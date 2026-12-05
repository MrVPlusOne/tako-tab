import Foundation
import XCTest
@testable import Cotabby

/// English typed through a Chinese input method (WeChat, Sogou, Apple Pinyin): the letters compose as
/// marked text, and Return commits them as English and closes the candidate list instead of choosing a
/// Chinese candidate. That Return belongs to the input method, not to the suggestion: afterwards the
/// suggestion goes on (or a new one comes) as after any typed word (Jiayi, Dec 5: no suggestion came
/// after such a word, and the one on screen was dismissed).
@MainActor
final class SuggestionInputMethodTests: SuggestionCoordinatorRigTestCase {
    /// No suggestion on screen: after "ok" committed with Return, a suggestion for the new text comes.
    func testEnglishCommittedWithReturnGetsASuggestion() async {
        let rig = makeRig(precedingText: "我们明天讨论一下")
        rig.engine.resultProvider = { request in
            let text = request.prefixText.hasSuffix("ok") ? " then" : "这个问题"
            return SuggestionResult(generation: request.generation, rawText: text, text: text, latency: 0.01, spacingIsExact: true)
        }
        compose("ok", after: "我们明天讨论一下", in: rig)
        commitWithReturn("我们明天讨论一下ok", in: rig)

        await waitUntil { rig.overlayController.shownTexts.last == " then" }
    }

    /// The ghost " review it" is on screen; the user types "review" through the input method and commits
    /// it with Return. The Return is the input method's, so the suggestion is not dismissed: it goes on
    /// with " it", and the same suggestion is not held back as dismissed afterwards.
    func testEnglishCommittedWithReturnKeepsTheSuggestionItTypedInto() async {
        let rig = makeRig(precedingText: "我们明天")
        rig.engine.resultProvider = { request in
            SuggestionResult(generation: request.generation, rawText: "review it", text: "review it", latency: 0.01,
                             spacingIsExact: true)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.overlayController.shownTexts.last == "review it" }

        compose("review", after: "我们明天", in: rig)
        commitWithReturn("我们明天review", in: rig)

        await waitUntil { rig.overlayController.state.isVisible }
        guard case let .visible(text, _, _) = rig.overlayController.state else { return XCTFail("A ghost should show") }
        XCTAssertEqual(text, " it")
    }

    /// Escape cancels the composition: the letters never reach the field. The suggestion they typed
    /// into goes, and comes back for the unchanged text, not held back as dismissed.
    func testCancelledCompositionBringsTheSuggestionBack() async {
        let rig = makeRig(precedingText: "我们明天")
        rig.engine.resultProvider = { request in
            SuggestionResult(generation: request.generation, rawText: "review it", text: "review it", latency: 0.01,
                             spacingIsExact: true)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.overlayController.shownTexts.last == "review it" }

        compose("re", after: "我们明天", in: rig)
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .dismissal, keyCode: 53))
        let shownBefore = rig.overlayController.shownTexts.count
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "我们明天"))

        await waitUntil { rig.overlayController.shownTexts.count > shownBefore }
        XCTAssertEqual(rig.overlayController.shownTexts.last, "review it")
        XCTAssertEqual(rig.interactionState.activeSession?.consumedCharacterCount, 0)
    }

    // MARK: Hosts that report no marked text

    /// Most hosts show the composing letters as plain text and never mark them. The Return that
    /// commits them changes nothing in the field, so only the keys say it was the input method's:
    /// a suggestion must still come after the English word.
    func testEnglishCommittedWithReturnGetsASuggestionWithoutMarkedText() async {
        let rig = makeRig(precedingText: "我们明天讨论一下", composingInputSource: true)
        rig.engine.resultProvider = { request in
            let text = request.prefixText.hasSuffix("ok") ? " then" : "这个问题"
            return SuggestionResult(generation: request.generation, rawText: text, text: text, latency: 0.01, spacingIsExact: true)
        }
        typeWithoutMarking("ok", after: "我们明天讨论一下", in: rig)
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .dismissal, keyCode: 36))

        try? await Task.sleep(nanoseconds: 800_000_000)
        guard case let .visible(text, _, _) = rig.overlayController.state else { return XCTFail("A suggestion should show") }
        XCTAssertEqual(text, " then")
    }

    /// The ghost "review it" is typed into through the input method in such a host; Return commits the
    /// letters. The ghost stays with " it".
    func testReturnCommittingLettersDoesNotDismissTheSuggestionWithoutMarkedText() async {
        let rig = makeRig(precedingText: "我们明天", composingInputSource: true)
        rig.engine.resultProvider = { request in
            SuggestionResult(generation: request.generation, rawText: "review it", text: "review it", latency: 0.01,
                             spacingIsExact: true)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.overlayController.shownTexts.last == "review it" }

        typeWithoutMarking("review", after: "我们明天", in: rig)
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .dismissal, keyCode: 36))
        try? await Task.sleep(nanoseconds: 600_000_000)
        guard case let .visible(text, _, _) = rig.overlayController.state else { return XCTFail("The ghost should stay") }
        XCTAssertEqual(text, " it")
        XCTAssertEqual(rig.engine.requests.count, 1)
    }

    /// Space that picks a Chinese candidate is not a typed space: nothing is asked for the field plus a
    /// space; the request waits for the candidate the host publishes.
    func testSpacePickingACandidateIsNotATypedSpace() async {
        let rig = makeRig(precedingText: "我们", composingInputSource: true)
        typeWithoutMarking("xx", after: "我们", in: rig)
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, keyCode: 49, characters: " "))
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "我们明天"))
        await waitUntil { rig.engine.requests.contains { $0.prefixText == "我们明天" } }
        XCTAssertFalse(rig.engine.requests.contains { $0.prefixText.hasSuffix(" ") })
    }

    /// Two candidates picked in quick succession in a host that shows no marked text, before it shows
    /// either: the first pick's publish, and the second letter's, leave the second pick in transit,
    /// so no request is built from them (model checking #26).
    func testTwoQuickCandidatePicksAreBothWaitedFor() async {
        let rig = makeRig(precedingText: "我们", composingInputSource: true)
        for _ in 0..<2 {
            _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: "m"))
            _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, keyCode: 49, characters: " "))
        }
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "我们明"))
        try? await Task.sleep(nanoseconds: 60_000_000)
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "我们明m"))
        try? await Task.sleep(nanoseconds: 60_000_000)
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "我们明天"))
        await waitUntil { rig.engine.requests.contains { $0.prefixText.hasSuffix("我们明天") } }
        XCTAssertFalse(rig.engine.requests.contains { $0.prefixText.hasSuffix("我们明") || $0.prefixText.hasSuffix("明m") },
                       "no request for the text before the second pick")
    }

    // MARK: The hold while marked text is shown

    /// A refill that lands while the host shows a composition does not draw the ghost over it, and a
    /// Tab then is the host's: it inserts nothing that is not shown.
    func testNothingShowsOrIsAcceptedDuringTheHold() async {
        let rig = makeRig(precedingText: "Let me ")
        let refill = AsyncGate()
        rig.engine.resultProvider = { request in
            var result = SuggestionResult(generation: request.generation, rawText: "see you", text: "see you",
                                          latency: 0.01, spacingIsExact: true)
            result.tokens = ["see", " you"].map { GenerationTrace.Token(text: $0, probability: 1) }
            result.reachedTokenLimit = true
            result.continuation = SuggestionContinuation(
                generation: GenerationContinuation(id: UUID(), promptTokens: [], outputTokens: [], outputBytes: Array("see you".utf8)),
                request: request, normalizedText: "see you"
            )
            return result
        }
        rig.engine.continuationProvider = { continuation, _ in
            await refill.wait()
            return SuggestionResult(generation: continuation.request.generation, rawText: "see you soon", text: " soon",
                                    latency: 0.01, spacingIsExact: true)
        }
        defer { refill.open() }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.overlayController.shownTexts.last == "see" }

        compose("s", after: "Let me ", in: rig)
        await waitUntil { rig.engine.continuations.count == 1 }
        refill.open()
        await waitUntil { rig.interactionState.activeSession?.fullText == "see you soon" }
        XCTAssertFalse(rig.overlayController.state.isVisible, "nothing is drawn over the composition")
        XCTAssertFalse(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
    }

    // MARK: - Helpers

    private func makeRig(precedingText: String, composingInputSource: Bool = false) -> CoordinatorRig {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: precedingText),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(suggestionTokenLimit: 6, debounceMilliseconds: 1)
        ))
        rig.coordinator.composingInputSourceProvider = { composingInputSource }
        return rig
    }

    /// A host that reports no marked text: each composing letter shows up as plain text.
    private func typeWithoutMarking(_ letters: String, after text: String, in rig: CoordinatorRig) {
        var typed = ""
        for letter in letters {
            _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: String(letter)))
            typed.append(letter)
            rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: text + typed))
        }
    }

    /// Each key reaches the coordinator, then the host shows the letters so far as marked text.
    private func compose(_ letters: String, after text: String, in rig: CoordinatorRig) {
        var spelling = ""
        for letter in letters {
            _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: String(letter)))
            spelling.append(letter)
            rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(
                precedingText: text + spelling,
                hostMarkedTextRange: NSRange(location: text.utf16.count, length: spelling.utf16.count)
            ))
        }
    }

    /// Return reaches the coordinator (as the dismissal key it is outside an input method), then the
    /// host publishes the letters as committed text.
    private func commitWithReturn(_ committed: String, in rig: CoordinatorRig) {
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .dismissal, keyCode: 36))
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: committed))
    }
}
