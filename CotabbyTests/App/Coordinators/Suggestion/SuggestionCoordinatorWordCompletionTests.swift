import XCTest
@testable import Cotabby

/// Deterministic interaction replays exercise the production coordinator with synthetic focus
/// and engine boundaries. They cover what isolated model accuracy misses: correction eligibility,
/// transient bad ghosts, exact insertion, dismissal/cache reuse, and cancelled delayed display.
@MainActor
final class SuggestionCoordinatorWordCompletionTests: SuggestionCoordinatorRigTestCase {
    func testMissingSpacePredictionAppearsAndAcceptsWithoutAnotherGeneration() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "predictions come up"),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(debounceMilliseconds: 1)))
        defer { rig.coordinator.stop() }
        rig.engine.resultProvider = { request in
            .init(generation: request.generation, rawText: "and it takes time",
                  text: "and it takes time", latency: 0.01)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { if case .ready = rig.coordinator.state { return true }; return false }
        XCTAssertEqual(rig.interactionState.activeSession?.fullText, " and it takes time")
        XCTAssertTrue(rig.overlayController.shownTexts.allSatisfy { $0.hasPrefix(" and") })
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks, [" and"])
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " it takes time")
        XCTAssertEqual(rig.engine.requests.count, 1)
    }

    func testPausingAfterEveryLetterCompletesWithoutReplacingTypedText() async {
        for word in ["because", "schedule", "recommend"] {
            for count in 1..<word.count {
                let prefix = String(word.prefix(count))
                let rig = retained(makeCoordinatorRig(
                    snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Please " + prefix),
                    settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(debounceMilliseconds: 1,
                        suppressCompletionsOnTypo: true)))
                let suffix = String(word.dropFirst(count))
                rig.engine.resultProvider = { request in
                    let text = request.prefixText.hasSuffix(" ") ? "" : suffix
                    return .init(generation: request.generation, rawText: text, text: text, latency: 0.01)
                }
                rig.coordinator.schedulePrediction()
                await waitUntil("No word completion for \(prefix)") { rig.interactionState.activeSession != nil }
                XCTAssertEqual(rig.engine.requests.filter { $0.prefixText == "Please " + prefix }.count, 1, prefix)
                XCTAssertTrue(rig.engine.requests.dropFirst().allSatisfy { $0.prefixText == "Please " + word + " " })
                XCTAssertEqual(rig.interactionState.activeSession?.remainingText, suffix, prefix)
                rig.coordinator.stop()
            }
        }
    }

    func testMalformedStreamNeverAppearsAndLocalFallbackAcceptsOnlyMissingLetters() async {
        let rig = retained(makeCoordinatorRig(snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Please schedu"),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(responseLanguages: ["English"], debounceMilliseconds: 1)))
        rig.coordinator.wordLists.loadForTesting(contents: "schedule 100\nscheduled 5\n")
        rig.engine.partialTexts = [" schedule", " schedule a meeting"]
        rig.engine.resultProvider = { request in
            let text = request.prefixText == "Please schedule " ? "a meeting" : " schedule a meeting"
            return .init(generation: request.generation, rawText: text, text: text, latency: 0.01)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession != nil }
        XCTAssertEqual(rig.overlayController.shownTexts, ["le"])
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks, ["le"])
    }

    func testDismissedSuggestionDoesNotReturnFromCacheOrRegeneration() async {
        let rig = retained(makeCoordinatorRig())
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession != nil }
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .dismissal))
        XCTAssertNil(rig.interactionState.activeSession)
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.engine.requests.count == 2 && rig.coordinator.state == .idle }
        XCTAssertEqual(rig.overlayController.shownTexts, [" world"])
    }

    func testShortPrefixKeepsFollowingWordsAfterAcceptingWordEnding() async {
        let rig = retained(makeCoordinatorRig(snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "I want to b")))
        rig.engine.resultProvider = { request in
            .init(generation: request.generation, rawText: "uild a spaceship", text: "uild a spaceship", latency: 0.01)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession != nil }
        XCTAssertEqual(rig.interactionState.activeSession?.fullText, "uild a spaceship")
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks, ["uild"])
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " a spaceship")
        XCTAssertEqual(rig.engine.requests.count, 1, "The following words were already generated.")
    }

    func testBoundaryPreferenceWaitsThenGeneratesAfterSpace() async {
        let rig = retained(makeCoordinatorRig(snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello"),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(debounceMilliseconds: 1, suggestWithinWords: false)))
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.coordinator.state == .idle }
        XCTAssertTrue(rig.engine.requests.isEmpty)
        XCTAssertTrue(rig.overlayController.shownTexts.isEmpty)

        publishText("Hello ", in: rig)
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession != nil }
        XCTAssertEqual(rig.engine.requests.map(\.prefixText), ["Hello "])
    }

    func testBoundaryPreferencePreservesVisibleTailThroughTypingAndRefresh() async {
        let rig = retained(makeCoordinatorRig(snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello "),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(debounceMilliseconds: 1, suggestWithinWords: false)))
        let context = rig.interactionState.materializeContext(from: rig.focusProvider.snapshot.context!)
        _ = rig.interactionState.startSession(fullText: "world again", liveContext: context, latency: 0.01)
        rig.overlayController.showSuggestion("world again", geometry: CotabbyTestFixtures.overlayGeometry())

        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: "w"))
        publishText("Hello w", in: rig)
        rig.coordinator.schedulePrediction()
        await waitUntil {
            rig.coordinator.state == .ready && rig.interactionState.activeSession?.remainingText == "orld again"
        }
        XCTAssertTrue(rig.engine.requests.isEmpty)
    }

    func testTypingAfterAHeldTabKeepsItFromAcceptingTheNextSuggestion() async {
        let rig = retained(makeCoordinatorRig(snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Please rec"),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(debounceMilliseconds: 1)))
        let context = rig.interactionState.materializeContext(from: rig.focusProvider.snapshot.context!)
        _ = rig.interactionState.startSession(fullText: "eive", liveContext: context, latency: 0)
        rig.overlayController.showSuggestion("eive", geometry: CotabbyTestFixtures.overlayGeometry())
        rig.engine.resultProvider = { request in
            let text = request.prefixText.hasSuffix("I") ? " love the package" : "the package"
            return .init(generation: request.generation, rawText: text, text: text, latency: 0.01)
        }

        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion(), "Rapid Tab is held while the continuation regenerates.")
        XCTAssertTrue(rig.coordinator.postExhaustionAcceptanceState.hasQueuedAccept)

        // The user starts the next word before anything new appears. The held Tab answered the
        // earlier text, so the suggestion for this new text must wait for its own acceptance.
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: "I"))
        XCTAssertFalse(rig.coordinator.postExhaustionAcceptanceState.isArmed)
        publishText("Please receive I", in: rig)
        await waitUntil { rig.interactionState.activeSession != nil }
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " love the package")
        XCTAssertEqual(rig.inserter.insertedChunks, ["eive"], "A suggestion the user never saw must not be accepted")
    }

    func testBoundaryPreferenceDoesNotCaptureNextTabWhenFinalAcceptAddsNoSpace() {
        let rig = retained(makeCoordinatorRig(settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(suggestWithinWords: false)))
        let context = rig.interactionState.materializeContext(from: rig.focusProvider.snapshot.context!)
        _ = rig.interactionState.startSession(fullText: " world", liveContext: context, latency: 0.01)
        rig.overlayController.showSuggestion(" world", geometry: CotabbyTestFixtures.overlayGeometry())
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks, [" world"])
        XCTAssertNil(inFlightPrecedingText(in: rig))
        XCTAssertFalse(rig.coordinator.postExhaustionAcceptanceState.isArmed)
        XCTAssertFalse(rig.coordinator.acceptCurrentSuggestion())
    }

    func testCancellationDuringTypingPausePreventsLatePresentation() async {
        let rig = retained(makeCoordinatorRig(snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Please schedu")))
        let context = rig.interactionState.materializeContext(from: rig.focusProvider.snapshot.context!)
        rig.coordinator.typingCadence.record(identityKey: context.focusedInputIdentityKey, characters: "u",
                                            at: ProcessInfo.processInfo.systemUptime)
        let workID = rig.coordinator.currentWorkID
        let task = Task { await rig.coordinator.apply(result: .init(generation: context.generation,
            rawText: "le", text: "le", latency: 0.01), workID: workID) }
        await Task.yield()
        rig.coordinator.cancelPredictionWork()
        await task.value
        XCTAssertTrue(rig.overlayController.shownTexts.isEmpty)
        XCTAssertNil(rig.interactionState.activeSession)
    }

    private func publishText(_ text: String, in rig: CoordinatorRig) {
        rig.setFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: text))
    }
}
