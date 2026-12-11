import Foundation

/// File overview:
/// Defines the product-facing engine choices for Cotabby's autocomplete pipeline.
/// This file exists because "which engine is active?" is a domain concept, not a UI-only detail.
///
/// The important architectural distinction is:
/// - a local GGUF file is a model option inside the llama runtime
/// - the local runtime vs. a configured endpoint is an engine choice above the runtime layer
///
/// Apple Intelligence was an engine until Dec 5, 2026 (decided after it scored 10% next-word
/// accuracy against 32% for Qwen3.5 2B on the real failure set). A saved `appleIntelligence` value no
/// longer decodes, so the settings store reads it as the Open Source default.
enum SuggestionEngineKind: String, CaseIterable, Equatable, Hashable, Sendable, Identifiable {
    case llamaOpenSource
    case openAICompatible

    var id: String { rawValue }

    var displayLabel: String {
        switch self {
        case .llamaOpenSource:
            return "Open Source"
        case .openAICompatible:
            return "Local Endpoint"
        }
    }

    /// Canonical SF Symbol for the engine, following the `CotabbyPermissionKind.systemImageName`
    /// precedent: one source so onboarding, the Settings Home status card, and any future surface
    /// render the same engine with the same glyph.
    var systemImageName: String {
        switch self {
        case .llamaOpenSource:
            return "cpu.fill"
        case .openAICompatible:
            return "network"
        }
    }

    var supportsLocalModelManagement: Bool {
        switch self {
        case .llamaOpenSource:
            return true
        case .openAICompatible:
            return false
        }
    }

}

/// A user-authored app blocklist entry.
///
/// The bundle identifier is the durable identity used by the suggestion pipeline. The display name
/// is saved only so Settings can show a readable list without having to resolve installed
/// applications again on every launch.
nonisolated struct DisabledApplicationRule: Codable, Equatable, Identifiable, Sendable {
    let bundleIdentifier: String
    let displayName: String

    var id: String { bundleIdentifier }
}

/// A compact snapshot of the autocomplete settings the coordinator actually needs at generation
/// time. Keeping this as a value type makes change detection simple and deterministic.
struct SuggestionSettingsSnapshot: Equatable, Sendable {
    let isGloballyEnabled: Bool
    /// Resolved live pause state. Timed pauses publish `false` when their expiration fires.
    let isTemporarilyPaused: Bool
    let disabledAppBundleIdentifiers: Set<String>
    /// When false (the default), ghost text is suppressed in integrated terminals (VS Code / Cursor
    /// xterm.js surfaces). Power users can opt back in. Travels in the snapshot so the availability
    /// gate sees the live value alongside the other "where Cotabby runs" rules.
    let suggestInIntegratedTerminals: Bool
    /// Whether the availability gate pauses suggestions during Low Power Mode.
    let isLowPowerModeAutoDisableEnabled: Bool
    let selectedEngine: SuggestionEngineKind
    /// How many tokens of a suggestion the ghost may show (see `SuggestionLength`).
    let suggestionTokenLimit: Int
    /// When true (the default), the request factory may condition prompts on the focused surface
    /// (app class, window title, web domain, field placeholder). Travels in the snapshot so
    /// generation uses the same value the Settings UI shows.
    let isSurfaceContextEnabled: Bool
    /// User-authored profile data for Cotabby's base-model completion prompt.
    /// This travels in the snapshot so generation uses the same value the Settings UI shows.
    let userName: String
    /// Free-form glossary / terminology / style notes pasted by the user in the Extended Context
    /// settings pane. Already trimmed and length-capped by `SuggestionSettingsModel`; empty string
    /// when the user has not set it. Travels in the snapshot so generation reflects the live value.
    let extendedContext: String
    /// The languages the user has declared they write in. Used to build a soft prompt hint; an empty
    /// set emits no directive (the renderers then just match the surrounding text). Never forces a
    /// language, so a code-switcher's other languages are preserved.
    let responseLanguages: [String]
    let debounceMilliseconds: Int
    let focusPollIntervalMilliseconds: Int
    let isMultiLineEnabled: Bool
    /// Whether new suggestions may start inside an unfinished word. The coordinator reads this
    /// request-timing policy from its current snapshot; matching an already visible tail remains
    /// independent so turning it off does not make ghost text disappear while the user follows it.
    let suggestWithinWords: Bool
    /// While the user types fast, suggestions offer only their next word until a pause or a Tab
    /// (`SuggestionInteractionState.holdFollowingWords`). Display only.
    let showsNextWordOnlyWhileTyping: Bool
    /// When true, the screenshot/OCR visual-context pipeline is skipped entirely for lower-latency
    /// suggestions. Defaults to false. Only affects visual context — predictions still run.
    let isFastModeEnabled: Bool
    /// User preference for how suggestions are presented (inline ghost text vs popup card vs auto
    /// based on caret geometry quality). Travels in the snapshot so consumers can react to changes
    /// without subscribing to the settings model directly.
    let mirrorPreference: MirrorPreference
    /// When true, Cotabby checks the committed word with `NSSpellChecker` and hides the normal
    /// continuation when it looks misspelled. Travels in the snapshot so the prediction gate reads
    /// the live value without subscribing to the settings model directly.
    let suppressCompletionsOnTypo: Bool
    /// When true, a second press of the Accept Word key within `DoubleTapAcceptanceState.window`
    /// accepts the rest of the suggestion. Travels in the snapshot so the acceptance path reads the
    /// live value without subscribing to the settings model.
    let doubleTapAcceptsEntireSuggestion: Bool
    /// When true, a plain Tab bound to Accept Word passes through to the host in single-line fields,
    /// so form navigation keeps working. See `SuggestionShortcutSettings.tabLeavesSingleLineFields`.
    let tabLeavesSingleLineFields: Bool
    /// Models trained for fill-in-the-middle that the user switched its prompt off for
    /// (`SuggestionEngineSettings.fillInTheMiddleOffModels`).
    var fillInTheMiddleOffModels: [String] = []
    /// Suggestions while the user composes pinyin in a Chinese input method, and the scheme they
    /// type syllables in (`SuggestionCompletionSettings.pinyinSuggestions`).
    var pinyinSuggestions: PinyinSuggestionMode = .off
}
