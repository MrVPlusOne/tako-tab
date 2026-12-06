import Foundation
import XCTest
@testable import Cotabby

/// Tests the coordinator-level acceptance contract.
///
/// `InputMonitor` owns the physical key event, but `SuggestionCoordinator` remains the final
/// validator for whether visible ghost text can be committed. These tests keep that boundary
/// explicit so future state-machine edits do not accidentally reintroduce `.ready` as a hard gate,
/// and they pin every pass-through and failure path: a `false` return hands Tab back to the host,
/// so each one must also leave no stale ghost text or session behind.
final class SuggestionCoordinatorAcceptanceTests: SuggestionCoordinatorRigTestCase {
    /// A field whose single-word suggestion is exhausted by one Tab.
    private var finalChunkSnapshot: FocusedInputSnapshot {
        CotabbyTestFixtures.focusedInputSnapshot(precedingText: "what's on your mind")
    }

    // MARK: - Gating

    func test_acceptCurrentSuggestionAllowsVisibleSessionWhilePipelineIsDebouncing() {
        let rig = retained(makeCoordinatorRig())
        startVisibleSession(in: rig, fullText: " world again")
        rig.coordinator.state = .debouncing

        XCTAssertTrue(
            rig.inputMonitor.shouldConsumeAcceptKeyProvider(),
            "Preflight should depend on visible overlay, not `.ready`."
        )
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())

        XCTAssertEqual(rig.inserter.insertedChunks, [" world"])
        XCTAssertEqual(rig.coordinator.state, .ready)
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " again")
    }

    func test_acceptCurrentSuggestionPassesThroughWhileTemporarilyPaused() {
        let rig = retained(makeCoordinatorRig(
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(isTemporarilyPaused: true)
        ))
        startVisibleSession(in: rig)

        XCTAssertFalse(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
        XCTAssertNil(rig.interactionState.activeSession)
        XCTAssertEqual(rig.overlayController.hideReasons.last, "Tako Tab is temporarily paused.")
    }

    func test_acceptPassesThroughAndClearsTheSessionWhenAccessibilityIsRevoked() {
        let rig = retained(makeCoordinatorRig())
        startVisibleSession(in: rig)
        rig.permissionProvider.accessibilityGranted = false

        XCTAssertFalse(rig.coordinator.acceptCurrentSuggestion())

        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
        XCTAssertNil(rig.interactionState.activeSession)
        XCTAssertFalse(rig.coordinator.overlayState.isVisible)
        XCTAssertEqual(rig.coordinator.state, .idle)
        XCTAssertEqual(
            rig.overlayController.hideReasons.last,
            "Accessibility permission is required before Tako Tab can react to typing."
        )
    }

    func test_acceptCurrentSuggestionCleansVisibleOverlayWhenSessionDisappears() {
        let rig = retained(makeCoordinatorRig(
            overlayState: .visible(text: " stale", geometry: CotabbyTestFixtures.overlayGeometry(), mode: .inline)
        ))
        rig.coordinator.state = .debouncing

        XCTAssertTrue(
            rig.inputMonitor.shouldConsumeAcceptKeyProvider(),
            "A visible stale overlay should still route the accept key into the coordinator for cleanup."
        )
        XCTAssertFalse(rig.coordinator.acceptCurrentSuggestion())

        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
        XCTAssertFalse(rig.coordinator.overlayState.isVisible)
        XCTAssertEqual(rig.coordinator.state, .idle)
        XCTAssertEqual(
            rig.overlayController.hideReasons.last,
            "Key passed through because no valid suggestion was ready."
        )
    }

    func test_acceptPreflightDeclinesTheKeyWhenNothingIsVisibleOrArmed() {
        let rig = retained(makeCoordinatorRig())

        XCTAssertFalse(
            rig.inputMonitor.shouldConsumeAcceptKeyProvider(),
            "With no ghost text and no post-exhaustion window, Tab belongs to the host app"
        )
    }

    // MARK: - Word acceptance and auto-space

    func test_acceptCurrentSuggestion_withAddSpaceAfterAccept_insertsTrailingSpaceOnNonFinalWord() {
        // With the setting ON and a multi-word suggestion, accepting the first word inserts the word
        // plus the suggestion's own following space (so the toggle fires per word, not only when the
        // suggestion is exhausted), while the tail keeps the rest.
        let rig = retained(makeCoordinatorRig(
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(debounceMilliseconds: 1, addSpaceAfterAccept: true)
        ))
        startVisibleSession(in: rig, fullText: " world how")

        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())

        XCTAssertEqual(rig.inserter.insertedChunks, [" world "])
        XCTAssertEqual(rig.coordinator.state, .ready)
        XCTAssertEqual(
            rig.interactionState.activeSession?.remainingText,
            "how",
            "The consumed following space should not lead the tail."
        )
    }

    func test_acceptCurrentSuggestion_withoutAddSpaceAfterAccept_insertsWordWithoutTrailingSpace() {
        let rig = retained(makeCoordinatorRig(
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(debounceMilliseconds: 1, addSpaceAfterAccept: false)
        ))
        startVisibleSession(in: rig, fullText: " world how")

        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())

        XCTAssertEqual(rig.inserter.insertedChunks, [" world"])
        XCTAssertEqual(rig.coordinator.state, .ready)
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " how")
    }

    // MARK: - Rapid successive accepts

    func test_rapidTabsAcceptEachWordWhileTheOverlayIsStillHoldingThePreviousPresent() {
        // Regression: the overlay controller can hold a presentation (pixel caret read, lagging
        // host caret) and leave `overlayState` on the pre-accept tail. A second Tab arriving in that
        // window, before the host has even published the first insertion to AX, used to fail the
        // "visible text equals tail" check, tear the session down, and pass Tab to the browser,
        // which moved focus to the page's other controls.
        let rig = retained(makeCoordinatorRig())
        startVisibleSession(in: rig, fullText: " hello world again")
        rig.overlayController.defersPresentations = true

        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.overlayController.heldPresentationText, " world again")
        XCTAssertEqual(
            visibleText(of: rig.coordinator.overlayState),
            " hello world again",
            "The held present leaves the published state on the previous tail"
        )
        XCTAssertTrue(
            rig.inputMonitor.shouldConsumeAcceptKeyProvider(),
            "The accept tap must keep owning Tab while the next present is held"
        )

        // The focus snapshot is untouched: AX has not published " hello" yet.
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion(), "The second rapid Tab must be consumed")
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion(), "So must the third")

        XCTAssertEqual(rig.inserter.insertedChunks, [" hello", " world", " again"])
        XCTAssertFalse(
            rig.overlayController.hideReasons.contains { $0.hasPrefix("Key passed through") },
            "No Tab may be handed back to the host during the rapid sequence"
        )
    }

    /// A browser field whose title and URL were readable when the suggestion was offered.
    private var browserComposerSnapshot: FocusedInputSnapshot {
        CotabbyTestFixtures.focusedInputSnapshot(
            precedingText: "Hello", isWebContentField: true,
            focusedURLString: "https://chat.example/one", windowTitle: "Chat one"
        )
    }

    func test_rapidTabIsStillConsumedWhenThePreAcceptRefreshCannotReadTheTitleOrURL() {
        // Regression: the accept path refreshes the focus snapshot synchronously, inside the event
        // tap, while the host is still busy with the previous synthetic insertion. The window title
        // and page URL are re-read on that refresh under a 50 ms AX timeout, and a busy Chromium
        // answers one of them with nothing. That nil used to fail the session-identity equality as
        // a "focused field" change: the session was torn down and Tab reached the page, moving
        // focus to its buttons. Slow Tabs never hit it because the host was idle by the next read.
        let rig = retained(makeCoordinatorRig(snapshot: browserComposerSnapshot))
        startVisibleSession(in: rig, fullText: " hello world again")

        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())

        // The second Tab's refresh reads the same field, but its title and URL time out. AX has not
        // published " hello" yet either.
        rig.setFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(
            precedingText: "Hello", isWebContentField: true, focusedURLString: nil, windowTitle: nil
        ))
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion(), "An unreadable title is not another field")

        // The third Tab's refresh reads both facts again.
        rig.setFocusedInput(browserComposerSnapshot)
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())

        XCTAssertEqual(rig.inserter.insertedChunks, [" hello", " world", " again"])
        XCTAssertFalse(
            rig.overlayController.hideReasons.contains { $0.contains("focused field changed") },
            "A timed-out surface read must not be mistaken for navigation"
        )
    }

    func test_tabStillPassesThroughWhenTheRefreshReadsAnotherConversation() {
        // The tolerance is for facts that could not be read, never for facts that read differently:
        // identical draft text in another conversation must still hand Tab back.
        let rig = retained(makeCoordinatorRig(snapshot: browserComposerSnapshot))
        startVisibleSession(in: rig, fullText: " hello world")
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())

        rig.setFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(
            precedingText: "Hello", isWebContentField: true,
            focusedURLString: "https://chat.example/two", windowTitle: "Chat two"
        ))

        XCTAssertFalse(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks, [" hello"])
        XCTAssertNil(rig.interactionState.activeSession)
    }

    func test_heldPresentLandingKeepsTheRemainingTailAcceptable() {
        let rig = retained(makeCoordinatorRig())
        startVisibleSession(in: rig, fullText: " hello world again")
        rig.overlayController.defersPresentations = true
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())

        rig.overlayController.defersPresentations = false
        rig.overlayController.landHeldPresentation()

        XCTAssertNil(rig.overlayController.heldPresentationText)
        XCTAssertEqual(visibleText(of: rig.coordinator.overlayState), " world again")
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks, [" hello", " world"])
    }

    func test_staleVisibleGhostWithoutAHeldPresentStillPassesTabThrough() {
        // The held text widens acceptance only for Cotabby's own in-flight present. A ghost that
        // shows something other than the tail, with nothing held, is stale UI and must not accept.
        let rig = retained(makeCoordinatorRig())
        startVisibleSession(in: rig, fullText: " hello world")
        rig.overlayController.showSuggestion(
            " something else",
            geometry: CotabbyTestFixtures.overlayGeometry()
        )

        XCTAssertFalse(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
        XCTAssertNil(rig.interactionState.activeSession)
    }

    // MARK: - Post-accept hold against screen-context refresh

    func test_screenContextChangeRightAfterAnAcceptKeepsTheTailBeingAccepted() {
        // Regression from a Gmail repro: the ~3s OCR refresh landed mid Tab burst, read the user's
        // own accepted words as navigation, and replaced the suggestion; the next Tab, finding no
        // ghost, went to Gmail and moved focus out of the compose body.
        let rig = retained(makeCoordinatorRig())
        startVisibleSession(in: rig, fullText: " hello world again")
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())

        rig.visualContext.onInjectedContextReady?(rig.focusProvider.snapshot.context!.identity)

        XCTAssertTrue(rig.coordinator.overlayState.isVisible)
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " world again")
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion(), "The next Tab must continue the same suggestion")
        XCTAssertEqual(rig.inserter.insertedChunks, [" hello", " world"])
    }

    /// The first excerpt for a field used to retire a suggestion made before it arrived, so a
    /// suggestion appeared and vanished a fraction of a second later. A shown one now stays.
    func test_firstScreenContextForAFieldLeavesAShownSuggestionAlone() async {
        let rig = retained(makeCoordinatorRig())
        startVisibleSession(in: rig, fullText: " hello world again")
        let requestsBefore = rig.engine.requests.count

        rig.visualContext.onInjectedContextReady?(rig.focusProvider.snapshot.context!.identity)
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertTrue(rig.coordinator.overlayState.isVisible)
        XCTAssertEqual(rig.engine.requests.count, requestsBefore)
        XCTAssertEqual(rig.coordinator.screenContextActedOnIdentity, rig.focusProvider.snapshot.context!.identity)
    }

    /// Screen text is background context: its first excerpt arriving while a suggestion is being
    /// generated must not cancel it and make the user wait for a new one.
    func test_firstScreenContextForAFieldLetsASuggestionInProgressFinish() async {
        let rig = retained(makeCoordinatorRig())
        var release: CheckedContinuation<Void, Never>?
        rig.engine.resultProvider = { request in
            await withCheckedContinuation { release = $0 }
            return SuggestionResult(generation: request.generation, rawText: " world", text: " world", latency: 0.01)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { release != nil }

        rig.visualContext.onInjectedContextReady?(rig.focusProvider.snapshot.context!.identity)
        release?.resume()

        await waitUntil { rig.coordinator.overlayState.isVisible }
        XCTAssertEqual(rig.engine.requests.count, 1)
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " world")
    }

    func test_laterScreenContextChangesInTheSameFieldLeaveTheSuggestionAlone() async {
        // Reported on a chat page receiving messages: every OCR refresh retired the ghost and
        // regenerated, so a shown suggestion vanished and came back over and over with no input.
        let rig = retained(makeCoordinatorRig())
        let identity = rig.focusProvider.snapshot.context!.identity
        rig.coordinator.screenContextActedOnIdentity = identity
        startVisibleSession(in: rig, fullText: " hello world again")
        let requestsBefore = rig.engine.requests.count

        rig.visualContext.onInjectedContextReady?(identity)
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertTrue(rig.coordinator.overlayState.isVisible)
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " hello world again")
        XCTAssertEqual(rig.engine.requests.count, requestsBefore, "no regeneration without input")
        XCTAssertFalse(rig.overlayController.hideReasons.contains("Overlay hidden because screen context changed."))
    }

    func test_caretMoveDuringTheHoldSettlesTheDeferredChangeWithoutPredicting() async {
        // The arrow key retires the tail and leaves Cotabby idle. The deferred change must not wake
        // after it and start a prediction the user never typed for.
        let rig = retained(makeCoordinatorRig())
        rig.coordinator.postAcceptHoldMilliseconds = 50
        startVisibleSession(in: rig, fullText: " hello world again")
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        rig.visualContext.onInjectedContextReady?(rig.focusProvider.snapshot.context!.identity)

        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .navigation))
        XCTAssertNil(rig.coordinator.deferredScreenContextRetirement)

        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(rig.coordinator.state, .idle)
        XCTAssertNil(rig.interactionState.activeSession)
        XCTAssertTrue(rig.engine.requests.isEmpty)
    }

    func test_screenContextChangeAfterTheFinalChunkKeepsOwningTab() {
        // After the last word there is no session, only the post-exhaustion window that keeps a fast
        // follow-up Tab from reaching the host. An undeferred retirement hides the (already hidden)
        // overlay, which ends that window and hands Tab back mid burst.
        let rig = retained(makeCoordinatorRig(snapshot: finalChunkSnapshot))
        startVisibleSession(in: rig, fullText: " today")
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertTrue(rig.coordinator.postExhaustionAcceptanceState.isArmed)

        rig.visualContext.onInjectedContextReady?(rig.focusProvider.snapshot.context!.identity)

        XCTAssertTrue(rig.coordinator.postExhaustionAcceptanceState.isArmed)
        XCTAssertTrue(rig.inputMonitor.shouldConsumeAcceptKeyProvider(), "A follow-up Tab must still be owned")
    }

    private func visibleText(of state: OverlayState) -> String? {
        guard case let .visible(text, _, _) = state else { return nil }
        return text
    }

    // MARK: - Insertion failures

    func test_failedInsertionReturnsTheKeyAndTearsTheSessionDown() {
        let rig = retained(makeCoordinatorRig())
        startVisibleSession(in: rig, fullText: " world again")
        rig.inserter.shouldInsert = false

        XCTAssertFalse(rig.coordinator.acceptCurrentSuggestion(), "A failed insert must not swallow Tab")

        XCTAssertEqual(rig.inserter.insertedChunks, [" world"], "The insert was attempted exactly once")
        XCTAssertNil(rig.interactionState.activeSession)
        XCTAssertFalse(rig.coordinator.overlayState.isVisible)
        XCTAssertEqual(rig.coordinator.state, .idle)
        XCTAssertEqual(rig.overlayController.hideReasons.last, "Overlay hidden because suggestion insertion failed.")
        XCTAssertNil(rig.coordinator.lastAcceptanceAt, "A failed insert is not an acceptance")
    }

    // MARK: - Correction acceptance

    func test_correctionPassesThroughWhenTheLiveWordNoLongerMatchesTheOffer() {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Please recieve ")
        ))
        startCorrectionSession(in: rig)
        // A keystroke slipped in between the offer and this Tab. Deleting the offered word's length
        // now would eat the wrong characters, so the key must pass through untouched.
        rig.setFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Please recieve i"))

        XCTAssertFalse(rig.coordinator.acceptCurrentSuggestion())

        XCTAssertTrue(rig.inserter.replacements.isEmpty)
        XCTAssertNil(rig.interactionState.activeSession)
        XCTAssertEqual(
            rig.overlayController.hideReasons.last,
            "Key passed through because the word to correct changed."
        )
    }

    func test_failedCorrectionReplacementReturnsTheKeyAndClearsTheOffer() {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Please recieve ")
        ))
        startCorrectionSession(in: rig)
        rig.inserter.shouldInsert = false

        XCTAssertFalse(rig.coordinator.acceptCurrentSuggestion())

        XCTAssertEqual(rig.inserter.replacements.count, 1, "The replacement was attempted exactly once")
        XCTAssertNil(rig.interactionState.activeSession)
        XCTAssertEqual(rig.coordinator.state, .idle)
        XCTAssertFalse(rig.coordinator.postExhaustionAcceptanceState.isArmed, "A failed fix must not hold Tab")
        XCTAssertEqual(rig.overlayController.hideReasons.last, "Overlay hidden because correction insertion failed.")
    }

    // MARK: - Final chunk and the post-exhaustion window

    func test_acceptingFinalChunkDefersRegenerationAndRecordsAcceptedTail() {
        let rig = retained(makeCoordinatorRig(snapshot: finalChunkSnapshot))
        startVisibleSession(in: rig, fullText: " today")

        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())

        XCTAssertEqual(rig.inserter.insertedChunks, [" today"])
        // The final-chunk accept starts the continuation immediately against the text the host is
        // about to publish (speculative prefetch) instead of idling through the publish poll; the
        // overlay still hides until that result lands and validates.
        XCTAssertEqual(rig.coordinator.state, .generating)
        XCTAssertEqual(inFlightPrecedingText(in: rig), "what's on your mind today")
        XCTAssertFalse(rig.coordinator.overlayState.isVisible)
        // It records what it committed so `apply` can drop a stale echo of the same tail.
        XCTAssertEqual(
            rig.coordinator.lastAcceptedTail,
            AcceptedSuggestionTail(text: " today", precedingText: "what's on your mind")
        )
    }

    func test_speculativePrefetchKillSwitchLeavesFinalAcceptIdle() {
        let rig = retained(makeCoordinatorRig(snapshot: finalChunkSnapshot))
        rig.coordinator.userDefaults.set(true, forKey: SuggestionCoordinator.speculativePrefetchDisabledDefaultsKey)
        startVisibleSession(in: rig, fullText: " today")

        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())

        XCTAssertEqual(rig.inserter.insertedChunks, [" today"])
        XCTAssertNil(inFlightPrecedingText(in: rig), "The kill switch must skip the speculative request")
        XCTAssertEqual(rig.coordinator.state, .idle, "Only the host-publish poll may regenerate now")
        XCTAssertTrue(rig.coordinator.postExhaustionAcceptanceState.isArmed, "Tab ownership does not depend on speculation")
    }

    func test_rapidSecondAcceptDuringRegenerationIsConsumedNotPassedThrough() {
        let rig = retained(makeCoordinatorRig(snapshot: finalChunkSnapshot))
        startVisibleSession(in: rig, fullText: " today")

        // First Tab accepts the only remaining chunk, exhausts the session, and arms the window.
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertTrue(rig.coordinator.postExhaustionAcceptanceState.isArmed)
        XCTAssertFalse(rig.coordinator.overlayState.isVisible)
        // Ownership of Tab was re-asserted even though the overlay is now hidden.
        XCTAssertEqual(rig.inputMonitor.acceptInterceptionRequests.last, true)
        XCTAssertTrue(
            rig.inputMonitor.shouldConsumeAcceptKeyProvider(),
            "The accept tap must keep owning Tab while the continuation regenerates."
        )

        // The rapid second Tab lands before the continuation regenerates. It must be swallowed and
        // queued, never forwarded to the host as a real Tab that moves focus.
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks, [" today"], "The second Tab is queued, not inserted.")
        XCTAssertTrue(rig.coordinator.postExhaustionAcceptanceState.hasQueuedAccept)
    }

    func test_postExhaustionWindowReleasesAcceptKeyWhenOverlayHides() {
        let rig = retained(makeCoordinatorRig(snapshot: finalChunkSnapshot))
        startVisibleSession(in: rig, fullText: " today")
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertTrue(rig.coordinator.postExhaustionAcceptanceState.isArmed)

        // Any teardown that hides the overlay (focus change, typing, dismissal, an empty
        // regeneration) must end the window so the user can Tab out of the field normally again.
        rig.coordinator.invalidateActiveSuggestion(reason: "Focus moved to another field.")

        XCTAssertFalse(rig.coordinator.postExhaustionAcceptanceState.isArmed)
        XCTAssertFalse(rig.coordinator.postExhaustionAcceptanceState.hasQueuedAccept)
        XCTAssertFalse(rig.inputMonitor.shouldConsumeAcceptKeyProvider())
        XCTAssertFalse(
            rig.coordinator.acceptCurrentSuggestion(),
            "With the window released and no suggestion, Tab must pass through to the host."
        )
    }

    func test_postExhaustionBackstopReleasesTabWhenNoContinuationArrives() async {
        let rig = retained(makeCoordinatorRig())

        rig.coordinator.armPostExhaustionAcceptance()
        XCTAssertEqual(rig.inputMonitor.acceptInterceptionRequests, [true])
        XCTAssertTrue(rig.inputMonitor.shouldConsumeAcceptKeyProvider())

        // A stalled regeneration must never trap Tab in the field: the token-keyed timer ends the
        // window on its own after `postExhaustionAcceptanceWindowSeconds`.
        await waitUntil(timeout: SuggestionCoordinator.postExhaustionAcceptanceWindowSeconds + 2) {
            !rig.coordinator.postExhaustionAcceptanceState.isArmed
        }
        XCTAssertEqual(rig.inputMonitor.acceptInterceptionRequests, [true, false])
        XCTAssertFalse(rig.inputMonitor.shouldConsumeAcceptKeyProvider())
    }

    func test_releasingTheWindowKeepsInterceptionWhileASuggestionIsVisible() {
        let rig = retained(makeCoordinatorRig())
        startVisibleSession(in: rig)
        rig.coordinator.armPostExhaustionAcceptance()
        XCTAssertEqual(rig.inputMonitor.acceptInterceptionRequests, [true, true])

        rig.coordinator.releasePostExhaustionAcceptanceWindow()

        XCTAssertFalse(rig.coordinator.postExhaustionAcceptanceState.isArmed)
        XCTAssertEqual(
            rig.inputMonitor.acceptInterceptionRequests,
            [true, true],
            "A visible suggestion still owns Tab through the normal overlay path"
        )
    }

    func test_queuedPostExhaustionAcceptInsertsNextWordWhenContinuationArrives() {
        let rig = retained(makeCoordinatorRig())
        startVisibleSession(in: rig, fullText: " world again")
        // Simulate a Tab that was swallowed and queued while this continuation was still loading;
        // `apply` calls `flushQueuedPostExhaustionAcceptIfNeeded` once the suggestion is on screen.
        rig.coordinator.postExhaustionAcceptanceState.arm()
        rig.coordinator.postExhaustionAcceptanceState.queueAcceptIfArmed()

        rig.coordinator.flushQueuedPostExhaustionAcceptIfNeeded()

        XCTAssertEqual(rig.inserter.insertedChunks, [" world"], "The queued Tab should accept the first word.")
        XCTAssertFalse(rig.coordinator.postExhaustionAcceptanceState.isArmed)
        XCTAssertFalse(rig.coordinator.postExhaustionAcceptanceState.hasQueuedAccept)
    }

    func test_flushWithoutAQueuedPressInsertsNothing() {
        let rig = retained(makeCoordinatorRig())
        startVisibleSession(in: rig, fullText: " world again")
        rig.coordinator.postExhaustionAcceptanceState.arm()

        rig.coordinator.flushQueuedPostExhaustionAcceptIfNeeded()

        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
        XCTAssertFalse(rig.coordinator.postExhaustionAcceptanceState.isArmed, "A fresh suggestion ends the window")
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " world again")
    }

    // MARK: - Bookkeeping

    /// Every Tab press that inserts text is one keystroke spent, whether it takes a word, a word's
    /// ending or the whole suggestion; what it saved is judged later from the text the user kept.
    func test_eachAcceptingTabPressCountsAsOneKeystroke() {
        let rig = retained(makeCoordinatorRig())
        startVisibleSession(in: rig, fullText: " world again")

        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        rig.setFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello world"))
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks, [" world", " again"])
        XCTAssertEqual(rig.coordinator.qualityMetricsStore.counters.keystrokesPressed, 2)
    }

    /// Keys reaching the coordinator in a field where suggestions are on count when typing the
    /// text takes them; in an app where suggestions are off, none count.
    func test_typingKeysCountInActiveFieldsOnly() {
        func event(_ kind: CapturedInputEvent.Kind, _ keyCode: CGKeyCode, _ characters: String = "") -> CapturedInputEvent {
            CapturedInputEvent(kind: kind, keyCode: keyCode, characters: characters, flags: [])
        }
        let keys = [event(.textMutation, 0, "a"), event(.textMutation, InputMethodComposition.backspaceKeyCode),
                    event(.dismissal, 53), event(.navigation, 123), event(.dismissal, InputMethodComposition.returnKeyCode)]
        let rig = retained(makeCoordinatorRig())
        keys.forEach { _ = rig.coordinator.handleInputEvent($0) }
        XCTAssertEqual(rig.coordinator.qualityMetricsStore.counters.keystrokesPressed, 3)

        let disabled = retained(makeCoordinatorRig(settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(
            disabledAppBundleIdentifiers: ["com.example.TestApp"]
        )))
        keys.forEach { _ = disabled.coordinator.handleInputEvent($0) }
        XCTAssertEqual(disabled.coordinator.qualityMetricsStore.counters.keystrokesPressed, 0)
    }

    /// The keys typing the text takes count toward the keystrokes the user pressed; shortcuts,
    /// navigation and Escape do not.
    func test_typingKeystrokesAreCharactersDeletionsAndReturn() {
        func event(_ kind: CapturedInputEvent.Kind, _ keyCode: CGKeyCode, _ characters: String = "") -> CapturedInputEvent {
            CapturedInputEvent(kind: kind, keyCode: keyCode, characters: characters, flags: [])
        }
        XCTAssertTrue(SuggestionCoordinator.isTypingKeystroke(event(.textMutation, 0, "a")))
        XCTAssertTrue(SuggestionCoordinator.isTypingKeystroke(event(.textMutation, 49, " ")))
        XCTAssertTrue(SuggestionCoordinator.isTypingKeystroke(event(.textMutation, InputMethodComposition.backspaceKeyCode)))
        XCTAssertTrue(SuggestionCoordinator.isTypingKeystroke(event(.dismissal, InputMethodComposition.returnKeyCode)))
        XCTAssertFalse(SuggestionCoordinator.isTypingKeystroke(event(.dismissal, 53)), "Escape")
        XCTAssertFalse(SuggestionCoordinator.isTypingKeystroke(event(.navigation, 123)))
        XCTAssertFalse(SuggestionCoordinator.isTypingKeystroke(event(.shortcutMutation, 9, "v")))
        XCTAssertFalse(SuggestionCoordinator.isTypingKeystroke(event(.acceptance, 48)))
    }

    // MARK: - Anchor cache and speculative results

    /// A cached suggestion consistent with the live text must re-show without any engine call.
    func test_anchorCacheRestoresSuggestionWithoutGenerating() async {
        let snapshot = CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello wo")
        let rig = retained(makeCoordinatorRig(snapshot: snapshot))
        // The suggestion was generated when the field held "Hello"; the user has since typed " wo",
        // which is exactly the suggestion's first three characters.
        recordCachedSuggestion(" world again", after: "Hello", for: snapshot, in: rig)

        await rig.coordinator.generateFromCurrentFocus(workID: rig.coordinator.currentWorkID)

        XCTAssertEqual(rig.coordinator.state, .ready)
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "rld again")
        XCTAssertEqual(rig.interactionState.activeSession?.fullText, "rld again")
        XCTAssertTrue(rig.engine.requests.isEmpty)
    }

    func test_anchorReuseKillSwitchForcesAFreshGeneration() async {
        let snapshot = CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello wo")
        let rig = retained(makeCoordinatorRig(snapshot: snapshot))
        rig.coordinator.userDefaults.set(true, forKey: SuggestionCoordinator.anchorReuseDisabledDefaultsKey)
        recordCachedSuggestion(" world again", after: "Hello", for: snapshot, in: rig)

        await rig.coordinator.generateFromCurrentFocus(workID: rig.coordinator.currentWorkID)

        XCTAssertNotEqual(rig.coordinator.state, .ready)
        await waitUntil { rig.engine.requests.count == 1 }
        XCTAssertEqual(rig.engine.requests.first?.prefixText, "Hello wo")
    }

    /// A speculative post-acceptance result carries a generation older than the live one by
    /// construction; it applies because the field now reads the text it was built for.
    func test_applyAcceptsSpeculativeResultWhenTheFieldReadsItsText() async {
        let snapshot = CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello world ")
        let rig = retained(makeCoordinatorRig(snapshot: snapshot))
        placeInFlightRequest(in: rig, for: FocusedInputContext(snapshot: snapshot, generation: 1))

        await rig.coordinator.apply(result: speculativeResult, workID: rig.coordinator.currentWorkID)

        XCTAssertEqual(rig.coordinator.state, .ready)
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "from here on")
        XCTAssertNil(rig.coordinator.parkedResult)
    }

    /// A speculative result can finish before the host publishes the keystroke it was built for.
    /// It must be held, not dropped: once the publish matches, the poll does not request again, so
    /// a dropped result would leave that keystroke without a suggestion.
    func test_speculativeResultFinishingBeforeThePublishIsParkedThenShown() async {
        let unpublished = CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello worl")
        let published = CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello world ")
        let rig = retained(makeCoordinatorRig(snapshot: unpublished))
        rig.coordinator.textInTransit.note(.insert("d "), publishedPrecedingText: "Hello worl")
        placeInFlightRequest(in: rig, for: FocusedInputContext(snapshot: published, generation: 999))

        await rig.coordinator.apply(result: speculativeResult, workID: rig.coordinator.currentWorkID)
        XCTAssertNotNil(rig.coordinator.parkedResult, "an early speculative result is held")
        XCTAssertNotEqual(rig.overlayController.hideReasons.last, "Overlay hidden because a stale result was dropped.")

        // The host publishes the speculated text; the parked result is applied and shows.
        rig.publishFocusedInput(published)
        await waitUntil { rig.interactionState.activeSession?.remainingText == "from here on" }
        XCTAssertNil(rig.coordinator.parkedResult)
    }

    /// A reschedule discards a parked result for good.
    func test_parkedSpeculativeResultIsDiscardedByAReschedule() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello worl")
        ))
        rig.coordinator.textInTransit.note(.insert("d "), publishedPrecedingText: "Hello worl")
        placeInFlightRequest(in: rig, for: FocusedInputContext(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello world "), generation: 999
        ))
        await rig.coordinator.apply(result: speculativeResult, workID: rig.coordinator.currentWorkID)
        XCTAssertNotNil(rig.coordinator.parkedResult, "the early result should be parked")

        rig.coordinator.schedulePrediction()
        XCTAssertNil(rig.coordinator.parkedResult)
    }

    /// Without the signature exemption, a stale-generation result must keep being dropped.
    func test_applyStillDropsStaleResultsWithoutSpeculativeSignature() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello world ")
        ))

        await rig.coordinator.apply(result: speculativeResult, workID: rig.coordinator.currentWorkID)

        XCTAssertEqual(rig.coordinator.state, .idle)
        XCTAssertNil(rig.interactionState.activeSession)
        XCTAssertEqual(rig.overlayController.hideReasons.last, "Overlay hidden because a stale result was dropped.")
    }

    // MARK: - Helpers

    private var speculativeResult: SuggestionResult {
        SuggestionResult(generation: 999, rawText: "from here on", text: "from here on", latency: 0.1)
    }

    private func startCorrectionSession(in rig: CoordinatorRig) {
        let context = rig.interactionState.materializeContext(from: rig.focusProvider.snapshot.context!)
        _ = rig.interactionState.startSession(
            fullText: "receive", liveContext: context, latency: 0, kind: .correction(typoWord: "recieve")
        )
        rig.overlayController.showSuggestion("receive", geometry: CotabbyTestFixtures.overlayGeometry())
    }

    private func recordCachedSuggestion(
        _ fullText: String,
        after precedingText: String,
        for snapshot: FocusedInputSnapshot,
        in rig: CoordinatorRig
    ) {
        let identityKey = FocusedInputContext(snapshot: snapshot, generation: 1).suggestionSessionIdentityKey
        rig.coordinator.suggestionAnchorCache.record(
            identityKey: identityKey, precedingText: precedingText, fullText: fullText
        )
    }
}
