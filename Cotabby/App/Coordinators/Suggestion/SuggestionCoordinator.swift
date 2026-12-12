import Combine
import Foundation

/// File overview:
/// Declares the shared state and dependency graph for Cotabby's inline-completion orchestrator.
/// The behavior lives in `SuggestionCoordinator+*.swift` files so maintainers can read the state
/// machine by concern instead of scrolling through one monolithic source file.
///
/// Swift does not offer a "type-private across multiple files" access level. Because this
/// coordinator is split across extension files, coordinator-owned mutable state uses module
/// visibility and is protected by convention: other types should observe these properties, not
/// mutate them.
@MainActor
final class SuggestionCoordinator: ObservableObject {
    /// Coordinator-owned state machine values. Tests inspect these directly, but no UI subscribes
    /// to them, so keeping them as plain properties avoids unrelated menu re-renders.
    var state: SuggestionPipelinePhase = .idle {
        // Only generation keeps a thinking mark up; any other phase change answers it (a ghost, a
        // keystroke, a disabled field). The "no suggestion" mark is shown once the phase settles and
        // stays until the phase moves again; re-entering the same phase leaves it alone.
        didSet { if state != oldValue, state != .generating { statusIndicator?.hide() } }
    }
    var overlayState: OverlayState = .hidden(reason: "Overlay idle.")
    var latestGenerationNumber: UInt64?
    /// True while the latest focus snapshot carried host-owned marked text (system inline
    /// prediction or IME composition); see `SuggestionCoordinator+HostMarkedText.swift`.
    var isHoldingForHostMarkedText = false
    @Published var visualContextStatus: VisualContextStatus = .idle
    @Published var latestVisualContextText: String?

    // Core collaborators. The coordinator depends on capability-shaped protocols here so its
    // orchestration logic stays separated from concrete service implementations.
    let permissionManager: any SuggestionPermissionProviding
    /// Provides the initial Low Power Mode state and subsequent transitions.
    let lowPowerModeProvider: any SuggestionLowPowerModeProviding
    let focusModel: any SuggestionFocusProviding
    let inputMonitor: any SuggestionInputMonitoring
    let overlayController: any SuggestionOverlayControlling
    let suggestionInserter: any SuggestionInserting
    let suggestionEngine: any SuggestionGenerating
    let suggestionSettings: any SuggestionSettingsProviding
    let visualContextCoordinator: any VisualContextCoordinating
    let interactionState: SuggestionInteractionState
    let workController: SuggestionWorkController
    let configuration: SuggestionConfiguration
    let userDefaults: UserDefaults
    let overlayPresenter: SuggestionOverlayPresenter
    /// The model-status mark beside the field; nil where nothing draws it.
    let statusIndicator: (any SuggestionStatusIndicating)?
    /// Requests by work ID, until `apply` settles their result (status mark, completion log).
    var settledRequests: [UInt64: SuggestionRequest] = [:]
    /// The completion log (`CompletionLogRecorder`); nil where nothing records.
    let completionLog: (any SuggestionCompletionLogging)?
    let logger: SuggestionDebugLogger
    /// Drives the typo gate before each prediction. Owned at app scope (constructed once in
    /// `CotabbyAppEnvironment`) so the underlying `NSSpellChecker` document tag persists across the
    /// coordinator's lifetime instead of churning per keystroke.
    let spellChecker: CurrentWordSpellChecker
    /// Always-on quality counters (shown / suppressed / accepted). The router counts generation
    /// outcomes; the coordinator owns the display-time and acceptance events only it can see.
    let qualityMetricsStore: SuggestionQualityMetricsStore
    /// Frequency-ranked word lists that finish a word the model left unfinished
    /// (`SuggestionCoordinator+WordCompletion`).
    let wordLists: WordListStore
    /// Chooses at most one word-list language, among those of the user's languages it has a list for,
    /// from the text around the word. Ambiguous contexts return nil, and no list is used.
    let spellingLanguageResolver: SpellingLanguageResolver

    /// Whether a composing input method (Chinese, Japanese, ...) is the selected input source; set by
    /// the app from `KeyboardInputSourceMonitor`. With it, `inputMethodComposition` tells the keys that
    /// end a composition from typed text in hosts that never report marked text.
    var composingInputSourceProvider: () -> Bool = { false }
    /// The loaded model's file name when it can take the fill-in-the-middle prompt (trained for it,
    /// with infill tokens), else nil; set by the app from `LlamaRuntimeManager`. Requests use the
    /// prompt for it unless the user switched it off for that model (`usesFillInTheMiddle`).
    var fillInTheMiddleModel: () -> String? = { nil }
    /// All presentations share one consuming key tap. Hiding one leaves Tab armed for the others.
    var ownsSuggestionAcceptKey: Bool {
        overlayState.isVisible || pinyinState.offer != nil || postExhaustionAcceptanceState.isArmed
    }

    func updateAcceptInterception() {
        inputMonitor.setAcceptInterceptionActive(ownsSuggestionAcceptKey)
    }

    var inputMethodComposition = InputMethodComposition()
    /// Whether a Chinese pinyin input method is the selected input source; set by the app from
    /// `KeyboardInputSourceMonitor`. Pinyin suggestions run only there.
    var pinyinInputSourceProvider: () -> Bool = { false }
    /// During an interactive screenshot the picker can receive a drag, Space, Escape or Return
    /// while the editor remains the frontmost app.
    var pinyinScreenshotWindows: () -> SystemScreenshotWindows = { SystemScreenshotWindows() }
    /// Some hosts echo the keys verbatim. The selected input method’s candidate window then
    /// distinguishes a composition from its pass-through English mode.
    var pinyinCandidateWindowVisible: () -> Bool? = { nil }
    /// The card a pinyin suggestion is shown in; set by the app (nil in tests that do not need it).
    var pinyinOfferPresenter: (any PinyinOfferPresenting)?
    /// Pinyin suggestions' own state (`SuggestionCoordinator+Pinyin`).
    var pinyinState = PinyinSuggestionState()

    // Mutable coordinator state from here down. The session and the debounce/generation tasks
    // live in `interactionState` and `workController`; what remains is grouped by concern:
    // request bookkeeping, streaming and typing lookahead, acceptance follow-up, and caches.
    var cancellables = Set<AnyCancellable>()
    var settingsSnapshot: SuggestionSettingsSnapshot
    /// Per-backend latency memory that sizes the next debounce; see `EngineLatencyTracker`.
    var engineLatency = EngineLatencyTracker()
    // Synchronous input/focus callbacks cannot directly `await`, so a reset is represented as a
    // barrier task that the next generation must cross before it can ask the runtime for output.
    var pendingCacheReset: Task<Void, Never>?
    /// Coalescing and monotonic-render state for engine partials. The coordinator owns scheduling
    /// and presentation; the value owns the stream's pure state transitions.
    var suggestionStreamingState = SuggestionStreamingState()

    /// Debug-only, text-free input-to-presentation timing; no separate persistent metrics store.
    var suggestionPresentationTiming = SuggestionPresentationTiming()

    /// Pure interaction policies live for the coordinator's lifetime; the only extra task owns a
    /// delayed stream presentation. Work IDs and cancellation protect it when typing resumes.
    var typingCadence = TypingCadence()
    var dismissalMemory = SuggestionDismissalMemory()
    var delayedStreamPresentation: Task<Void, Never>?

    /// One ordinary on-device request may survive matching keys before it becomes visible.
    /// The value owns text reconciliation; this timer bounds how long the model/AX may lag.
    var typingPrediction: TypingPredictionCandidate?
    var typingPredictionExpiry: Task<Void, Never>?

    /// Monotonic cancellation token for the "wait until the host publishes typed text to AX" loop.
    ///
    /// Keystrokes can arrive faster than Chromium publishes contenteditable updates. Without this
    /// token, every key starts its own delayed polling chain and those chains stack up, each doing
    /// synchronous `refreshNow()` calls on the main actor. `cancelHostPublishPoll()` bumps the
    /// token, which makes older chains no-op before they can perform another expensive AX read.
    var hostPublishPollGeneration: UInt64 = 0
    /// Suppresses single-poll `Supported → Blocked → Supported` flicker on the same focused element
    /// so the overlay does not tear down and rebuild on every transient AX redraw. See
    /// `FocusCapabilityFlickerGate` for the rationale and the reproduction (Apple Calendar event
    /// editor).
    var capabilityFlickerGate = FocusCapabilityFlickerGate()
    /// Correlation ID for the most recently built `SuggestionRequest`. Stamped onto every
    /// state-transition log line so all events tied to one suggestion (debounce → generating →
    /// ready → accepted/rejected) can be joined with a single `jq` filter on `request_id`.
    /// `nil` between sessions; replaced when `+Prediction` builds the next request.
    var latestRequestID: String?
    /// The text before the caret the request now in flight was built from. A base model's
    /// completion is exact text following it, so `GhostSpaceBoundary` reads the model's own word
    /// boundary against it (see `SuggestionResult.spacingIsExact`). Kept beside `latestRequestID`
    /// because both describe the in-flight request, and every reader is already guarded by the
    /// work-id check that makes "in flight" meaningful.
    var latestRequestPrecedingText: String?
    /// The decode of the text after the active suggestion's buffer (see `refillIfRunningLow`); one
    /// at a time, cancelled whenever the session is torn down or replaced.
    var refillTask: Task<Void, Never>?
    /// The writing samples requests in a field use (`historyExamples(for:)`).
    var historyPin: (fieldKey: UInt64, examples: [String])?
    /// Set when a full acceptance commits its final chunk; consumed by the next `apply`. Lets the
    /// coordinator drop a regeneration that only re-proposes the just-accepted tail before the host
    /// publishes the insert, the Chromium AX-publish race that otherwise loops accept/regenerate/
    /// accept on the last word. See `SuggestionSessionReconciler.isStaleAcceptanceEcho`.
    var lastAcceptedTail: AcceptedSuggestionTail?

    /// `ProcessInfo.systemUptime` of the most recent committed acceptance. Monotonic, so a clock
    /// change cannot stretch either window keyed on its age. The stability gate uses it to scope
    /// the backward-drift hold: only geometry read shortly after our own insert can be the
    /// stale-frame kind, so older backward corrections stay re-anchorable. The post-accept hold
    /// uses it to defer screen-context retirement while the user is still accepting.
    var lastAcceptanceAt: TimeInterval?

    /// The pending re-check of a screen-context change deferred by the post-accept hold. Replaced
    /// by each newer change and cancelled on stop, so at most one retirement is ever owed.
    var deferredScreenContextRetirement: Task<Void, Never>?
    /// The field whose screen context the coordinator last acted on. Later excerpts for the same
    /// field only feed the next request (see `handleInjectedContextReady`).
    var screenContextActedOnIdentity: FocusedInputIdentity?
    /// Screen text kept steady while the user types (see `ScreenTextPin`).
    var screenTextPin = ScreenTextPin()
    /// The live generation a dropped stale result last asked again for, so a field whose text
    /// keeps changing on its own cannot loop requests (see `apply`).
    var staleDropRetryGeneration: UInt64?
    var screenTextPauseTask: Task<Void, Never>?

    /// The post-accept hold (`SuggestionAvailabilityEvaluator.postAcceptHoldMilliseconds`). Fixed
    /// product policy; stored here only so tests can shorten it.
    var postAcceptHoldMilliseconds = SuggestionAvailabilityEvaluator.postAcceptHoldMilliseconds

    /// Bounded string-only memory of recent suggestions for instant re-show on rollback and
    /// re-entry (see `SuggestionAnchorCache`). `cotabbyAnchorReuseDisabled` is the kill switch.
    var suggestionAnchorCache = SuggestionAnchorCache()
    static let anchorReuseDisabledDefaultsKey = "cotabbyAnchorReuseDisabled"
    static let speculativePrefetchDisabledDefaultsKey = "cotabbySpeculativePrefetchDisabled"
    static let refillDisabledDefaultsKey = "cotabbyRefillDisabled"

    /// Text typed or inserted that the host may not have published yet (see `TextInTransit`): every
    /// freshness decision asks what the field will read, not only what it shows.
    var textInTransit = TextInTransit()
    /// Identifies the latest note in `textInTransit`; the wait for it to publish ends after the
    /// host-publish ceiling unless a later note moved the deadline.
    var textInTransitDeadline: UInt64 = 0
    /// Identifies the latest key's wait to show the rest of a suggestion held to its next word (see
    /// `holdFollowingWordsWhileTyping`): a later key moves it.
    var followingWordsRevealGeneration: UInt64 = 0
    /// A result whose text the field has not caught up with yet (`SuggestionPlacement.Fit.pending`),
    /// applied again when the host publishes.
    var parkedResult: (result: SuggestionResult, workID: UInt64)?
    /// Whether the user has typed at the caret since it was placed; no request starts until they
    /// have (see `CaretTypingGate`).
    var caretTypingGate = CaretTypingGate()
    /// The app of the last focus snapshot, so moving to another app counts as placing the caret.
    var lastFocusedBundleIdentifier: String?

    /// One bounded next-word request can outlive consumption of its source word. It has its own
    /// work identity so accepting the word it follows does not cancel the answer being prepared for it.
    /// Normal edits, dismissal, focus changes, and settings changes cancel both work controllers.
    let continuationWorkController = SuggestionWorkController()
    var preparedContinuation: PreparedContinuation?

    /// Pure state for the bounded "keep owning Tab" window after a final-chunk acceptance. The
    /// coordinator continues to own the timer and input-monitor effects around these transitions.
    var postExhaustionAcceptanceState = PostExhaustionAcceptanceState()

    /// Pure state for recognizing a quick second press of the Accept Word key. Only real key presses
    /// feed it; the queued post-exhaustion accept stays a plain one-word accept.
    var doubleTapAcceptanceState = DoubleTapAcceptanceState()

    /// Clock for double-tap timing, in seconds of system uptime. Tests substitute a manual clock so
    /// a busy runner cannot stretch two back-to-back presses past the window.
    var doubleTapUptimeProvider: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    /// The user's typing history, when the app has one. Optional so test rigs and previews run
    /// without it; the provider itself returns nothing while history is turned off.
    let historyProvider: (any SuggestionHistoryProviding)?

    /// Examples of the user's past writing for this field, for every request built from it.
    /// Every request kind (ordinary, speculative, continuation, prewarm) passes the same examples so
    /// their prompts share one head and the llama KV cache stays reusable between them. They are
    /// pinned per field like the screen text (`ScreenTextPin`): chosen when the field's first request
    /// is built, and changed only by `refreshHistoryPin` at a pause in typing.
    func historyExamples(for context: FocusedInputContext) -> [String] {
        if let historyPin, historyPin.fieldKey == context.focusedInputIdentityKey { return historyPin.examples }
        let examples = historyProvider?.historyExamples(for: context, engine: settingsSnapshot.selectedEngine) ?? []
        historyPin = (context.focusedInputIdentityKey, examples)
        return examples
    }

    /// Chooses the field's writing samples again for its current text. True when they changed.
    func refreshHistoryPin(for context: FocusedInputContext) -> Bool {
        let examples = historyProvider?.historyExamples(for: context, engine: settingsSnapshot.selectedEngine) ?? []
        guard historyPin?.fieldKey != context.focusedInputIdentityKey || historyPin?.examples != examples else { return false }
        historyPin = (context.focusedInputIdentityKey, examples)
        return true
    }

    init(
        permissionManager: any SuggestionPermissionProviding,
        lowPowerModeProvider: any SuggestionLowPowerModeProviding,
        focusModel: any SuggestionFocusProviding,
        inputMonitor: any SuggestionInputMonitoring,
        overlayController: any SuggestionOverlayControlling,
        suggestionInserter: any SuggestionInserting,
        suggestionEngine: any SuggestionGenerating,
        suggestionSettings: any SuggestionSettingsProviding,
        visualContextCoordinator: any VisualContextCoordinating,
        interactionState: SuggestionInteractionState,
        workController: SuggestionWorkController,
        configuration: SuggestionConfiguration,
        spellChecker: CurrentWordSpellChecker,
        wordLists: WordListStore,
        spellingLanguageResolver: SpellingLanguageResolver = SpellingLanguageResolver(),
        qualityMetricsStore: SuggestionQualityMetricsStore,
        historyProvider: (any SuggestionHistoryProviding)? = nil,
        statusIndicator: (any SuggestionStatusIndicating)? = nil,
        completionLog: (any SuggestionCompletionLogging)? = nil,
        userDefaults: UserDefaults = .standard
    ) {
        self.permissionManager = permissionManager
        self.lowPowerModeProvider = lowPowerModeProvider
        self.focusModel = focusModel
        self.inputMonitor = inputMonitor
        self.overlayController = overlayController
        self.suggestionInserter = suggestionInserter
        self.suggestionEngine = suggestionEngine
        self.suggestionSettings = suggestionSettings
        self.visualContextCoordinator = visualContextCoordinator
        self.interactionState = interactionState
        self.workController = workController
        self.configuration = configuration
        self.spellChecker = spellChecker
        self.wordLists = wordLists
        self.spellingLanguageResolver = spellingLanguageResolver
        self.qualityMetricsStore = qualityMetricsStore
        self.historyProvider = historyProvider
        self.statusIndicator = statusIndicator
        self.completionLog = completionLog
        self.userDefaults = userDefaults
        settingsSnapshot = suggestionSettings.snapshot
        // These collaborators isolate "how overlay/logging works" from "when the coordinator
        // wants to show state," which keeps the coordinator closer to orchestration code.
        overlayPresenter = SuggestionOverlayPresenter(overlayController: overlayController)
        logger = SuggestionDebugLogger()
        visualContextStatus = visualContextCoordinator.status
        latestVisualContextText = visualContextCoordinator.latestExcerpt

        overlayState = overlayController.state

        focusModel.snapshotPublisher
            .sink { [weak self] snapshot in
                self?.handleFocusSnapshotChange(snapshot)
            }
            .store(in: &cancellables)

        permissionManager.accessibilityGrantedPublisher
            .sink { [weak self] _ in
                self?.handlePermissionChange()
            }
            .store(in: &cancellables)

        permissionManager.screenRecordingGrantedPublisher
            .sink { [weak self] _ in
                self?.handlePermissionChange()
            }
            .store(in: &cancellables)

        lowPowerModeProvider.lowPowerModeChanges
            .sink { [weak self] _ in
                self?.handleLowPowerModeChange()
            }
            .store(in: &cancellables)

        // The monitor and overlay controller are callback-driven. The coordinator translates those
        // callbacks back into its state-machine methods.
        inputMonitor.onEvent = { [weak self] event in
            self?.handleInputEvent(event) ?? false
        }

        inputMonitor.onSuppressedSyntheticInput = { [weak self] in
            self?.handleSuppressedSyntheticInput()
        }

        // Fail-open preflight for the active accept tap. The tap should only route a matching key
        // into the coordinator while there is visible suggestion UI. We deliberately do not require
        // `.ready` or even an active session here: a background refresh can move `state`, and if the
        // session has gone stale the coordinator still needs one chance to hide the stale overlay
        // before the tap passes the original key through.
        inputMonitor.shouldConsumeAcceptKeyProvider = { [weak self] in
            self?.ownsSuggestionAcceptKey ?? false
        }

        overlayController.onStateChange = { [weak self] state in
            guard let self else { return }
            self.overlayState = state
            GhostTrace.record(
                state, endsSuggestion: self.shownSuggestionEnds, cutAtLimit: self.shownSuggestionIsCutAtLimit
            )
            // Only sit in the synchronous keystroke critical path while a suggestion is actually
            // visible. With the overlay hidden, Cotabby observes via a listen-only tap that does
            // not gate event delivery to other apps (issue #328).
            if !state.isVisible {
                // A hidden overlay ends any post-exhaustion Tab-ownership window. Every teardown and
                // abort path hides the overlay, so ending the window here is the single catch-all
                // that returns the accept key to the host (and cancels the backstop timer) once the
                // window is genuinely over. The `.exhausted` accept re-arms *after* its own
                // `hideOverlay` call, so this never cancels a window that was just opened.
                self.clearPostExhaustionAcceptanceWindow()
            }
            self.updateAcceptInterception()
        }

        // Screen text is extra context for the next request. When it expires or is lost, a
        // suggestion already shown or being generated stays, and the next request goes without
        // it. Hiding it here made suggestions vanish whenever a slow screen read let the text
        // expire, with nothing to replace them until the next keystroke. A switch to another
        // conversation is caught by the field's identity (focus, window title), which retires
        // the suggestion on its own path.
        visualContextCoordinator.onStateChange = { [weak self] status, excerpt in
            guard let self else { return }
            self.visualContextStatus = status
            self.latestVisualContextText = excerpt
        }

        visualContextCoordinator.onInjectedContextReady = { [weak self] identity in
            self?.handleInjectedContextReady(identity)
        }
        visualContextCoordinator.refreshContextProvider = { [weak self] in
            self?.currentVisualRefreshContext()
        }

        suggestionSettings.snapshotPublisher
            .dropFirst()
            .sink { [weak self] snapshot in
                self?.handleSuggestionSettingsChange(snapshot)
            }
            .store(in: &cancellables)
    }

    /// Exposes the latest cancellation token for the split extension files.
    var currentWorkID: UInt64 {
        workController.currentWorkID
    }
}
