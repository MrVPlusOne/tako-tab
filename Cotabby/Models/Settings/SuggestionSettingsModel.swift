import ApplicationServices
import Combine
import Foundation
import Logging

/// Identifies one of the three user-configurable keyboard shortcuts so the recorder can ask which
/// other action (if any) already owns a proposed key combination before committing it.
enum ShortcutAction: CaseIterable {
    case acceptWord
    case acceptEntireSuggestion
    case toggleTabby

    var displayName: String {
        switch self {
        case .acceptWord: return "Accept Word"
        case .acceptEntireSuggestion: return "Accept Entire Suggestion"
        case .toggleTabby: return "Toggle Tako Tab"
        }
    }
}

/// File overview:
/// Owns the durable autocomplete preferences that are shared across the app: engine selection,
/// completion length, indicator appearance, and profile personalization.
///
/// This type is the right owner for these values because they are product settings, not
/// `SuggestionCoordinator` session state. The coordinator should react to settings changes, not
/// persist them itself.
///
/// It is a thin `@Published` facade: the durable values themselves live in the pure
/// `SuggestionSettingsData`, and all load / migrate / persist mechanics live in
/// `SuggestionSettingsStore` (which is unit-tested in isolation). The facade keeps the `@Published`
/// properties (so SwiftUI observation and the `$`-projected publishers keep working), applies the
/// cross-field keybinding rules, and routes each setter through the store.
@MainActor
final class SuggestionSettingsModel: ObservableObject {
    @Published private(set) var isGloballyEnabled: Bool
    /// The settings model owns pause lifetime so views and services observe one shared state.
    @Published private(set) var pauseState: SuggestionPauseState?
    @Published private(set) var showIndicator: Bool
    /// Whether the keycap hint (the small pill that teaches the accept key) is drawn after ghost text.
    @Published private(set) var showAcceptanceHint: Bool
    /// AppDelegate observes this presentation-only preference to enable the debug panels live.
    /// Kept outside SuggestionSettingsSnapshot so changing it cannot restart generation.
    @Published private(set) var showDevelopmentDebugOverlays: Bool
    @Published private(set) var disabledAppRules: [DisabledApplicationRule]
    /// Whether Cotabby should suggest inside integrated terminals (VS Code / Cursor xterm.js
    /// surfaces). Off by default: a terminal's own completion/history conflicts with ghost text and
    /// overlaps command output. Power users who want it can opt back in from the Apps settings pane.
    @Published private(set) var suggestInIntegratedTerminals: Bool
    @Published private(set) var customSuggestionTextColorHex: String?
    @Published private(set) var ghostTextOpacity: Double
    @Published private(set) var selectedEngine: SuggestionEngineKind
    @Published private(set) var openAICompatibleBaseURL: String
    @Published private(set) var openAICompatibleModelName: String
    @Published private(set) var openAICompatibleAPIMode: OpenAICompatibleAPIMode
    /// Non-secret change token that lets lifecycle observers react to Keychain updates without
    /// publishing the credential itself.
    @Published private(set) var endpointCredentialRevision: UInt64 = 0
    /// How many tokens of a suggestion the ghost may show (see `SuggestionLength`).
    @Published private(set) var suggestionTokenLimit: Int
    /// When on (the default), prompts may state which app, window, domain, and field the user is
    /// typing in. See `SurfaceContextComposer` for what is actually rendered.
    @Published private(set) var isSurfaceContextEnabled: Bool
    @Published private(set) var isFastModeEnabled: Bool
    /// When on, a misspelled committed word hides the normal continuation (see the typo gate).
    @Published private(set) var suppressCompletionsOnTypo: Bool
    /// The one switch for everything kept for debugging: the completion log and the per-request
    /// latency log (see `CotabbyDebugOptions.recordingDefaultsKey`). Off for a fresh install, so a
    /// normal user pays no storage or write cost.
    @Published private(set) var isDebugRecordingEnabled: Bool
    /// UI-facing preference for pausing suggestions in Low Power Mode.
    @Published private(set) var isLowPowerModeAutoDisableEnabled: Bool
    /// Whether Cotabby's status item is inserted into the menu bar. The process and suggestion
    /// pipeline remain active when hidden; launching the app again opens Settings as the recovery path.
    @Published private(set) var isMenuBarIconVisible: Bool
    /// How suggestions are presented (inline ghost text vs popup card vs auto).
    @Published private(set) var mirrorPreference: MirrorPreference
    @Published private(set) var userName: String
    @Published private(set) var responseLanguages: [String]
    /// Free-form user-authored context (glossary, jargon, style notes) injected into every
    /// completion request. Empty string when unset. Length-capped on write so an accidental paste
    /// of a huge document can't blow out the model's context window; whitespace is kept as typed
    /// (see `SuggestionSettingsStore.normalizedExtendedContext`).
    @Published private(set) var extendedContext: String
    @Published private(set) var debounceMilliseconds: Int
    @Published private(set) var focusPollIntervalMilliseconds: Int
    @Published private(set) var isMultiLineEnabled: Bool
    /// The UI controls request timing here; the immutable snapshot carries this choice to the
    /// coordinator so generation never needs to observe a SwiftUI-facing model directly.
    @Published private(set) var suggestWithinWords: Bool
    /// The store owns durability; snapshots carry this live choice to the coordinator.
    @Published private(set) var showsNextWordOnlyWhileTyping: Bool
    /// Whether each Tab accept throws sparks off the accepted word. Read live by
    /// `OverlayController` at the accept; it never reaches generation.
    @Published private(set) var showsTabAcceptSparks: Bool
    /// Each shortcut is published as one binding, so observers never see a key code paired with
    /// the previous binding's modifiers or label.
    @Published private(set) var acceptanceBinding: SuggestionShortcutBindingSettings
    /// The Accept Entire Suggestion slot: unbound, a one-press key, or a double press of the Accept
    /// Word key. Edited only through `AcceptanceShortcuts` transitions, which keep it consistent
    /// with `acceptanceBinding`.
    @Published private(set) var fullAcceptanceShortcut: FullAcceptanceShortcut
    /// User-configurable hotkey that flips `isGloballyEnabled`. Defaults to unbound so the user has
    /// to opt in; without a binding the listener tap for this hotkey is never installed.
    @Published private(set) var globalToggleBinding: SuggestionShortcutBindingSettings
    /// Whether Tab moves to the next field instead of accepting in single-line fields.
    @Published private(set) var tabLeavesSingleLineFields: Bool
    /// Retry with the Open Source model when Apple Intelligence rejects the text's language.
    /// Read live by `SuggestionEngineRouter` at request time.
    @Published private(set) var isAppleLanguageFallbackEnabled: Bool
    /// Keep the fallback model loaded while Apple Intelligence is selected (see `AppDelegate`).
    @Published private(set) var keepsFallbackModelLoaded: Bool

    /// Owns the on-disk keys, defaults, migrations, and per-field writes. The facade holds one and
    /// routes every load and save through it.
    private let store: SuggestionSettingsStore
    private let endpointCredentialStore: OpenAICompatibleCredentialStoring

    /// Retained so `resetToDefaults` can re-resolve the same first-launch values the app shipped with
    /// (a few defaults — word-count preset, profile name, debounce/poll cadence — come from here).
    private let configuration: SuggestionConfiguration
    private var pauseExpirationTimer: Timer?

    convenience init(
        configuration: SuggestionConfiguration,
        userDefaults: UserDefaults = .standard
    ) {
        self.init(
            configuration: configuration,
            userDefaults: userDefaults,
            endpointCredentialStore: InMemoryOpenAICompatibleCredentialStore()
        )
    }

    init(
        configuration: SuggestionConfiguration,
        userDefaults: UserDefaults = .standard,
        endpointCredentialStore: OpenAICompatibleCredentialStoring
    ) {
        let store = SuggestionSettingsStore(userDefaults: userDefaults)
        let data = store.load(configuration: configuration)
        self.store = store
        self.endpointCredentialStore = endpointCredentialStore
        self.configuration = configuration

        isGloballyEnabled = data.isGloballyEnabled
        pauseState = data.pauseState
        showIndicator = data.showIndicator
        showAcceptanceHint = data.showAcceptanceHint
        showDevelopmentDebugOverlays = data.presentation.showDevelopmentDebugOverlays
        disabledAppRules = data.disabledAppRules
        suggestInIntegratedTerminals = data.suggestInIntegratedTerminals
        customSuggestionTextColorHex = data.customSuggestionTextColorHex
        ghostTextOpacity = data.ghostTextOpacity
        selectedEngine = data.selectedEngine
        openAICompatibleBaseURL = data.openAICompatibleBaseURL
        openAICompatibleModelName = data.openAICompatibleModelName
        openAICompatibleAPIMode = data.openAICompatibleAPIMode
        suggestionTokenLimit = data.suggestionTokenLimit
        isSurfaceContextEnabled = data.isSurfaceContextEnabled
        isFastModeEnabled = data.isFastModeEnabled
        suppressCompletionsOnTypo = data.suppressCompletionsOnTypo
        isDebugRecordingEnabled = data.isDebugRecordingEnabled
        isLowPowerModeAutoDisableEnabled = data.isLowPowerModeAutoDisableEnabled
        isMenuBarIconVisible = data.isMenuBarIconVisible
        mirrorPreference = data.mirrorPreference
        userName = data.userName
        responseLanguages = data.responseLanguages
        extendedContext = data.extendedContext
        debounceMilliseconds = data.debounceMilliseconds
        focusPollIntervalMilliseconds = data.focusPollIntervalMilliseconds
        isMultiLineEnabled = data.isMultiLineEnabled
        suggestWithinWords = data.suggestWithinWords
        showsNextWordOnlyWhileTyping = data.showsNextWordOnlyWhileTyping
        showsTabAcceptSparks = data.showsTabAcceptSparks
        acceptanceBinding = data.shortcuts.acceptance
        fullAcceptanceShortcut = data.shortcuts.fullAcceptance
        globalToggleBinding = data.shortcuts.globalToggle
        tabLeavesSingleLineFields = data.tabLeavesSingleLineFields
        isAppleLanguageFallbackEnabled = data.isAppleLanguageFallbackEnabled
        keepsFallbackModelLoaded = data.keepsFallbackModelLoaded
        schedulePauseExpirationIfNeeded()
    }

    /// Restores every preference this facade owns to its first-launch default and persists the reset.
    ///
    /// The store clears its keys and re-resolves defaults; this then re-fans the pristine values across
    /// the `@Published` properties so SwiftUI, the snapshot publisher, and every live reader (overlay,
    /// input monitor, coordinator) pick up the defaults immediately, with no relaunch. The assignment
    /// list mirrors `init` on purpose — `test_resetToDefaults_restoresEveryFieldToItsDefault` fails if
    /// the two ever drift. Scope matches the store's `allPreferenceDefaultsKeys`: unrelated app state
    /// (onboarding, the usage statistics, the login-item flag) is left
    /// untouched, and so is menu bar icon visibility, whose key is not in that list.
    func resetToDefaults() {
        let data = store.resetToDefaults(configuration: configuration)

        isGloballyEnabled = data.isGloballyEnabled
        pauseState = data.pauseState
        showIndicator = data.showIndicator
        showAcceptanceHint = data.showAcceptanceHint
        showDevelopmentDebugOverlays = data.presentation.showDevelopmentDebugOverlays
        disabledAppRules = data.disabledAppRules
        suggestInIntegratedTerminals = data.suggestInIntegratedTerminals
        customSuggestionTextColorHex = data.customSuggestionTextColorHex
        ghostTextOpacity = data.ghostTextOpacity
        selectedEngine = data.selectedEngine
        openAICompatibleBaseURL = data.openAICompatibleBaseURL
        openAICompatibleModelName = data.openAICompatibleModelName
        openAICompatibleAPIMode = data.openAICompatibleAPIMode
        suggestionTokenLimit = data.suggestionTokenLimit
        isSurfaceContextEnabled = data.isSurfaceContextEnabled
        isFastModeEnabled = data.isFastModeEnabled
        suppressCompletionsOnTypo = data.suppressCompletionsOnTypo
        isDebugRecordingEnabled = data.isDebugRecordingEnabled
        isLowPowerModeAutoDisableEnabled = data.isLowPowerModeAutoDisableEnabled
        isMenuBarIconVisible = data.isMenuBarIconVisible
        mirrorPreference = data.mirrorPreference
        userName = data.userName
        responseLanguages = data.responseLanguages
        extendedContext = data.extendedContext
        debounceMilliseconds = data.debounceMilliseconds
        focusPollIntervalMilliseconds = data.focusPollIntervalMilliseconds
        isMultiLineEnabled = data.isMultiLineEnabled
        suggestWithinWords = data.suggestWithinWords
        showsNextWordOnlyWhileTyping = data.showsNextWordOnlyWhileTyping
        showsTabAcceptSparks = data.showsTabAcceptSparks
        acceptanceBinding = data.shortcuts.acceptance
        fullAcceptanceShortcut = data.shortcuts.fullAcceptance
        globalToggleBinding = data.shortcuts.globalToggle
        tabLeavesSingleLineFields = data.tabLeavesSingleLineFields
        isAppleLanguageFallbackEnabled = data.isAppleLanguageFallbackEnabled
        keepsFallbackModelLoaded = data.keepsFallbackModelLoaded
        do {
            try endpointCredentialStore.deleteAPIKey()
            endpointCredentialRevision &+= 1
        } catch {
            CotabbyLogger.app.error("Failed to clear endpoint API key during settings reset: \(error.localizedDescription)")
        }
        schedulePauseExpirationIfNeeded()
    }

    /// Cohesive read model for non-UI consumers and persistence-oriented tests.
    ///
    /// SwiftUI-facing properties remain individually `@Published` for source compatibility. This
    /// projection gives new code subsystem-owned settings without duplicating durable state or
    /// changing when `objectWillChange` fires.
    var domainSettings: SuggestionSettingsData {
        SuggestionSettingsData(
            general: SuggestionGeneralSettings(
                isGloballyEnabled: isGloballyEnabled,
                pauseState: pauseState,
                disabledAppRules: disabledAppRules,
                suggestInIntegratedTerminals: suggestInIntegratedTerminals,
                isDebugRecordingEnabled: isDebugRecordingEnabled,
                isLowPowerModeAutoDisableEnabled: isLowPowerModeAutoDisableEnabled
            ),
            engine: SuggestionEngineSettings(
                selectedEngine: selectedEngine,
                openAICompatibleBaseURL: openAICompatibleBaseURL,
                openAICompatibleModelName: openAICompatibleModelName,
                openAICompatibleAPIMode: openAICompatibleAPIMode,
                isAppleLanguageFallbackEnabled: isAppleLanguageFallbackEnabled,
                keepsFallbackModelLoaded: keepsFallbackModelLoaded
            ),
            completion: SuggestionCompletionSettings(
                suggestionTokenLimit: suggestionTokenLimit,
                debounceMilliseconds: debounceMilliseconds,
                focusPollIntervalMilliseconds: focusPollIntervalMilliseconds,
                isMultiLineEnabled: isMultiLineEnabled,
                suggestWithinWords: suggestWithinWords,
                showsNextWordOnlyWhileTyping: showsNextWordOnlyWhileTyping
            ),
            context: SuggestionContextSettings(
                isSurfaceContextEnabled: isSurfaceContextEnabled,
                isFastModeEnabled: isFastModeEnabled,
                userName: userName,
                responseLanguages: responseLanguages,
                extendedContext: extendedContext
            ),
            correction: SuggestionCorrectionSettings(
                suppressCompletionsOnTypo: suppressCompletionsOnTypo
            ),
            presentation: SuggestionPresentationSettings(
                showIndicator: showIndicator,
                showAcceptanceHint: showAcceptanceHint,
                customSuggestionTextColorHex: customSuggestionTextColorHex,
                ghostTextOpacity: ghostTextOpacity,
                isMenuBarIconVisible: isMenuBarIconVisible,
                mirrorPreference: mirrorPreference,
                showsTabAcceptSparks: showsTabAcceptSparks,
                showDevelopmentDebugOverlays: showDevelopmentDebugOverlays
            ),
            shortcuts: SuggestionShortcutSettings(
                acceptance: acceptanceBinding,
                fullAcceptance: fullAcceptanceShortcut,
                globalToggle: globalToggleBinding,
                tabLeavesSingleLineFields: tabLeavesSingleLineFields
            )
        )
    }

    var snapshot: SuggestionSettingsSnapshot {
        let settings = domainSettings
        return SuggestionSettingsSnapshot(
            isGloballyEnabled: settings.general.isGloballyEnabled,
            isTemporarilyPaused: settings.general.pauseState?.isActive() == true,
            disabledAppBundleIdentifiers: Set(settings.general.disabledAppRules.map(\.bundleIdentifier)),
            suggestInIntegratedTerminals: settings.general.suggestInIntegratedTerminals,
            isLowPowerModeAutoDisableEnabled: settings.general.isLowPowerModeAutoDisableEnabled,
            selectedEngine: settings.engine.selectedEngine,
            suggestionTokenLimit: settings.completion.suggestionTokenLimit,
            isSurfaceContextEnabled: settings.context.isSurfaceContextEnabled,
            userName: settings.context.userName,
            extendedContext: settings.context.extendedContext,
            responseLanguages: settings.context.responseLanguages,
            debounceMilliseconds: settings.completion.debounceMilliseconds,
            focusPollIntervalMilliseconds: settings.completion.focusPollIntervalMilliseconds,
            isMultiLineEnabled: settings.completion.isMultiLineEnabled,
            suggestWithinWords: settings.completion.suggestWithinWords,
            showsNextWordOnlyWhileTyping: settings.completion.showsNextWordOnlyWhileTyping,
            isFastModeEnabled: settings.context.isFastModeEnabled,
            mirrorPreference: settings.presentation.mirrorPreference,
            suppressCompletionsOnTypo: settings.correction.suppressCompletionsOnTypo,
            doubleTapAcceptsEntireSuggestion: settings.shortcuts.fullAcceptance.isDoubleTap,
            tabLeavesSingleLineFields: settings.shortcuts.tabLeavesSingleLineFields
        )
    }

    func selectEngine(_ engine: SuggestionEngineKind) {
        guard selectedEngine != engine else {
            return
        }

        selectedEngine = engine
        store.saveSelectedEngine(engine)
    }

    func setOpenAICompatibleBaseURL(_ baseURL: String) {
        guard openAICompatibleBaseURL != baseURL else { return }
        openAICompatibleBaseURL = baseURL
        store.saveOpenAICompatibleBaseURL(baseURL)
    }

    func setOpenAICompatibleModelName(_ modelName: String) {
        guard openAICompatibleModelName != modelName else { return }
        openAICompatibleModelName = modelName
        store.saveOpenAICompatibleModelName(modelName)
    }

    func setOpenAICompatibleAPIMode(_ mode: OpenAICompatibleAPIMode) {
        guard openAICompatibleAPIMode != mode else { return }
        openAICompatibleAPIMode = mode
        store.saveOpenAICompatibleAPIMode(mode)
    }

    var openAICompatibleConfiguration: OpenAICompatibleEndpointConfiguration {
        get throws {
            try OpenAICompatibleEndpointConfiguration(
                baseURLString: openAICompatibleBaseURL,
                modelName: openAICompatibleModelName,
                apiMode: openAICompatibleAPIMode
            )
        }
    }

    /// Why the endpoint cannot be used as configured, or nil when it can. The sidebar's attention
    /// dot and the Engine & Model pane's callout both read this, so a dot always has a callout
    /// explaining it. An empty model name passes URL validation but still cannot serve a request.
    var openAICompatibleConfigurationError: String? {
        do {
            let configuration = try openAICompatibleConfiguration
            return configuration.modelName.isEmpty
                ? OpenAICompatibleEndpointError.emptyModelName.localizedDescription
                : nil
        } catch {
            return error.localizedDescription
        }
    }

    func openAICompatibleAPIKey() throws -> String? {
        try endpointCredentialStore.readAPIKey()
    }

    func saveOpenAICompatibleAPIKey(_ apiKey: String?) throws {
        try endpointCredentialStore.saveAPIKey(apiKey)
        endpointCredentialRevision &+= 1
    }

    func setAppleLanguageFallbackEnabled(_ enabled: Bool) {
        guard isAppleLanguageFallbackEnabled != enabled else { return }
        isAppleLanguageFallbackEnabled = enabled
        store.saveAppleLanguageFallbackEnabled(enabled)
    }

    func setKeepsFallbackModelLoaded(_ enabled: Bool) {
        guard keepsFallbackModelLoaded != enabled else { return }
        keepsFallbackModelLoaded = enabled
        store.saveKeepsFallbackModelLoaded(enabled)
    }

    /// Whether the local runtime should keep its model loaded under the current settings. Read
    /// this outside a `@Published` sink; inside one, use `localRuntimeResidencyPublisher`.
    var keepsLocalRuntimeLoaded: Bool {
        LocalRuntimeResidencyPolicy.keepsModelLoaded(
            engine: selectedEngine,
            isAppleLanguageFallbackEnabled: isAppleLanguageFallbackEnabled,
            keepsFallbackModelLoaded: keepsFallbackModelLoaded
        )
    }

    /// Emits the residency decision whenever the engine or either fallback switch changes, starting
    /// with the current value. The decision is computed from the *emitted* values on purpose:
    /// `@Published` publishes from the property's `willSet`, so a subscriber that read
    /// `selectedEngine` back would still see the previous engine and start or stop the wrong way.
    /// Equal decisions are not collapsed: switching from Apple Intelligence to the endpoint emits
    /// `false` again, and that repeat is what releases a model the fallback loaded on demand.
    var localRuntimeResidencyPublisher: AnyPublisher<Bool, Never> {
        Publishers.CombineLatest3(
            $selectedEngine.removeDuplicates(),
            $isAppleLanguageFallbackEnabled.removeDuplicates(),
            $keepsFallbackModelLoaded.removeDuplicates()
        )
        .map { engine, isFallbackEnabled, keepsFallbackLoaded in
            LocalRuntimeResidencyPolicy.keepsModelLoaded(
                engine: engine,
                isAppleLanguageFallbackEnabled: isFallbackEnabled,
                keepsFallbackModelLoaded: keepsFallbackLoaded
            )
        }
        .eraseToAnyPublisher()
    }

    /// Clamped to `SuggestionLength.tokenLimits`.
    func setSuggestionTokenLimit(_ tokenLimit: Int) {
        let clamped = SuggestionLength(tokenLimit: tokenLimit).tokenLimit
        guard suggestionTokenLimit != clamped else {
            return
        }
        suggestionTokenLimit = clamped
        store.saveSuggestionTokenLimit(clamped)
    }

    func setSurfaceContextEnabled(_ enabled: Bool) {
        guard isSurfaceContextEnabled != enabled else {
            return
        }

        isSurfaceContextEnabled = enabled
        store.saveSurfaceContextEnabled(enabled)
    }

    func setFastModeEnabled(_ enabled: Bool) {
        guard isFastModeEnabled != enabled else {
            return
        }

        isFastModeEnabled = enabled
        store.saveFastModeEnabled(enabled)
    }

    func setSuppressCompletionsOnTypo(_ enabled: Bool) {
        guard suppressCompletionsOnTypo != enabled else {
            return
        }

        suppressCompletionsOnTypo = enabled
        store.saveSuppressCompletionsOnTypo(enabled)
    }

    func setDebugRecordingEnabled(_ enabled: Bool) {
        guard isDebugRecordingEnabled != enabled else {
            return
        }

        isDebugRecordingEnabled = enabled
        store.saveDebugRecordingEnabled(enabled)
    }

    func setLowPowerModeAutoDisableEnabled(_ enabled: Bool) {
        guard isLowPowerModeAutoDisableEnabled != enabled else {
            return
        }

        isLowPowerModeAutoDisableEnabled = enabled
        store.saveLowPowerModeAutoDisableEnabled(enabled)
    }

    func setMenuBarIconVisible(_ visible: Bool) {
        guard isMenuBarIconVisible != visible else {
            return
        }

        isMenuBarIconVisible = visible
        store.saveMenuBarIconVisible(visible)
    }

    func setMirrorPreference(_ preference: MirrorPreference) {
        guard mirrorPreference != preference else {
            return
        }

        mirrorPreference = preference
        store.saveMirrorPreference(preference)
    }

    func setMultiLineEnabled(_ enabled: Bool) {
        guard isMultiLineEnabled != enabled else {
            return
        }
        isMultiLineEnabled = enabled
        store.saveMultiLineEnabled(enabled)
    }

    func setSuggestWithinWords(_ enabled: Bool) {
        guard suggestWithinWords != enabled else { return }
        suggestWithinWords = enabled
        store.saveSuggestWithinWords(enabled)
    }

    func setTabLeavesSingleLineFields(_ enabled: Bool) {
        guard tabLeavesSingleLineFields != enabled else {
            return
        }
        tabLeavesSingleLineFields = enabled
        store.saveTabLeavesSingleLineFields(enabled)
    }

    // MARK: - Accept shortcuts

    var acceptanceKeyCode: CGKeyCode { acceptanceBinding.keyCode }
    var acceptanceKeyModifiers: ShortcutModifierMask { acceptanceBinding.modifiers }
    var acceptanceKeyLabel: String { acceptanceBinding.label }

    /// The one-press Accept Entire Suggestion key, unbound while the slot is empty or holds the
    /// double tap.
    var fullAcceptanceKeyCode: CGKeyCode { fullAcceptanceShortcut.keyBinding.keyCode }
    var fullAcceptanceKeyModifiers: ShortcutModifierMask { fullAcceptanceShortcut.keyBinding.modifiers }
    var fullAcceptanceKeyLabel: String { fullAcceptanceShortcut.keyBinding.label }

    /// Whether Accept Entire Suggestion is bound to a quick double press of the Accept Word key.
    var doubleTapAcceptsEntireSuggestion: Bool { fullAcceptanceShortcut.isDoubleTap }

    var globalToggleKeyCode: CGKeyCode { globalToggleBinding.keyCode }
    var globalToggleKeyModifiers: ShortcutModifierMask { globalToggleBinding.modifiers }
    var globalToggleKeyLabel: String { globalToggleBinding.label }

    private var acceptanceShortcuts: AcceptanceShortcuts {
        AcceptanceShortcuts(acceptWord: acceptanceBinding, acceptEntireSuggestion: fullAcceptanceShortcut)
    }

    /// Runs one transition over both accept shortcuts, then publishes and persists whichever side
    /// it changed. Routing every edit through here is what keeps the pair from being saved in a
    /// combination the transitions do not allow.
    private func updateAcceptanceShortcuts(_ transition: (inout AcceptanceShortcuts) -> Void) {
        var updated = acceptanceShortcuts
        transition(&updated)

        if fullAcceptanceShortcut != updated.acceptEntireSuggestion {
            fullAcceptanceShortcut = updated.acceptEntireSuggestion
            store.saveFullAcceptance(updated.acceptEntireSuggestion)
        }
        if acceptanceBinding != updated.acceptWord {
            acceptanceBinding = updated.acceptWord
            store.saveAcceptanceKey(updated.acceptWord)
        }
    }

    /// Binds Accept Entire Suggestion to a double press of the Accept Word key, replacing any
    /// one-press key in that slot. Ignored while Accept Word is unbound, since there is no key to
    /// press twice.
    func setDoubleTapFullAcceptance() {
        updateAcceptanceShortcuts { $0.recordDoubleTap() }
    }

    /// True when the double-tap binding can actually fire. It rides on the Accept Word key, so it
    /// is inert while that key is unbound.
    var isDoubleTapFullAcceptanceActive: Bool {
        acceptanceShortcuts.isDoubleTapActive
    }

    /// The Accept Entire Suggestion shortcut as users should read it: the one-press key, or the
    /// Accept Word key written twice ("Tab Tab").
    var fullAcceptanceDisplayLabel: String {
        acceptanceShortcuts.acceptEntireSuggestionDisplayLabel
    }

    /// Whether any shortcut accepts the whole suggestion, so views can offer Clear.
    var hasFullAcceptanceShortcut: Bool {
        acceptanceShortcuts.hasAcceptEntireSuggestionShortcut
    }

    /// Whether Accept Word still holds the factory key, so views can hide Reset.
    var isAcceptanceShortcutDefault: Bool {
        acceptanceShortcuts.isAcceptWordFactoryDefault
    }

    /// The Accept Word key offered to the Accept Entire Suggestion recorder as a double press, or
    /// `nil` while Accept Word is unbound.
    var doubleTapRecordingKey: SuggestionShortcutBindingSettings? {
        acceptanceShortcuts.doubleTapRecordingKey
    }

    func setShowsNextWordOnlyWhileTyping(_ enabled: Bool) {
        guard showsNextWordOnlyWhileTyping != enabled else { return }
        showsNextWordOnlyWhileTyping = enabled
        store.saveShowsNextWordOnlyWhileTyping(enabled)
    }

    func setTabAcceptSparks(_ enabled: Bool) {
        guard showsTabAcceptSparks != enabled else {
            return
        }
        showsTabAcceptSparks = enabled
        store.saveTabAcceptSparks(enabled)
    }

    func setGloballyEnabled(_ enabled: Bool) {
        guard isGloballyEnabled != enabled else {
            return
        }

        isGloballyEnabled = enabled
        store.saveGloballyEnabled(enabled)
    }

    /// Whether autocomplete is currently paused. Expired state is rejected synchronously too, so
    /// callers stay correct if the system delayed the timer while the Mac was asleep.
    var isTemporarilyPaused: Bool {
        pauseState?.isActive() == true
    }

    var pauseStatusText: String? {
        pauseState?.statusText()
    }

    func pauseSuggestions(for duration: SuggestionPauseDuration) {
        let newState = duration.pauseState()
        guard pauseState != newState else { return }

        pauseState = newState
        store.savePauseState(newState)
        schedulePauseExpirationIfNeeded()
    }

    /// Clears both disable mechanisms used by the menu-bar recovery action. This makes the single
    /// "Enable Cotabby" button reliable whether a pause or the older global switch disabled it.
    func enableCotabby() {
        clearPause()
        setGloballyEnabled(true)
    }

    func clearPause() {
        pauseExpirationTimer?.invalidate()
        pauseExpirationTimer = nil
        guard pauseState != nil else { return }

        pauseState = nil
        store.savePauseState(nil)
    }

    private func schedulePauseExpirationIfNeeded() {
        pauseExpirationTimer?.invalidate()
        pauseExpirationTimer = nil

        guard let expiration = pauseState?.expirationDate else { return }
        let interval = expiration.timeIntervalSinceNow
        guard interval > 0 else {
            clearPause()
            return
        }

        // The timer only publishes the state transition. The coordinator's existing settings-change
        // boundary owns cancellation while pausing and normal reconciliation when the pause ends.
        let timer = Timer(fire: expiration, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.clearPause()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pauseExpirationTimer = timer
    }

    func setSuggestInIntegratedTerminals(_ enabled: Bool) {
        guard suggestInIntegratedTerminals != enabled else {
            return
        }

        suggestInIntegratedTerminals = enabled
        store.saveSuggestInIntegratedTerminals(enabled)
    }

    func disableApplication(
        bundleIdentifier: String,
        displayName: String
    ) {
        guard let normalizedBundleIdentifier = SuggestionSettingsStore.normalizedBundleIdentifier(bundleIdentifier) else {
            return
        }

        let normalizedDisplayName = SuggestionSettingsStore.normalizedDisplayName(
            displayName,
            fallbackBundleIdentifier: normalizedBundleIdentifier
        )
        let rule = DisabledApplicationRule(
            bundleIdentifier: normalizedBundleIdentifier,
            displayName: normalizedDisplayName
        )
        let updatedRules = SuggestionSettingsStore.upserting(rule, into: disabledAppRules)

        guard disabledAppRules != updatedRules else {
            return
        }

        disabledAppRules = updatedRules
        store.saveDisabledAppRules(updatedRules)
    }

    func removeDisabledApplication(bundleIdentifier: String?) {
        guard let normalizedBundleIdentifier = SuggestionSettingsStore.normalizedBundleIdentifier(bundleIdentifier)
        else {
            return
        }

        let updatedRules = disabledAppRules.filter {
            $0.bundleIdentifier != normalizedBundleIdentifier
        }

        guard disabledAppRules != updatedRules else {
            return
        }

        disabledAppRules = updatedRules
        store.saveDisabledAppRules(updatedRules)
    }

    func isApplicationDisabled(bundleIdentifier: String?) -> Bool {
        guard let normalizedBundleIdentifier = SuggestionSettingsStore.normalizedBundleIdentifier(bundleIdentifier)
        else {
            return false
        }

        return disabledAppRules.contains {
            $0.bundleIdentifier == normalizedBundleIdentifier
        }
    }

    func setShowIndicator(_ show: Bool) {
        guard showIndicator != show else {
            return
        }

        showIndicator = show
        store.saveShowIndicator(show)
    }

    func setShowDevelopmentDebugOverlays(_ show: Bool) {
        guard showDevelopmentDebugOverlays != show else { return }
        showDevelopmentDebugOverlays = show
        store.saveShowDevelopmentDebugOverlays(show)
    }

    func setShowAcceptanceHint(_ show: Bool) {
        guard showAcceptanceHint != show else {
            return
        }

        showAcceptanceHint = show
        store.saveShowAcceptanceHint(show)
    }

    /// The key the ghost's hint shows: Accept Word, else the one-press Accept Entire Suggestion
    /// key, else nothing (also when the hint is turned off).
    var acceptanceHintLabel: String? {
        guard showAcceptanceHint else {
            return nil
        }
        if acceptanceBinding.isBound {
            return acceptanceBinding.label
        }
        let fullAccept = fullAcceptanceShortcut.keyBinding
        return fullAccept.isBound ? fullAccept.label : nil
    }

    func setCustomSuggestionTextColorHex(_ hex: String?) {
        let normalizedHex = SuggestionSettingsStore.normalizedHexString(hex)
        guard customSuggestionTextColorHex != normalizedHex else {
            return
        }

        customSuggestionTextColorHex = normalizedHex
        store.saveCustomSuggestionTextColorHex(normalizedHex)
    }

    func setGhostTextOpacity(_ opacity: Double) {
        let clamped = SuggestionSettingsStore.clampedGhostTextOpacity(opacity)
        guard ghostTextOpacity != clamped else {
            return
        }

        ghostTextOpacity = clamped
        store.saveGhostTextOpacity(clamped)
    }

    func setUserName(_ name: String) {
        guard userName != name else {
            return
        }

        userName = name
        store.saveUserName(name)
    }

    /// All extended-context mutations funnel through here so storage stays bounded: the body is
    /// hard-capped at `maximumExtendedContextCharacters` so a runaway paste cannot blow out the
    /// model's context window on every subsequent request. Whitespace is deliberately not trimmed,
    /// because the editor writes back on every keystroke and a trim would eat a trailing space.
    func setExtendedContext(_ context: String) {
        let normalized = SuggestionSettingsStore.normalizedExtendedContext(context)
        guard extendedContext != normalized else {
            return
        }

        extendedContext = normalized
        store.saveExtendedContext(normalized)
    }

    /// All language mutations funnel through here so storage stays normalized (trimmed, deduped,
    /// capped).
    func setLanguages(_ languages: [String]) {
        let normalized = LanguageCatalog.normalize(languages)
        guard responseLanguages != normalized else {
            return
        }

        responseLanguages = normalized
        store.saveResponseLanguages(normalized)
    }

    func addLanguage(_ language: String) {
        setLanguages(responseLanguages + [language])
    }

    func removeLanguage(_ language: String) {
        setLanguages(responseLanguages.filter { $0 != language })
    }

    /// Restores `LanguageCatalog.defaultLanguages`, the set a fresh install starts with.
    func resetLanguages() {
        setLanguages(LanguageCatalog.defaultLanguages)
    }

    func setAcceptanceKey(keyCode: CGKeyCode, modifiers: ShortcutModifierMask, label: String) {
        let binding = SuggestionShortcutBindingSettings(recordedKeyCode: keyCode, modifiers: modifiers, label: label)
        updateAcceptanceShortcuts { $0.recordAcceptWord(binding) }
    }

    func resetAcceptanceKey() {
        updateAcceptanceShortcuts { $0.resetAcceptWord() }
    }

    func clearAcceptanceKey() {
        updateAcceptanceShortcuts { $0.clearAcceptWord() }
    }

    func setFullAcceptanceKey(keyCode: CGKeyCode, modifiers: ShortcutModifierMask, label: String) {
        let binding = SuggestionShortcutBindingSettings(recordedKeyCode: keyCode, modifiers: modifiers, label: label)
        updateAcceptanceShortcuts { $0.recordAcceptEntireSuggestion(binding) }
    }

    func clearFullAcceptanceKey() {
        updateAcceptanceShortcuts { $0.clearAcceptEntireSuggestion() }
    }

    func setGlobalToggleKey(keyCode: CGKeyCode, modifiers: ShortcutModifierMask, label: String) {
        updateGlobalToggleBinding(
            SuggestionShortcutBindingSettings(recordedKeyCode: keyCode, modifiers: modifiers, label: label)
        )
    }

    func clearGlobalToggleKey() {
        updateGlobalToggleBinding(.unbound)
    }

    private func updateGlobalToggleBinding(_ binding: SuggestionShortcutBindingSettings) {
        guard globalToggleBinding != binding else {
            return
        }

        globalToggleBinding = binding
        store.saveGlobalToggleKey(binding)
    }

    // All stored state is thread-safe to release (Combine subjects, the value-typed store). The
    // nonisolated deinit prevents Swift from scheduling the teardown through the
    // back-deployment main-actor executor shim, which has a StopLookupScope bug on macOS 26.
    nonisolated deinit {}

    /// Convenience used by the hotkey callback. Wrapping the flip here keeps the InputMonitor
    /// closure trivial and gives the menu bar / tests a single entry point.
    func toggleGloballyEnabled() {
        if isTemporarilyPaused || !isGloballyEnabled {
            enableCotabby()
        } else {
            setGloballyEnabled(false)
        }
    }

    /// Returns the user-facing name of the shortcut action already bound to `(keyCode, modifiers)`,
    /// excluding `action` itself, or `nil` when the combo is free.
    ///
    /// This is the single source of truth the recorder consults before committing a new binding.
    /// Without it the global-toggle hotkey can silently collide with an accept key: the toggle tap
    /// is head-inserted but the accept tap (installed later while a suggestion is visible) sits ahead
    /// of it and consumes the shared key first, so the toggle never fires. Blocking the duplicate up
    /// front keeps every binding unambiguous. The disabled sentinel never conflicts — several actions
    /// may be left unbound at once.
    func conflictingShortcutName(
        keyCode: CGKeyCode,
        modifiers: ShortcutModifierMask,
        excluding action: ShortcutAction
    ) -> String? {
        guard keyCode != SuggestionSettingsStore.disabledKeyCode else { return nil }

        for other in ShortcutAction.allCases where other != action {
            if shortcutBinding(for: other).matches(keyCode: keyCode, modifiers: modifiers) {
                return other.displayName
            }
        }
        return nil
    }

    private func shortcutBinding(for action: ShortcutAction) -> SuggestionShortcutBindingSettings {
        switch action {
        case .acceptWord:
            return acceptanceBinding
        case .acceptEntireSuggestion:
            return fullAcceptanceShortcut.keyBinding
        case .toggleTabby:
            return globalToggleBinding
        }
    }
}

extension SuggestionSettingsModel: SuggestionSettingsProviding {
    var snapshotPublisher: AnyPublisher<SuggestionSettingsSnapshot, Never> {
        // Combine caps each operator at four upstreams, so related settings are grouped into
        // nested combiners. Every value is read from the emitted tuple rather than from `self`:
        // `@Published` publishes from `willSet`, so the model still holds the previous value while
        // a subscriber runs.
        let primary = Publishers.CombineLatest4(
            Publishers.CombineLatest4(
                Publishers.CombineLatest($isGloballyEnabled, $pauseState),
                $disabledAppRules,
                $selectedEngine,
                $suggestionTokenLimit
            ),
            Publishers.CombineLatest3($isFastModeEnabled, $mirrorPreference, $suppressCompletionsOnTypo),
            // Profile and language policy travel together because both affect a request without
            // changing presentation or timing.
            Publishers.CombineLatest($userName, $responseLanguages),
            Publishers.CombineLatest4(
                $debounceMilliseconds,
                $focusPollIntervalMilliseconds,
                // Typing choices travel together so the subscriber receives the incoming
                // @Published value, rather than re-reading the model before its setter completes.
                Publishers.CombineLatest($isMultiLineEnabled, $suggestWithinWords),
                $showsNextWordOnlyWhileTyping
            )
        )
        // What a press of an accept key does: whether a double tap takes the rest, and whether Tab
        // leaves single-line fields.
        let acceptance = Publishers.CombineLatest(
            $fullAcceptanceShortcut.map { $0.isDoubleTap },
            $tabLeavesSingleLineFields
        )
        return Publishers.CombineLatest3(
            primary,
            acceptance,
            Publishers.CombineLatest4(
                $extendedContext,
                $suggestInIntegratedTerminals,
                $isSurfaceContextEnabled,
                $isLowPowerModeAutoDisableEnabled
            )
        )
            .map { primaryTuple, acceptanceTuple, extendedContextTuple in
                let (combinedSettings, contextToggles, profile, timing) = primaryTuple
                let (globalState, disabledAppRules, engine, tokenLimit) = combinedSettings
                let (globallyEnabled, pauseState) = globalState
                let (fastModeEnabled, mirrorPreference, suppressOnTypo) = contextToggles
                let (userName, responseLanguages) = profile
                let (debounce, focusPoll, generationToggles, nextWordOnlyWhileTyping) = timing
                let (multiLine, suggestWithinWords) = generationToggles
                let (doubleTapAcceptsEntireSuggestion, tabLeavesSingleLineFields) = acceptanceTuple
                let (extendedContext, suggestInIntegratedTerminals, surfaceContextEnabled, lowPowerModeAutoDisableEnabled) =
                    extendedContextTuple
                return SuggestionSettingsSnapshot(
                    isGloballyEnabled: globallyEnabled,
                    isTemporarilyPaused: pauseState?.isActive() == true,
                    disabledAppBundleIdentifiers: Set(disabledAppRules.map(\.bundleIdentifier)),
                    suggestInIntegratedTerminals: suggestInIntegratedTerminals,
                    isLowPowerModeAutoDisableEnabled: lowPowerModeAutoDisableEnabled,
                    selectedEngine: engine,
                    suggestionTokenLimit: tokenLimit,
                    isSurfaceContextEnabled: surfaceContextEnabled,
                    userName: userName,
                    extendedContext: extendedContext,
                    responseLanguages: responseLanguages,
                    debounceMilliseconds: debounce,
                    focusPollIntervalMilliseconds: focusPoll,
                    isMultiLineEnabled: multiLine,
                    suggestWithinWords: suggestWithinWords,
                    showsNextWordOnlyWhileTyping: nextWordOnlyWhileTyping,
                    isFastModeEnabled: fastModeEnabled,
                    mirrorPreference: mirrorPreference,
                    suppressCompletionsOnTypo: suppressOnTypo,
                    doubleTapAcceptsEntireSuggestion: doubleTapAcceptsEntireSuggestion,
                    tabLeavesSingleLineFields: tabLeavesSingleLineFields
                )
            }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
}
