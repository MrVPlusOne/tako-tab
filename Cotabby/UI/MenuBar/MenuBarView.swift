import AppKit
import SwiftUI

/// File overview:
/// Composes Cotabby's primary menu-bar control panel as a status-first surface
/// with inline quick controls for session-level preferences.
///
/// Design philosophy: the menu bar is the primary interaction surface for a menu bar app.
/// It shows status at a glance (one line of usage numbers) and exposes the controls users reach
/// for mid-session (pause, per-app switch, engine, model, suggestion length, debug recording).
/// Rarely-changed settings live in the Settings window. Labels sit in one column and switches
/// and dropdowns in another, so every control lines up.
///
/// The focused-app context card was intentionally removed: opening the menu bar panel
/// steals focus from whatever app the user was typing in, so live focus state is always
/// stale by the time the panel renders.
struct MenuBarView: View {
    @ObservedObject var permissionManager: PermissionManager
    @ObservedObject var runtimeModel: RuntimeBootstrapModel
    @ObservedObject var modelDownloadManager: ModelDownloadManager
    let permissionGuidanceController: PermissionGuidanceController
    @ObservedObject var suggestionSettings: SuggestionSettingsModel
    @ObservedObject var foundationModelAvailabilityService: FoundationModelAvailabilityService
    @ObservedObject var powerSourceMonitor: PowerSourceMonitor
    /// The last app the user worked in; read when the panel opens, see `targetApplication`.
    let latestExternalApplication: () -> FocusedApplicationIdentity?
    /// Read when the panel opens rather than observed: the counters change with every suggestion,
    /// and the panel may stay alive while closed.
    let usageStats: () -> MenuBarUsageStats
    let onOpenSettings: () -> Void
    let onOpenCompletionLog: () -> Void

    /// Captures the popover's host window so `Button` actions that open another window can dismiss
    /// the popover behind them. SwiftUI's `\.dismiss` does not work for `MenuBarExtra(.window)`.
    @StateObject private var popoverDismisser = MenuBarPopoverDismisser()
    /// One-time "turn off Apple's inline predictions" card, a week into use (see `InlinePredictionNudge`).
    @StateObject private var inlinePredictionNudge = InlinePredictionNudge()
    /// The app the "Suggest in" switch targets, captured when the panel opens. It stays fixed while
    /// the panel is up even though opening the panel moved focus to Cotabby.
    @State private var targetApplication: FocusedApplicationIdentity?
    @State private var stats: MenuBarUsageStats?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
            Divider().padding(.bottom, 10)
            controlsSection
            permissionsCard
            inlinePredictionCard
            footerSection
        }
        .padding(16)
        .frame(width: 340)
        .modifier(MenuBarWindowBackgroundModifier())
        .background(
            MenuBarPresentationObserver { refreshOnPresent() }
        )
        .background(
            MenuBarPopoverDismisserBinder(
                dismisser: popoverDismisser,
                onWindowBind: configureMenuBarWindowIfNeeded
            )
        )
        .onAppear { refreshOnPresent() }
    }

    /// Permission grants, model files and the nudge's eligibility all change while the popover is
    /// closed. `MenuBarExtra` may keep this view alive between openings, so `onAppear` alone misses
    /// reopens; the presentation observer runs the same refresh whenever the panel shows again.
    private func refreshOnPresent() {
        permissionManager.refresh()
        runtimeModel.refreshAvailableModels()
        inlinePredictionNudge.refresh()
        targetApplication = latestExternalApplication()
        stats = usageStats()
    }

    // MARK: - Header

    @ViewBuilder
    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Cotabby")
                    .font(.headline)

                if let appShortVersion = Bundle.main.cotabbyShortVersion {
                    Text(appShortVersion)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Version \(appShortVersion)")
                }

                Spacer(minLength: 0)

                // This build is Jiayi's fork, so the source link points there.
                if let projectURL = URL(string: "https://github.com/MrVPlusOne/tako-tab") {
                    Link("GitHub", destination: projectURL)
                        .buttonStyle(.borderless)
                        .font(.subheadline)
                }
            }

            if let stats {
                Text(stats.line)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(Self.statsHelp)
            }
        }
        .padding(.bottom, 10)
    }

    private static let statsHelp = "Keystrokes Tab saved: characters it inserted that you kept (spaces and "
        + "punctuation too) minus one keystroke per Tab press, and their share of the keystrokes typing everything "
        + "yourself would have taken. Then the share of Tab presses whose text you kept. Judged once you have "
        + "written past each suggestion, so text deleted right after its Tab saves nothing."

    private func configureMenuBarWindowIfNeeded(_ window: NSWindow) {
        if #available(macOS 26.0, *) {
            MenuBarWindowChromeConfigurator.configure(window)
        }
    }

    private var blockingDownload: BlockingModelDownload? {
        BlockingModelDownload.current(
            engine: suggestionSettings.selectedEngine,
            runtimeState: runtimeModel.state,
            selectedModelFilename: runtimeModel.selectedModelFilename,
            downloads: modelDownloadManager.catalogDownloads
        )
    }

    // MARK: - Quick controls

    /// Session-level preferences that users reach for mid-work: where Cotabby runs, what it reads,
    /// which engine and model generate, and how long suggestions are.
    @ViewBuilder
    private var controlsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let download = blockingDownload {
                MenuBarModelDownloadCard(
                    download: download,
                    onResume: { modelDownloadManager.download(download.model) }
                )

                Divider()
            }

            activationSection

            Divider()

            generationGrid

            if suggestionSettings.selectedEngine == .appleIntelligence,
               !foundationModelAvailabilityService.isAvailable {
                Text(foundationModelAvailabilityService.userVisibleMessage)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Divider()

            debugSection
        }
        .padding(.bottom, 12)
    }

    /// Activation lives in its own band. While active, the menu offers bounded and manual pauses.
    /// While paused or globally disabled, those choices are replaced by one recovery action so the
    /// user cannot accidentally stack contradictory disable states.
    @ViewBuilder
    private var activationSection: some View {
        if suggestionSettings.isTemporarilyPaused || !suggestionSettings.isGloballyEnabled {
            Button {
                suggestionSettings.enableCotabby()
            } label: {
                Label("Enable Tako Tab", systemImage: "play.fill")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.borderless)

            if let pauseStatus = suggestionSettings.pauseStatusText {
                Text(pauseStatus)
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else {
                Text("Tako Tab is turned off")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            Menu {
                ForEach(SuggestionPauseDuration.allCases) { duration in
                    Button(duration.menuLabel) {
                        suggestionSettings.pauseSuggestions(for: duration)
                    }
                }
            } label: {
                Label("Pause Tako Tab", systemImage: "pause.fill")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: false, vertical: true)
        }

        // Terminals are always off (`TerminalAppDetector`), so a switch there would do nothing.
        if let application = targetApplication,
           !TerminalAppDetector.isTerminal(bundleIdentifier: application.bundleIdentifier) {
            MenuBarSwitchRow(
                title: "Suggest in current app (\(application.applicationName))",
                isOn: appEnabledBinding(for: application)
            )
        }

        VStack(alignment: .leading, spacing: 2) {
            MenuBarSwitchRow(
                title: "Use screen context",
                isOn: screenContextUnavailable ? .constant(false) : screenContextEnabledBinding
            )
            .disabled(screenContextUnavailable)

            if screenContextUnavailable {
                Text("Unavailable while Screen Recording is off")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Engine, model and length as one label column and one control column, so every control starts
    /// at the same edge. A menu-style picker keeps the width of its current item whatever frame it is
    /// offered (a wider frame only centered it, checked in screenshots), so the dropdowns are pinned
    /// to the column's leading edge.
    private var generationGrid: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                gridLabel("Engine")
                Picker("Engine", selection: selectedEngineBinding) {
                    // Same gating as Settings and onboarding: an unavailable engine is shown
                    // greyed out with an "(Unavailable)" suffix and cannot be picked.
                    ForEach(SuggestionEngineKind.allCases) { engine in
                        Text(
                            SuggestionEngineSelectionPolicy.pickerLabel(
                                for: engine,
                                foundationModelAvailable: foundationModelAvailabilityService.isAvailable
                            )
                        )
                        .tag(engine)
                        .selectionDisabled(!isEngineSelectable(engine))
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }

            if suggestionSettings.selectedEngine.supportsLocalModelManagement {
                GridRow {
                    gridLabel("Model")
                    modelPicker
                }
            }

            GridRow {
                gridLabel("Suggestion length")
                HStack(spacing: 6) {
                    // Typed or stepped; the settings model clamps to `SuggestionLength.tokenLimits`.
                    TextField("Tokens", value: tokenLimitBinding, format: .number)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 40)
                    Stepper("Tokens", value: tokenLimitBinding, in: SuggestionLength.tokenLimits)
                        .labelsHidden()
                    Text("tokens")
                        .foregroundStyle(.secondary)
                }
                .controlSize(.small)
                .help("Show the whole words that fit in this many tokens, always at least one "
                    + "(\(SuggestionLength.tokenLimits.lowerBound)–\(SuggestionLength.tokenLimits.upperBound)).")
            }
        }
    }

    private func gridLabel(_ title: String) -> some View {
        Text(title)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .gridColumnAlignment(.leading)
    }

    /// The installed models, with the models folder and a rescan as the menu's last items. Keeping
    /// those two actions inside the dropdown, instead of as icons beside it, lets the Model dropdown
    /// line up with the Engine one.
    @ViewBuilder
    private var modelPicker: some View {
        if runtimeModel.availableModels.isEmpty {
            HStack(spacing: 6) {
                Text("No models found")
                    .foregroundStyle(.secondary)
                    .font(.subheadline)
                Spacer(minLength: 0)
                Button("Open Folder") { modelDownloadManager.openModelsDirectory() }
                    .buttonStyle(.borderless)
                    .font(.subheadline)
            }
        } else {
            Picker("Model", selection: selectedModelBinding) {
                ForEach(runtimeModel.availableModels) { model in
                    Text(model.displayName)
                        .tag(model.filename)
                }
                Divider()
                Text("Open Models Folder…").tag(Self.openModelsFolderTag)
                Text("Rescan Models").tag(Self.rescanModelsTag)
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            .disabled(runtimePickerDisabled)
        }
    }

    /// Picker tags for the two actions at the end of the Model dropdown. They are not filenames, so
    /// `selectedModelBinding` runs the action and leaves the selection on the current model.
    private static let openModelsFolderTag = "\u{1}open-models-folder"
    private static let rescanModelsTag = "\u{1}rescan-models"

    /// One switch for everything kept for debugging, with the window that shows what it recorded.
    @ViewBuilder
    private var debugSection: some View {
        MenuBarSwitchRow(
            title: "Debug recording",
            isOn: suggestionSettings.binding(\.isDebugRecordingEnabled) { $0.setDebugRecordingEnabled($1) }
        )
        .help("Keep the recent completions (prompt, suggestion, screen capture, what you typed next) and "
            + "the timing of model requests on this Mac, for debugging. ⌃⌥B saves the latest completion. "
            + "Off: Tako Tab keeps none of it.")

        Button {
            popoverDismisser.dismiss()
            onOpenCompletionLog()
        } label: {
            Label("Show Recorded Completions…", systemImage: "list.bullet.rectangle")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.borderless)
        .help("Open the window listing the completions recorded while debug recording was on.")
    }

    // MARK: - Permissions (conditional)

    /// Lists every permission Cotabby can use and appears whenever at least one is missing, including
    /// the optional Screen Recording enhancement. Each row carries its own grant state, so the card
    /// keeps showing the still-missing permission until nothing is left to grant, then vanishes.
    /// Screen Recording is surfaced as a normal "(Optional)" permission row rather than hidden or
    /// shown as a feature toggle, but it never blocks autocomplete (see
    /// `CotabbyPermissionKind.isRequiredForAutocomplete`).
    @ViewBuilder
    private var permissionsCard: some View {
        if !permissionManager.allPermissionsGranted {
            VStack(alignment: .leading, spacing: 6) {
                Text("Permissions")
                    .font(.subheadline.weight(.medium))
                    .padding(.bottom, 2)

                ForEach(CotabbyPermissionKind.allCases) { permission in
                    PermissionRow(
                        title: permission.compactRowTitle,
                        granted: permissionManager.isGranted(permission),
                        action: { sourceFrameInScreen in
                            permissionGuidanceController.requestAccess(
                                for: permission,
                                sourceFrameInScreen: sourceFrameInScreen
                            )
                        }
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            .padding(.bottom, 12)
        }
    }

    // MARK: - Inline prediction reminder

    /// Shown once, a week into use, while macOS inline predictive text is still on. Same styling as
    /// the permissions card so the popover keeps one card vocabulary.
    @ViewBuilder
    private var inlinePredictionCard: some View {
        if inlinePredictionNudge.isVisible {
            InlinePredictionReminderCard(
                onOpenSettings: {
                    popoverDismisser.dismiss()
                    inlinePredictionNudge.openKeyboardSettings()
                },
                onDismiss: inlinePredictionNudge.dismiss
            )
        }
    }

    // MARK: - Footer

    /// No "Check for Updates": Sparkle is compiled out of Tako Tab, and in a release build of this
    /// fork it would offer upstream's release in place of the fork. No "Report Bug" either: this is
    /// Jiayi's own fork.
    @ViewBuilder
    private var footerSection: some View {
        Divider()
            .padding(.bottom, 10)

        HStack {
            Button("Settings…") {
                // Dismiss the popover before opening the Settings window so the popover doesn't
                // remain on top of (and obscure) the Settings pane. See issue #455.
                popoverDismisser.dismiss()
                onOpenSettings()
            }
            .buttonStyle(.borderless)

            Spacer(minLength: 0)

            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("q")
        }
        .font(.subheadline)
    }

    // MARK: - Bindings

    /// Writes the same disabled-app rule Settings > Apps lists, so the two always agree.
    private func appEnabledBinding(for application: FocusedApplicationIdentity) -> Binding<Bool> {
        Binding(
            get: { !suggestionSettings.isApplicationDisabled(bundleIdentifier: application.bundleIdentifier) },
            set: { enabled in
                if enabled {
                    suggestionSettings.removeDisabledApplication(bundleIdentifier: application.bundleIdentifier)
                } else {
                    suggestionSettings.disableApplication(
                        bundleIdentifier: application.bundleIdentifier,
                        displayName: application.applicationName
                    )
                }
            }
        )
    }

    /// Keep the positive UI control compatible with the existing inverse stored preference.
    private var screenContextEnabledBinding: Binding<Bool> {
        Binding(
            get: { !suggestionSettings.isFastModeEnabled },
            set: { suggestionSettings.setFastModeEnabled(!$0) }
        )
    }

    private func isEngineSelectable(_ engine: SuggestionEngineKind) -> Bool {
        SuggestionEngineSelectionPolicy.isSelectable(
            engine,
            foundationModelAvailable: foundationModelAvailabilityService.isAvailable
        )
    }

    private var selectedEngineBinding: Binding<SuggestionEngineKind> {
        Binding(
            get: { suggestionSettings.selectedEngine },
            set: { engine in
                // Never persist an engine this Mac cannot run, as a guard behind the disabled item.
                guard isEngineSelectable(engine) else { return }
                // With power-based switching on, the active engine is owned by the current power
                // source's profile. Editing it here writes that profile (battery vs. plugged-in)
                // instead of `selectedEngine`, which the switcher would otherwise revert. The profile
                // carries engine + model, so an Apple Intelligence pick drops the model and an Open
                // Source pick keeps the currently selected one.
                guard suggestionSettings.isPowerBasedModelSwitchingEnabled else {
                    suggestionSettings.selectEngine(engine)
                    return
                }
                let profile: PowerProfile
                switch engine {
                case .appleIntelligence:
                    profile = .appleIntelligence
                case .llamaOpenSource:
                    profile = .llama(filename: runtimeModel.selectedModelFilename ?? "")
                case .openAICompatible:
                    profile = .openAICompatible(modelName: suggestionSettings.openAICompatibleModelName)
                }
                applyProfileForCurrentPowerSource(profile)
            }
        )
    }

    private var tokenLimitBinding: Binding<Int> {
        suggestionSettings.binding(\.suggestionTokenLimit) { $0.setSuggestionTokenLimit($1) }
    }

    private var selectedModelBinding: Binding<String> {
        Binding(
            get: {
                runtimeModel.selectedModelFilename
                    ?? runtimeModel.availableModels.first?.filename
                    ?? ""
            },
            set: { filename in
                switch filename {
                case Self.openModelsFolderTag:
                    modelDownloadManager.openModelsDirectory()
                    return
                case Self.rescanModelsTag:
                    modelDownloadManager.refreshModelStates()
                    runtimeModel.refreshAvailableModels()
                    return
                default:
                    break
                }
                // With power-based switching on, write the model into the current power source's
                // profile so it sticks for that source (and the other source keeps its own model).
                // Calling `selectModel` directly would be reverted by the power switcher on its next
                // evaluation, which read as "the popup just resets my choice".
                guard suggestionSettings.isPowerBasedModelSwitchingEnabled else {
                    Task {
                        await runtimeModel.selectModel(filename)
                    }
                    return
                }
                applyProfileForCurrentPowerSource(.llama(filename: filename))
            }
        )
    }

    /// Writes a profile into whichever per-power-source slot is currently active, so a menu-bar edit
    /// updates the battery profile while on battery and the plugged-in profile while charging. The
    /// power-source observer then applies it to the runtime, so no direct `selectModel`/`selectEngine`
    /// call is needed here.
    private func applyProfileForCurrentPowerSource(_ profile: PowerProfile) {
        suggestionSettings.setPowerProfile(profile, for: PowerSource(isPluggedIn: powerSourceMonitor.isPluggedIn))
    }

    private var runtimePickerDisabled: Bool {
        switch runtimeModel.state {
        case .loading:
            return true
        case .idle, .ready, .failed:
            return false
        }
    }

    // MARK: - Derived state

    /// Permission availability changes the displayed state without overwriting the user's choice.
    /// Granting Screen Recording restores that choice through the settings model.
    private var screenContextUnavailable: Bool {
        !permissionManager.screenRecordingGranted
    }
}

/// Applies the menu panel's fill at the native window-container level when the OS supports it.
///
/// `MenuBarView` owns the menu contents, but SwiftUI owns the actual `NSWindow` created by
/// `MenuBarExtra`. Keeping this as a dedicated modifier gives the UI a narrow boundary for one
/// platform-specific presentation rule without mixing availability checks into the main view body.
private struct MenuBarWindowBackgroundModifier: ViewModifier {
    private static let macOS26PopoverCornerRadius: CGFloat = 16

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            // macOS 26 Liquid Glass composites `containerBackground(_, for: .window)` through a
            // translucent glass backdrop (a `CABackdropLayer`), so passing it an opaque `Color`
            // does NOT produce an opaque fill: the desktop still bleeds through the glass and the
            // native window shadow detaches from the see-through panel on light backgrounds. That
            // is why #492 (translucent material) recurred as #646 even after #566 swapped the
            // material for an opaque color, which the system still re-routed through the backdrop.
            //
            // Draw the panel as ordinary SwiftUI content and make the native host window clear in
            // `MenuBarWindowChromeConfigurator`. On macOS 26 the host adds its own rounded frame
            // outside the content; keeping both surfaces visible is what creates the double
            // outline. By owning the one visible rounded surface here, the menu has a single border
            // regardless of how much padding the system host reserves around it.
            //
            // No SwiftUI `.shadow` here: the host window is only a few points larger than this
            // panel, so a soft shadow gets clipped at the window edge and reads as a hard gray
            // frame around the menu. The native window shadow (enabled in the configurator) is
            // drawn by the window server outside the window and follows the panel's alpha shape.
            //
            // `.ignoresSafeArea()` matters on macOS 27: the host window is 8pt taller than this
            // view (a 4pt safe-area inset top and bottom), and the system paints its own rounded
            // backing across the whole window. A panel that stops at the safe area leaves that
            // backing showing as a gray frame above and below the menu; filling to the window
            // edges covers it so there is one surface.
            content
                .background {
                    RoundedRectangle(cornerRadius: Self.macOS26PopoverCornerRadius, style: .continuous)
                        .fill(Color(nsColor: .windowBackgroundColor))
                        .ignoresSafeArea()
                }
                .overlay {
                    RoundedRectangle(cornerRadius: Self.macOS26PopoverCornerRadius, style: .continuous)
                        .stroke(Color(nsColor: .separatorColor).opacity(0.7), lineWidth: 1)
                        .ignoresSafeArea()
                }
        } else if #available(macOS 15.0, *) {
            // MenuBarExtra's `.window` style already gives us native rounded window chrome. Place
            // the fill at the hosting window instead of this view's local bounds so it reaches the
            // native rounded frame as one surface (avoids the double-border look fixed in #403).
            // The `.windowBackground` material renders correctly on macOS 15 through pre-26, so
            // keep it there to preserve the vibrant appearance and only patch the 26 regression.
            content.containerBackground(.windowBackground, for: .window)
        } else {
            content
        }
    }
}

/// Configures the AppKit window behind `MenuBarExtra(.window)` on macOS 26.
///
/// SwiftUI owns the menu contents, but the double-outline regression lives one layer above SwiftUI:
/// macOS 26 gives the menu popover a larger non-opaque host window than the SwiftUI root view. A
/// normal SwiftUI background can stop at that root view and read as a second rounded panel. This
/// helper clears the actual `NSWindow` and its content view so the SwiftUI panel remains the only
/// visible rounded shape.
@available(macOS 26.0, *)
private enum MenuBarWindowChromeConfigurator {
    static func configure(_ window: NSWindow) {
        window.isOpaque = false
        window.backgroundColor = .clear
        // The window itself is clear, so the window server derives the shadow from the alpha of
        // the SwiftUI panel: it hugs the rounded rectangle and, unlike a SwiftUI shadow, is not
        // clipped by the window's bounds.
        window.hasShadow = true

        for backingView in [window.contentView, window.contentView?.superview].compactMap({ $0 }) {
            backingView.wantsLayer = true
            backingView.layer?.backgroundColor = NSColor.clear.cgColor
            backingView.layer?.borderWidth = 0
            backingView.layer?.shadowOpacity = 0
            backingView.layer?.masksToBounds = false
        }
        window.invalidateShadow()
    }
}

/// The week-later reminder card in the menu bar popover (see `InlinePredictionNudge`).
private struct InlinePredictionReminderCard: View {
    let onOpenSettings: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("You've been using Tako Tab for a week")
                .font(.subheadline.weight(.medium))

            Text(
                "macOS still shows its own gray inline predictions, and they take Tab too. "
                    + SystemKeyboardSettingsLabels.current.turnOffInstruction
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button("Open Keyboard Settings") {
                    onOpenSettings()
                }
                .controlSize(.small)

                Button("No Thanks") {
                    onDismiss()
                }
                .controlSize(.small)
                .buttonStyle(.borderless)
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .padding(.bottom, 12)
    }
}
