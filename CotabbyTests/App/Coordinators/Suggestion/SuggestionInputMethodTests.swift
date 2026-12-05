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

    // MARK: - Helpers

    private func makeRig(precedingText: String) -> CoordinatorRig {
        retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: precedingText),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(suggestionTokenLimit: 6, debounceMilliseconds: 1)
        ))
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
