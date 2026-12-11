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
/// It is a thin observable facade over one value: `data`, the pure `SuggestionSettingsData`. Every
/// write goes through `set(_:_:)` (or `update`, for edits that touch several fields at once), which
/// normalizes the new value, persists only the fields that changed through `SuggestionSettingsStore`
/// and publishes it once. Readers name a field directly (`settings.isFastModeEnabled`) through
/// `@dynamicMemberLookup`, which forwards to `data`; observers subscribe to one field with
/// `publisher(for:)` or to the whole inference-facing state with `snapshotPublisher`.
///
/// `@dynamicMemberLookup` lets `settings.x` compile as `settings[dynamicMember: \.x]`, a key path
/// into `data`, so readers need no per-field forwarding property. It is read-only: the subscript
/// takes a `KeyPath`, so every write still has to go through `set` and its normalization.
@MainActor
@dynamicMemberLookup
final class SuggestionSettingsModel: ObservableObject {
    /// Every durable preference. `@Published` fires `objectWillChange` for SwiftUI and publishes
    /// from `willSet`, so a subscriber must use the emitted value rather than read this back.
    @Published private(set) var data: SuggestionSettingsData
    /// Non-secret change token that lets lifecycle observers react to Keychain updates without
    /// publishing the credential itself.
    @Published private(set) var endpointCredentialRevision: UInt64 = 0

    /// Owns the on-disk keys, defaults and writes. The facade holds one and routes every load and
    /// save through it.
    private let store: SuggestionSettingsStore
    private let endpointCredentialStore: OpenAICompatibleCredentialStoring

    /// Retained so `resetToDefaults` can re-resolve the same first-launch values the app shipped with
    /// (a few defaults, such as length, profile name and timing, come from here).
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
        self.store = store
        self.endpointCredentialStore = endpointCredentialStore
        self.configuration = configuration
        data = store.load(configuration: configuration)
        schedulePauseExpirationIfNeeded()
    }

    subscript<Value>(dynamicMember path: KeyPath<SuggestionSettingsData, Value>) -> Value {
        data[keyPath: path]
    }

    /// Writes one preference. A value outside its allowed range is normalized first (a token limit
    /// clamped, a color hex validated, extended context capped), and a write that changes nothing
    /// neither persists nor publishes.
    func set<Value: Equatable>(_ path: WritableKeyPath<SuggestionSettingsData, Value>, _ value: Value) {
        update { $0[keyPath: path] = value }
    }

    /// The current value of one preference, then each distinct change. Values come from the emitted
    /// `data`, so a subscriber never sees the previous value that `willSet` leaves on the model.
    func publisher<Value: Equatable>(for path: KeyPath<SuggestionSettingsData, Value>) -> AnyPublisher<Value, Never> {
        $data.map(path).removeDuplicates().eraseToAnyPublisher()
    }

    /// Applies `change`, normalizes, persists the changed fields and publishes the result once, so
    /// observers never see half of an edit that spans several fields.
    private func update(_ change: (inout SuggestionSettingsData) -> Void) {
        var updated = data
        change(&updated)
        updated = SuggestionSettingsStore.normalized(updated)
        guard updated != data else {
            return
        }
        store.save(updated, changedFrom: data)
        data = updated
    }

    /// Restores every preference this facade owns to its first-launch default and persists the reset.
    /// Scope matches the store's resettable rows: unrelated app state (onboarding, the usage
    /// statistics, the login-item flag) is left untouched, and so is menu bar icon visibility.
    func resetToDefaults() {
        data = store.resetToDefaults(configuration: configuration)
        do {
            try endpointCredentialStore.deleteAPIKey()
            endpointCredentialRevision &+= 1
        } catch {
            CotabbyLogger.app.error("Failed to clear endpoint API key during settings reset: \(error.localizedDescription)")
        }
        schedulePauseExpirationIfNeeded()
    }

    var snapshot: SuggestionSettingsSnapshot {
        Self.snapshot(of: data)
    }

    private static func snapshot(of settings: SuggestionSettingsData) -> SuggestionSettingsSnapshot {
        SuggestionSettingsSnapshot(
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
            tabLeavesSingleLineFields: settings.shortcuts.tabLeavesSingleLineFields,
            fillInTheMiddleOffModels: settings.engine.fillInTheMiddleOffModels,
            pinyinSuggestions: settings.completion.pinyinSuggestions
        )
    }

    var openAICompatibleConfiguration: OpenAICompatibleEndpointConfiguration {
        get throws {
            try OpenAICompatibleEndpointConfiguration(
                baseURLString: data.engine.openAICompatibleBaseURL,
                modelName: data.engine.openAICompatibleModelName,
                apiMode: data.engine.openAICompatibleAPIMode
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

    /// Whether the local runtime should keep its model loaded: only the Open Source engine uses it,
    /// and an endpoint runs its own model, so a resident GGUF would only double memory use. Read
    /// this outside a `data` sink; inside one, use `localRuntimeResidencyPublisher`.
    var keepsLocalRuntimeLoaded: Bool {
        data.engine.selectedEngine == .llamaOpenSource
    }

    /// Emits the residency decision whenever the engine changes, starting with the current value.
    var localRuntimeResidencyPublisher: AnyPublisher<Bool, Never> {
        publisher(for: \.engine.selectedEngine)
            .map { $0 == .llamaOpenSource }
            .eraseToAnyPublisher()
    }

    // MARK: - Accept shortcuts

    var acceptanceKeyCode: CGKeyCode { data.shortcuts.acceptance.keyCode }
    var acceptanceKeyModifiers: ShortcutModifierMask { data.shortcuts.acceptance.modifiers }
    var acceptanceKeyLabel: String { data.shortcuts.acceptance.label }

    /// The one-press Accept Entire Suggestion key, unbound while the slot is empty or holds the
    /// double tap.
    var fullAcceptanceKeyCode: CGKeyCode { data.shortcuts.fullAcceptance.keyBinding.keyCode }
    var fullAcceptanceKeyModifiers: ShortcutModifierMask { data.shortcuts.fullAcceptance.keyBinding.modifiers }
    var fullAcceptanceKeyLabel: String { data.shortcuts.fullAcceptance.keyBinding.label }

    /// Whether Accept Entire Suggestion is bound to a quick double press of the Accept Word key.
    var doubleTapAcceptsEntireSuggestion: Bool { data.shortcuts.fullAcceptance.isDoubleTap }

    var globalToggleKeyCode: CGKeyCode { data.shortcuts.globalToggle.keyCode }
    var globalToggleKeyModifiers: ShortcutModifierMask { data.shortcuts.globalToggle.modifiers }
    var globalToggleKeyLabel: String { data.shortcuts.globalToggle.label }

    private var acceptanceShortcuts: AcceptanceShortcuts {
        AcceptanceShortcuts(acceptWord: data.shortcuts.acceptance, acceptEntireSuggestion: data.shortcuts.fullAcceptance)
    }

    /// Runs one transition over both accept shortcuts and stores both sides in one update. Routing
    /// every edit through here is what keeps the pair from being saved in a combination the
    /// transitions do not allow.
    private func updateAcceptanceShortcuts(_ transition: (inout AcceptanceShortcuts) -> Void) {
        var updated = acceptanceShortcuts
        transition(&updated)
        update {
            $0.shortcuts.acceptance = updated.acceptWord
            $0.shortcuts.fullAcceptance = updated.acceptEntireSuggestion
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

    /// Whether autocomplete is currently paused. Expired state is rejected synchronously too, so
    /// callers stay correct if the system delayed the timer while the Mac was asleep.
    var isTemporarilyPaused: Bool {
        data.general.pauseState?.isActive() == true
    }

    var pauseStatusText: String? {
        data.general.pauseState?.statusText()
    }

    func pauseSuggestions(for duration: SuggestionPauseDuration) {
        set(\.general.pauseState, duration.pauseState())
        schedulePauseExpirationIfNeeded()
    }

    /// Clears both disable mechanisms used by the menu-bar recovery action. This makes the single
    /// "Enable Cotabby" button reliable whether a pause or the older global switch disabled it.
    func enableCotabby() {
        clearPause()
        set(\.general.isGloballyEnabled, true)
    }

    func clearPause() {
        pauseExpirationTimer?.invalidate()
        pauseExpirationTimer = nil
        set(\.general.pauseState, nil)
    }

    private func schedulePauseExpirationIfNeeded() {
        pauseExpirationTimer?.invalidate()
        pauseExpirationTimer = nil

        guard let expiration = data.general.pauseState?.expirationDate else { return }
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

    /// Convenience used by the hotkey callback. Wrapping the flip here keeps the InputMonitor
    /// closure trivial and gives the menu bar / tests a single entry point.
    func toggleGloballyEnabled() {
        if isTemporarilyPaused || !data.general.isGloballyEnabled {
            enableCotabby()
        } else {
            set(\.general.isGloballyEnabled, false)
        }
    }

    // MARK: - Disabled apps

    func disableApplication(
        bundleIdentifier: String,
        displayName: String
    ) {
        guard let normalizedBundleIdentifier = SuggestionSettingsStore.normalizedBundleIdentifier(bundleIdentifier) else {
            return
        }

        let rule = DisabledApplicationRule(
            bundleIdentifier: normalizedBundleIdentifier,
            displayName: SuggestionSettingsStore.normalizedDisplayName(
                displayName,
                fallbackBundleIdentifier: normalizedBundleIdentifier
            )
        )
        set(\.general.disabledAppRules, SuggestionSettingsStore.upserting(rule, into: data.general.disabledAppRules))
    }

    func removeDisabledApplication(bundleIdentifier: String?) {
        guard let normalizedBundleIdentifier = SuggestionSettingsStore.normalizedBundleIdentifier(bundleIdentifier)
        else {
            return
        }

        set(\.general.disabledAppRules, data.general.disabledAppRules.filter {
            $0.bundleIdentifier != normalizedBundleIdentifier
        })
    }

    func isApplicationDisabled(bundleIdentifier: String?) -> Bool {
        guard let normalizedBundleIdentifier = SuggestionSettingsStore.normalizedBundleIdentifier(bundleIdentifier)
        else {
            return false
        }

        return data.general.disabledAppRules.contains {
            $0.bundleIdentifier == normalizedBundleIdentifier
        }
    }

    // MARK: - Hint and languages

    /// The key the ghost's hint shows: Accept Word, else the one-press Accept Entire Suggestion
    /// key, else nothing (also when the hint is turned off).
    var acceptanceHintLabel: String? {
        guard data.presentation.showAcceptanceHint else {
            return nil
        }
        if data.shortcuts.acceptance.isBound {
            return data.shortcuts.acceptance.label
        }
        let fullAccept = data.shortcuts.fullAcceptance.keyBinding
        return fullAccept.isBound ? fullAccept.label : nil
    }

    func addLanguage(_ language: String) {
        set(\.context.responseLanguages, data.context.responseLanguages + [language])
    }

    func removeLanguage(_ language: String) {
        set(\.context.responseLanguages, data.context.responseLanguages.filter { $0 != language })
    }

    /// Restores `LanguageCatalog.defaultLanguages`, the set a fresh install starts with.
    func resetLanguages() {
        set(\.context.responseLanguages, LanguageCatalog.defaultLanguages)
    }

    // MARK: - Shortcut recording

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
        set(
            \.shortcuts.globalToggle,
            SuggestionShortcutBindingSettings(recordedKeyCode: keyCode, modifiers: modifiers, label: label)
        )
    }

    func clearGlobalToggleKey() {
        set(\.shortcuts.globalToggle, .unbound)
    }

    // All stored state is thread-safe to release (Combine subjects, the value-typed store). The
    // nonisolated deinit prevents Swift from scheduling the teardown through the
    // back-deployment main-actor executor shim, which has a StopLookupScope bug on macOS 26.
    nonisolated deinit {}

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
            return data.shortcuts.acceptance
        case .acceptEntireSuggestion:
            return data.shortcuts.fullAcceptance.keyBinding
        case .toggleTabby:
            return data.shortcuts.globalToggle
        }
    }
}

extension SuggestionSettingsModel: SuggestionSettingsProviding {
    /// Every inference-facing setting as one value, re-published only when it differs.
    var snapshotPublisher: AnyPublisher<SuggestionSettingsSnapshot, Never> {
        $data
            .map(Self.snapshot(of:))
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
}
