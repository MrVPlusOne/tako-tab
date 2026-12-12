import Combine
import Foundation
import XCTest
@testable import Cotabby

/// English typed through a Chinese input method (WeChat, Sogou, Apple Pinyin): the letters compose as
/// marked text, and Return commits them as English and closes the candidate list instead of choosing a
/// Chinese candidate. That Return belongs to the input method, not to the suggestion: afterwards the
/// suggestion goes on (or a new one comes) as after any typed word (Dec 5: no suggestion came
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
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .returnKey, keyCode: 36))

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
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .returnKey, keyCode: 36))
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
        await waitUntil { rig.overlayController.shownTexts.last == "see " }

        compose("s", after: "Let me ", in: rig)
        await waitUntil { rig.engine.continuations.count == 1 }
        refill.open()
        await waitUntil { rig.interactionState.activeSession?.fullText == "see you soon" }
        XCTAssertFalse(rig.overlayController.state.isVisible, "nothing is drawn over the composition")
        XCTAssertFalse(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
    }

    /// Replays a host that publishes a formatted spelling without an AX marked range. The real
    /// monitor checks both the consuming tap and its preflight before delivering an accept.
    func testPinyinCardOwnsTabAndPastesOnlyAfterEscapeRestoresTheField() async {
        let (rig, panel) = makePinyinRig()
        typeWithoutMarking("haha", after: "请", in: rig)
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请ha'ha"))
        await waitUntil { panel.text == "哈哈。还有呢" }
        rig.overlayController.hide(reason: "ordinary ghost hidden during composition")
        XCTAssertTrue(rig.inputMonitor.shouldConsumeAcceptKeyProvider())
        XCTAssertEqual(rig.inputMonitor.acceptInterceptionRequests.last, true)
        var cancelled = false
        rig.inserter.onCancelComposition = {
            cancelled = true
            return true
        }
        XCTAssertEqual(rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48)), true)
        XCTAssertTrue(cancelled)
        XCTAssertNil(panel.text)
        XCTAssertFalse(rig.inputMonitor.shouldConsumeAcceptKeyProvider())
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请"))
        await waitUntil { rig.inserter.insertedChunks == ["哈哈。"] }
        XCTAssertNil(rig.interactionState.activeSession, "A sent paste has not been observed in the host.")
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请哈哈。"))
        await waitUntil { rig.interactionState.activeSession?.remainingText == "还有呢" }
        XCTAssertEqual(rig.overlayController.shownTexts.last, "还有呢")
    }

    /// Literal AX letters need the candidate dialog. If Escape commits a candidate or the focus
    /// moves to another field with the same original text, no paste may follow.
    func testPinyinLiteralEchoAndFocusSwitchDuringEscape() async {
        let (rig, panel) = makePinyinRig()
        typeWithoutMarking("ha", after: "请", in: rig)
        await rig.coordinator.pinyinState.search?.value
        XCTAssertNil(panel.text)
        rig.coordinator.pinyinCandidateWindowVisible = { true }
        typeWithoutMarking("h", after: "请ha", in: rig)
        await waitUntil { panel.text != nil }
        rig.inserter.onCancelComposition = { true }
        XCTAssertEqual(rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48)), true)
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(elementIdentifier: "another", precedingText: "请"))
        XCTAssertFalse(rig.coordinator.pinyinState.isAccepting)
        await Task.yield()
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
    }

    func testPinyinEchoThatEscapeDidNotClearIsNeverPastedOver() async {
        let (rig, panel) = makePinyinRig()
        rig.coordinator.pinyinCandidateWindowVisible = { true }
        typeWithoutMarking("ha", after: "请", in: rig)
        await waitUntil { panel.text != nil }
        rig.inserter.onCancelComposition = { true }
        XCTAssertEqual(rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48)), true)
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请哈"))
        await waitUntil { !rig.coordinator.pinyinState.isAccepting }
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
    }

    func testDispatchedPasteThatDidNotLandDoesNotPublishATailOrRetry() async {
        let (rig, panel) = makePinyinRig()
        rig.coordinator.pinyinCandidateWindowVisible = { true }
        typeWithoutMarking("haha", after: "请", in: rig)
        await waitUntil { panel.text != nil }
        rig.inserter.onCancelComposition = { true }
        _ = rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48))
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请"))
        await waitUntil { !rig.coordinator.pinyinState.isAccepting }
        XCTAssertEqual(rig.inserter.insertedChunks, ["哈哈。"])
        XCTAssertFalse(rig.overlayController.shownTexts.contains("还有呢"))
    }

    func testMissingPasteCommandLeavesTheCompositionAndTabWithTheHost() async {
        let (rig, panel) = makePinyinRig()
        rig.inserter.supportsPaste = false
        rig.inserter.onCancelComposition = { XCTFail("Escape would discard the input method’s keys"); return false }
        typeWithoutMarking("haha", after: "请", in: rig)
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请ha'ha"))
        await rig.coordinator.pinyinState.search?.value
        XCTAssertNil(panel.text)
        XCTAssertFalse(rig.inputMonitor.shouldConsumeAcceptKeyProvider())
        XCTAssertEqual(rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48)), false)
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
    }

    func testPasteCommandLostAfterShowingTheCardLeavesTabUntouched() async {
        let (rig, panel) = makePinyinRig()
        rig.coordinator.pinyinCandidateWindowVisible = { true }
        typeWithoutMarking("haha", after: "请", in: rig)
        await waitUntil { panel.text != nil }
        rig.inserter.supportsPaste = false
        rig.inserter.onCancelComposition = { XCTFail("Must recheck the Paste command before Escape"); return false }
        XCTAssertEqual(rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48)), false)
        XCTAssertNil(panel.text)
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
    }

    func testInlineHostPredictionAfterTheCaretIsNeverAPinyinOffer() async {
        let (rig, panel) = makePinyinRig()
        typeWithoutMarking("haha", after: "请", in: rig)
        let prefix = "请haha"
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: prefix,
            hostMarkedTextRange: NSRange(location: prefix.utf16.count, length: 3)))
        await rig.coordinator.pinyinState.search?.value
        XCTAssertNil(panel.text)
        XCTAssertEqual(rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48)), false)
    }

    func testCandidateNavigationWithdrawsPinyinUntilTheCurrentCompositionEnds() async {
        let (rig, panel) = makePinyinRig()
        rig.coordinator.pinyinCandidateWindowVisible = { true }
        typeWithoutMarking("ha", after: "请", in: rig)
        await waitUntil { panel.text != nil }
        _ = rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .navigation, keyCode: 123))
        typeWithoutMarking("h", after: "请ha", in: rig)
        await rig.coordinator.pinyinState.search?.value
        XCTAssertNil(panel.text)
        XCTAssertEqual(rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48)), false)
    }

    /// Chrome can report a perfectly ordinary caret throughout composition. Its own candidate
    /// must commit and the IME dialog must close before a punctuation-only suffix can be pasted.
    func testWebAcceptCommitsTheCandidateBeforeAppendingOnlyTheMissingSuffix() async {
        let (rig, panel) = makePinyinRig(web: true)
        var dialog = true
        rig.coordinator.pinyinCandidateWindowVisible = { dialog }
        rig.inserter.pinyinTextSelection = PinyinTextSelection(spelling: "ha'ha", select: {
            XCTFail("Must not select the active preedit"); return false
        }, isSelected: { false })
        rig.inserter.onCommitCandidate = {
            rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请哈哈", isWebContentField: true))
            return true
        }
        await showWebOffer(rig, panel)
        XCTAssertEqual(rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48)), true)
        await Task.yield()
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
        dialog = false
        await waitUntil { rig.inserter.insertedChunks == ["。"] }
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请哈哈。", isWebContentField: true))
        await waitUntil { rig.interactionState.activeSession?.remainingText == "还有呢" }
    }

    func testWebAcceptDoesNotPasteWhileTheIMEStillOwnsItsCandidate() async {
        let (rig, panel) = makePinyinRig(web: true)
        rig.coordinator.pinyinCandidateWindowVisible = { true }
        rig.inserter.pinyinTextSelection = PinyinTextSelection(spelling: "ha'ha", select: { false }, isSelected: { false })
        rig.inserter.onCommitCandidate = {
            // The field already looks committed; only the live dialog gives the stale composition away.
            rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请哈哈", isWebContentField: true))
            return true
        }
        await showWebOffer(rig, panel)
        XCTAssertEqual(rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48)), true)
        await waitUntil { !rig.coordinator.pinyinState.isAccepting }
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
        XCTAssertNil(rig.interactionState.activeSession)
    }

    func testWebReplacementRechecksTheCommittedHomophoneBeforePaste() async {
        let (rig, panel) = makePinyinRig(web: true)
        var dialog = true
        var reads = 0
        rig.coordinator.pinyinCandidateWindowVisible = { dialog }
        rig.inserter.pinyinTextSelection = PinyinTextSelection(spelling: "ha'ha", select: { false }, isSelected: { false })
        rig.inserter.onCommitCandidate = {
            dialog = false
            rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请蛤蛤", isWebContentField: true))
            rig.inserter.pinyinTextSelection = PinyinTextSelection(spelling: "蛤蛤", select: {
                rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(
                    precedingText: "请", selection: NSRange(location: 1, length: 2), isWebContentField: true
                ), capability: .blocked(FocusCapability.selectedTextReason))
                return true
            }, isSelected: {
                reads += 1
                return reads == 1
            })
            return true
        }
        await showWebOffer(rig, panel)
        XCTAssertEqual(rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48)), true)
        await waitUntil { !rig.coordinator.pinyinState.isAccepting }
        XCTAssertGreaterThanOrEqual(reads, 2)
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
    }

    func testWebFieldWithoutASelectableSpellingKeepsTabAndNeverReceivesEscape() async {
        let (rig, panel) = makePinyinRig(web: true)
        rig.coordinator.pinyinCandidateWindowVisible = { true }
        for key in "haha" {
            _ = rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: String(key)))
        }
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请ha'ha", isWebContentField: true))
        await rig.coordinator.pinyinState.search?.value
        XCTAssertNil(panel.text)
        XCTAssertEqual(rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48)), false)
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
    }

    func testFinishedWebSearchWaitsForTheLastKeysToReachAccessibility() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CompletionLogStore(directory: directory)
        let defaults = IsolatedUserDefaults.make()
        defaults.set(true, forKey: CotabbyDebugOptions.recordingDefaultsKey)
        let log = CompletionLogRecorder(store: store, focusPublisher: Empty().eraseToAnyPublisher(), defaults: defaults)
        let (rig, panel) = makePinyinRig(web: true, log: log)
        rig.coordinator.pinyinCandidateWindowVisible = { true }
        rig.inserter.pinyinTextSelection = PinyinTextSelection(spelling: "ha'ha", select: { false }, isSelected: { false })
        for key in "haha" {
            _ = rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: String(key)))
        }
        // The engine has all four keys while the last AX poll only saw three. Even after the
        // short dialog observation window, the later editor publication should reveal this result.
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请ha'h", isWebContentField: true))
        await rig.coordinator.pinyinState.search?.value
        XCTAssertNil(panel.text)
        let waiting = try XCTUnwrap(store.records.first { $0.pinyin?.keys == "haha" })
        XCTAssertNil(waiting.output.shown)
        XCTAssertFalse(rig.inputMonitor.shouldConsumeAcceptKeyProvider())

        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请ha'ha", isWebContentField: true))
        await waitUntil { panel.text == "哈哈。还有呢" }
        let records = store.records.filter { $0.pinyin?.keys == "haha" }
        XCTAssertEqual(records.map(\.id), [waiting.id])
        XCTAssertEqual(records.first?.pinyin?.nextTab, "哈哈。")
        XCTAssertEqual(records.first?.output.shown, panel.text)
        XCTAssertNil(records.first?.output.hiddenReason)
        XCTAssertTrue(rig.inputMonitor.shouldConsumeAcceptKeyProvider())
        await store.flush()
    }

    func testWebCandidateWindowCanOpenAfterTheSpellingWithoutAnotherEditorUpdate() async {
        let (rig, panel) = makePinyinRig(web: true)
        var dialog = false
        rig.coordinator.pinyinCandidateWindowVisible = { dialog }
        rig.inserter.pinyinTextSelection = PinyinTextSelection(spelling: "haha", select: { false }, isSelected: { false })
        for key in "haha" {
            _ = rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: String(key)))
        }
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请haha", isWebContentField: true))
        await waitUntil { rig.coordinator.pinyinState.pending != nil }
        XCTAssertNil(panel.text)
        dialog = true
        await waitUntil { panel.text != nil }
    }

    func testEarlierWebResultCannotAppearAfterCompositionEnds() async {
        let (rig, panel) = makePinyinRig(web: true)
        rig.coordinator.pinyinCandidateWindowVisible = { true }
        rig.inserter.pinyinTextSelection = PinyinTextSelection(spelling: "ha'ha", select: { false }, isSelected: { false })
        for key in "haha" {
            _ = rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: String(key)))
        }
        await waitUntil { rig.coordinator.pinyinState.pending != nil }
        XCTAssertEqual(rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48)), false)
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请ha'ha", isWebContentField: true))
        XCTAssertNil(rig.coordinator.pinyinState.pending)
        XCTAssertNil(panel.text)
        XCTAssertFalse(rig.inputMonitor.shouldConsumeAcceptKeyProvider())
    }

    func testJoiningAnOpenWebCompositionCannotClaimItsLastThreeKeys() async {
        let (rig, panel) = makePinyinRig(web: true)
        rig.coordinator.pinyinCandidateWindowVisible = { true }
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请p", isWebContentField: true))
        rig.engine.pinyinOutput = .init(reading: .chinese, matched: "颞叶", text: "颞叶", logprob: -1, decodedTokens: 2)
        rig.inserter.pinyinTextSelection = .init(spelling: "n'xx", select: { false }, isSelected: { false })
        for letter in "nxx" {
            _ = rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: String(letter)))
        }
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请pn'xx", isWebContentField: true))
        await rig.coordinator.pinyinState.search?.value
        XCTAssertNil(rig.coordinator.pinyinState.request)
        XCTAssertNil(panel.text)
        XCTAssertFalse(rig.inputMonitor.shouldConsumeAcceptKeyProvider())
    }

    func testLateWebSeparatorRetractsACardThatMatchedOnlyAnUnformattedSuffix() async {
        let (rig, panel) = makePinyinRig(web: true)
        var dialog = false
        rig.coordinator.pinyinCandidateWindowVisible = { dialog }
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请p", isWebContentField: true))
        rig.engine.pinyinOutput = .init(reading: .chinese, matched: "颞叶", text: "颞叶", logprob: -1, decodedTokens: 2)
        rig.inserter.pinyinTextSelection = .init(spelling: "nxx", select: { false }, isSelected: { false })
        for letter in "nxx" {
            _ = rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: String(letter)))
        }
        dialog = true
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请pnxx", isWebContentField: true))
        await waitUntil { panel.text == "颞叶" }
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请pn'xx", isWebContentField: true))
        XCTAssertNil(panel.text)
        XCTAssertFalse(rig.inputMonitor.shouldConsumeAcceptKeyProvider())
    }

    func testEditingTheRemainingPreeditAfterCaptureUsesTheOriginalPromptAndAllKeys() async {
        let (rig, panel) = screenshotWebRig()
        rig.engine.pinyinOutput = .init(reading: .chinese, matched: "拼音", text: "拼音", logprob: -1, decodedTokens: 2)
        rig.inserter.pinyinTextSelection = .init(spelling: "pn'yn", select: { false }, isSelected: { false })
        for letter in "pnyn" {
            _ = rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: String(letter)))
        }
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请pn'yn", isWebContentField: true))
        await waitUntil { panel.text == "拼音" }
        interruptWithScreenshot(rig)
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请p", isWebContentField: true, focusChangeSequence: 7))
        XCTAssertEqual(rig.coordinator.pinyinState.composition.keys, "p")
        XCTAssertNil(panel.text)
        rig.engine.pinyinOutput = .init(reading: .chinese, matched: "拼写", text: "拼写", logprob: -1, decodedTokens: 2)
        rig.inserter.pinyinTextSelection = .init(spelling: "pn'xx", select: { false }, isSelected: { false })
        for letter in "nxx" {
            _ = rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: String(letter)))
        }
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请pn'xx", isWebContentField: true, focusChangeSequence: 7))
        await waitUntil { panel.text == "拼写" }
        XCTAssertEqual(rig.coordinator.pinyinState.request?.context.precedingText, "请")
        XCTAssertEqual(rig.coordinator.pinyinState.offer?.keys, "pnxx")
    }

    private func showWebOffer(_ rig: CoordinatorRig, _ panel: RecordingPinyinPanel) async {
        rig.inserter.onCancelComposition = { XCTFail("Escape would reach the page"); return false }
        for key in "haha" {
            _ = rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: String(key)))
        }
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请ha'ha", isWebContentField: true))
        await waitUntil { panel.text != nil }
    }

    func testScreenshotShortcutKeepsTheVisiblePinyinOfferAndItsSpelling() async {
        let (rig, panel) = makePinyinRig()
        rig.coordinator.pinyinCandidateWindowVisible = { true }
        typeWithoutMarking("haha", after: "请", in: rig)
        await waitUntil { panel.text != nil }
        let shown = panel.text
        _ = rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(
            kind: .other, keyCode: 21, characters: "4", flags: [.maskCommand, .maskShift]
        ))
        XCTAssertEqual(panel.text, shown)
        XCTAssertEqual(rig.coordinator.pinyinState.composition.keys, "haha")
        XCTAssertTrue(rig.inputMonitor.shouldConsumeAcceptKeyProvider())
        XCTAssertTrue(rig.coordinator.inputMethodComposition.isComposing)
    }

    func testVisiblePinyinCardAndConfirmedFirstTabReachRecentCompletions() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CompletionLogStore(directory: directory)
        let defaults = IsolatedUserDefaults.make()
        defaults.set(true, forKey: CotabbyDebugOptions.recordingDefaultsKey)
        let log = CompletionLogRecorder(store: store, focusPublisher: Empty().eraseToAnyPublisher(), defaults: defaults)
        let (rig, panel) = makePinyinRig(log: log)
        rig.coordinator.pinyinCandidateWindowVisible = { true }
        typeWithoutMarking("haha", after: "请", in: rig)
        await waitUntil { panel.text != nil }
        let offered = try XCTUnwrap(store.records.first { $0.pinyin?.keys == "haha" })
        XCTAssertEqual(offered.pinyin?.reading, .chinese)
        XCTAssertEqual(offered.output.shown, panel.text)
        XCTAssertEqual(offered.pinyin?.nextTab, "哈哈。")
        rig.inserter.onCancelComposition = {
            rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请"))
            return true
        }
        XCTAssertEqual(rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48)), true)
        await waitUntil { !rig.inserter.insertedChunks.isEmpty }
        XCTAssertEqual(store.record(withID: offered.id)?.outcome.acceptedText, "")
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请哈哈。"))
        await waitUntil { store.record(withID: offered.id)?.outcome.acceptedText == "哈哈。" }
        await store.flush()
    }

    func testScreenshotRegionDragAndToolbarKeysLeaveThePinyinCardVisible() async {
        let (rig, panel) = makePinyinRig()
        rig.coordinator.pinyinCandidateWindowVisible = { true }
        typeWithoutMarking("haha", after: "请", in: rig)
        await waitUntil { panel.text != nil }
        let shown = panel.text
        _ = rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .other, keyCode: 21, flags: [.maskCommand, .maskShift]))
        rig.coordinator.notePointerDown()
        XCTAssertEqual(panel.text, shown)
        rig.coordinator.pinyinScreenshotWindows = { SystemScreenshotWindows(visible: [1], selection: [1]) }
        for kind in [CapturedInputEvent.Kind.returnKey, .dismissal, .acceptance] {
            XCTAssertEqual(rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: kind)), false)
            XCTAssertEqual(panel.text, shown)
        }
        rig.coordinator.pinyinScreenshotWindows = { SystemScreenshotWindows() }
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请另"))
        XCTAssertNil(panel.text, "A genuine caret change after a click must still withdraw the card.")
    }

    /// Reproduce the observed order: the rectangle closes, a smaller Screenshot window
    /// takes focus, then the original web editor returns under a new AX focus sequence.
    private func interruptWithScreenshot(_ rig: CoordinatorRig) {
        rig.coordinator.pinyinScreenshotWindows = { SystemScreenshotWindows(visible: [1, 2], selection: [1]) }
        rig.coordinator.notePointerDown()
        rig.coordinator.pinyinScreenshotWindows = { SystemScreenshotWindows(visible: [2]) }
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(
            bundleIdentifier: SystemScreenshotWindows.bundleID, processIdentifier: 45,
            elementIdentifier: "capture-control", precedingText: "", focusChangeSequence: 4
        ))
        rig.coordinator.pinyinScreenshotWindows = { SystemScreenshotWindows(visible: [2], frontmostBundle: "com.example.TestApp") }
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(
            bundleIdentifier: "com.example.RemoteView", processIdentifier: 46, elementIdentifier: "remote-control",
            precedingText: "", focusChangeSequence: 5
        ))
        XCTAssertFalse(rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48)) ?? true)
        let transient = FocusSnapshot(applicationName: "TestApp", bundleIdentifier: "com.example.TestApp",
                                      capability: .unsupported("No focused editor"), context: nil)
        rig.focusProvider.snapshot = transient
        rig.coordinator.handleFocusSnapshotChange(transient)
        rig.coordinator.pinyinScreenshotWindows = { SystemScreenshotWindows() }
        rig.coordinator.handleFocusSnapshotChange(transient)
    }

    private func screenshotWebRig() -> (CoordinatorRig, RecordingPinyinPanel) {
        let (rig, panel) = makePinyinRig(web: true)
        rig.coordinator.pinyinCandidateWindowVisible = { true }
        rig.inserter.pinyinTextSelection = PinyinTextSelection(spelling: "ha'ha", select: { false }, isSelected: { false })
        return (rig, panel)
    }

    func testCaptureAccessoryFocusAndNewEditorEpochKeepTheSameOffer() async {
        let (rig, panel) = screenshotWebRig()
        await showWebOffer(rig, panel)
        let offer = rig.coordinator.pinyinState.offer
        interruptWithScreenshot(rig)
        XCTAssertEqual(panel.text, "哈哈。还有呢")
        XCTAssertFalse(rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48)) ?? true)
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请ha'ha", isWebContentField: true, focusChangeSequence: 7))
        XCTAssertEqual(rig.coordinator.pinyinState.offer, offer)
        XCTAssertEqual(rig.coordinator.pinyinState.returnedEditor?.focusChangeSequence, 7)
        XCTAssertEqual(panel.text, "哈哈。还有呢")
    }

    func testScreenshotCancellingIMECanAcceptOnlyAtTheVerifiedOriginalBareCaret() async {
        let (rig, panel) = screenshotWebRig()
        await showWebOffer(rig, panel)
        interruptWithScreenshot(rig)
        rig.coordinator.pinyinCandidateWindowVisible = { false }
        let base = CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请", isWebContentField: true, focusChangeSequence: 8)
        rig.publishFocusedInput(base)
        XCTAssertEqual(panel.text, "哈哈。还有呢")
        XCTAssertTrue(rig.coordinator.pinyinState.restoredBareCaret)
        rig.inserter.onCommitCandidate = { XCTFail("The screenshot already ended the composition"); return false }
        XCTAssertEqual(rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48)), true)
        await waitUntil { rig.inserter.insertedChunks == ["哈哈。"] }
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请哈哈。", isWebContentField: true, focusChangeSequence: 8))
        await waitUntil { rig.interactionState.activeSession?.remainingText == "还有呢" }
    }

    func testScreenshotReturnNeverRebindsAnotherDocumentOrChangedText() async {
        for changed in [
            CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请ha'ha", isWebContentField: true, focusChangeSequence: 7,
                                                     focusedURLString: "https://example.test/other"),
            CotabbyTestFixtures.focusedInputSnapshot(elementIdentifier: "other", precedingText: "请ha'ha", isWebContentField: true, focusChangeSequence: 7),
            CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请另", isWebContentField: true, focusChangeSequence: 7)
        ] {
            let (rig, panel) = screenshotWebRig()
            await showWebOffer(rig, panel)
            interruptWithScreenshot(rig)
            rig.publishFocusedInput(changed)
            XCTAssertNil(panel.text)
            XCTAssertFalse(rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48)) ?? true)
            XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
        }
    }

    func testRestoredPasteRechecksTheNativeCandidateBeforeWriting() async {
        let (rig, panel) = screenshotWebRig()
        await showWebOffer(rig, panel)
        interruptWithScreenshot(rig)
        var dialog = false
        rig.coordinator.pinyinCandidateWindowVisible = { dialog }
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请", isWebContentField: true, focusChangeSequence: 7))
        XCTAssertEqual(rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48)), true)
        dialog = true
        await waitUntil { !rig.coordinator.pinyinState.isAccepting }
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
    }

    func testRestoredPasteDoesNotWriteIfThePickerReopensBeforeThePaste() async {
        let (rig, panel) = screenshotWebRig()
        await showWebOffer(rig, panel)
        interruptWithScreenshot(rig)
        rig.coordinator.pinyinCandidateWindowVisible = { false }
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请", isWebContentField: true, focusChangeSequence: 7))
        XCTAssertEqual(rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48)), true)
        rig.coordinator.pinyinScreenshotWindows = { SystemScreenshotWindows(visible: [9], selection: [9]) }
        await waitUntil { !rig.coordinator.pinyinState.isAccepting }
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
    }

    func testNewTypingAtTheRestoredCaretStartsANewSpelling() async {
        let (rig, panel) = screenshotWebRig()
        await showWebOffer(rig, panel)
        interruptWithScreenshot(rig)
        rig.coordinator.pinyinCandidateWindowVisible = { false }
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请", isWebContentField: true, focusChangeSequence: 7))
        _ = rig.inputMonitor.onEvent?(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: "n"))
        XCTAssertEqual(rig.coordinator.pinyinState.composition.keys, "n")
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
    }

    func testNotesTitleFollowsThePreeditWithoutStartingAnotherSearchSession() async {
        let (rig, panel) = makePinyinRig()
        func note(_ text: String, sequence: UInt64) -> FocusedInputSnapshot {
            CotabbyTestFixtures.focusedInputSnapshot(bundleIdentifier: "com.apple.Notes", precedingText: text,
                                                     focusChangeSequence: sequence, windowTitle: text)
        }
        rig.publishFocusedInput(note("请", sequence: 10))
        rig.coordinator.pinyinCandidateWindowVisible = { true }
        for (index, key) in "haha".enumerated() {
            _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: String(key)))
            let echo = ["h", "ha", "ha'h", "ha'ha"][index]
            rig.publishFocusedInput(note("请" + echo, sequence: UInt64(11 + index)))
        }
        await waitUntil { panel.text == "哈哈。还有呢" }
        XCTAssertEqual(rig.coordinator.pinyinState.frozenContext?.precedingText, "请")
        XCTAssertTrue(rig.coordinator.isHoldingForHostMarkedText)
    }

    private func makePinyinRig(web: Bool = false, log: CompletionLogRecorder? = nil) -> (CoordinatorRig, RecordingPinyinPanel) {
        var settings = CotabbyTestFixtures.settingsSnapshot()
        settings.pinyinSuggestions = .sogouShuangpin
        let snapshot = CotabbyTestFixtures.focusedInputSnapshot(precedingText: "请", isWebContentField: web)
        let rig = retained(makeCoordinatorRig(snapshot: snapshot, settingsSnapshot: settings, completionLog: log))
        rig.coordinator.composingInputSourceProvider = { true }
        rig.coordinator.pinyinInputSourceProvider = { true }
        let panel = RecordingPinyinPanel()
        rig.coordinator.pinyinOfferPresenter = panel
        rig.engine.pinyinOutput = PinyinSuggestionOutput(reading: .chinese, matched: "哈哈", text: "哈哈。还有呢",
                                                         logprob: -1, decodedTokens: 2)
        return (rig, panel)
    }

    private final class RecordingPinyinPanel: PinyinOfferPresenting {
        var text: String?
        func show(_ text: String, accepting chunk: String, above caretRect: CGRect) { self.text = text }
        func hide() { text = nil }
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
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .returnKey, keyCode: 36))
        rig.publishFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: committed))
    }
}
