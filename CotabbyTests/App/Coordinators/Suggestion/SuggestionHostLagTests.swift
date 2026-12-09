import Foundation
import XCTest
@testable import Cotabby

/// Hosts publish typed and inserted text to Accessibility later than the key or Tab that made it,
/// often by tens of milliseconds in Chromium. These are the cases where that lag met a suggestion
/// growing, ending or being taken, found by model checking the suggestion state machine (each
/// test names the event sequence). The field's snapshot below is held back on purpose: the keys
/// reach the coordinator, the host has not published them yet.
@MainActor
final class SuggestionHostLagTests: SuggestionCoordinatorRigTestCase {
    /// Open result " see you" shows " see"; typing " see" uses it up and waits for the refill; the
    /// refill lands before the host publishes those letters. The session must survive the stale
    /// snapshot and show the refilled words, not be read as "partially undone" and dropped.
    func testRefillAfterTypingThroughTheLastShownWordSurvivesTheHostsLag() async {
        let rig = makeLaggingRig(precedingText: "Hello", tokenLimit: 3)
        rig.engine.resultProvider = { request in
            Self.openResult(" see you", tokens: [" see", " you"], for: request)
        }
        let refill = AsyncGate()
        rig.engine.continuationProvider = { continuation, _ in
            await refill.wait()
            var result = SuggestionResult(generation: continuation.request.generation, rawText: " see you soon",
                                          text: " soon", latency: 0.01, spacingIsExact: true)
            result.tokens = [GenerationTrace.Token(text: " soon", probability: 1)]
            return result
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession?.remainingText == " see " }

        type(" see", into: rig)
        await waitUntil { rig.engine.continuations.count == 1 }
        refill.open()

        await waitUntil { rig.overlayController.shownTexts.last == " you soon" }
        XCTAssertEqual(rig.interactionState.activeSession?.fullText, " see you soon")
        XCTAssertEqual(rig.engine.requests.count, 1, "the refill continues the suggestion; nothing is asked again")
    }

    /// A streamed " go now" shows " go"; typing " go" waits for the stream; its final result adds
    /// nothing. The suggestion ends, and the next request must wait for the host to publish " go":
    /// built at once, it read the field without the user's letters and drew its ghost behind them.
    func testSuggestionEndingWhileTheHostOwesTextWaitsForThePublish() async {
        let rig = makeLaggingRig(precedingText: "Hello", tokenLimit: 6)
        let stream = AsyncGate()
        rig.engine.partialTexts = [" go now"]
        rig.engine.resultProvider = { request in
            if request.prefixText == "Hello" {
                await stream.wait()
                return SuggestionResult(generation: request.generation, rawText: " go", text: " go", latency: 0.01,
                                        spacingIsExact: true)
            }
            return SuggestionResult(generation: request.generation, rawText: " later", text: " later", latency: 0.01,
                                    spacingIsExact: true)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession?.remainingText == " go " }

        type(" go", into: rig)
        stream.open()
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(rig.engine.requests.map(\.prefixText), ["Hello"], "no request from the field without the typed letters")

        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello go"))
        await waitUntil { rig.engine.requests.count == 2 }
        XCTAssertEqual(rig.engine.requests.last?.prefixText, "Hello go")
    }

    /// A Tab inserts "there" and the host has not published it when the refill lands: the grown ghost
    /// is drawn after "there", not at the snapshot's caret before it, over the word just accepted.
    func testRefillWhileATabIsUnpublishedIsDrawnAfterTheAcceptedWord() async {
        let rig = makeLaggingRig(precedingText: "Hello ", tokenLimit: 3)
        rig.engine.resultProvider = { request in
            Self.openResult("there my good friend", tokens: ["there", " my", " good", " friend"], for: request)
        }
        let refill = AsyncGate()
        rig.engine.continuationProvider = { continuation, _ in
            await refill.wait()
            return SuggestionResult(generation: continuation.request.generation, rawText: "there my good friend and",
                                    text: " and", latency: 0.01, spacingIsExact: true)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession?.remainingText == "there my good " }
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        await waitUntil { rig.engine.continuations.count == 1 }
        let shownBefore = rig.overlayController.shownTexts.count
        refill.open()

        await waitUntil { rig.overlayController.shownTexts.count > shownBefore }
        guard case let .visible(text, geometry, _) = rig.overlayController.state else {
            return XCTFail("The grown ghost should be visible")
        }
        XCTAssertEqual(text, "my good friend ")
        let snapshotCaret = CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello ").caretRect
        XCTAssertGreaterThan(geometry.caretRect.minX, snapshotCaret.minX, "drawn after the unpublished \"there\"")
    }

    /// Ghost " foo bar"; the user types " foo" fast and the host has published only the space. Tab
    /// takes " bar": its space is the boundary the field does not have yet, so it stays (" bar"); read
    /// from the lagging snapshot, the field seemed to end in a space and Tab glued "foobar".
    func testTabAfterAPartialPublishKeepsTheWordsSpace() async {
        let rig = makeLaggingRig(precedingText: "Hello", tokenLimit: 8)
        rig.engine.resultProvider = { request in
            SuggestionResult(generation: request.generation, rawText: " foo bar", text: " foo bar", latency: 0.01,
                             spacingIsExact: true)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession?.remainingText == " foo bar" }

        type(" foo", into: rig)
        rig.setFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello "))
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks.last, " bar")
    }

    /// An open result that is one long piece (a URL as long as the decode) shows nothing while it
    /// may still grow. It must ask for the rest instead of leaving the field without a ghost.
    func testOpenResultWithNothingToShowYetRefills() async {
        let rig = makeLaggingRig(precedingText: "See", tokenLimit: 2)
        let url = " https://example.com/a/b/c"
        rig.engine.resultProvider = { request in Self.openResult(url, tokens: nil, for: request) }
        rig.engine.continuationProvider = { continuation, _ in
            SuggestionResult(generation: continuation.request.generation, rawText: url + " now", text: " now",
                             latency: 0.01, spacingIsExact: true)
        }
        rig.coordinator.schedulePrediction()

        await waitUntil { rig.overlayController.shownTexts.last == url + " " }
        XCTAssertEqual(rig.engine.continuations.count, 1)
    }

    /// Two keys arrive faster than the host publishes; the first key's publish must not satisfy the
    /// second key's wait, or a request is built (and shown) one letter behind the caret.
    func testAnEarlierKeysPublishDoesNotStandInForALaterKey() async {
        let rig = makeLaggingRig(precedingText: "Hel", tokenLimit: 6)
        rig.engine.resultProvider = { request in
            SuggestionResult(generation: request.generation, rawText: " there", text: " there", latency: 0.01,
                             spacingIsExact: true)
        }
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: "l"))
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: "o"))
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hell"))
        try? await Task.sleep(nanoseconds: 150_000_000)
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello"))
        await waitUntil { rig.engine.requests.contains { $0.prefixText == "Hello" } }
        XCTAssertFalse(rig.engine.requests.contains { $0.prefixText == "Hell" })
    }

    /// A streamed " so on" shows " so"; the user types " " and, before the host publishes it, the
    /// next partial arrives. The ghost goes on after the space (" so ..." minus the typed space), and
    /// a Tab inserts "so", not the space again.
    func testNextPartialAfterATypedLetterKeepsItTyped() async {
        let rig = makeLaggingRig(precedingText: "Hello", tokenLimit: 6)
        let partials = AsyncGate()
        let final = AsyncGate()
        rig.engine.partialTexts = [" so on", " so on and"]
        rig.engine.partialGate = partials
        rig.engine.resultProvider = { request in
            await final.wait()
            return SuggestionResult(generation: request.generation, rawText: " so on and on", text: " so on and on",
                                    latency: 0.01, spacingIsExact: true)
        }
        defer { partials.open(); final.open() }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession?.remainingText == " so " }

        type(" ", into: rig)
        partials.open()
        await waitUntil { rig.interactionState.activeSession?.fullText == " so on and" }
        XCTAssertEqual(rig.interactionState.activeSession?.consumedCharacterCount, 1)
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "so on ")
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks.last, "so ")
    }

    /// A streamed " so." shows whole (its period ends the word); typing " so" leaves the "."; the final
    /// result " so. I'll" regroups so ". I'll" is held back as possibly cut. The "." stays shown (the
    /// floor), and a Tab takes exactly it: never a piece nobody saw, and never the host.
    func testRegroupedFinalResultAfterTypingNeverLeavesATabToTheHost() async {
        let rig = makeLaggingRig(precedingText: "Hello", tokenLimit: 2)
        let final = AsyncGate()
        rig.engine.partialTexts = [" so."]
        rig.engine.resultProvider = { request in
            await final.wait()
            return Self.openResult(" so. I'll", tokens: [" so", ".", " I", "'ll"], for: request)
        }
        let refill = AsyncGate()
        rig.engine.continuationProvider = { _, _ in
            await refill.wait()
            return nil
        }
        defer { refill.open() }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession?.remainingText == " so." }

        type(" so", into: rig)
        final.open()
        await waitUntil { rig.engine.continuations.count == 1 }
        XCTAssertEqual(rig.interactionState.activeSession?.fullText, " so. I'll")
        guard case let .visible(text, _, _) = rig.overlayController.state else { return XCTFail("The period stays shown") }
        XCTAssertEqual(text, ".")
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion(), "the Tab takes what is shown, not sent to the host")
        XCTAssertEqual(rig.inserter.insertedChunks.last, ".")
    }

    /// A streamed " go." shows " go"; typing " go" waits for the stream, whose final result is the
    /// same " go." and ended. Its "." is complete now and shows; it is not lost as a cut-off piece.
    func testFinalResultEqualToTheStreamShowsItsLastPiece() async {
        let rig = makeLaggingRig(precedingText: "Hello", tokenLimit: 6)
        let final = AsyncGate()
        rig.engine.partialTexts = [" go."]
        rig.engine.resultProvider = { request in
            await final.wait()
            return SuggestionResult(generation: request.generation, rawText: " go.", text: " go.", latency: 0.01,
                                    spacingIsExact: true)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession?.remainingText == " go." }

        type(" go", into: rig)
        final.open()
        await waitUntil { rig.overlayController.shownTexts.last == "." }
    }

    /// The same when the stream ran to its budget: the session stays open and the refill is asked for,
    /// rather than waiting for a refill nothing starts.
    func testOpenFinalResultEqualToTheStreamAsksForTheRefill() async {
        let rig = makeLaggingRig(precedingText: "Hello", tokenLimit: 6)
        let final = AsyncGate()
        rig.engine.partialTexts = [" go now"]
        rig.engine.resultProvider = { request in
            await final.wait()
            return Self.openResult(" go now", tokens: [" go", " now"], for: request)
        }
        rig.engine.continuationProvider = { continuation, _ in
            SuggestionResult(generation: continuation.request.generation, rawText: " go now please", text: " please",
                             latency: 0.01, spacingIsExact: true)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession?.remainingText == " go " }

        type(" go", into: rig)
        final.open()
        await waitUntil { rig.overlayController.shownTexts.last == " now please" }
    }

    /// An earlier key's publish poll is still waiting when the user Tabs into the stream behind the
    /// suggestion on screen; the host then publishes the key and the accepted word together. The poll
    /// must not take that for a different edit and ask again, which cancelled the stream: its final
    /// result still extends the suggestion.
    func testAnEarlierKeysPollDoesNotCancelAStreamTheUserTabbedInto() async {
        let rig = makeLaggingRig(precedingText: "Hello", tokenLimit: 6)
        let final = AsyncGate()
        rig.engine.partialTexts = [" there is"]
        rig.engine.resultProvider = { request in
            await final.wait()
            return SuggestionResult(generation: request.generation, rawText: " there is more", text: " there is more",
                                    latency: 0.01, spacingIsExact: true)
        }
        defer { final.open() }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession?.remainingText == " there " }
        rig.coordinator.schedulePredictionAfterHostPublishDelay()
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello there "))
        try? await Task.sleep(nanoseconds: 150_000_000)
        final.open()

        await waitUntil { rig.interactionState.activeSession?.fullText == " there is more" }
        XCTAssertEqual(rig.engine.requests.count, 1, "the stream was kept; nothing was asked again")
    }

    /// Two quick identical keys ("wil" + "l") before the host publishes the first: the host's publish
    /// of the first key ("wil") must not pass for the second key's text ("will").
    func testSpeculationOnADoubleLetterIsNotPaidByTheFirstLettersPublish() async {
        let rig = makeLaggingRig(precedingText: "I wi", tokenLimit: 6)
        rig.engine.resultProvider = { request in
            SuggestionResult(generation: request.generation, rawText: " do", text: " do", latency: 0.01, spacingIsExact: true)
        }
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: "l"))
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: "l"))
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "I wil"))
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNil(rig.interactionState.activeSession, "no suggestion for \"I wil\" while the field holds \"I will\"")
    }

    /// A cached stream buffer that ended in a space ("again ") restored right after its word leaves
    /// only a space to show. That is no suggestion: the coordinator asks the model instead of showing a
    /// blank ghost and waiting for the next key.
    func testCacheDoesNotRestoreAWhitespaceRemainder() async {
        let rig = makeLaggingRig(precedingText: "Hello again", tokenLimit: 6)
        let context = FocusedInputContext(snapshot: rig.focusProvider.snapshot.context!, generation: 1)
        rig.coordinator.suggestionAnchorCache.record(
            identityKey: context.suggestionSessionIdentityKey, precedingText: "Hello", fullText: " again "
        )
        rig.engine.resultProvider = { request in
            SuggestionResult(generation: request.generation, rawText: " today", text: " today", latency: 0.01, spacingIsExact: true)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.overlayController.shownTexts.last == " today" }
        XCTAssertEqual(rig.engine.requests.count, 1)
    }

    /// A suggestion restored from the cache with its decode state waits for a refill; when that refill
    /// cannot continue the decode, the next prediction must not restore it with the same decode again
    /// (and wait, fail and restore in a loop): it shows what the cache has, closed.
    func testRestoredSuggestionWhoseRefillFailsIsNotRestoredToWaitAgain() async {
        let rig = makeLaggingRig(precedingText: "Hello see", tokenLimit: 3)
        let cached = Self.openResult(" see you", tokens: nil, for: CotabbyTestFixtures.suggestionRequest())
        let key = FocusedInputContext(snapshot: rig.focusProvider.snapshot.context!, generation: 1).suggestionSessionIdentityKey
        rig.coordinator.suggestionAnchorCache.record(
            identityKey: key, precedingText: "Hello", fullText: " see you", continuation: cached.continuation
        )
        rig.engine.continuationProvider = { _, _ in nil }
        rig.coordinator.schedulePrediction()

        await waitUntil { rig.overlayController.shownTexts.last == " you" }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(rig.engine.continuations.count, 1)
    }

    /// With Predict Ahead, a debounced request has a typing candidate. A Tab into its
    /// stream before the final result keeps the stream all the same: the final result extends the
    /// suggestion, rather than the stream being cancelled and the ghost settling on what had arrived.
    func testTabIntoAStreamWithATypingCandidateKeepsTheStream() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello"),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(
                suggestionTokenLimit: 6, debounceMilliseconds: 1
            )
        ))
        let final = AsyncGate()
        rig.engine.partialTexts = [" so on and"]
        rig.engine.resultProvider = { request in
            await final.wait()
            return SuggestionResult(generation: request.generation, rawText: " so on and more", text: " so on and more",
                                    latency: 0.01, spacingIsExact: true)
        }
        defer { final.open() }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession?.remainingText == " so on " }
        XCTAssertNotNil(rig.coordinator.typingPrediction, "the request has a typing candidate")

        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        final.open()
        await waitUntil { rig.interactionState.activeSession?.fullText == " so on and more" }
        XCTAssertEqual(rig.engine.requests.count, 1)
    }

    /// Predict Ahead's final answer waits for the host to publish a letter the user typed into the
    /// stream; a Tab comes first. The answer is the stream's final result for the suggestion Tabbed
    /// into: it extends it, rather than the waiting delivery restarting and dropping that suggestion.
    func testTabWhileTheTypingCandidatesAnswerWaitsForThePublishKeepsTheSuggestion() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello"),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(
                suggestionTokenLimit: 6, debounceMilliseconds: 1
            )
        ))
        let final = AsyncGate()
        rig.engine.partialTexts = [" so on"]
        rig.engine.resultProvider = { request in
            await final.wait()
            return SuggestionResult(generation: request.generation, rawText: " so on and more", text: " so on and more",
                                    latency: 0.01, spacingIsExact: true)
        }
        defer { final.open() }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession?.remainingText == " so " }

        type(" ", into: rig)
        final.open()
        await waitUntil { rig.coordinator.typingPrediction?.isFinal == true }
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks.last, "so ")

        await waitUntil { rig.interactionState.activeSession?.fullText == " so on and more" }
        XCTAssertEqual(rig.interactionState.activeSession?.consumedCharacterCount, 4)
        XCTAssertEqual(rig.engine.requests.count, 1)
    }

    /// A suggestion on screen at the caret is kept when a prediction runs again there (a late publish,
    /// a poll): an older cached suggestion one letter back, which the cache prefers, must not replace it.
    func testSuggestionOnScreenIsKeptOverAnOlderCachedOne() async {
        let rig = makeLaggingRig(precedingText: "Hello ", tokenLimit: 6)
        rig.engine.resultProvider = { request in
            SuggestionResult(generation: request.generation, rawText: "world", text: "world", latency: 0.01, spacingIsExact: true)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.overlayController.shownTexts.last == "world" }
        let key = FocusedInputContext(snapshot: rig.focusProvider.snapshot.context!, generation: 1).suggestionSessionIdentityKey
        rig.coordinator.suggestionAnchorCache.record(identityKey: key, precedingText: "Hello", fullText: " and then")

        rig.coordinator.schedulePrediction()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(rig.overlayController.shownTexts.last, "world")
        XCTAssertEqual(rig.interactionState.activeSession?.fullText, "world")
        XCTAssertEqual(rig.engine.requests.count, 1)
    }

    /// The keys an input method composes with are not text: no request is started on them.
    func testComposingKeysStartNoRequest() async {
        let rig = makeLaggingRig(precedingText: "我想", tokenLimit: 6)
        rig.setFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(
            precedingText: "我想x", hostMarkedTextRange: NSRange(location: 2, length: 1)
        ))
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: "x"))
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(rig.engine.requests.isEmpty)
    }

    /// Return commits an input method's composition and a space follows at once: the commit
    /// publishes first. The request waits for the space instead of being built from the text without it.
    func testReleaseOfTheHoldWaitsForKeysTypedAfterTheCommit() async {
        let rig = makeLaggingRig(precedingText: "我们明天", tokenLimit: 6)
        rig.engine.resultProvider = { request in
            SuggestionResult(generation: request.generation, rawText: "review", text: "review", latency: 0.01, spacingIsExact: true)
        }
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(
            precedingText: "我们明天ok", hostMarkedTextRange: NSRange(location: 4, length: 2)
        ))
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .returnKey, keyCode: 36))
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, keyCode: 49, characters: " "))
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "我们明天ok"))
        try? await Task.sleep(nanoseconds: 100_000_000)
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "我们明天ok "))
        await waitUntil { rig.engine.requests.contains { $0.prefixText == "我们明天ok " } }
        XCTAssertFalse(rig.engine.requests.contains { $0.prefixText == "我们明天ok" }, "no request from the text without the space")
    }

    /// A letter typed and deleted before the host shows either (common in Chromium): the letter's
    /// publish is not the field's text, and no request is built (and shown) for it (model checking #23).
    func testBackspaceBeforeThePublishDoesNotLetTheLettersPublishPass() async {
        let rig = makeLaggingRig(precedingText: "Hello wor", tokenLimit: 6)
        rig.engine.resultProvider = { request in
            SuggestionResult(generation: request.generation, rawText: "ld", text: "ld", latency: 0.01, spacingIsExact: true)
        }
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: "k"))
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, keyCode: 51))
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello work"))
        try? await Task.sleep(nanoseconds: 150_000_000)
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello wor"))
        await waitUntil { rig.engine.requests.contains { $0.prefixText == "Hello wor" } }
        XCTAssertFalse(rig.engine.requests.contains { $0.prefixText == "Hello work" }, "no request for the deleted letter")
    }

    /// A letter the host has not shown yet, then Return (it commits the letter through an input
    /// method) and a space, all before the host's publish. The space is not noted onto the text from
    /// before the letter, so the release of the hold waits for it (model checking #24).
    func testKeyAfterAReturnWaitsForTheTextTheReturnLeaves() async {
        let rig = makeLaggingRig(precedingText: "我们明天", tokenLimit: 6)
        rig.engine.resultProvider = { request in
            SuggestionResult(generation: request.generation, rawText: "review", text: "review", latency: 0.01, spacingIsExact: true)
        }
        type("ok", into: rig)
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .returnKey, keyCode: 36))
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, keyCode: 49, characters: " "))
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(
            precedingText: "我们明天ok", hostMarkedTextRange: NSRange(location: 4, length: 2)
        ))
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "我们明天ok"))
        try? await Task.sleep(nanoseconds: 100_000_000)
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "我们明天ok "))
        await waitUntil { rig.engine.requests.contains { $0.prefixText == "我们明天ok " } }
        XCTAssertFalse(rig.engine.requests.contains { $0.prefixText == "我们明天ok" }, "no request from the text without the space")
    }

    /// "s", a space and Backspace before the host shows any of them: the field reads "I like cats"
    /// twice on the way. Its first publish is not the end, so the request waits for the space and its
    /// deletion instead of being built (and its suggestion dropped) in between (model checking #25).
    /// The words are spelled right so the typo gate stays out of it, and the debounce outlasts the
    /// space's publish, so a request asked for at the first "I like cats" reads the space.
    func testATextTheFieldPassesTwiceIsNotTakenForTheEnd() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "I like cat"),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(
                suggestionTokenLimit: 6, debounceMilliseconds: 100
            )
        ))
        rig.engine.resultProvider = { request in
            SuggestionResult(generation: request.generation, rawText: " and dogs", text: " and dogs", latency: 0.01,
                             spacingIsExact: true)
        }
        type("s ", into: rig)
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, keyCode: 51))
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "I like cats"))
        try? await Task.sleep(nanoseconds: 60_000_000)
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "I like cats "))
        try? await Task.sleep(nanoseconds: 60_000_000)
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "I like cats"))
        await waitUntil { rig.overlayController.shownTexts.last == " and dogs" }
        XCTAssertEqual(rig.engine.requests.filter { $0.prefixText.hasSuffix("cats") }.count, 1,
                       "one request, for the text the field ends on")
        XCTAssertFalse(rig.engine.requests.contains { $0.prefixText.hasSuffix("cats ") })
    }

    /// A suggestion shows at "I like cats" while a Backspace and the "s" typed again are still in
    /// transit (after a Tab, say). The Backspace's publish, "I like cat", is a text the field only
    /// passes through, though the final text starts with it: the suggestion is kept, not reconciled
    /// against it and dropped (model checking #27).
    func testASuggestionIsNotDroppedOnAPrefixTheFieldOnlyPassesThrough() async {
        let rig = makeLaggingRig(precedingText: "I like cats", tokenLimit: 6)
        rig.coordinator.textInTransit.note(.deleteOne, publishedPrecedingText: "I like cats")
        rig.coordinator.textInTransit.note(.insert("s"), publishedPrecedingText: "I like cats")
        let session = startVisibleSession(in: rig, fullText: " and dogs")

        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "I like cat"))
        XCTAssertEqual(rig.interactionState.activeSession?.fullText, session.fullText, "kept through the Backspace's publish")
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "I like cats"))
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " and dogs")
        XCTAssertTrue(rig.overlayController.state.isVisible)
    }

    // MARK: - Helpers

    /// Typed letters stay on the session's own path here (the one endpoint and speculative requests
    /// take): the hidden prefetch switch keeps a typing candidate from taking them instead.
    private func makeLaggingRig(precedingText: String, tokenLimit: Int) -> CoordinatorRig {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: precedingText),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(
                suggestionTokenLimit: tokenLimit, debounceMilliseconds: 1
            )
        ))
        rig.coordinator.userDefaults.set(true, forKey: SuggestionCoordinator.speculativePrefetchDisabledDefaultsKey)
        return rig
    }

    /// Keys reach the coordinator one at a time; the host publishes none of them.
    private func type(_ text: String, into rig: CoordinatorRig) {
        for character in text {
            _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: String(character)))
        }
    }

    /// A result that ran to its decode budget, with the decode state a refill continues.
    private static func openResult(_ text: String, tokens: [String]?, for request: SuggestionRequest) -> SuggestionResult {
        var result = SuggestionResult(generation: request.generation, rawText: text, text: text, latency: 0.01,
                                      spacingIsExact: true)
        if let tokens { result.tokens = tokens.map { GenerationTrace.Token(text: $0, probability: 1) } }
        result.reachedTokenLimit = true
        result.continuation = SuggestionContinuation(
            generation: GenerationContinuation(id: UUID(), promptTokens: [], outputTokens: [], outputBytes: Array(text.utf8)),
            request: request, normalizedText: text
        )
        return result
    }
}
