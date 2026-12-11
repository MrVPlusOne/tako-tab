import Combine
import Foundation
import Logging

/// File overview:
/// Builds Cotabby's long-lived dependency graph in one place. This is the app's composition model:
/// services are constructed once here, then handed to `AppDelegate` and the UI as shared owners.
///
/// In frontend terms, this plays the role of a top-level dependency container or provider tree.
/// The important architectural idea is that creation happens in one place, while usage happens
/// elsewhere. That keeps lifecycle ownership easy to follow.
@MainActor
final class CotabbyAppEnvironment {
    // `private` members are graph-internal: nothing outside the initializer reads them, but they
    // stay stored because several are only weakly captured by the closures wired below and would
    // otherwise deallocate as soon as `init` returns.
    let permissionManager: PermissionManager
    let runtimeModel: RuntimeBootstrapModel
    let runtimeManager: LlamaRuntimeManager
    let modelDownloadManager: ModelDownloadManager
    let focusModel: FocusTrackingModel
    let inputMonitor: InputMonitor
    /// Temporarily pauses Calendar AX traversal only while its date/time editor is active.
    private let calendarAccessibilityCaptureGuard: CalendarAccessibilityCaptureGuard
    let appUpdateManager: AppUpdateManager
    let permissionGuidanceController: PermissionGuidanceController
    let suggestionSettings: SuggestionSettingsModel
    private let openAICompatibleConnectionModel: OpenAICompatibleConnectionModel
    /// Process-lifetime Low Power Mode observer shared with suggestion orchestration.
    private let lowPowerModeMonitor: LowPowerModeMonitor
    /// Detects when a composing input method (Japanese kana, Chinese pinyin, Korean hangul, ...) is
    /// active so `SuggestionInserter` commits accepted text through an IME-safe path instead of a
    /// synthetic keystroke the input method would swallow. See `KeyboardInputSourceMonitor`.
    private let keyboardInputSourceMonitor: KeyboardInputSourceMonitor
    let suggestionCoordinator: SuggestionCoordinator
    let welcomeCoordinator: WelcomeCoordinator
    private let huggingFaceSearchService: HuggingFaceSearchService
    private let performanceMetricsStore: PerformanceMetricsStore
    let qualityMetricsStore: SuggestionQualityMetricsStore
    let typingHistoryStore: TypingHistoryStore
    let settingsCoordinator: SettingsCoordinator
    let statusIndicatorController: ModelStatusIndicatorController
    let completionLogRecorder: CompletionLogRecorder
    let focusDebugOverlayController: FocusDebugOverlayController?

    private var cancellables = Set<AnyCancellable>()

    /// Xcode's app-hosted unit tests launch the real menu-bar app binary before loading the test
    /// bundle. Those tests build the services they need directly, so the host process must not touch
    /// user data or start global taps, focus polling, update checks, or the llama runtime: that only
    /// adds side effects and can crash before a test assertion runs. XCTest alone sets this variable.
    static var isRunningUnderXCTest: Bool {
        ProcessInfo.processInfo.environment[xcTestConfigurationKey] != nil
    }

    /// Whether the process `pid` is such a test host: the Cotabby test bundle's host app running
    /// unit tests or a model eval, which shows nothing and suggests nowhere (see `isRunningUnderXCTest`).
    nonisolated static func isXCTestHost(processIdentifier pid: pid_t) -> Bool {
        ProcessEnvironment.variables(ofProcess: pid)?[xcTestConfigurationKey] != nil
    }

    private nonisolated static let xcTestConfigurationKey = "XCTestConfigurationFilePath"

    init() {
        CotabbyLogger.app.info("Building dependency graph")
        let configuration = SuggestionConfiguration.standard
        let permissionManager = PermissionManager()
        let permissionGuidanceController = PermissionGuidanceController(
            permissionManager: permissionManager
        )
        let runtimeManager = LlamaRuntimeManager()
        let runtimeModel = RuntimeBootstrapModel(runtimeManager: runtimeManager)
        let modelDownloadManager = ModelDownloadManager()
        let endpointCredentialStore = KeychainOpenAICompatibleCredentialStore()
        let suggestionSettings = SuggestionSettingsModel(
            configuration: configuration,
            endpointCredentialStore: endpointCredentialStore
        )
        let openAICompatibleClient = OpenAICompatibleAPIClient()
        let openAICompatibleConnectionModel = OpenAICompatibleConnectionModel(
            client: openAICompatibleClient
        )
        let lowPowerModeMonitor = LowPowerModeMonitor()
        let keyboardInputSourceMonitor = KeyboardInputSourceMonitor()
        let suppressionController = InputSuppressionController()
        // Accessibility authorizes both listen-only and active taps. Gating on it also keeps a
        // listen-only tap from being created early, which would make macOS prompt for Input Monitoring.
        let inputMonitor = InputMonitor(
            permissionProvider: { permissionManager.accessibilityGranted },
            suppressionController: suppressionController
        )
        let calendarAccessibilityCaptureGuard = CalendarAccessibilityCaptureGuard()
        inputMonitor.globalToggleKeyCodeProvider = { suggestionSettings.globalToggleKeyCode }
        inputMonitor.globalToggleKeyModifiersProvider = { suggestionSettings.globalToggleKeyModifiers }
        inputMonitor.onGlobalToggleHotkey = { [weak suggestionSettings] in
            suggestionSettings?.toggleGloballyEnabled()
        }
        // Stop the deep AX walk when Cotabby is disabled for the focused app or while Calendar's
        // fragile date/time editor is active. The latter is interaction-scoped: Calendar text fields
        // still resolve normally, unlike the old app-wide suppression workaround for #544.
        let focusModel = FocusTrackingModel(
            permissionProvider: { permissionManager.accessibilityGranted },
            ignoredBundleIdentifier: Bundle.main.bundleIdentifier,
            // The Context pane's live-preview field is the single sanctioned spot where Cotabby may
            // complete inside its own UI; the focus tracker recognises it by this AX identifier.
            selfCaptureAllowedElementIdentifier: ContextLivePreview.accessibilityIdentifier,
            isCaptureSuppressedForBundle: { bundleIdentifier in
                guard suggestionSettings.isGloballyEnabled,
                      !suggestionSettings.isTemporarilyPaused
                else { return true }
                if let bundleIdentifier,
                   suggestionSettings.isApplicationDisabled(bundleIdentifier: bundleIdentifier) {
                    return true
                }
                return calendarAccessibilityCaptureGuard.shouldSuppressCapture(
                    for: bundleIdentifier
                )
            }
        )
        // The snapshot is poll-based, so after a fast app switch the closure may briefly
        // evaluate against the previous app's identity until the next AX poll fires. This
        // is the same race the downstream evaluator already has — not a new regression.
        inputMonitor.shouldProcessEventsProvider = { [weak focusModel] in
            guard suggestionSettings.isGloballyEnabled,
                  !suggestionSettings.isTemporarilyPaused
            else { return false }
            guard let snapshot = focusModel?.snapshot else { return true }
            if calendarAccessibilityCaptureGuard.shouldSuppressCapture(
                for: snapshot.bundleIdentifier
            ) {
                return false
            }
            if TerminalAppDetector.isTerminal(bundleIdentifier: snapshot.bundleIdentifier) { return false }
            if let bundleID = snapshot.bundleIdentifier,
               suggestionSettings.isApplicationDisabled(bundleIdentifier: bundleID) {
                return false
            }
            return true
        }
        // Read at event time, so a rebound key takes effect on the next press.
        inputMonitor.acceptanceBindingProvider = {
            let binding = suggestionSettings.acceptanceBinding
            return (binding.keyCode, binding.modifiers)
        }
        inputMonitor.fullAcceptanceBindingProvider = {
            let binding = suggestionSettings.fullAcceptanceShortcut.keyBinding
            return (binding.keyCode, binding.modifiers)
        }
        let appUpdateManager = AppUpdateManager()
        let welcomeCoordinator = WelcomeCoordinator(
            permissionManager: permissionManager,
            permissionGuidanceController: permissionGuidanceController,
            runtimeModel: runtimeModel,
            modelDownloadManager: modelDownloadManager,
            suggestionSettings: suggestionSettings
        )
        let huggingFaceSearchService = HuggingFaceSearchService()
        let performanceMetricsStore = PerformanceMetricsStore()
        // The model making suggestions, which the statistics and the completion log are kept by:
        // the selected GGUF on the Open Source engine, the endpoint's model name on the endpoint.
        let modelInUse = { [weak runtimeModel, weak suggestionSettings] () -> String? in
            guard suggestionSettings?.selectedEngine == .openAICompatible else { return runtimeModel?.selectedModelFilename }
            let name = suggestionSettings?.openAICompatibleModelName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return name.isEmpty ? nil : name
        }
        // Always-on quality counters (generated / shown / suppressed-by-reason / accepted).
        // Counters only, no content, so unlike latency tracking there is no opt-in gate.
        let qualityMetricsStore = SuggestionQualityMetricsStore(currentModel: modelInUse)
        // Live CPU/RAM graph backing for the Performance pane. Holds no state until the pane asks it
        // to start sampling, so constructing it eagerly here costs nothing.
        let systemMetricsStore = SystemMetricsStore()
        let suggestionInserter = SuggestionInserter(suppressionController: suppressionController)
        // Commit accepted text through an IME-safe path (Accessibility / paste) while a composing IME
        // is active; a synthetic keystroke would be re-absorbed into composition and the accept would
        // silently fail.
        suggestionInserter.isComposingIMEActiveProvider = { [weak keyboardInputSourceMonitor] in
            keyboardInputSourceMonitor?.isComposingIMEActive ?? false
        }
        let overlayController = OverlayController(
            suggestionSettings: suggestionSettings,
            baselineCalibrator: HostBaselineCalibrator(),
            faceMemoryDefaults: .standard
        )
        let statusIndicatorController = ModelStatusIndicatorController()
        let screenshotContextGenerator = ScreenshotContextGenerator()
        let visualContextCoordinator = VisualContextCoordinator(
            screenshotContextGenerator: screenshotContextGenerator,
            screenRecordingPermissionProvider: { permissionManager.screenRecordingGranted }
        )
        let routedEngine: any SuggestionGenerating = SuggestionEngineRouter(
            suggestionSettings: suggestionSettings,
            llamaEngine: LlamaSuggestionEngine(runtimeManager: runtimeManager),
            performanceMetricsStore: performanceMetricsStore,
            qualityMetricsStore: qualityMetricsStore,
            llamaModelNameProvider: { [weak runtimeManager] in
                runtimeManager?.currentModelFilename
            },
            openAICompatibleEngine: OpenAICompatibleSuggestionEngine(
                client: openAICompatibleClient,
                configurationProvider: { [weak suggestionSettings] in
                    guard let suggestionSettings else {
                        throw OpenAICompatibleClientError.invalidResponse
                    }
                    return try suggestionSettings.openAICompatibleConfiguration
                },
                apiKeyProvider: { [weak suggestionSettings] in
                    try suggestionSettings?.openAICompatibleAPIKey()
                }
            ),
            endpointModelNameProvider: { [weak suggestionSettings] in
                suggestionSettings?.openAICompatibleModelName.nonEmpty
            }
        )
        // Typing history owns its own encrypted archive. Inside the XCTest host it starts empty and
        // never opens the real archive or Keychain item, so tests cannot read or overwrite it.
        let typingHistoryStore = TypingHistoryStore(loadsArchive: !Self.isRunningUnderXCTest)
        // Phrase shortcuts answer from history before the router runs. The live engine kind is
        // read per request so a switch to the endpoint stops shortcuts immediately.
        let historyAwareEngine = TypingHistoryPhraseEngine(
            wrapping: routedEngine,
            history: typingHistoryStore,
            engineKind: { [weak suggestionSettings] in suggestionSettings?.selectedEngine ?? .openAICompatible }
        )
        // Under `-cotabby-debug` with `cotabbyDebugForcedSuggestion` set, every request answers with
        // that fixed text so ghost placement can be measured deterministically without a model.
        let suggestionEngine: any SuggestionGenerating = DebugForcedSuggestionEngine.isConfigured()
            ? DebugForcedSuggestionEngine(wrapping: historyAwareEngine)
            : historyAwareEngine

        let settingsCoordinator = SettingsCoordinator(
            permissionManager: permissionManager,
            permissionGuidanceController: permissionGuidanceController,
            suggestionSettings: suggestionSettings,
            openAICompatibleConnectionModel: openAICompatibleConnectionModel,
            runtimeModel: runtimeModel,
            modelDownloadManager: modelDownloadManager,
            huggingFaceSearchService: huggingFaceSearchService,
            performanceMetricsStore: performanceMetricsStore,
            qualityMetricsStore: qualityMetricsStore,
            systemMetricsStore: systemMetricsStore,
            onShowWelcome: { [weak welcomeCoordinator] in
                welcomeCoordinator?.showWelcome()
            },
            typingHistoryStore: typingHistoryStore
        )

        let interactionState = SuggestionInteractionState()
        let workController = SuggestionWorkController()
        // Constructed once at app scope so the underlying `NSSpellChecker` document tag survives
        // across coordinator state transitions instead of churning per keystroke.
        let spellChecker = CurrentWordSpellChecker()
        // No launch-time preload: a list is only consulted when the model leaves a word unfinished,
        // and that first ask starts its background load.
        let wordLists = WordListStore(preloadLanguage: nil)
        let completionLogRecorder = CompletionLogRecorder(
            store: CompletionLogStore(directory: CompletionLogStore.defaultDirectory()),
            focusPublisher: focusModel.snapshotPublisher,
            modelName: modelInUse
        )
        // Tab presses are judged after the fact, against the text the user kept, so text deleted
        // right after its Tab saves no keystrokes in the quality counters.
        completionLogRecorder.onTabsJudged = { [weak qualityMetricsStore] savings, app, model in
            qualityMetricsStore?.recordJudgedTabs(savings, in: app, model: model)
        }
        let suggestionCoordinator = SuggestionCoordinator(
            permissionManager: permissionManager,
            lowPowerModeProvider: lowPowerModeMonitor,
            focusModel: focusModel,
            inputMonitor: inputMonitor,
            overlayController: overlayController,
            suggestionInserter: suggestionInserter,
            suggestionEngine: suggestionEngine,
            suggestionSettings: suggestionSettings,
            visualContextCoordinator: visualContextCoordinator,
            interactionState: interactionState,
            workController: workController,
            configuration: configuration,
            spellChecker: spellChecker,
            wordLists: wordLists,
            spellingLanguageResolver: SpellingLanguageResolver(),
            qualityMetricsStore: qualityMetricsStore,
            historyProvider: typingHistoryStore,
            statusIndicator: statusIndicatorController,
            completionLog: completionLogRecorder
        )

        // The keys that end an input method's composition are told apart while one is selected. The
        // ghost end-to-end test types through a simulated input method in its own window, which accepts
        // Roman sources only, so it launches the app with COTABBY_ASSUME_COMPOSING_INPUT_SOURCE set; that
        // reaches only this, never how accepted text is inserted.
        let assumesComposingInputSource =
            ProcessInfo.processInfo.environment["COTABBY_ASSUME_COMPOSING_INPUT_SOURCE"] == "1"
        suggestionCoordinator.composingInputSourceProvider = { [weak keyboardInputSourceMonitor] in
            assumesComposingInputSource || (keyboardInputSourceMonitor?.isComposingIMEActive ?? false)
        }
        suggestionCoordinator.fillInTheMiddleModel = { [weak runtimeManager] in runtimeManager?.fillInTheMiddleModel }
        suggestionCoordinator.pinyinInputSourceProvider = { [weak keyboardInputSourceMonitor] in
            keyboardInputSourceMonitor?.isPinyinInputSourceActive ?? false
        }
        keyboardInputSourceMonitor.onInputSourceChanged = { [weak suggestionCoordinator] in
            suggestionCoordinator?.endPinyinComposition(reason: "input source changed")
        }
        suggestionCoordinator.pinyinCandidateWindowVisible = { [weak keyboardInputSourceMonitor] in
            keyboardInputSourceMonitor?.hasCandidateDialog
        }
        suggestionCoordinator.pinyinScreenCaptureIsActive = { PinyinOfferPanelController.isInteractiveScreenCaptureVisible }
        suggestionCoordinator.pinyinOfferPresenter = PinyinOfferPanelController()
        // A click may place the caret, so no suggestion starts there until the user types.
        inputMonitor.onPointerDown = { [weak calendarAccessibilityCaptureGuard, weak suggestionCoordinator] point in
            calendarAccessibilityCaptureGuard?.handlePointerDown(atAccessibilityPoint: point)
            suggestionCoordinator?.notePointerDown()
        }

        self.permissionManager = permissionManager
        self.runtimeModel = runtimeModel
        self.runtimeManager = runtimeManager
        self.modelDownloadManager = modelDownloadManager
        self.focusModel = focusModel
        self.inputMonitor = inputMonitor
        self.calendarAccessibilityCaptureGuard = calendarAccessibilityCaptureGuard
        self.appUpdateManager = appUpdateManager
        self.permissionGuidanceController = permissionGuidanceController
        self.suggestionSettings = suggestionSettings
        self.openAICompatibleConnectionModel = openAICompatibleConnectionModel
        self.lowPowerModeMonitor = lowPowerModeMonitor
        self.keyboardInputSourceMonitor = keyboardInputSourceMonitor
        self.suggestionCoordinator = suggestionCoordinator
        self.welcomeCoordinator = welcomeCoordinator
        self.huggingFaceSearchService = huggingFaceSearchService
        self.performanceMetricsStore = performanceMetricsStore
        self.qualityMetricsStore = qualityMetricsStore
        self.typingHistoryStore = typingHistoryStore
        self.settingsCoordinator = settingsCoordinator
        self.statusIndicatorController = statusIndicatorController
        self.completionLogRecorder = completionLogRecorder
        self.focusDebugOverlayController = CotabbyDebugOptions.areOverlaysAvailable
            ? FocusDebugOverlayController()
            : nil

        // Recording reads every focus snapshot; the store ignores them unless recording is on and
        // the text changed. The same rule that decides whether Cotabby suggests (on, not paused,
        // app or site not disabled, not paused for Low Power Mode) decides where recording may
        // happen, so history is only collected where Cotabby is active. The store checks the
        // field's capability, secure fields, and terminals itself.
        focusModel.$snapshot
            .sink { [weak typingHistoryStore, weak suggestionSettings, weak permissionManager, weak lowPowerModeMonitor] snapshot in
                guard let typingHistoryStore, let suggestionSettings, let permissionManager, let lowPowerModeMonitor else { return }
                typingHistoryStore.observe(snapshot) {
                    let settings = suggestionSettings.snapshot
                    return SuggestionAvailabilityEvaluator.disabledReason(
                        globallyEnabled: settings.isGloballyEnabled,
                        temporarilyPaused: settings.isTemporarilyPaused,
                        isLowPowerModeActive: lowPowerModeMonitor.isLowPowerModeEnabled,
                        isLowPowerModeAutoDisableEnabled: settings.isLowPowerModeAutoDisableEnabled,
                        disabledAppBundleIdentifiers: settings.disabledAppBundleIdentifiers,
                        disabledDomains: PerDomainDisableSettings.disabledDomains(),
                        suggestInIntegratedTerminals: settings.suggestInIntegratedTerminals,
                        accessibilityGranted: permissionManager.accessibilityGranted,
                        focusSnapshot: snapshot,
                        checkCapability: false
                    ) == nil
                }
            }
            .store(in: &cancellables)

        // Update the AX polling timer whenever the user changes the poll interval setting.
        suggestionSettings.publisher(for: \.completion.focusPollIntervalMilliseconds)
            .removeDuplicates()
            .sink { [weak focusModel] milliseconds in
                focusModel?.updatePollInterval(milliseconds: milliseconds)
            }
            .store(in: &cancellables)

        // Key code changes reach InputMonitor through closures that read from the model
        // at event time (set above), so no Combine subscription is needed here.

        // The global-toggle hotkey is the exception: its tap is install-on-demand so a user who
        // never binds it pays zero per-keystroke cost. Install/uninstall whenever the binding
        // crosses the unbound/bound boundary or when the key code itself changes.
        suggestionSettings.publisher(for: \.shortcuts.globalToggle)
            .map { $0.keyCode }
            .removeDuplicates()
            .sink { [weak inputMonitor] _ in
                inputMonitor?.refreshToggleTap()
            }
            .store(in: &cancellables)

        observeOpenAICompatibleSelection()
    }

    /// Connect once when the endpoint engine becomes active. Only server identity and credentials
    /// invalidate discovery: the selected model and generation route do not affect `GET /models`,
    /// so changing either must keep the catalog and connected status alive. Settings still owns
    /// explicit Connect/Return refreshes and avoids network traffic per keystroke.
    private func observeOpenAICompatibleSelection() {
        suggestionSettings.publisher(for: \.engine.selectedEngine)
            .removeDuplicates()
            .sink { [weak self] engine in
                guard engine == .openAICompatible, let self else { return }
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        let configuration = try self.suggestionSettings.openAICompatibleConfiguration
                        let apiKey = try self.suggestionSettings.openAICompatibleAPIKey()
                        await self.openAICompatibleConnectionModel.refresh(
                            configuration: configuration,
                            apiKey: apiKey
                        )
                    } catch {
                        self.openAICompatibleConnectionModel.invalidate()
                    }
                }
            }
            .store(in: &cancellables)

        let configurationChanges: [AnyPublisher<Void, Never>] = [
            suggestionSettings.publisher(for: \.engine.openAICompatibleBaseURL).dropFirst().map { _ in () }.eraseToAnyPublisher(),
            suggestionSettings.$endpointCredentialRevision.dropFirst().map { _ in () }.eraseToAnyPublisher()
        ]

        Publishers.MergeMany(configurationChanges)
            .sink { [weak self] _ in
                guard let self, self.suggestionSettings.selectedEngine == .openAICompatible else { return }
                self.openAICompatibleConnectionModel.invalidate()
            }
            .store(in: &cancellables)
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
