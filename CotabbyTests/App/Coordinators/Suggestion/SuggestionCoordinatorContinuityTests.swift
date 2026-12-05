import Foundation
import XCTest
@testable import Cotabby

/// Replays the visible typing experience across prediction, presentation, insertion, and AX
/// publication. The recording rig keeps the engine and host editor deterministic while the real
/// coordinator owns cancellation and promotion of following words.
@MainActor
final class SuggestionCoordinatorContinuityTests: SuggestionCoordinatorRigTestCase {
    func testConfiguredEndpointWaitsForCorrectionAcceptanceAndPublicationBeforeRequesting() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Please recieve "),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(
                selectedEngine: .openAICompatible, debounceMilliseconds: 1,
                suppressCompletionsOnTypo: true, offerTypoCorrections: true
            )
        ))
        rig.coordinator.symSpellCorrector.loadForTesting(contents: "receive 100\n")
        rig.engine.resultProvider = { request in
            SuggestionResult(generation: request.generation, rawText: "the package", text: "the package", latency: 0.01)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession?.kind.isCorrection == true }
        XCTAssertNil(rig.coordinator.preparedContinuation)
        XCTAssertTrue(rig.engine.requests.isEmpty, "An unaccepted hypothetical edit must not create endpoint traffic")
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertTrue(rig.engine.requests.isEmpty)
        rig.setFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Please receive "))
        await waitUntil { !rig.engine.requests.isEmpty }
        XCTAssertTrue(rig.engine.requests.allSatisfy { $0.prefixText == "Please receive " })
    }

    func testUnknownWordEndingRetainsFollowingWordsUntilTheVisibleEndingIsAccepted() async {
        let rig = retained(makeCoordinatorRig(snapshot: CotabbyTestFixtures.focusedInputSnapshot(
            precedingText: "Use Zorbquux"
        )))
        rig.engine.resultProvider = { request in
            // Pin only the invented joined word's lexical evidence. This keeps the integration
            // replay independent of the user's installed spell-checking dictionaries.
            rig.coordinator.suggestionStreamingState.spellingAssessments["Zorbquuxbeam"] = .uncorrectableTypo
            return SuggestionResult(generation: request.generation, rawText: "beam for the device",
                                    text: "beam for the device", latency: 0.01)
        }

        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession != nil }

        XCTAssertEqual(rig.interactionState.activeSession?.fullText, "beam for the device")
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "beam")
        XCTAssertEqual(rig.overlayController.shownTexts, ["beam"])
        XCTAssertTrue(rig.coordinator.acceptEntireSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks, ["beam"])
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " for the device")
        XCTAssertEqual(rig.engine.requests.count, 1)
    }

    func testOneWordPresentationFullAcceptInsertsOnlyTheVisibleWordThenOffersTheNext() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello "),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(suggestionTokenLimit: 1, debounceMilliseconds: 1)
        ))
        rig.engine.resultProvider = { request in
            SuggestionResult(generation: request.generation, rawText: "world again tomorrow",
                             text: "world again tomorrow", latency: 0.01)
        }

        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession != nil }

        XCTAssertEqual(rig.overlayController.shownTexts, ["world"])
        XCTAssertTrue(rig.coordinator.acceptEntireSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks, ["world"])
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " again")
        XCTAssertEqual(rig.interactionState.activeSession?.predictedRemainingText, " again tomorrow")
        XCTAssertEqual(rig.engine.requests.count, 1)
    }

    /// A one-token length decodes ahead without showing it: the first word appears once it is
    /// complete, while the decode goes on (never half a word), and a Tab then reveals the next
    /// decoded word with no new model call.
    func testOneTokenLengthShowsTheFirstWordEarlyAndTabRevealsTheWordDecodedAhead() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello "),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(suggestionTokenLimit: 1, debounceMilliseconds: 1)
        ))
        let gate = ResultGate()
        defer { gate.resume(text: "world again tomorrow"); rig.coordinator.stop() }
        rig.engine.partialTexts = ["worl", "world ag"]
        rig.engine.resultProvider = { request in await gate.wait(for: request) }

        rig.coordinator.schedulePrediction()
        await waitUntil { gate.isWaiting && rig.overlayController.shownTexts == ["world"] }
        // One token shown plus the lookahead, raised to the configuration's floor of five.
        XCTAssertEqual(rig.engine.requests.first?.maxPredictionTokens, 5)

        gate.resume(text: "world again tomorrow")
        await waitUntil { rig.interactionState.activeSession?.fullText == "world again tomorrow" }
        XCTAssertEqual(rig.overlayController.shownTexts, ["world"], "the words decoded ahead stay hidden")
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks, ["world"])
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " again")
        XCTAssertEqual(rig.engine.requests.count, 1)
    }

    /// When the model puts a comma first, the first word shows with it (", world"), never the comma
    /// alone or nothing, and the comma does not count as the first word.
    func testFirstWordShowsALeadingCommaWithTheWordAfterIt() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello"),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(suggestionTokenLimit: 1, debounceMilliseconds: 1)
        ))
        let gate = ResultGate()
        defer { gate.resume(text: ", world again"); rig.coordinator.stop() }
        rig.engine.partialTexts = [",", ", wor", ", world ag"]
        rig.engine.resultProvider = { request in await gate.wait(for: request) }

        rig.coordinator.schedulePrediction()
        await waitUntil { gate.isWaiting && rig.overlayController.shownTexts == [", world"] }

        gate.resume(text: ", world again")
        await waitUntil { rig.interactionState.activeSession?.fullText == ", world again" }
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks, [", world"])
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " again")
    }

    /// A suggestion that ran to its decode budget is refilled in the background once an accept
    /// leaves less than the lookahead ready. The refill continues the model's own decode with the
    /// suggestion's prompt unchanged (no new request), so the words on screen stay exactly as they
    /// were and the half-finished last word becomes showable.
    func testAcceptRefillsAnOpenBufferFromTheModelsOwnDecode() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello "),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(suggestionTokenLimit: 3, debounceMilliseconds: 1)
        ))
        rig.engine.resultProvider = { request in
            var result = SuggestionResult(generation: request.generation, rawText: "there my good friend",
                                          text: "there my good friend", latency: 0.01)
            result.reachedTokenLimit = true
            result.continuation = Self.continuation(of: request, text: "there my good friend")
            return result
        }
        rig.engine.continuationProvider = { continuation, _ in
            SuggestionResult(generation: continuation.request.generation, rawText: "there my good friend and more",
                             text: " and more", latency: 0.01)
        }

        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession != nil }
        // Estimated at four characters a token, "there my" fits three tokens; "friend" may be cut.
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "there my")
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " my good")

        await waitUntil { rig.interactionState.activeSession?.fullText == "there my good friend and more" }
        XCTAssertEqual(rig.engine.requests.count, 1, "A refill continues the decode; the prompt is not rebuilt")
        XCTAssertEqual(rig.engine.continuations.first?.request.prefixText, "Hello ")
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " my good")
        XCTAssertEqual(rig.interactionState.activeSession?.isOpen, false)
    }

    /// A refill that cannot continue changes nothing on screen and is not retried.
    func testFailedRefillKeepsTheShownWords() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello "),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(suggestionTokenLimit: 3, debounceMilliseconds: 1)
        ))
        rig.engine.resultProvider = { request in
            var result = SuggestionResult(generation: request.generation, rawText: "there my good friend",
                                          text: "there my good friend", latency: 0.01)
            result.reachedTokenLimit = true
            result.continuation = Self.continuation(of: request, text: "there my good friend")
            return result
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession != nil }
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        await waitUntil { rig.engine.continuations.count == 1 && rig.coordinator.refillTask == nil }
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " my good")
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        await Task.yield()
        XCTAssertEqual(rig.engine.continuations.count, 1)
        XCTAssertEqual(rig.engine.requests.count, 1)
    }

    /// Typing into a suggestion whose open buffer ends in a word of several tokens asks for more
    /// once less than a decode is left ahead of the caret. Counting only the tokens past the shown
    /// words never did: the held-back last word (". I'll", three tokens) kept that count at three
    /// while typing shrank the ghost to one word, "ions" after "any quest" (found by the ghost
    /// end-to-end test, the one-word ghosts Jiayi reported on Dec 4).
    func testTypingIntoABufferEndingInAHeldBackWordAsksForMore() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Let me know if you have any ques"),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(suggestionTokenLimit: 6, debounceMilliseconds: 1)
        ))
        let text = "tions. I'll"
        rig.engine.resultProvider = { request in
            var result = SuggestionResult(generation: request.generation, rawText: text, text: text, latency: 0.01)
            result.tokens = ["t", "ions", ".", " I", "'ll"].map { GenerationTrace.Token(text: $0, probability: 1) }
            result.reachedTokenLimit = true
            result.continuation = Self.continuation(of: request, text: text)
            return result
        }
        rig.engine.continuationProvider = { continuation, _ in
            var result = SuggestionResult(generation: continuation.request.generation, rawText: text + " send you the",
                                          text: " send you the", latency: 0.01)
            result.tokens = [" send", " you", " the"].map { GenerationTrace.Token(text: $0, probability: 1) }
            result.reachedTokenLimit = true
            return result
        }

        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession != nil }
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "tions")
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: "t"))
        rig.setFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Let me know if you have any quest"))

        await waitUntil { rig.interactionState.activeSession?.remainingText == "ions. I'll send you" }
        XCTAssertEqual(rig.engine.requests.count, 1, "the refill continues the suggestion; nothing is asked again")
    }

    /// A phrase from typing history ends where the history did. The model's words after it are
    /// prepared and attached behind it, open, so the ghost is refilled like a model suggestion as
    /// the user takes the phrase instead of shrinking to its last word and going blank.
    func testHistoryPhraseGetsTheModelsWordsAfterItAsAnOpenBuffer() async {
        await assertHistoryPhraseGetsTheModelsWordsAfterIt(reschedulingOnceShown: false)
    }

    /// A prediction scheduled right after the phrase showed (a late host publish does this) finds
    /// the same phrase in the suggestion cache. It keeps the session on screen and prepares the
    /// following words again; re-showing the cached text instead dropped them, and the phrase ran
    /// dry after a few words (the ghost keyboard test, Dec 4).
    func testPredictionRightAfterAHistoryPhraseKeepsItAndItsFollowingWords() async {
        await assertHistoryPhraseGetsTheModelsWordsAfterIt(reschedulingOnceShown: true)
    }

    private func assertHistoryPhraseGetsTheModelsWordsAfterIt(reschedulingOnceShown: Bool) async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Ok let me "),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(suggestionTokenLimit: 6, debounceMilliseconds: 1)
        ))
        // The model's words are held until the prediction below has run, as a real decode takes
        // longer than the host's late publish.
        let hold = Hold(released: !reschedulingOnceShown)
        rig.engine.resultProvider = { request in
            guard request.prefixText.hasSuffix("type ") else {
                var phrase = SuggestionResult(generation: request.generation, rawText: "try to type", text: "try to type", latency: 0.001)
                phrase.isHistoryPhrase = true
                return phrase
            }
            while !hold.released { try? await Task.sleep(nanoseconds: 2_000_000) }
            let text = "a few words here"
            var result = SuggestionResult(generation: request.generation, rawText: text, text: text, latency: 0.01)
            result.tokens = ["a", " few", " words", " here"].map { GenerationTrace.Token(text: $0, probability: 1) }
            result.reachedTokenLimit = true
            result.continuation = Self.continuation(of: request, text: text)
            return result
        }
        rig.engine.continuationProvider = { continuation, _ in
            SuggestionResult(generation: continuation.request.generation, rawText: "a few words here and more",
                             text: " and more", latency: 0.01)
        }

        rig.coordinator.schedulePrediction()
        if reschedulingOnceShown {
            await waitUntil { rig.interactionState.activeSession?.fullText == "try to type" && rig.engine.requests.count == 2 }
            rig.coordinator.schedulePrediction()
            await waitUntil { rig.engine.requests.count >= 3 }
            hold.released = true
        }
        // Attached open, the model's words are refilled from its own decode at once: the estimated
        // phrase plus four tokens leave less than a decode ahead of the caret.
        await waitUntil { rig.interactionState.activeSession?.fullText == "try to type a few words here and more" }
        XCTAssertEqual(rig.engine.requests.first?.prefixText, "Ok let me ")
        XCTAssertEqual(rig.engine.requests.last?.prefixText, "Ok let me try to type ")
        XCTAssertEqual(rig.engine.continuations.map(\.request.prefixText), ["Ok let me try to type "])
    }

    @MainActor
    private final class Hold {
        var released: Bool
        init(released: Bool) { self.released = released }
    }

    /// Every finished word shows as soon as it is decoded, not only the first one with the rest at
    /// the end (Jiayi, Dec 4): the ghost grows through the partials, each presentation adding to
    /// the one before, and the final result only adds the rest.
    func testWordsShowAsTheyAreDecoded() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello "),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(
                suggestionTokenLimit: 16, debounceMilliseconds: 1, predictAheadWhileTyping: false
            )
        ))
        let gate = ResultGate()
        defer { gate.resume(text: "world again today and more"); rig.coordinator.stop() }
        rig.engine.partialTexts = ["world ag", "world again to", "world again today an"]
        rig.engine.resultProvider = { request in await gate.wait(for: request) }

        rig.coordinator.schedulePrediction()
        await waitUntil { gate.isWaiting && rig.interactionState.activeSession?.remainingText == "world again today" }
        gate.resume(text: "world again today and more")
        await waitUntil { rig.overlayController.shownTexts.last == "world again today and more" }
        let shown = rig.overlayController.shownTexts
        for (earlier, later) in zip(shown, shown.dropFirst()) {
            XCTAssertTrue(later.hasPrefix(earlier), "\(later) must add to \(earlier)")
        }
    }

    private static func continuation(of request: SuggestionRequest, text: String) -> SuggestionContinuation {
        SuggestionContinuation(
            generation: GenerationContinuation(id: UUID(), promptTokens: [], outputTokens: [], outputBytes: Array(text.utf8)),
            request: request, normalizedText: text
        )
    }

    /// Typing the first word a stream showed early keeps that stream running, with no typing
    /// candidate collecting it (as for the speculative requests most keys start); its final result
    /// then extends the shown session in place, typed letters kept, to the full window. Cancelling
    /// it left that one word as the whole suggestion (Jiayi, Dec 4).
    func testTypingThroughAStreamedFirstWordKeepsTheStreamAndExtendsTheSession() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello "),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(
                suggestionTokenLimit: 6, debounceMilliseconds: 1, predictAheadWhileTyping: false
            )
        ))
        let gate = ResultGate()
        defer { gate.resume(text: "world again today"); rig.coordinator.stop() }
        rig.engine.partialTexts = ["world ag"]
        rig.engine.resultProvider = { request in await gate.wait(for: request) }

        rig.coordinator.schedulePrediction()
        await waitUntil { gate.isWaiting && rig.interactionState.activeSession?.remainingText == "world" }
        for (index, letter) in ["w", "o"].enumerated() {
            _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: letter))
            rig.setFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello " + "wo".prefix(index + 1)))
        }
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "rld")

        gate.resume(text: "world again today")
        await waitUntil { rig.interactionState.activeSession?.fullText == "world again today" }
        XCTAssertEqual(rig.interactionState.activeSession?.consumedCharacterCount, 2)
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "rld again today")
        XCTAssertEqual(rig.engine.requests.count, 1, "The stream's own answer is used; nothing is asked again")
    }

    /// A Tab on a streamed word, with more of the stream already buffered, keeps the stream too;
    /// its final result extends the session after the accepted word.
    func testTabOnAStreamedWordKeepsTheStreamAndExtendsTheSession() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello "),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(
                suggestionTokenLimit: 6, debounceMilliseconds: 1, predictAheadWhileTyping: false
            )
        ))
        let gate = ResultGate()
        defer { gate.resume(text: "world again today"); rig.coordinator.stop() }
        rig.engine.partialTexts = ["world again to"]
        rig.engine.resultProvider = { request in await gate.wait(for: request) }

        rig.coordinator.schedulePrediction()
        await waitUntil { gate.isWaiting && rig.interactionState.activeSession?.remainingText == "world again" }
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks, ["world"])
        rig.setFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello world"))

        gate.resume(text: "world again today")
        await waitUntil { rig.interactionState.activeSession?.fullText == "world again today" }
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " again today")
        XCTAssertEqual(rig.engine.requests.count, 1)
    }

    /// A Tab that takes the only word a stream has shown keeps the session for the stream's final
    /// result instead of asking again from the caret; a Tab pressed meanwhile is held, then takes
    /// the next word once the result arrives.
    func testTabTakingAStreamsOnlyWordWaitsForItsResult() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello "),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(
                suggestionTokenLimit: 6, debounceMilliseconds: 1, predictAheadWhileTyping: false
            )
        ))
        let gate = ResultGate()
        defer { gate.resume(text: "world again today"); rig.coordinator.stop() }
        rig.engine.partialTexts = ["world ag"]
        rig.engine.resultProvider = { request in await gate.wait(for: request) }

        rig.coordinator.schedulePrediction()
        await waitUntil { gate.isWaiting && rig.interactionState.activeSession?.remainingText == "world" }
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        rig.setFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello world"))
        XCTAssertEqual(rig.interactionState.activeSession?.isExhausted, true, "kept, used up, for the result")
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion(), "a Tab meanwhile is held, not passed to the host")

        gate.resume(text: "world again today")
        await waitUntil { rig.inserter.insertedChunks.count == 2 }
        XCTAssertEqual(rig.inserter.insertedChunks, ["world", " again"])
        XCTAssertEqual(rig.engine.requests.count, 1, "the stream's own result continues the suggestion")
    }

    /// Accepting the last shown word of an open buffer waits for its refill instead of ending the
    /// suggestion and asking again from the caret.
    func testAcceptingTheLastShownWordWaitsForTheRefill() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello "),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(suggestionTokenLimit: 3, debounceMilliseconds: 1)
        ))
        rig.engine.resultProvider = { request in
            var result = SuggestionResult(generation: request.generation, rawText: "there my good friend",
                                          text: "there my good friend", latency: 0.01)
            result.reachedTokenLimit = true
            result.continuation = Self.continuation(of: request, text: "there my good friend")
            return result
        }
        let refill = ResultGate()
        rig.engine.continuationProvider = { continuation, _ in await refill.wait(for: continuation.request) }

        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession != nil }
        var text = "Hello "
        for _ in 0..<3 {
            let before = rig.inserter.insertedChunks.count
            XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
            text += rig.inserter.insertedChunks.dropFirst(before).joined()
            rig.setFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: text))
        }
        XCTAssertEqual(text, "Hello there my good")
        XCTAssertEqual(rig.interactionState.activeSession?.isExhausted, true, "the half word friend waits for the refill")

        await waitUntil { refill.isWaiting }
        refill.resume(text: " and more")
        await waitUntil { rig.interactionState.activeSession?.remainingText == " friend and" }
        XCTAssertEqual(rig.engine.requests.count, 1)
    }

    func testStreamingGrowsFollowingWordBufferWithoutRedisplayingTheSameVisibleWord() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello "),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(
                suggestionTokenLimit: 1, debounceMilliseconds: 1, streamSuggestionsWhileGenerating: true
            )
        ))
        let gate = ResultGate()
        defer { gate.resume(text: "world again tomorrow"); rig.coordinator.stop() }
        rig.engine.partialTexts = ["world again ", "world again tomorrow "]
        rig.engine.resultProvider = { request in await gate.wait(for: request) }

        rig.coordinator.schedulePrediction()
        await waitUntil {
            gate.isWaiting && rig.interactionState.activeSession?.fullText == "world again tomorrow "
        }

        XCTAssertEqual(rig.overlayController.shownTexts, ["world"])
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "world")
        XCTAssertTrue(rig.coordinator.acceptEntireSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks, ["world"])
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " again")
        XCTAssertEqual(rig.interactionState.activeSession?.predictedRemainingText, " again tomorrow ")

        gate.resume(text: "world again tomorrow")
        await waitUntil { gate.didReturn }
        await Task.yield()
        XCTAssertEqual(rig.interactionState.activeSession?.consumedCharacterCount, 5,
                       "The cancelled stream's final result must not restart the already accepted word")
    }

    func testAcceptingAStreamedWordNeverRevealsAnIncompleteHiddenFollowingWord() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello "),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(
                suggestionTokenLimit: 1, debounceMilliseconds: 1, streamSuggestionsWhileGenerating: true
            )
        ))
        let gate = ResultGate()
        defer { gate.resume(text: "world again"); rig.coordinator.stop() }
        rig.engine.partialTexts = ["world ag"]
        rig.engine.resultProvider = { request in
            if request.prefixText == "Hello " { return await gate.wait(for: request) }
            return SuggestionResult(generation: request.generation, rawText: "", text: "", latency: 0.01)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { gate.isWaiting && rig.interactionState.activeSession?.remainingText == "world" }

        XCTAssertEqual(rig.interactionState.activeSession?.predictedRemainingText
            .trimmingCharacters(in: .whitespacesAndNewlines), "world",
            "An unfinished hidden model token is not a usable following word")
        rig.engine.partialTexts = []
        XCTAssertTrue(rig.coordinator.acceptEntireSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks, ["world"])
        XCTAssertFalse(rig.overlayController.state.isVisible, "the used-up suggestion waits for its stream")
        XCTAssertFalse(rig.overlayController.shownTexts.contains(" ag"))

        // The kept stream's final result brings the whole next word, never its unfinished start.
        gate.resume(text: "world again")
        await waitUntil { rig.overlayController.shownTexts.last == " again" }
        XCTAssertFalse(rig.overlayController.shownTexts.contains(" ag"))
    }

    func testLocalFallbackPredictsAfterTheCompletedWordAndAttachesTheHiddenContinuation() async {
        let rig = retained(makeCoordinatorRig(snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Please schedu")))
        rig.coordinator.symSpellCorrector.loadForTesting(contents: "schedule 100\nscheduled 5\n")
        rig.engine.resultProvider = { request in
            let text = request.prefixText == "Please schedu" ? " schedule a meeting" : "a meeting"
            return SuggestionResult(generation: request.generation, rawText: text, text: text, latency: 0.01)
        }

        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession?.fullText == "le a meeting" }

        XCTAssertEqual(rig.engine.requests.map(\.prefixText), ["Please schedu", "Please schedule "])
        XCTAssertEqual(rig.overlayController.shownTexts, ["le"])
        XCTAssertTrue(rig.coordinator.acceptEntireSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks, ["le"])
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " a meeting")
        XCTAssertEqual(rig.engine.requests.count, 2, "Acceptance should reveal the prepared tail without a third request")
    }

    func testAXOnlyWordExhaustionPreservesTheInflightContinuation() async {
        let rig = retained(makeCoordinatorRig(snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Please schedu")))
        let gate = ResultGate()
        defer { gate.resume(text: "a meeting"); rig.coordinator.stop() }
        rig.engine.resultProvider = { request in
            if request.prefixText == "Please schedu" {
                return SuggestionResult(generation: request.generation, rawText: "le", text: "le", latency: 0.01)
            }
            return await gate.wait(for: request)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { gate.isWaiting }

        // AX can publish matching input that the key tap never observed, for example an editor's
        // own text service. Exhaustion through this path must commit the same prepared request as
        // typed-through input, even though no optimistic key-event advancement occurred.
        publishText("Please schedule", in: rig)
        rig.coordinator.handleFocusSnapshotChange(rig.focusProvider.snapshot)
        XCTAssertNil(rig.interactionState.activeSession)
        XCTAssertEqual(rig.coordinator.preparedContinuation?.isCommitted, true)
        XCTAssertEqual(rig.engine.requests.map(\.prefixText), ["Please schedu", "Please schedule "])

        gate.resume(text: "a meeting")
        await waitUntil { rig.interactionState.activeSession?.remainingText == " a meeting" }
        XCTAssertEqual(rig.engine.requests.count, 2, "AX-only exhaustion must not restart the prepared generation")
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
    }

    func testRestoredCachedWordEndingImmediatelyPreparesItsFollowingWords() async {
        let snapshot = CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Please schedu")
        let rig = retained(makeCoordinatorRig(snapshot: snapshot))
        let gate = ResultGate()
        defer { gate.resume(text: "a meeting"); rig.coordinator.stop() }
        let context = rig.interactionState.materializeContext(from: snapshot)
        rig.coordinator.suggestionAnchorCache.record(identityKey: context.suggestionSessionIdentityKey,
            precedingText: context.precedingText, fullText: "le")
        rig.engine.resultProvider = { request in await gate.wait(for: request) }

        rig.coordinator.schedulePrediction()
        await waitUntil { gate.isWaiting }
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "le")
        XCTAssertEqual(rig.engine.requests.map(\.prefixText), ["Please schedule "],
                       "A cached ending avoids regenerating that word but must still prepare its continuation")

        gate.resume(text: "a meeting")
        await waitUntil { rig.interactionState.activeSession?.fullText == "le a meeting" }
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks, ["le"])
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " a meeting")
        XCTAssertEqual(rig.engine.requests.count, 1)
    }

    func testCorrectionContinuationStaysHiddenUntilTheExactReplacementPublishes() async {
        let rig = correctionRig()
        rig.engine.resultProvider = { request in
            SuggestionResult(generation: request.generation, rawText: "the package", text: "the package", latency: 0.01)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.coordinator.preparedContinuation?.readyText == "the package" }

        XCTAssertEqual(rig.engine.requests.map(\.prefixText), ["Please receive "])
        XCTAssertEqual(rig.overlayController.shownTexts, ["receive"])
        XCTAssertEqual(rig.interactionState.activeSession?.kind, .correction(typoWord: "recieve"))
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.replacements.map(\.text), ["receive "])
        XCTAssertNil(rig.interactionState.activeSession)
        XCTAssertFalse(rig.coordinator.usePreparedContinuationIfPossible(), "The old typo is not the prefetch target")

        publishText("Please receives ", in: rig)
        XCTAssertFalse(rig.coordinator.usePreparedContinuationIfPossible(), "A different edit cannot promote the prefetch")
        XCTAssertNil(rig.interactionState.activeSession)

        publishText("Please receive ", in: rig)
        XCTAssertTrue(rig.coordinator.usePreparedContinuationIfPossible())
        await waitUntil { rig.interactionState.activeSession?.remainingText == "the package" }
        // Let the earlier acceptance poll's deadline pass: it must not regenerate after the
        // prepared result was already promoted, even when presentation won that scheduling race.
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(rig.engine.requests.count, 1)
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty, "Prepared text becomes a ghost, never an automatic insertion")
    }

    func testAcceptingCorrectionPreservesAnInflightContinuationRequest() async {
        let rig = correctionRig()
        let gate = ResultGate()
        defer { gate.resume(text: "the package"); rig.coordinator.stop() }
        rig.engine.resultProvider = { request in await gate.wait(for: request) }
        rig.coordinator.schedulePrediction()
        await waitUntil { gate.isWaiting && rig.interactionState.activeSession?.kind.isCorrection == true }

        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        publishText("Please receive ", in: rig)
        XCTAssertTrue(rig.coordinator.usePreparedContinuationIfPossible())
        XCTAssertNil(rig.interactionState.activeSession)
        XCTAssertEqual(rig.engine.requests.count, 1)

        gate.resume(text: "the package")
        await waitUntil { rig.interactionState.activeSession?.remainingText == "the package" }
        XCTAssertEqual(rig.engine.requests.count, 1, "The same request should survive correction acceptance")
        XCTAssertEqual(rig.inserter.replacements.count, 1)
    }

    func testFieldSwitchAfterCorrectionPublicationCancelsLookaheadWithoutAnActiveSession() async {
        let rig = correctionRig()
        let gate = ResultGate()
        defer { gate.resume(text: "the package"); rig.coordinator.stop() }
        rig.engine.resultProvider = { request in await gate.wait(for: request) }
        rig.coordinator.schedulePrediction()
        await waitUntil { gate.isWaiting && rig.interactionState.activeSession?.kind.isCorrection == true }

        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        let refreshCountBeforePublication = rig.focusProvider.refreshCount
        publishText("Please receive ", in: rig)
        await waitUntil { rig.focusProvider.refreshCount > refreshCountBeforePublication }
        XCTAssertTrue(rig.coordinator.usePreparedContinuationIfPossible())
        XCTAssertNil(rig.interactionState.activeSession)
        XCTAssertEqual(rig.coordinator.preparedContinuation?.isCommitted, true)

        // The corrected text has already published, so its publication poll may stand down while
        // the engine still runs. There is no active session left to notice a subsequent field switch.
        rig.setFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(
            elementIdentifier: "other-field", precedingText: "Please receive ", focusChangeSequence: 2
        ))
        rig.coordinator.handleSupportedSnapshot(rig.focusProvider.snapshot)
        XCTAssertNil(rig.coordinator.preparedContinuation,
                     "Focus handling must cancel prepared work even when the source session is gone")

        gate.resume(text: "the package")
        await waitUntil { gate.didReturn }
        await Task.yield()
        XCTAssertNil(rig.interactionState.activeSession)
        XCTAssertFalse(rig.coordinator.overlayState.isVisible)
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
        XCTAssertEqual(rig.inserter.replacements.count, 1)
    }

    func testEditorChangeBeforeTheQueuedContinuationAppliesRequestsAFreshPrediction() async {
        let rig = correctionRig()
        rig.engine.resultProvider = { request in
            SuggestionResult(generation: request.generation, rawText: "the package", text: "the package", latency: 0.01)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.coordinator.preparedContinuation?.readyText == "the package" }
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())

        // Seeing the exact replacement retires the publication poll and the plan, then queues the
        // prepared text for presentation. An edit that reaches AX without a key event (a host text
        // service, auto-formatting, a late publication) lands before that queued work runs.
        publishText("Please receive ", in: rig)
        XCTAssertTrue(rig.coordinator.usePreparedContinuationIfPossible())
        XCTAssertNil(rig.coordinator.preparedContinuation)
        publishText("Please receive a ", in: rig)

        await waitUntil { rig.engine.requests.count == 2 }
        XCTAssertEqual(rig.engine.requests.last?.prefixText, "Please receive a ",
                       "The queued apply owned the next prediction, so it must request one for the new text")
        await waitUntil { rig.interactionState.activeSession?.remainingText == "the package" }
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
        XCTAssertEqual(rig.inserter.replacements.count, 1)
    }

    func testContinuationFinishingAfterTheEditorMovesOnRequestsAFreshPrediction() async {
        let rig = correctionRig()
        let gate = ResultGate()
        defer { gate.resume(text: "the package"); rig.coordinator.stop() }
        rig.engine.resultProvider = { request in
            if request.prefixText == "Please receive " { return await gate.wait(for: request) }
            return SuggestionResult(generation: request.generation, rawText: "the package", text: "the package", latency: 0.01)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { gate.isWaiting && rig.interactionState.activeSession?.kind.isCorrection == true }
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())

        // The replacement publishes while the continuation still runs: the publication poll stands
        // down and hands the next prediction to that request.
        let refreshCountBeforePublication = rig.focusProvider.refreshCount
        publishText("Please receive ", in: rig)
        await waitUntil { rig.focusProvider.refreshCount > refreshCountBeforePublication }
        XCTAssertEqual(rig.coordinator.preparedContinuation?.isCommitted, true)
        publishText("Please receive a ", in: rig)

        gate.resume(text: "the package")
        await waitUntil { rig.engine.requests.count == 2 }
        XCTAssertEqual(rig.engine.requests.last?.prefixText, "Please receive a ")
        XCTAssertNil(rig.coordinator.preparedContinuation, "A result for the old target must not stay buffered")
        await waitUntil { rig.interactionState.activeSession?.remainingText == "the package" }
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
    }

    func testUnusableContinuationAfterTheEditorMovesOnRequestsAFreshPrediction() async {
        let rig = correctionRig()
        let gate = ResultGate()
        defer { gate.resume(text: ""); rig.coordinator.stop() }
        rig.engine.resultProvider = { request in
            if request.prefixText == "Please receive " { return await gate.wait(for: request) }
            return SuggestionResult(generation: request.generation, rawText: "the package", text: "the package", latency: 0.01)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { gate.isWaiting && rig.interactionState.activeSession?.kind.isCorrection == true }
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())

        let refreshCountBeforePublication = rig.focusProvider.refreshCount
        publishText("Please receive ", in: rig)
        await waitUntil { rig.focusProvider.refreshCount > refreshCountBeforePublication }
        publishText("Please receive a ", in: rig)

        // The target already published, so the empty result must not wait for yet another edit
        // (and then abandon the field on timeout the way an unpublished replacement does).
        gate.resume(text: "")
        await waitUntil { rig.engine.requests.count == 2 }
        XCTAssertEqual(rig.engine.requests.last?.prefixText, "Please receive a ")
        XCTAssertNil(rig.coordinator.preparedContinuation)
    }

    func testDismissalCancelsCorrectionLookaheadAndALateResultCannotResurrectIt() async {
        let rig = correctionRig()
        let gate = ResultGate()
        defer { gate.resume(text: "the package"); rig.coordinator.stop() }
        rig.engine.resultProvider = { request in await gate.wait(for: request) }
        rig.coordinator.schedulePrediction()
        await waitUntil { gate.isWaiting }

        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .dismissal))
        XCTAssertNil(rig.coordinator.preparedContinuation)
        XCTAssertNil(rig.interactionState.activeSession)

        gate.resume(text: "the package")
        await waitUntil { gate.didReturn }
        await Task.yield()
        XCTAssertNil(rig.coordinator.preparedContinuation)
        XCTAssertNil(rig.interactionState.activeSession)
        XCTAssertFalse(rig.coordinator.overlayState.isVisible)
        XCTAssertTrue(rig.inserter.replacements.isEmpty)
    }

    func testChangingFieldsCancelsCorrectionLookaheadEvenWhenTheTextMatches() async {
        let rig = correctionRig()
        let gate = ResultGate()
        defer { gate.resume(text: "the package"); rig.coordinator.stop() }
        rig.engine.resultProvider = { request in await gate.wait(for: request) }
        rig.coordinator.schedulePrediction()
        await waitUntil { gate.isWaiting }

        let otherField = CotabbyTestFixtures.focusedInputSnapshot(
            elementIdentifier: "other-field", precedingText: "Please recieve ", focusChangeSequence: 2
        )
        rig.setFocusedInput(otherField)
        rig.coordinator.handleFocusSnapshotChange(rig.focusProvider.snapshot)
        XCTAssertNil(rig.coordinator.preparedContinuation)
        XCTAssertNil(rig.interactionState.activeSession)

        gate.resume(text: "the package")
        await waitUntil { gate.didReturn }
        await Task.yield()
        XCTAssertNil(rig.interactionState.activeSession)
        XCTAssertFalse(rig.coordinator.overlayState.isVisible)
        XCTAssertTrue(rig.inserter.replacements.isEmpty)
    }

    func testCorrectionAndItsPreparedContinuationSurviveAXElementTokenChurn() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(
                precedingText: "Please recieve ", isWebContentField: true
            ),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(
                debounceMilliseconds: 1, suppressCompletionsOnTypo: true, offerTypoCorrections: true
            )
        ))
        rig.coordinator.symSpellCorrector.loadForTesting(contents: "receive 100\n")
        rig.engine.resultProvider = { request in
            SuggestionResult(generation: request.generation, rawText: "the package", text: "the package", latency: 0.01)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.coordinator.preparedContinuation?.readyText == "the package" }

        // Chromium may replace the AX element token without a focus change. Sequence and exact
        // content still identify the original edit; treating token churn as a field switch would
        // remove the correction just as the user reaches for Tab.
        rig.setFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(
            elementIdentifier: "recycled-ax-token", precedingText: "Please recieve ",
            isWebContentField: true, focusChangeSequence: 1
        ))
        rig.coordinator.handleFocusSnapshotChange(rig.focusProvider.snapshot)
        XCTAssertEqual(rig.interactionState.activeSession?.kind, .correction(typoWord: "recieve"))
        XCTAssertEqual(rig.coordinator.preparedContinuation?.readyText, "the package")
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.replacements.map(\.text), ["receive "])

        rig.setFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(
            elementIdentifier: "recycled-ax-token", precedingText: "Please receive ",
            isWebContentField: true, focusChangeSequence: 1
        ))
        XCTAssertTrue(rig.coordinator.usePreparedContinuationIfPossible())
        await waitUntil { rig.interactionState.activeSession?.remainingText == "the package" }
        XCTAssertEqual(rig.engine.requests.count, 1)
    }

    private func correctionRig() -> CoordinatorRig {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Please recieve "),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(
                debounceMilliseconds: 1, suppressCompletionsOnTypo: true, offerTypoCorrections: true
            )
        ))
        rig.coordinator.symSpellCorrector.loadForTesting(contents: "receive 100\n")
        return rig
    }

    private func publishText(_ text: String, in rig: CoordinatorRig) {
        rig.setFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: text))
    }

    /// A test-owned engine suspension deliberately ignores task cancellation. Releasing it after
    /// dismissal or a field switch proves that coordinator work identity, not a cooperative mock,
    /// prevents stale results from returning to the screen. Every test resumes its gate in defer.
    @MainActor
    private final class ResultGate {
        private var continuation: CheckedContinuation<SuggestionResult, Never>?
        private var request: SuggestionRequest?
        private(set) var didReturn = false
        var isWaiting: Bool { continuation != nil }

        func wait(for request: SuggestionRequest) async -> SuggestionResult {
            self.request = request
            let result = await withCheckedContinuation { continuation in self.continuation = continuation }
            didReturn = true
            return result
        }

        func resume(text: String) {
            guard let continuation, let request else { return }
            self.continuation = nil
            continuation.resume(returning: SuggestionResult(
                generation: request.generation, rawText: text, text: text, latency: 0.01
            ))
        }
    }
}
