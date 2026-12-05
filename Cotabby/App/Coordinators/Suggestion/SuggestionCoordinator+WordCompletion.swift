import Foundation

/// Adapts pure word/presentation policies to the app's spell checker, local dictionary, and live
/// work identity. Keeping this at the orchestration boundary avoids giving pure rules access to
/// AppKit or user settings, and keeps the prediction lifecycle readable.
extension SuggestionCoordinator {
    /// Keeps prediction separate from its first visible offer. An uncertain word ending can be
    /// shown conservatively while its following words stay buffered. Validate their first word
    /// independently: the seam check that approved a name ending did not approve `teh` after it.
    func bufferedCompletionText(_ prediction: String, visibleText: String,
                                context: FocusedInputContext, isFinal: Bool) -> String {
        var buffered = visibleText
        if prediction.hasPrefix(visibleText), prediction.count > visibleText.count {
            let following = String(prediction.dropFirst(visibleText.count))
            if case .show = CompletionSeamGuard.presentation(
                precedingText: context.precedingText + visibleText + " ", completion: following,
                isFinal: isFinal, spellingAssessment: spellingAssessor(context: context)
            ) { buffered = prediction }
        }
        // A partial's session is open, so its window already holds back the word still being decoded.
        // Animated streaming shows that word as it forms, so its session is not open; there the word
        // that may still grow is left out of the buffer instead, or a Tab that stops the stream would
        // later offer a fragment (`ag` of `world ag`) as a word. What is shown stays.
        if !isFinal, settingsSnapshot.streamSuggestionsWhileGenerating {
            buffered = SuggestionUnits.settled(buffered, keepingAtLeast: SuggestionUnits.next(in: visibleText).count)
        }
        return buffered
    }

    /// Partials and the final result offer the same window (`SuggestionLength`), counted over the
    /// tokens decoded so far, so the ghost grows word by word as the model writes and the final
    /// result only adds to it. `modelTokens` are the decoded tokens behind `prediction` and
    /// `reachedTokenLimit` whether decoding ran to its budget (see `SuggestionResult`).
    func startCompletionSession(prediction: String, visibleText: String, context: FocusedInputContext,
                                latency: TimeInterval, isFinal: Bool, wordEndingOnly: Bool = false,
                                modelTokens: [GenerationTrace.Token] = [],
                                reachedTokenLimit: Bool = false, tail: SuggestionTail = .ended) -> ActiveSuggestionSession {
        interactionState.install(completionSession(
            prediction: prediction, visibleText: visibleText, context: context, latency: latency, isFinal: isFinal,
            wordEndingOnly: wordEndingOnly, modelTokens: modelTokens, reachedTokenLimit: reachedTokenLimit, tail: tail
        ))
    }

    /// The session `startCompletionSession` installs, without installing it. `tail` is where more
    /// comes from; a decode to refill is kept only while the buffer runs to where it stopped.
    func completionSession(prediction: String, visibleText: String, context: FocusedInputContext,
                           latency: TimeInterval, isFinal: Bool, wordEndingOnly: Bool = false,
                           modelTokens: [GenerationTrace.Token] = [],
                           reachedTokenLimit: Bool = false, tail: SuggestionTail = .ended) -> ActiveSuggestionSession {
        let fullText = bufferedCompletionText(prediction, visibleText: visibleText, context: context, isFinal: isFinal)
        // A partial is still growing unless streaming shows its words as they form; a final result
        // may continue only if it ran to the budget and nothing after the seam check was dropped.
        let isOpen = isFinal ? reachedTokenLimit && fullText == prediction : !settingsSnapshot.streamSuggestionsWhileGenerating
        return ActiveSuggestionSession(
            baseContext: context, fullText: fullText,
            initialVisibleCharacterCount: wordEndingOnly || fullText != visibleText ? visibleText.count : nil,
            length: suggestionLength, tokens: SuggestionToken.spans(for: fullText, from: modelTokens),
            isOpen: isOpen, latency: latency, tail: tail.continuation == nil || isOpen ? tail : .ended
        )
    }

    /// The configured window: the settings' token limit.
    var suggestionLength: SuggestionLength {
        SuggestionLength(tokenLimit: settingsSnapshot.suggestionTokenLimit)
    }

    func completionPresentation(
        text: String, context: FocusedInputContext, isFinal: Bool
    ) -> CompletionSeamGuard.PresentationDecision {
        CompletionSeamGuard.presentation(
            precedingText: context.precedingText, completion: text, isFinal: isFinal,
            spellingAssessment: spellingAssessor(context: context)
        )
    }

    /// Spelling as the seam guard sees it: a word in the document, the glossary or the screen text
    /// the request was given is known (a name copied from the screen is not a typo); anything else
    /// goes to the spell checker, memoized per word.
    private func spellingAssessor(context: FocusedInputContext) -> (String) -> CompletionSeamGuard.SpellingAssessment {
        let knownReferences = Set(completionReferenceWords(context: context).map { $0.lowercased() })
        return { word in
            if knownReferences.contains(word.lowercased()) { return .known }
            if let cached = self.suggestionStreamingState.spellingAssessments[word] { return cached }
            let assessment = self.completionSpellingAssessment(for: word)
            self.suggestionStreamingState.spellingAssessments[word] = assessment
            return assessment
        }
    }

    func completionReferenceWords(context: FocusedInputContext) -> Set<String> {
        let field = FocusedInputIdentity(elementIdentifier: context.elementIdentifier, focusChangeSequence: context.focusChangeSequence)
        return WordCompletionFallback.referenceWords(precedingText: context.precedingText,
                                                    trailingText: context.trailingText,
                                                    glossary: settingsSnapshot.extendedContext,
                                                    screenText: screenTextPin.pinnedText(for: field) ?? "")
    }

    /// A final unusable model result may fall back to a single exact-prefix word ending. This
    /// remains entirely local even for the endpoint backend and never invokes another generation.
    func localWordCompletion(context: FocusedInputContext) -> String? {
        guard context.trailingText.first?.isLetter != true,
              let prefix = CaretWordContext.unfinishedWord(in: context.precedingText) else { return nil }
        let languages = SpellingDictionaryCatalog.languages(for: settingsSnapshot.enabledSpellingDictionaryCodes)
        let language = spellingLanguageResolver.resolve(precedingText: context.precedingText,
                                                       currentWord: prefix, enabledLanguages: languages)
        let candidates = language.map { symSpellCorrector.completionCandidates(for: prefix, language: $0) } ?? []
        return WordCompletionFallback.suffix(for: prefix, references: completionReferenceWords(context: context),
                                             dictionaryCandidates: candidates, locale: language?.caseLocale)
    }

    func wasDismissed(_ text: String, context: FocusedInputContext) -> Bool {
        dismissalMemory.suppresses(identityKey: context.suggestionSessionIdentityKey,
                                  precedingText: context.precedingText, trailingText: context.trailingText,
                                  completion: text, at: ProcessInfo.processInfo.systemUptime)
    }

    func presentationDelay(context: FocusedInputContext) -> TimeInterval {
        typingCadence.remainingDelay(identityKey: context.focusedInputIdentityKey,
                                     precedingText: context.precedingText, at: ProcessInfo.processInfo.systemUptime)
    }

    /// Await inside the existing generation task so cancellation remains owned by the work
    /// controller. The caller must re-read focus and validate again after this suspension.
    func waitForTypingPause(workID: UInt64) async -> Bool {
        if let raw = focusModel.snapshot.context {
            let context = interactionState.materializeContext(from: raw)
            let delay = presentationDelay(context: context)
            if delay > 0 {
                do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return false }
            }
        }
        return !Task.isCancelled && workController.isCurrent(workID)
    }
}
