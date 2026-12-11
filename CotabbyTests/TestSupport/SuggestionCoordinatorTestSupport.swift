import Combine
import Foundation
import XCTest
@testable import Cotabby

/// Shared, recording test doubles for `SuggestionCoordinator` suites.
///
/// Every coordinator suite builds on these so the protocol surface is mocked once. Each double
/// records what the coordinator asked of it, because most of the pipeline's contracts are about
/// *which* boundary was poked, not return values.
@MainActor
final class RigPermissionProvider: SuggestionPermissionProviding {
    var accessibilityGranted = true
    var screenRecordingGranted = true

    let accessibilitySubject = PassthroughSubject<Bool, Never>()
    let screenSubject = PassthroughSubject<Bool, Never>()

    var accessibilityGrantedPublisher: AnyPublisher<Bool, Never> {
        accessibilitySubject.eraseToAnyPublisher()
    }

    var screenRecordingGrantedPublisher: AnyPublisher<Bool, Never> {
        screenSubject.eraseToAnyPublisher()
    }
}

@MainActor
final class RigLowPowerModeProvider: SuggestionLowPowerModeProviding {
    private(set) var isLowPowerModeEnabled: Bool

    private let subject = PassthroughSubject<Bool, Never>()

    init(isLowPowerModeEnabled: Bool = false) {
        self.isLowPowerModeEnabled = isLowPowerModeEnabled
    }

    var lowPowerModeChanges: AnyPublisher<Bool, Never> {
        subject.eraseToAnyPublisher()
    }

    /// Updates current state before publishing its matching transition.
    func setLowPowerModeEnabled(_ enabled: Bool) {
        guard isLowPowerModeEnabled != enabled else {
            return
        }

        isLowPowerModeEnabled = enabled
        subject.send(enabled)
    }
}

@MainActor
final class RigFocusProvider: SuggestionFocusProviding {
    /// Tests can simulate a recent poll followed by a focus change discovered only on refresh.
    var millisecondsSinceLastCapture: Int?
    var onRefresh: (() -> Void)?
    var snapshot: FocusSnapshot
    private(set) var refreshCount = 0
    private(set) var transientCaretCacheInvalidations = 0

    let snapshotSubject = PassthroughSubject<FocusSnapshot, Never>()

    var snapshotPublisher: AnyPublisher<FocusSnapshot, Never> {
        snapshotSubject.eraseToAnyPublisher()
    }

    init(snapshot: FocusSnapshot) {
        self.snapshot = snapshot
    }

    func refreshNow() {
        refreshCount += 1
        onRefresh?()
    }

    func invalidateTransientCaretCaches() {
        transientCaretCacheInvalidations += 1
    }
}

@MainActor
final class RigInputMonitor: SuggestionInputMonitoring {
    var onEvent: ((CapturedInputEvent) -> Bool)?
    var onSuppressedSyntheticInput: (() -> Void)?
    var shouldConsumeAcceptKeyProvider: @MainActor @Sendable () -> Bool = { false }
    private(set) var acceptInterceptionRequests: [Bool] = []

    func setAcceptInterceptionActive(_ active: Bool) {
        acceptInterceptionRequests.append(active)
    }
}

/// Records what the model-status mark was asked to show, in order (`nil` is a hide).
@MainActor
final class RigStatusIndicator: SuggestionStatusIndicating {
    private(set) var events: [GenerationStatus?] = []

    func show(_ status: GenerationStatus, in context: FocusedInputSnapshot) {
        events.append(status)
    }

    func hide() {
        events.append(nil)
    }
}

@MainActor
final class RigOverlayController: SuggestionOverlayControlling {
    var state: OverlayState
    var onStateChange: ((OverlayState) -> Void)?
    private(set) var shownTexts: [String] = []
    private(set) var hideReasons: [String] = []
    /// Records slide attempts (and declines them, like the protocol default) so tests can assert
    /// which accept paths even try to slide versus re-anchor through a present.
    private(set) var advanceInlineCalls: [(remaining: String, inserted: String)] = []
    /// When true, `showSuggestion` behaves like the real controller waiting on a pixel caret read
    /// or a lagging host caret: it records the text as held and leaves `state` on the previous
    /// presentation. `landHeldPresentation()` then applies it, as the capture callback would.
    var defersPresentations = false
    /// One value, so a held text can never be reported without the geometry it would land with.
    private var heldPresentation: (text: String, geometry: SuggestionOverlayGeometry)?

    var heldPresentationText: String? { heldPresentation?.text }

    init(state: OverlayState = .hidden(reason: "initial")) {
        self.state = state
    }

    func advanceInline(to remainingText: String, insertedText: String) -> Bool {
        advanceInlineCalls.append((remainingText, insertedText))
        return false
    }

    func showSuggestion(_ text: String, geometry: SuggestionOverlayGeometry) {
        shownTexts.append(text)
        if defersPresentations {
            heldPresentation = (text, geometry)
            return
        }
        heldPresentation = nil
        state = .visible(text: text, geometry: geometry, mode: .inline)
        onStateChange?(state)
    }

    /// Applies the held presentation, the way the real controller's capture callback re-runs it.
    func landHeldPresentation() {
        guard let held = heldPresentation else { return }
        heldPresentation = nil
        state = .visible(text: held.text, geometry: held.geometry, mode: .inline)
        onStateChange?(state)
    }

    func hide(reason: String) {
        hideReasons.append(reason)
        heldPresentation = nil
        state = .hidden(reason: reason)
        onStateChange?(state)
    }
}

@MainActor
final class RigInserter: SuggestionInserting {
    var lastErrorMessage: String?
    var insertedChunks: [String] = []
    var shouldInsert = true
    var onCancelComposition: (() -> Bool)?
    var onCommitCandidate: (() -> Bool)?
    func commitInputMethodCandidate() -> Bool { onCommitCandidate?() ?? false }
    var supportsPaste = true
    func supportsCompositionPaste(in processIdentifier: Int32) -> Bool { supportsPaste }

    func cancelInputMethodComposition() -> Bool { onCancelComposition?() ?? false }

    var pinyinTextSelection: PinyinTextSelection?
    func preparePinyinSelection(_ spelling: String, in field: FocusedInputSnapshot) -> PinyinTextSelection? {
        pinyinTextSelection?.spelling == spelling ? pinyinTextSelection : nil
    }
    func pasteOnly(_ text: String, into processIdentifier: Int32, while valid: () -> Bool) -> Bool { valid() && insert(text) }

    func insert(_ suggestion: String) -> Bool {
        insertedChunks.append(suggestion)
        return shouldInsert
    }
}

@MainActor
final class RigSuggestionEngine: SuggestionGenerating {
    /// Provides the result for each generation. The default echoes a fixed continuation with the
    /// request's own generation, which is what a fresh (non-stale) engine reply looks like.
    var resultProvider: (SuggestionRequest) async throws -> SuggestionResult = { request in
        SuggestionResult(generation: request.generation, rawText: " world", text: " world", latency: 0.01)
    }
    /// Cumulative synthetic engine snapshots exercise real coordinator streaming and acceptance.
    var partialTexts: [String] = []
    /// When set, the partials after the first wait for it, as a decode still running would.
    var partialGate: AsyncGate?
    private(set) var requests: [SuggestionRequest] = []
    private(set) var resetCount = 0
    private(set) var prewarmedRequests: [SuggestionRequest] = []

    func generateSuggestion(for request: SuggestionRequest) async throws -> SuggestionResult {
        requests.append(request)
        return try await resultProvider(request)
    }

    func generateSuggestion(
        for request: SuggestionRequest, onPartial: (@MainActor (SuggestionResult) -> Void)?
    ) async throws -> SuggestionResult {
        for (index, text) in partialTexts.enumerated() {
            if index > 0, let partialGate { await partialGate.wait() }
            onPartial?(SuggestionResult(generation: request.generation, rawText: text, text: text, latency: 0.01))
            await Task.yield()
        }
        return try await generateSuggestion(for: request)
    }

    func resetCachedGenerationContext() async {
        resetCount += 1
    }

    func prewarm(for request: SuggestionRequest) async {
        prewarmedRequests.append(request)
    }

    /// Answers refills; nil (the default) behaves like an engine that cannot continue.
    var continuationProvider: ((SuggestionContinuation, Int) async -> SuggestionResult?)?
    private(set) var continuations: [SuggestionContinuation] = []

    func continueSuggestion(_ continuation: SuggestionContinuation, maxTokens: Int) async -> SuggestionResult? {
        continuations.append(continuation)
        return await continuationProvider?(continuation, maxTokens)
    }

    var pinyinOutput: PinyinSuggestionOutput?

    func pinyinSuggestion(for request: SuggestionRequest, keys: String, scheme: PinyinScheme) async throws
        -> PinyinSuggestionOutput? {
        pinyinOutput
    }
}

@MainActor
final class RigSettingsProvider: SuggestionSettingsProviding {
    var snapshot: SuggestionSettingsSnapshot

    let snapshotSubject = PassthroughSubject<SuggestionSettingsSnapshot, Never>()

    var snapshotPublisher: AnyPublisher<SuggestionSettingsSnapshot, Never> {
        snapshotSubject.eraseToAnyPublisher()
    }

    init(snapshot: SuggestionSettingsSnapshot) {
        self.snapshot = snapshot
    }
}

@MainActor
final class RigVisualContextCoordinator: VisualContextCoordinating {
    var status: VisualContextStatus = .idle
    var latestExcerpt: String?
    var onStateChange: ((VisualContextStatus, String?) -> Void)?
    var onInjectedContextReady: ((FocusedInputIdentity) -> Void)?
    var refreshContextProvider: (() -> FocusedInputSnapshot?)?
    private(set) var startedSessions: [FocusedInputSnapshot] = []
    private(set) var cancelCount = 0
    var excerptValue: String?

    func startSessionIfNeeded(for snapshotContext: FocusedInputSnapshot, configuration: VisualContextConfiguration) {
        startedSessions.append(snapshotContext)
    }

    func cancel() {
        cancelCount += 1
    }

    func excerpt(for context: FocusedInputContext) -> String? {
        excerptValue
    }
}

/// One fully-stubbed coordinator plus handles to every double, so a test can both drive the
/// pipeline and assert which boundaries it touched.
@MainActor
struct CoordinatorRig {
    let coordinator: SuggestionCoordinator
    let permissionProvider: RigPermissionProvider
    let lowPowerModeProvider: RigLowPowerModeProvider
    let focusProvider: RigFocusProvider
    let inputMonitor: RigInputMonitor
    let overlayController: RigOverlayController
    let inserter: RigInserter
    let engine: RigSuggestionEngine
    let settingsProvider: RigSettingsProvider
    let visualContext: RigVisualContextCoordinator
    let interactionState: SuggestionInteractionState
    let statusIndicator: RigStatusIndicator

    /// Replaces the focused field without publishing a focus event, mimicking a host that has
    /// updated AX before Cotabby's poll or publisher notices.
    func setFocusedInput(_ raw: FocusedInputSnapshot, capability: FocusCapability = .supported) {
        focusProvider.snapshot = CotabbyTestFixtures.focusSnapshot(for: raw, capability: capability)
    }

    /// Replaces the focused field and emits it on the focus publisher, the path a real focus
    /// change or polled text change takes into the coordinator.
    func publishFocusedInput(_ raw: FocusedInputSnapshot, capability: FocusCapability = .supported) {
        setFocusedInput(raw, capability: capability)
        focusProvider.snapshotSubject.send(focusProvider.snapshot)
    }
}

@MainActor
func makeCoordinatorRig(
    snapshot: FocusedInputSnapshot = CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Hello"),
    capability: FocusCapability = .supported,
    overlayState: OverlayState = .hidden(reason: "initial"),
    lowPowerModeEnabled: Bool = false,
    settingsSnapshot: SuggestionSettingsSnapshot = CotabbyTestFixtures.settingsSnapshot(debounceMilliseconds: 1),
    generationEngine: (any SuggestionGenerating)? = nil,
    configuration: SuggestionConfiguration = .standard,
    completionLog: (any SuggestionCompletionLogging)? = nil
) -> CoordinatorRig {
    let focusSnapshot = CotabbyTestFixtures.focusSnapshot(for: snapshot, capability: capability)
    let permissionProvider = RigPermissionProvider()
    let lowPowerModeProvider = RigLowPowerModeProvider(isLowPowerModeEnabled: lowPowerModeEnabled)
    let focusProvider = RigFocusProvider(snapshot: focusSnapshot)
    let inputMonitor = RigInputMonitor()
    let overlayController = RigOverlayController(state: overlayState)
    let inserter = RigInserter()
    let engine = RigSuggestionEngine()
    let settingsProvider = RigSettingsProvider(snapshot: settingsSnapshot)
    let visualContext = RigVisualContextCoordinator()
    let interactionState = SuggestionInteractionState()
    let statusIndicator = RigStatusIndicator()
    let coordinator = SuggestionCoordinator(
        permissionManager: permissionProvider,
        lowPowerModeProvider: lowPowerModeProvider,
        focusModel: focusProvider,
        inputMonitor: inputMonitor,
        overlayController: overlayController,
        suggestionInserter: inserter,
        suggestionEngine: generationEngine ?? engine,
        suggestionSettings: settingsProvider,
        visualContextCoordinator: visualContext,
        interactionState: interactionState,
        workController: SuggestionWorkController(),
        configuration: configuration,
        // Pinned to English: the replays assert English corrections, which must not follow the
        // locale of the machine running the tests.
        spellChecker: CurrentWordSpellChecker(language: "en"),
        wordLists: WordListStore(preloadLanguage: nil),
        qualityMetricsStore: SuggestionQualityMetricsStore(userDefaults: IsolatedUserDefaults.make()),
        statusIndicator: statusIndicator,
        completionLog: completionLog,
        userDefaults: IsolatedUserDefaults.make()
    )
    let rig = CoordinatorRig(
        coordinator: coordinator,
        permissionProvider: permissionProvider,
        lowPowerModeProvider: lowPowerModeProvider,
        focusProvider: focusProvider,
        inputMonitor: inputMonitor,
        overlayController: overlayController,
        inserter: inserter,
        engine: engine,
        settingsProvider: settingsProvider,
        visualContext: visualContext,
        interactionState: interactionState,
        statusIndicator: statusIndicator
    )
    // Each test must still stop its coordinator (see `SuggestionCoordinatorRigTestCase`): a retained
    // rig's tasks and subscriptions would otherwise outlive the test.
    return TestLifetime.retain(rig)
}

/// Polls a main-actor condition until it holds or the timeout elapses, yielding to the run loop
/// between checks. The coordinator pipeline hops through Tasks and a debounce timer, so tests
/// await observable state instead of sleeping fixed amounts.
@MainActor
func waitUntil(
    timeout: TimeInterval = 5,
    _ message: @autoclosure () -> String = "Condition not met before timeout",
    file: StaticString = #filePath,
    line: UInt = #line,
    condition: @MainActor () -> Bool
) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else {
            XCTFail(message(), file: file, line: line)
            return
        }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}

/// Holds an async caller until `open()`, so a test can look at the state partials left behind before
/// the final result lands.
@MainActor
final class AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}
