import Foundation

/// Represents one active inline-completion session after the model has produced a suggestion.
/// `SuggestionInteractionState` owns this immutable value while the user accepts or types through
/// it. Prediction and presentation have separate boundaries: the model decodes further than the
/// ghost shows (`SuggestionLength`), and the ghost may offer only a word ending. Consuming visible
/// text reveals the already predicted continuation without rebuilding the request or resetting its
/// AX anchor, and never changes a word already shown: the window is counted from the caret, and
/// the buffer only grows (`extendingPrediction`).
struct ActiveSuggestionSession: Equatable, Sendable {
    /// The focused field state that produced the original suggestion.
    /// We keep this as the anchor so later text changes can be interpreted as:
    /// "user consumed part of the suggestion" vs "user diverged from it."
    let baseContext: FocusedInputContext
    /// All predicted text, including following words that have not been offered for acceptance yet.
    let fullText: String
    /// Absolute character boundary for the first offer, usually an uncertain word ending. Once
    /// consumption reaches this boundary, the following text can be offered. Nil has no first-step
    /// restriction; retaining nil matters when streaming later extends an unrestricted prediction.
    let initialVisibleCharacterCount: Int?
    /// How much of the buffer the ghost offers from the caret (see `SuggestionWindow`); nil offers
    /// all of it.
    let length: SuggestionLength?
    /// Each decoded token's share of `fullText`, for the window's token count.
    let tokens: [SuggestionToken]
    /// True while more text may follow `fullText` (decoding ran to its budget, or is still
    /// streaming): its last word may be cut off, so the window does not offer it yet.
    let isOpen: Bool
    let consumedCharacterCount: Int
    /// Absolute end of the text the ghost has already shown, carried by every derived session and by
    /// `SuggestionInteractionState.install` into the next one of the same suggestion. The window never
    /// offers less than that.
    let shownCharacterCount: Int?
    let latency: TimeInterval
    /// Where more of the suggestion comes from once its buffer runs out (see `SuggestionTail`).
    let tail: SuggestionTail
    /// True while the user is typing fast: the ghost offers only the next word of its window, so a
    /// suggestion answered again after every key does not stream its following words in over and
    /// over (Dec 5). It also holds a suggestion shown whole before the typing began to its next
    /// word: more than one word while typing fast read as the rule not holding (Dec 8). Set and
    /// cleared by `SuggestionInteractionState`; the floor (`shownCharacterCount`) is kept, so a
    /// pause or a Tab brings the words back.
    let showsNextWordOnly: Bool

    init(
        baseContext: FocusedInputContext,
        fullText: String,
        initialVisibleCharacterCount: Int? = nil,
        length: SuggestionLength? = nil,
        tokens: [SuggestionToken]? = nil,
        isOpen: Bool = false,
        consumedCharacterCount: Int = 0,
        shownCharacterCount: Int? = nil,
        latency: TimeInterval,
        tail: SuggestionTail = .ended,
        showsNextWordOnly: Bool = false
    ) {
        self.baseContext = baseContext
        self.fullText = fullText
        self.initialVisibleCharacterCount = initialVisibleCharacterCount.map { min(max($0, 0), fullText.count) }
        self.length = length
        self.tokens = SuggestionToken.covering(fullText, tokens ?? [])
        self.isOpen = isOpen
        self.consumedCharacterCount = min(max(consumedCharacterCount, 0), fullText.count)
        self.shownCharacterCount = shownCharacterCount.map { min(max($0, 0), fullText.count) }
        self.latency = latency
        self.tail = tail
        self.showsNextWordOnly = showsNextWordOnly
    }

    /// The full buffered tail is used to reconcile user-authored text and decide exhaustion. It
    /// must not be used for acceptance: accepting an unseen following word would break the promise
    /// that Tab inserts only the ghost currently offered to the user.
    var predictedRemainingText: String {
        fullText.droppingLeadingCharacters(consumedCharacterCount)
    }

    /// The field's text before the caret now, by the session's own count: the text it was generated
    /// for plus what of it was typed or accepted. Exact even while the host has not published it yet.
    var precedingTextAtCaret: String {
        baseContext.precedingText + fullText.prefix(consumedCharacterCount)
    }

    /// The field's text before the caret once the whole suggestion is typed or accepted: the text
    /// it was generated for plus all of it, whatever the host has published so far.
    var precedingTextOnceTypedThrough: String {
        baseContext.precedingText + fullText
    }

    /// The next visible and acceptable offer. It advances through the buffered prediction, so a
    /// short ghost does not require a fresh model call after every word.
    var remainingText: String {
        // Until the first offer is consumed the window sees only it, and it is complete.
        var availableText = fullText
        var isOpen = isOpen
        if let initialVisibleCharacterCount, consumedCharacterCount < initialVisibleCharacterCount {
            availableText = fullText.leadingCharacters(initialVisibleCharacterCount)
            isOpen = false
        }
        guard let length else { return availableText.droppingLeadingCharacters(consumedCharacterCount) }
        var shown = SuggestionWindow.visibleText(
            in: availableText, from: consumedCharacterCount, tokens: tokens, length: length, isOpen: isOpen
        )
        if let shownCharacterCount, shownCharacterCount > consumedCharacterCount + shown.count {
            shown = String(fullText.leadingCharacters(shownCharacterCount).dropFirst(consumedCharacterCount))
        }
        // Cut after the floor: while the user types fast the ghost is one word, however much of the
        // suggestion was shown before the typing began. The floor itself is kept, so the words
        // come back when the hold ends.
        return showsNextWordOnly ? SuggestionUnits.next(in: shown) : shown
    }

    /// The end of what the ghost shows now, kept as the floor for the next state of this suggestion.
    /// While the next-word hold cuts the ghost short, the floor from before the cut counts: typing
    /// through a held word or a refill must not lose the words the reveal brings back.
    var shownEnd: Int {
        max(shownCharacterCount ?? 0, consumedCharacterCount + remainingText.count)
    }

    /// Nothing left to offer. A whitespace-only tail counts: "ghost spaces" are confusing and not
    /// worth preserving. So does a half word at the end of an open buffer that was never extended.
    var isExhausted: Bool {
        remainingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Tokens of the buffer from the caret on: what the ghost can still be cut from. Counted from
    /// the caret, not from the end of what is shown, because an open buffer holds back the word that
    /// reaches its end: a held-back word of three tokens kept the count past the shown words at three
    /// while Tabs and typing shrank the ghost to one word, and no refill started (Dec 4).
    var tokensAheadOfCaret: Int {
        SuggestionWindow.tokenCount(tokens, from: consumedCharacterCount, to: fullText.count)
    }

    /// True when the ghost stops before a piece of the buffer that would take it past the token
    /// limit: the window is full, however few words it shows ("Thanks" before "! 2025", six
    /// tokens of its own).
    var isCutAtTokenLimit: Bool {
        guard let length else { return false }
        let visibleEnd = consumedCharacterCount + remainingText.count
        let unit = SuggestionUnits.next(in: String(fullText.dropFirst(visibleEnd)))
        guard !unit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let wordEnd = visibleEnd + unit.count - unit.reversed().prefix(while: \.isWhitespace).count
        return SuggestionWindow.tokenCount(tokens, from: consumedCharacterCount, to: wordEnd) > length.tokenLimit
    }

    /// The same session showing at least `count` characters of its buffer from its start (the floor
    /// `SuggestionInteractionState.install` carries over).
    func showing(atLeast count: Int) -> ActiveSuggestionSession {
        ActiveSuggestionSession(
            baseContext: baseContext,
            fullText: fullText,
            initialVisibleCharacterCount: initialVisibleCharacterCount,
            length: length,
            tokens: tokens,
            isOpen: isOpen,
            consumedCharacterCount: consumedCharacterCount,
            shownCharacterCount: max(shownCharacterCount ?? 0, count),
            latency: latency,
            tail: tail,
            showsNextWordOnly: showsNextWordOnly
        )
    }

    /// The same session offering only its next word (`showsNextWordOnly`), or its whole window again.
    /// It keeps its floor (`shownCharacterCount`) but sets none: for a session already on screen, the
    /// caller keeps what it shows with `showing(atLeast:)` first.
    func showingNextWordOnly(_ nextWordOnly: Bool) -> ActiveSuggestionSession {
        guard nextWordOnly != showsNextWordOnly else { return self }
        return ActiveSuggestionSession(
            baseContext: baseContext,
            fullText: fullText,
            initialVisibleCharacterCount: initialVisibleCharacterCount,
            length: length,
            tokens: tokens,
            isOpen: isOpen,
            consumedCharacterCount: consumedCharacterCount,
            shownCharacterCount: shownCharacterCount,
            latency: latency,
            tail: tail,
            showsNextWordOnly: nextWordOnly
        )
    }

    /// Returns a new session advanced by the accepted or typed character count.
    /// The original value stays unchanged because this type models immutable interaction state.
    func advancing(by consumedCharacters: Int) -> ActiveSuggestionSession {
        withConsumedCharacters(consumedCharacterCount + max(consumedCharacters, 0))
    }

    /// Rebuilds the session from a fully observed live editor state during reconciliation.
    /// This is useful when AX catches up after optimistic UI updates such as partial Tab accepts.
    func withConsumedCharacters(_ consumedCharacters: Int) -> ActiveSuggestionSession {
        ActiveSuggestionSession(
            baseContext: baseContext,
            fullText: fullText,
            initialVisibleCharacterCount: initialVisibleCharacterCount,
            length: length,
            tokens: tokens,
            isOpen: isOpen,
            consumedCharacterCount: consumedCharacters,
            shownCharacterCount: shownEnd,
            latency: latency,
            tail: tail,
            showsNextWordOnly: showsNextWordOnly
        )
    }

    /// Streaming, lookahead and refills may append prediction text, but cannot revise characters
    /// the user has already seen or consumed. The unchanged anchor and consumed position let the
    /// interaction owner preserve any outstanding AX-publication sentinel while adding following
    /// words. `addedTokens` cover the appended text (estimated when nil); `isOpen` says whether
    /// still more may follow it, and `tail` where it comes from.
    func extendingPrediction(
        to extendedText: String, addedTokens: [SuggestionToken]? = nil, isOpen: Bool? = nil, tail: SuggestionTail? = nil
    ) -> ActiveSuggestionSession? {
        guard extendedText.hasPrefix(fullText) else { return nil }
        let added = String(extendedText.dropFirst(fullText.count))
        return ActiveSuggestionSession(
            baseContext: baseContext,
            fullText: extendedText,
            initialVisibleCharacterCount: initialVisibleCharacterCount,
            length: length,
            tokens: tokens + SuggestionToken.covering(added, addedTokens ?? []),
            isOpen: isOpen ?? self.isOpen,
            consumedCharacterCount: consumedCharacterCount,
            shownCharacterCount: shownEnd,
            latency: latency,
            tail: tail ?? self.tail,
            showsNextWordOnly: showsNextWordOnly
        )
    }
}

/// Where more of a suggestion comes from once its buffer runs out. It travels with the buffer it
/// belongs to, so a suggestion that is replaced, restored from the cache or grown can never be
/// refilled from another one's decode, and "is more on its way" is a question about the session
/// itself (`SuggestionCoordinator.isAwaitingExtension`).
enum SuggestionTail: Equatable, Sendable {
    /// Nothing: the suggestion ends where its buffer does.
    case ended
    /// The request it was streamed from (work `workID`) is still decoding; that request's final
    /// result extends the suggestion (`SuggestionCoordinator.extendStreamedSession`).
    case streaming(workID: UInt64)
    /// The model can keep decoding after the buffer: a refill continues it
    /// (`SuggestionCoordinator.refillIfRunningLow`).
    case decoding(SuggestionContinuation)
    /// A phrase from the user's typing history. It ends where history did; the model's words after
    /// it come from a separate request (`SuggestionCoordinator.prepareContinuation`).
    case historyPhrase

    /// The decode a refill continues, if any.
    var continuation: SuggestionContinuation? {
        if case let .decoding(continuation) = self { return continuation }
        return nil
    }
}

/// Records the chunk committed by the most recent full acceptance and the field text it was
/// appended after. The coordinator stamps this on a final-chunk accept and consumes it on the next
/// generation. If the model only re-proposes `text` while the live preceding text still equals
/// `precedingText`, the host has not published our insert yet (the Chromium AX-publish race), so the
/// suggestion is dropped instead of looping accept/regenerate/accept on the last word.
struct AcceptedSuggestionTail: Equatable, Sendable {
    let text: String
    let precedingText: String
}

private extension String {
    /// Swift `String` is a collection of extended grapheme clusters, not bytes.
    /// These helpers slice by user-visible characters so emoji and composed characters stay intact.
    /// That matters because autocomplete acceptance is a user-facing action, not a byte-level one.
    func leadingCharacters(_ count: Int) -> String {
        String(prefix(max(count, 0)))
    }

    func droppingLeadingCharacters(_ count: Int) -> String {
        String(dropFirst(max(count, 0)))
    }
}
