import AppKit
import Combine
import LaunchAtLogin
import Logging

/// File overview:
/// Starts the long-lived services that power permissions, focus tracking, suggestion generation,
/// overlay rendering, acceptance, and app updates. `CotabbyAppEnvironment` constructs them;
/// `AppDelegate` owns their launch/terminate lifecycle and the cross-subsystem subscriptions.
///
/// In React terms, this is the top-level container that owns the long-lived stores/services.
/// SwiftUI renders views from these objects, but the view layer does not create or own them.
///
/// App lifecycle callbacks happen on the main thread; marking this type clarifies actor expectations.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let permissionManager: PermissionManager
    let runtimeModel: RuntimeBootstrapModel
    let modelDownloadManager: ModelDownloadManager
    let focusModel: FocusTrackingModel
    let inputMonitor: InputMonitor
    let appUpdateManager: AppUpdateManager
    let permissionGuidanceController: PermissionGuidanceController
    let suggestionSettings: SuggestionSettingsModel
    let suggestionCoordinator: SuggestionCoordinator
    let welcomeCoordinator: WelcomeCoordinator
    let settingsCoordinator: SettingsCoordinator
    let completionLogWindowCoordinator: CompletionLogWindowCoordinator
    let qualityMetricsStore: SuggestionQualityMetricsStore
    private var saveCompletionHotKey: GlobalHotKey?

    private let statusIndicatorController: ModelStatusIndicatorController
    private let focusDebugOverlayController: FocusDebugOverlayController?
    /// Retained for the app's lifetime because the environment owns subscriptions nothing else holds
    /// (focus-poll interval, global-toggle rebind, typing-history recording, power-profile switching,
    /// endpoint discovery) and graph-internal objects that are only captured weakly. If it deallocated
    /// when `init` returned, those would silently stop working until the next relaunch.
    private let environment: CotabbyAppEnvironment
    private var cancellables = Set<AnyCancellable>()
    private var didStartServices = false

    override init() {
        CotabbyLogger.bootstrap()

        // Build the dependency graph once up front so every scene/view observes the same
        // long-lived objects for the entire app session.
        let environment = CotabbyAppEnvironment()
        self.environment = environment
        permissionManager = environment.permissionManager
        runtimeModel = environment.runtimeModel
        modelDownloadManager = environment.modelDownloadManager
        focusModel = environment.focusModel
        inputMonitor = environment.inputMonitor
        appUpdateManager = environment.appUpdateManager
        permissionGuidanceController = environment.permissionGuidanceController
        suggestionSettings = environment.suggestionSettings
        suggestionCoordinator = environment.suggestionCoordinator
        welcomeCoordinator = environment.welcomeCoordinator
        settingsCoordinator = environment.settingsCoordinator
        qualityMetricsStore = environment.qualityMetricsStore
        let completionLog = environment.completionLogRecorder
        completionLogWindowCoordinator = CompletionLogWindowCoordinator(
            store: completionLog.store,
            replayer: CompletionReplayer(runtimeManager: environment.runtimeManager, store: completionLog.store)
        )
        statusIndicatorController = environment.statusIndicatorController
        focusDebugOverlayController = environment.focusDebugOverlayController
        super.init()
        saveCompletionHotKey = GlobalHotKey.saveLatestCompletion { [weak completionLog] in
            completionLog?.flagLatest()
        }

        // These closures bridge events across subsystems without forcing those subsystems
        // to know about each other directly.
        runtimeModel.onWillReloadModel = { [weak suggestionCoordinator] in
            suggestionCoordinator?.prepareForRuntimeModelSwitch()
        }

        modelDownloadManager.onModelDirectoryChanged = { [weak self] in
            self?.handleModelDirectoryChange()
        }

        // Combine subscriptions keep the app's long-lived services in sync as permission and
        // focus state changes over time.
        // The deferred publisher (not `$accessibilityGranted`) so `refresh()` reads the new grant.
        permissionManager.accessibilityGrantedPublisher
            .sink { [weak self] _ in
                self?.inputMonitor.refresh()
            }
            .store(in: &cancellables)

        // The engine and the two fallback switches decide whether the local model stays loaded.
        // The publisher carries the decision computed from the emitted values: `@Published` emits
        // before the property changes, so reading `suggestionSettings` here would act on the old
        // settings. `dropFirst` skips the replayed current value; launch applies it explicitly.
        suggestionSettings.localRuntimeResidencyPublisher
            .dropFirst()
            .sink { [weak self] keepsModelLoaded in
                self?.applyRuntimeResidency(keepsModelLoaded: keepsModelLoaded)
            }
            .store(in: &cancellables)

        focusModel.$snapshot
            .sink { [weak self] snapshot in
                self?.updateStatusIndicatorAvailability(for: snapshot)
                self?.focusDebugOverlayController?.update(for: snapshot)
            }
            .store(in: &cancellables)

        // Focus may stay on the same field while a menu action pauses or resumes Cotabby. React to
        // settings snapshots too so the model-status mark cannot remain visible during a pause.
        suggestionSettings.snapshotPublisher
            .dropFirst()
            .sink { [weak self] settings in
                guard let self else { return }
                self.updateStatusIndicatorAvailability(for: self.focusModel.snapshot, settings: settings)
            }
            .store(in: &cancellables)

        // The toggle is not part of the settings snapshot; @Published emits the new value before
        // the property changes, so use the emitted value.
        suggestionSettings.publisher(for: \.presentation.showIndicator)
            .sink { [weak self] enabled in
                self?.statusIndicatorController.isEnabled = enabled
            }
            .store(in: &cancellables)

        if let focusDebugOverlayController {
            // @Published emits its new value before the property itself changes. Use `enabled`
            // directly so the panels respond immediately, including the initial stored value.
            suggestionSettings.publisher(for: \.presentation.showDevelopmentDebugOverlays)
                .removeDuplicates()
                .sink { [weak self, weak focusDebugOverlayController] enabled in
                    guard let self, let focusDebugOverlayController else { return }
                    focusDebugOverlayController.setEnabled(enabled)
                    self.focusModel.setPollingDiagnosticsEnabled(focusDebugOverlayController.isEnabled)
                    if focusDebugOverlayController.isEnabled {
                        focusDebugOverlayController.update(for: self.focusModel.snapshot)
                        focusDebugOverlayController.updateVisualContext(
                            status: self.suggestionCoordinator.visualContextStatus,
                            excerpt: self.suggestionCoordinator.latestVisualContextText
                        )
                    }
                }
                .store(in: &cancellables)

            focusModel.$latestPollEvent
                .compactMap { $0 }
                .sink { [weak focusDebugOverlayController] pollEvent in
                    focusDebugOverlayController?.updateFocusPolling(event: pollEvent)
                }
                .store(in: &cancellables)
        }

        suggestionCoordinator.$visualContextStatus
            .combineLatest(suggestionCoordinator.$latestVisualContextText)
            .sink { [weak self] status, excerpt in
                self?.focusDebugOverlayController?.updateVisualContext(
                    status: status,
                    excerpt: excerpt
                )
            }
            .store(in: &cancellables)

    }

    /// Starts runtime and polling services once AppKit reports that app launch finished.
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !CotabbyAppEnvironment.isRunningUnderXCTest else {
            CotabbyLogger.app.info("Unit test host detected; skipping production service startup")
            return
        }

        let version = Bundle.main.cotabbyShortVersion ?? "?"
        let build = Bundle.main.cotabbyBuildNumber ?? "?"
        CotabbyLogger.app.info(
            "Cotabby \(version) (build \(build)) launching on macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"
        )
        applyLaunchAtLoginDefaultIfNeeded()
        offerToQuitAnotherRunningCotabby()
        startRuntimeIfPreferredEngineRequiresIt()
        focusModel.start()
        inputMonitor.start()
        appUpdateManager.start()
        suggestionCoordinator.start()
        welcomeCoordinator.presentIfNeeded()
        welcomeCoordinator.presentPermissionReminderIfNeeded()
        InlinePredictionNudge.recordStartIfNeeded()
        didStartServices = true
        CotabbyLogger.app.info("All services started")

        // A manual cold launch must remain recoverable after the user hides the only status item.
        // Login-item launches stay silent so hiding the icon does not make Settings appear after
        // every sign-in. The development argument deliberately overrides both policies.
        let wasSettingsExplicitlyRequested =
            ProcessInfo.processInfo.arguments.contains("-cotabby-open-settings")
        let shouldShowSettings = MenuBarRecoveryPolicy.shouldShowSettingsOnColdLaunch(
            isMenuBarIconVisible: suggestionSettings.isMenuBarIconVisible,
            wasLaunchedAtLogin: LaunchAtLogin.wasLaunchedAtLogin,
            wasSettingsExplicitlyRequested: wasSettingsExplicitlyRequested
        )
        if shouldShowSettings {
            if !suggestionSettings.isMenuBarIconVisible && !wasSettingsExplicitlyRequested {
                CotabbyLogger.app.info(
                    "Opening Settings because Cotabby launched with its menu bar icon hidden"
                )
            }
            settingsCoordinator.showSettings()
        }
    }

    /// Launch Services sends a reopen event when the user opens Cotabby while it is already running,
    /// and, while Settings is open, when the user clicks its Dock tile. `MenuBarRecoveryPolicy` owns
    /// the decision so the whole reopen rule stays in one testable place.
    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        switch MenuBarRecoveryPolicy.reopenAction(
            isMenuBarIconVisible: suggestionSettings.isMenuBarIconVisible,
            isSettingsWindowOpen: settingsCoordinator.isSettingsWindowOpen
        ) {
        case .letAppKitHandle:
            return true
        case .focusExistingSettings:
            // `showSettings` reuses and deminiaturizes the existing window; it never creates a second.
            settingsCoordinator.showSettings()
            return false
        case .openSettingsForRecovery:
            CotabbyLogger.app.info("Opening Settings because Cotabby was reopened with its menu bar icon hidden")
            settingsCoordinator.showSettings()
            return false
        }
    }

    /// One-time default: enable Open at Login for every user (new and existing) the first time this
    /// build runs. The applied-flag persists the decision so any later opt-out the user makes is
    /// respected on subsequent launches and we only ever flip the toggle once per user.
    private func applyLaunchAtLoginDefaultIfNeeded() {
        let appliedKey = "cotabbyLaunchAtLoginDefaultApplied"
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: appliedKey) else { return }
        LaunchAtLogin.isEnabled = true
        defaults.set(true, forKey: appliedKey)
        CotabbyLogger.app.info("Applied default Open at Login = true (one-time)")
    }

    /// Two Cotabby apps at once (the release build and this one, or two builds) both draw a
    /// suggestion in the same field and keep hiding each other's. Offer to quit the other one.
    private func offerToQuitAnotherRunningCotabby() {
        let ownID = ProcessInfo.processInfo.processIdentifier
        guard let other = NSWorkspace.shared.runningApplications.first(where: {
            Self.isCompetingCotabby(
                bundleIdentifier: $0.bundleIdentifier, processIdentifier: $0.processIdentifier,
                ownBundleIdentifier: Bundle.main.bundleIdentifier, ownProcessIdentifier: ownID,
                isTestHost: CotabbyAppEnvironment.isXCTestHost(processIdentifier:)
            )
        }) else { return }
        let name = other.localizedName ?? "Cotabby"
        let alert = NSAlert()
        alert.messageText = "\(name) is also running"
        alert.informativeText = "Both apps would suggest in the same field and keep hiding each other's suggestions."
        alert.addButton(withTitle: "Quit \(name)")
        alert.addButton(withTitle: "Keep Both")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            other.terminate()
        }
    }

    /// Whether a running app is another Cotabby that would suggest in the same fields: Cotabby's
    /// release or dev identity, or this app's own, in another process. Cotabby's test host shares
    /// the release identity but runs unit tests and model evals with every service off and nothing
    /// on screen; offering to quit it would kill an eval mid-run, so it is not one (`isTestHost`,
    /// asked last because it reads the other process's environment).
    static func isCompetingCotabby(
        bundleIdentifier: String?,
        processIdentifier: pid_t,
        ownBundleIdentifier: String?,
        ownProcessIdentifier: pid_t,
        isTestHost: (pid_t) -> Bool
    ) -> Bool {
        let cotabbyIDs: Set<String> = ["com.jacobfu.tabby", "com.jacobfu.tabby.dev", ownBundleIdentifier ?? ""]
        guard processIdentifier != ownProcessIdentifier, let bundleIdentifier, !bundleIdentifier.isEmpty,
              cotabbyIDs.contains(bundleIdentifier)
        else { return false }
        return !isTestHost(processIdentifier)
    }

    /// Synchronously releases native runtime resources before AppKit calls `exit()`.
    ///
    /// `exit()` runs C++ static destructors that tear down the Metal device. If llama contexts
    /// are still live at that point, `ggml_metal_rsets_free` aborts. We MUST release them first
    /// — but we cannot use `.terminateLater` to do it: a deferred reply leaves the app alive
    /// long enough that macOS's "Quit & Reopen" TCC handshake (after a permission grant) does
    /// not propagate the new grant to the relaunched process, leaving users stuck on the
    /// permission reminder forever.
    ///
    /// The compromise: stop new work synchronously, then call `shutdownSync` which blocks up to
    /// ~1.5s for in-flight `generate()` calls to drain before forcing `engine.unloadModel()`.
    /// In the common case (no autocomplete mid-flight) this returns in milliseconds. If a
    /// generation is genuinely stuck, we accept the small risk of the original ggml crash over
    /// the larger UX bug of a broken permission flow.
    func applicationWillTerminate(_ notification: Notification) {
        guard didStartServices else {
            return
        }

        CotabbyLogger.app.info("Cotabby terminating, releasing services")
        statusIndicatorController.hide()
        focusDebugOverlayController?.hide()
        suggestionCoordinator.stop()
        // Write the field being typed in now; the debounced background save may not have run yet.
        environment.typingHistoryStore.flush()
        inputMonitor.stop()
        focusModel.stop()

        runtimeModel.shutdownSync(timeoutSeconds: 1.5)
    }

    /// The suggestion coordinator shows the model-status mark; this takes it down when Cotabby is
    /// off or paused, or the focus leaves a field it suggests in, so a stale mark cannot linger.
    private func updateStatusIndicatorAvailability(
        for snapshot: FocusSnapshot,
        settings: SuggestionSettingsSnapshot? = nil
    ) {
        let settings = settings ?? suggestionSettings.snapshot
        guard settings.isGloballyEnabled,
              !settings.isTemporarilyPaused,
              !settings.disabledAppBundleIdentifiers.contains(snapshot.bundleIdentifier ?? ""),
              case .supported = snapshot.capability,
              snapshot.context != nil
        else {
            statusIndicatorController.hide()
            return
        }
    }

    /// Warm the local runtime only when the user is actually on the local engine. This avoids noisy
    /// startup failures and wasted work for endpoint users. Safe to call outside a `@Published` sink, where settings are current.
    private func startRuntimeIfPreferredEngineRequiresIt() {
        applyRuntimeResidency(keepsModelLoaded: suggestionSettings.keepsLocalRuntimeLoaded)
    }

    /// Starts or stops the runtime for a residency decision (`SuggestionSettingsModel.keepsLocalRuntimeLoaded`).
    private func applyRuntimeResidency(keepsModelLoaded: Bool) {
        if keepsModelLoaded {
            runtimeModel.startIfNeeded()
        } else {
            // Switching away must release Metal buffers and the mapped GGUF. Otherwise an Ollama
            // user still pays the duplicate memory cost the external endpoint is meant to avoid.
            runtimeModel.stop()
        }
    }

    /// Model availability can change after downloads or manual file drops. Re-scan first, then
    /// warm the runtime only if the current engine choice needs it.
    private func handleModelDirectoryChange() {
        runtimeModel.refreshAvailableModels()
        startRuntimeIfPreferredEngineRequiresIt()
    }
}
