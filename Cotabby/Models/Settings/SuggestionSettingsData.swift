import CoreGraphics
import Foundation

/// Process-level enablement and host-application policy.
///
/// This value lives for as long as a loaded settings snapshot. It has no persistence behavior of
/// its own; `SuggestionSettingsStore` maps the fields to the existing UserDefaults keys. Each
/// field's initial value is its first-launch default, which the store keeps for an absent key.
struct SuggestionGeneralSettings: Equatable {
    var isGloballyEnabled = true
    var pauseState: SuggestionPauseState?
    /// The store replaces this with `SuggestionSettingsStore.defaultDisabledAppRules` until the user
    /// saves a list of their own.
    var disabledAppRules: [DisabledApplicationRule] = []
    /// Off: a terminal's own completion and history conflict with ghost text.
    var suggestInIntegratedTerminals = false
    var isDebugRecordingEnabled = false
    /// Whether suggestions pause while Low Power Mode is active.
    var isLowPowerModeAutoDisableEnabled = true
}

/// Backend selection, endpoint configuration, and power-source routing.
struct SuggestionEngineSettings: Equatable {
    var selectedEngine = SuggestionEngineKind.llamaOpenSource
    var openAICompatibleBaseURL = OpenAICompatibleEndpointConfiguration.defaultBaseURLString
    var openAICompatibleModelName = ""
    var openAICompatibleAPIMode = OpenAICompatibleAPIMode.chatCompletions
    /// Models trained for fill-in-the-middle (`RuntimeModelCatalog.isFillInTheMiddleTrained`) that
    /// the user switched the fill-in-the-middle prompt off for; the others use it. Other models
    /// always get the normal prompt.
    var fillInTheMiddleOffModels: [String] = []
}

/// Completion length, timing, streaming, and acceptance behavior.
struct SuggestionCompletionSettings: Equatable {
    /// How many tokens of a suggestion the ghost may show (see `SuggestionLength`).
    var suggestionTokenLimit: Int
    var debounceMilliseconds: Int
    var focusPollIntervalMilliseconds: Int
    var isMultiLineEnabled = false
    /// Controls when new generation may start; a visible suggestion still follows matching typing.
    var suggestWithinWords = true
    /// While the user types fast, the ghost offers only the next word; the rest shows once they pause
    /// or take a word with Tab. Display only: generation is the same either way.
    var showsNextWordOnlyWhileTyping: Bool = true
    /// Off: suggestions while composing pinyin in a Chinese input method are an experiment the user
    /// turns on, choosing how they type syllables (`PinyinSuggestionMode`).
    var pinyinSuggestions = PinyinSuggestionMode.off
}

/// Optional request context and user-authored personalization.
struct SuggestionContextSettings: Equatable {
    /// On: knowing the app, window, domain and field keeps suggestions on topic, and the data never
    /// leaves the Mac.
    var isSurfaceContextEnabled = true
    /// Off: fast mode turns the visual-context pipeline off.
    var isFastModeEnabled = false
    var userName: String
    var responseLanguages = LanguageCatalog.defaultLanguages
    /// User-authored glossary and style notes, capped at
    /// `SuggestionSettingsStore.maximumExtendedContextCharacters`.
    var extendedContext = ""
}

/// The typo pause: whether a misspelled finished word hides suggestions.
struct SuggestionCorrectionSettings: Equatable {
    var suppressCompletionsOnTypo = true
}

/// Overlay, indicator, menu-bar, and transition presentation.
struct SuggestionPresentationSettings: Equatable {
    var showIndicator = true
    var showAcceptanceHint = true
    var customSuggestionTextColorHex: String?
    var ghostTextOpacity = SuggestionSettingsStore.defaultGhostTextOpacity
    /// Hiding the status item never quits the accessory app; launching it again opens Settings.
    var isMenuBarIconVisible = true
    /// `.auto` keeps the inline ghost wherever the host reports a trustworthy caret.
    var mirrorPreference = MirrorPreference.auto
    /// Throws a few sparks off each word a Tab accepts (`TabAcceptEffect`). Off by default.
    var showsTabAcceptSparks: Bool = false
    /// UI-only developer preference. Release builds ignore it; it never enters inference snapshots.
    var showDevelopmentDebugOverlays: Bool = false
}

/// One complete physical key binding. Keeping key code, modifiers, and label together prevents a
/// domain value from representing a half-updated shortcut.
struct SuggestionShortcutBindingSettings: Codable, Equatable, Sendable {
    var keyCode: CGKeyCode
    var modifiers: ShortcutModifierMask
    var label: String
}

/// The independently configurable shortcut actions.
struct SuggestionShortcutSettings: Equatable {
    var acceptance = SuggestionShortcutBindingSettings.defaultAcceptWord
    /// One-press key, double tap of Accept Word, or nothing. The store reads and writes it as the
    /// key triple plus the double-tap flag earlier builds persisted. Unbound by default.
    var fullAcceptance = FullAcceptanceShortcut.unbound
    /// Unbound by default, so its listener tap is never installed until the user opts in.
    var globalToggle = SuggestionShortcutBindingSettings.unbound
    /// When true and Accept Word is plain Tab, Tab in a single-line field (an HTML `<input>`, an
    /// `NSTextField`) is left to the host, so it moves to the next field as it would without
    /// Cotabby. Accept Entire Suggestion still accepts there.
    var tabLeavesSingleLineFields: Bool = false
}

/// Pure domain representation of every durable suggestion preference.
///
/// Persistence keys remain flat for compatibility, while this in-memory value is grouped by the
/// subsystem that owns each decision. The read-only flat properties below let readers of
/// `SuggestionSettingsModel` name a field without knowing which domain owns it; writes go through
/// the owning domain's key path so a field has exactly one mutable path.
struct SuggestionSettingsData: Equatable {
    var general = SuggestionGeneralSettings()
    var engine = SuggestionEngineSettings()
    var completion: SuggestionCompletionSettings
    var context: SuggestionContextSettings
    var correction = SuggestionCorrectionSettings()
    var presentation = SuggestionPresentationSettings()
    var shortcuts = SuggestionShortcutSettings()
}

extension SuggestionSettingsData {
    /// The settings of a fresh install: every field at its first-launch default. The few defaults
    /// the app's configuration chooses (length, timing, profile name) come from `configuration`.
    init(configuration: SuggestionConfiguration) {
        self.init(
            completion: SuggestionCompletionSettings(
                suggestionTokenLimit: configuration.defaultSuggestionTokenLimit,
                debounceMilliseconds: configuration.debounceMilliseconds,
                focusPollIntervalMilliseconds: configuration.focusPollIntervalMilliseconds
            ),
            context: SuggestionContextSettings(userName: configuration.defaultUserName ?? "")
        )
    }
}

extension SuggestionSettingsData {
    var isGloballyEnabled: Bool { general.isGloballyEnabled }

    var pauseState: SuggestionPauseState? { general.pauseState }

    var disabledAppRules: [DisabledApplicationRule] { general.disabledAppRules }

    var suggestInIntegratedTerminals: Bool { general.suggestInIntegratedTerminals }

    var isDebugRecordingEnabled: Bool { general.isDebugRecordingEnabled }

    var isLowPowerModeAutoDisableEnabled: Bool { general.isLowPowerModeAutoDisableEnabled }

    var selectedEngine: SuggestionEngineKind { engine.selectedEngine }

    var openAICompatibleBaseURL: String { engine.openAICompatibleBaseURL }

    var openAICompatibleModelName: String { engine.openAICompatibleModelName }

    var openAICompatibleAPIMode: OpenAICompatibleAPIMode { engine.openAICompatibleAPIMode }

    var fillInTheMiddleOffModels: [String] { engine.fillInTheMiddleOffModels }

    var suggestionTokenLimit: Int { completion.suggestionTokenLimit }

    var debounceMilliseconds: Int { completion.debounceMilliseconds }

    var focusPollIntervalMilliseconds: Int { completion.focusPollIntervalMilliseconds }

    var isMultiLineEnabled: Bool { completion.isMultiLineEnabled }

    var suggestWithinWords: Bool { completion.suggestWithinWords }

    var showsNextWordOnlyWhileTyping: Bool { completion.showsNextWordOnlyWhileTyping }

    var pinyinSuggestions: PinyinSuggestionMode { completion.pinyinSuggestions }

    var isSurfaceContextEnabled: Bool { context.isSurfaceContextEnabled }

    var isFastModeEnabled: Bool { context.isFastModeEnabled }

    var userName: String { context.userName }

    var responseLanguages: [String] { context.responseLanguages }

    var extendedContext: String { context.extendedContext }

    var suppressCompletionsOnTypo: Bool { correction.suppressCompletionsOnTypo }

    var showIndicator: Bool { presentation.showIndicator }

    var showAcceptanceHint: Bool { presentation.showAcceptanceHint }

    var customSuggestionTextColorHex: String? { presentation.customSuggestionTextColorHex }

    var ghostTextOpacity: Double { presentation.ghostTextOpacity }

    var isMenuBarIconVisible: Bool { presentation.isMenuBarIconVisible }

    var mirrorPreference: MirrorPreference { presentation.mirrorPreference }

    var showsTabAcceptSparks: Bool { presentation.showsTabAcceptSparks }

    var showDevelopmentDebugOverlays: Bool { presentation.showDevelopmentDebugOverlays }

    var acceptanceBinding: SuggestionShortcutBindingSettings { shortcuts.acceptance }

    var fullAcceptanceShortcut: FullAcceptanceShortcut { shortcuts.fullAcceptance }

    var globalToggleBinding: SuggestionShortcutBindingSettings { shortcuts.globalToggle }

    var tabLeavesSingleLineFields: Bool { shortcuts.tabLeavesSingleLineFields }
}
