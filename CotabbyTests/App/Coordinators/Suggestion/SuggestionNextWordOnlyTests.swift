import Foundation
import XCTest
@testable import Cotabby

/// "Only show the next word while typing fast" (Dec 5): a suggestion answered while the user
/// types offers only its next word, and the rest shows once they pause or take a word with Tab.
/// Generation is the same either way.
@MainActor
final class SuggestionNextWordOnlyTests: SuggestionCoordinatorRigTestCase {
    /// Right after a key the ghost is the next word; after the pause the whole window shows.
    func testATypedKeyShowsTheNextWordUntilThePause() async {
        let rig = makeRig(nextWordOnly: true)
        let keyAt = Date()
        type(" ", after: "We can", in: rig)

        await waitUntil { rig.overlayController.shownTexts.last == "talk " }
        XCTAssertEqual(rig.overlayController.shownTexts, ["talk "], "no more than the next word while typing")
        await waitUntil { rig.overlayController.shownTexts.last == "talk about it" }
        let pause = Double(SuggestionCoordinator.typingPauseBeforeFollowingWords) / 1000
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(keyAt), pause - 0.02)
        XCTAssertEqual(rig.engine.requests.count, 1, "the reveal asks the model for nothing")
    }

    /// A Tab on the next word shows the rest at once, without waiting for the pause.
    func testATabShowsTheRestAtOnce() async {
        let rig = makeRig(nextWordOnly: true)
        type(" ", after: "We can", in: rig)
        await waitUntil { rig.overlayController.shownTexts.last == "talk " }

        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks.last, "talk ")
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "about it")
    }

    /// A suggestion shown whole after a pause is held to its next word by the next key, typed
    /// through or not, and shows whole again after the next pause (Dec 8: more than one word while
    /// typing fast read as the rule not holding).
    func testASuggestionShownWholeIsHeldToOneWordByTheNextKey() async {
        let rig = makeRig(nextWordOnly: true, precedingText: "We can ")
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.overlayController.shownTexts.last == "talk about it" }

        type("t", after: "We can ", in: rig)
        guard case let .visible(held, _, _) = rig.overlayController.state else { return XCTFail("The ghost should stay") }
        XCTAssertEqual(held, "alk ", "one word while typing fast")
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "alk ", "the ghost drawn is the session's offer")
        await waitUntil { rig.overlayController.shownTexts.last == "alk about it" }
        XCTAssertEqual(rig.engine.requests.count, 1)
    }

    /// Typing through an input method is typing fast too: the suggestion after a picked candidate is
    /// held to one word, as after any typed key.
    func testInputMethodKeysHoldTheFollowingWords() async {
        let rig = makeRig(nextWordOnly: true)
        rig.coordinator.composingInputSourceProvider = { true }
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: "m"))
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "We canm"))
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, keyCode: 49, characters: " "))
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "We can "))

        await waitUntil { !rig.overlayController.shownTexts.isEmpty }
        XCTAssertEqual(rig.overlayController.shownTexts.first, "talk ", "one word right after the input method's keys")
    }

    /// Turned off, the whole window shows right after the key, as before.
    func testTurnedOffShowsTheWholeWindowRightAway() async {
        let rig = makeRig(nextWordOnly: false)
        type(" ", after: "We can", in: rig)
        await waitUntil { !rig.overlayController.shownTexts.isEmpty }
        XCTAssertEqual(rig.overlayController.shownTexts.first, "talk about it")
    }

    // MARK: - Helpers

    private func makeRig(nextWordOnly: Bool, precedingText: String = "We can") -> CoordinatorRig {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: precedingText),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(
                suggestionTokenLimit: 6, debounceMilliseconds: 1,
                showsNextWordOnlyWhileTyping: nextWordOnly
            )
        ))
        rig.engine.resultProvider = { request in
            var result = SuggestionResult(generation: request.generation, rawText: "talk about it", text: "talk about it",
                                          latency: 0.01, spacingIsExact: true)
            result.tokens = ["talk", " about", " it"].map { GenerationTrace.Token(text: $0, probability: 1) }
            return result
        }
        return rig
    }

    /// One key reaches the coordinator, then the host publishes it.
    private func type(_ text: String, after preceding: String, in rig: CoordinatorRig) {
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: text))
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: preceding + text))
    }
}
