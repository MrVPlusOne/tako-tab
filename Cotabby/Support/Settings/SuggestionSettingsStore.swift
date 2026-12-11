import CoreGraphics
import Foundation

/// File overview:
/// Loads and persists `SuggestionSettingsData` against `UserDefaults`. This is the only type that
/// knows the on-disk keys and how each stored value reads back.
///
/// Every preference is one row of `settings`, a table of `SettingKey`s: the field it fills, the
/// keys it owns, how it reads and writes, and how its value is kept in range. Load, save, change
/// detection and reset all walk that one table, so a new preference is one new row rather than a
/// key constant, a load branch, a save method, a write-back line and a reset entry. The pure default
/// constants, limits and value normalizers live here too, so the settings model, the store and the
/// Settings UI all read one definition of each.
///
/// The store is a value type with no state of its own besides the `UserDefaults` it writes to;
/// `SuggestionSettingsModel` owns one for the app's lifetime and tests make their own against an
/// isolated suite.
struct SuggestionSettingsStore {
    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults) {
        self.userDefaults = userDefaults
    }

    // MARK: - Public defaults and limits (also read by the Settings UI)

    static let defaultAcceptanceKeyCode: CGKeyCode = 48
    static let defaultAcceptanceKeyLabel = "Tab"
    /// A key code that will never match a real keyboard event, used to represent "no keybind".
    static let disabledKeyCode: CGKeyCode = CGKeyCode(UInt16.max)
    static let disabledKeyLabel = "None"
    /// `kVK_ANSI_Grave` — the `~`/`` ` `` key in the keyboard's top-left corner. Older builds bound
    /// Accept Entire Suggestion to plain `` ` `` by default; the one-time migration below clears that
    /// shipped default so typing inline code (backticks) no longer triggers full acceptance unless the
    /// user explicitly binds it again.
    private static let legacyDefaultFullAcceptanceKeyCode: CGKeyCode = 50
    private static let currentFullAcceptanceDefaultRevision = 1

    /// Floor kept above zero so ghost text can be faded but never made fully invisible (which would
    /// look like the suggestion engine is broken). 100% is the out-of-box default.
    static let minimumGhostTextOpacity: Double = 0.3
    static let maximumGhostTextOpacity: Double = 1.0
    static let defaultGhostTextOpacity: Double = 1.0
    static let ghostTextOpacityStep: Double = 0.1

    /// Hard upper bound on the persisted Extended Context blob, in characters. Sized to match what the
    /// engines actually consume rather than what they can store: the OSS base path renders this as a
    /// budgeted "notes" section (`BaseCompletionPromptRenderer`, `maxChars` 1300) inside a 2400-char
    /// prompt, so a larger cap would just be clipped on-device instead of used. ~1200 chars (~300
    /// tokens) is a meaningful glossary or style guide that still leaves room for the prefix and other
    /// context. Keep this
    /// at or below the notes section's `maxChars` minus its label so the full blob survives on the OSS
    /// path. Larger pastes are truncated at write time so the cost is bounded on every request.
    static let maximumExtendedContextCharacters: Int = 1_200

    /// Apps Cotabby starts disabled in: code editors that draw their own inline completions, show
    /// completion menus and auto-close brackets, so a second ghost on top of theirs fights them and
    /// a word-at-a-time prediction is the wrong shape for code. They are ordinary rules once loaded:
    /// an install that has never saved its disabled-app list starts with these, and from then on the
    /// user's own list (with any of these removed or others added) is what persists. Bundle
    /// identifiers rather than names so every reader keeps matching on one key.
    static let defaultDisabledAppRules: [DisabledApplicationRule] = [
        DisabledApplicationRule(bundleIdentifier: "com.microsoft.VSCode", displayName: "Visual Studio Code"),
        DisabledApplicationRule(
            bundleIdentifier: "com.microsoft.VSCodeInsiders",
            displayName: "Visual Studio Code - Insiders"
        ),
        DisabledApplicationRule(bundleIdentifier: "com.vscodium", displayName: "VSCodium"),
        DisabledApplicationRule(bundleIdentifier: "com.todesktop.230313mzl4w4u92", displayName: "Cursor"),
        DisabledApplicationRule(bundleIdentifier: "com.exafunction.windsurf", displayName: "Windsurf"),
        DisabledApplicationRule(bundleIdentifier: "com.google.antigravity", displayName: "Antigravity"),
        DisabledApplicationRule(bundleIdentifier: "dev.zed.Zed", displayName: "Zed"),
        DisabledApplicationRule(bundleIdentifier: "com.apple.dt.Xcode", displayName: "Xcode"),
        DisabledApplicationRule(bundleIdentifier: "com.sublimetext.4", displayName: "Sublime Text"),
        DisabledApplicationRule(bundleIdentifier: "com.google.android.studio", displayName: "Android Studio"),
        DisabledApplicationRule(bundleIdentifier: "com.jetbrains.intellij", displayName: "IntelliJ IDEA"),
        DisabledApplicationRule(bundleIdentifier: "com.jetbrains.intellij.ce", displayName: "IntelliJ IDEA CE"),
        DisabledApplicationRule(bundleIdentifier: "com.jetbrains.pycharm", displayName: "PyCharm"),
        DisabledApplicationRule(bundleIdentifier: "com.jetbrains.pycharm.ce", displayName: "PyCharm CE"),
        DisabledApplicationRule(bundleIdentifier: "com.jetbrains.WebStorm", displayName: "WebStorm"),
        DisabledApplicationRule(bundleIdentifier: "com.jetbrains.goland", displayName: "GoLand"),
        DisabledApplicationRule(bundleIdentifier: "com.jetbrains.CLion", displayName: "CLion"),
        DisabledApplicationRule(bundleIdentifier: "com.jetbrains.rustrover", displayName: "RustRover")
    ]

    /// Retired settings, removed from defaults on load (see `load`) so nothing stale applies if a key
    /// is ever reused: the ghost size settings (the ghost is drawn at the host's text size), and, from
    /// the Dec 5, 2026 settings overhaul, Add Space After Accepting, Automatically Fix Typos and the
    /// inline emoji picker (its switch, skin tone, people style and usage history), the Apple
    /// Intelligence language-fallback switches, which went with the engine, and the word-count length
    /// and the indicator's on/off flag, which the token limit and the indicator mode replaced; and
    /// the global fill-in-the-middle switch, which became per model on Dec 9, 2026.
    static let retiredDefaultsKeys = [
        "cotabbyGhostTextSizeMultiplier", "cotabbyGhostFontSizeFloor", "cotabbyGhostFontSizeCeiling",
        "cotabbyMatchesHostTextSize",
        "cotabbyAddSpaceAfterAccept", "cotabbyAutomaticallyFixTypos",
        "cotabbyEmojiPickerEnabled", "cotabbyPreferredEmojiSkinTone", "cotabbyPreferredEmojiGender", "cotabbyEmojiUsage",
        "cotabbyStreamSuggestionsWhileGenerating", "cotabbyPredictAheadWhileTyping",
        "cotabbyFadeInSuggestions", "cotabbyFadeInDurationSeconds", "cotabbyFadeInDurationDefaultRevision",
        "cotabbyGhostTextBold", "cotabbyGhostTextItalic", "cotabbyMacroExpansionEnabled",
        "cotabbyOfferTypoCorrections", "cotabbyEnabledSpellingDictionaryCodes", "cotabbyCustomRules",
        "cotabbyAcceptanceGranularity", "cotabbyPerAppShortcutOverrides",
        "cotabbyPowerBasedModelSwitchingEnabled", "cotabbyBatteryEngine", "cotabbyBatteryModelFilename",
        "cotabbyBatteryEndpointModelName", "cotabbyPluggedInEngine", "cotabbyPluggedInModelFilename",
        "cotabbyPluggedInEndpointModelName",
        "cotabbyAppleLanguageFallbackEnabled", "cotabbyKeepFallbackModelLoaded",
        "cotabbySelectedWordCountPreset", "cotabbyUsingCustomWordCountRange",
        "cotabbyCustomWordCountLowWords", "cotabbyCustomWordCountHighWords", "cotabbyShowCaretIndicator",
        "cotabbyFillInTheMiddleEnabled"
    ]

    /// Shared with `CotabbyApp` because SwiftUI's scene-level `@AppStorage` is what invalidates the
    /// `MenuBarExtra` insertion binding when the settings model writes this preference.
    static let menuBarIconVisibleDefaultsKey = "cotabbyMenuBarIconVisible"

    // MARK: - The table

    /// Every persisted preference, one row each. Key strings are the ones every shipped build used;
    /// renaming one orphans existing users' choices.
    static let settings: [SettingKey] = [
        .value(\.general.isGloballyEnabled, "cotabbyGloballyEnabled"),
        .field(
            \.general.pauseState, keys: ["cotabbySuggestionPauseState"],
            // An expired pause is dropped on read, so a Mac that slept past the deadline never comes
            // back in a stale disabled state.
            read: { defaults, _ in
                defaults.data(forKey: "cotabbySuggestionPauseState")
                    .flatMap { try? JSONDecoder().decode(SuggestionPauseState.self, from: $0) }?
                    .activeState()
            },
            write: { pauseState, defaults in
                let encoded = pauseState.flatMap { try? JSONEncoder().encode($0) }
                defaults.set(encoded, forKey: "cotabbySuggestionPauseState")
            }
        ),
        .field(
            \.general.disabledAppRules, keys: ["cotabbyDisabledAppRules"],
            // A missing key means "never chosen" and starts from `defaultDisabledAppRules`; an
            // empty list is a real choice and stays empty.
            read: { defaults, _ in
                guard let data = defaults.data(forKey: "cotabbyDisabledAppRules") else {
                    return sanitizedDisabledAppRules(defaultDisabledAppRules)
                }
                let decoded = try? JSONDecoder().decode([DisabledApplicationRule].self, from: data)
                return sanitizedDisabledAppRules(decoded ?? [])
            },
            write: { rules, defaults in
                defaults.set(try? JSONEncoder().encode(rules), forKey: "cotabbyDisabledAppRules")
            }
        ),
        .value(\.general.suggestInIntegratedTerminals, "cotabbySuggestInIntegratedTerminals"),
        .field(
            \.general.isDebugRecordingEnabled, keys: [CotabbyDebugOptions.recordingDefaultsKey],
            // Off for a fresh install. The switch used to be "Record completions", on by default, so
            // an install that has run before (it has saved the global switch) keeps recording until
            // the user turns it off. Reads run before any write-back, so the check sees the old state.
            read: { defaults, _ in
                defaults.object(forKey: CotabbyDebugOptions.recordingDefaultsKey) as? Bool
                    ?? (defaults.object(forKey: "cotabbyGloballyEnabled") != nil)
            },
            write: { enabled, defaults in defaults.set(enabled, forKey: CotabbyDebugOptions.recordingDefaultsKey) }
        ),
        .value(\.general.isLowPowerModeAutoDisableEnabled, "cotabbyLowPowerModeAutoDisableEnabled"),

        .rawValue(\.engine.selectedEngine, "cotabbySelectedEngine"),
        .value(\.engine.openAICompatibleBaseURL, "cotabbyOpenAICompatibleBaseURL"),
        .field(
            \.engine.openAICompatibleModelName, keys: ["cotabbyOpenAICompatibleModelName"],
            // Trimmed on read only: the text field writes on every keystroke, and trimming there
            // would eat a space the user is still typing.
            read: { defaults, fallback in
                defaults.string(forKey: "cotabbyOpenAICompatibleModelName")?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? fallback
            },
            write: { name, defaults in defaults.set(name, forKey: "cotabbyOpenAICompatibleModelName") }
        ),
        .rawValue(\.engine.openAICompatibleAPIMode, "cotabbyOpenAICompatibleAPIMode"),
        .value(\.engine.fillInTheMiddleOffModels, "cotabbyFillInTheMiddleOffModels"),

        .value(
            \.completion.suggestionTokenLimit, "cotabbySuggestionTokenLimit",
            normalize: { SuggestionLength(tokenLimit: $0).tokenLimit }
        ),
        .cadence(\.completion.debounceMilliseconds, "cotabbyDebounceMilliseconds"),
        .cadence(\.completion.focusPollIntervalMilliseconds, "cotabbyFocusPollIntervalMilliseconds"),
        .value(\.completion.isMultiLineEnabled, "cotabbyMultiLineEnabled"),
        .value(\.completion.suggestWithinWords, "cotabbySuggestWithinWords"),
        .value(\.completion.showsNextWordOnlyWhileTyping, "cotabbyNextWordOnlyWhileTyping"),
        .rawValue(\.completion.pinyinSuggestions, "cotabbyPinyinSuggestions"),

        .value(\.context.isSurfaceContextEnabled, "cotabbySurfaceContextEnabled"),
        .value(\.context.isFastModeEnabled, "cotabbyFastModeEnabled"),
        .value(\.context.userName, "cotabbyUserName"),
        .value(\.context.responseLanguages, "cotabbyResponseLanguages", normalize: LanguageCatalog.normalize),
        .value(\.context.extendedContext, "cotabbyExtendedContext", normalize: normalizedExtendedContext),

        .value(\.correction.suppressCompletionsOnTypo, "cotabbySuppressCompletionsOnTypo"),

        .field(
            \.presentation.showIndicator, keys: ["cotabbySelectedIndicatorMode"],
            read: { defaults, fallback in
                defaults.string(forKey: "cotabbySelectedIndicatorMode")
                    .map { $0 != ActivationIndicatorMode.hidden.rawValue } ?? fallback
            },
            write: { show, defaults in
                let mode: ActivationIndicatorMode = show ? .fieldEdgeIcon : .hidden
                defaults.set(mode.rawValue, forKey: "cotabbySelectedIndicatorMode")
            }
        ),
        .value(\.presentation.showAcceptanceHint, "cotabbyShowAcceptanceHint"),
        .field(
            \.presentation.customSuggestionTextColorHex, keys: ["cotabbyCustomSuggestionTextColorHex"],
            read: { defaults, _ in defaults.string(forKey: "cotabbyCustomSuggestionTextColorHex") },
            write: { hex, defaults in defaults.set(hex, forKey: "cotabbyCustomSuggestionTextColorHex") },
            normalize: normalizedHexString
        ),
        .value(\.presentation.ghostTextOpacity, "cotabbyGhostTextOpacity", normalize: clampedGhostTextOpacity),
        // Not cleared by Reset to Defaults: a reset must leave a hidden menu bar icon hidden.
        .value(\.presentation.isMenuBarIconVisible, menuBarIconVisibleDefaultsKey, resets: false),
        .rawValue(\.presentation.mirrorPreference, "cotabbyMirrorPreference"),
        .value(\.presentation.showsTabAcceptSparks, "cotabbyTabAcceptSparks"),
        .value(\.presentation.showDevelopmentDebugOverlays, "cotabbyShowDevelopmentDebugOverlays"),

        .shortcut(\.shortcuts.acceptance, "cotabbyAcceptance"),
        .field(
            \.shortcuts.fullAcceptance,
            keys: SettingKey.shortcutKeys("cotabbyFullAcceptance")
                + ["cotabbyDoubleTapAcceptsEntireSuggestion", "cotabbyFullAcceptanceDefaultRevision"],
            // Stored as the two facts earlier builds wrote: the one-press key and the double-tap flag.
            read: { defaults, _ in
                let revision = defaults.object(forKey: "cotabbyFullAcceptanceDefaultRevision") as? Int ?? 0
                let persisted = SettingKey.readShortcut(defaults, "cotabbyFullAcceptance", fallback: .unbound)
                return FullAcceptanceShortcut(
                    keyBinding: resolvedFullAcceptanceKeyBinding(persisted: persisted, appliedDefaultRevision: revision),
                    doubleTap: defaults.object(forKey: "cotabbyDoubleTapAcceptsEntireSuggestion") as? Bool ?? false
                )
            },
            write: { shortcut, defaults in
                SettingKey.writeShortcut(shortcut.keyBinding, defaults, "cotabbyFullAcceptance")
                defaults.set(shortcut.isDoubleTap, forKey: "cotabbyDoubleTapAcceptsEntireSuggestion")
                defaults.set(currentFullAcceptanceDefaultRevision, forKey: "cotabbyFullAcceptanceDefaultRevision")
            }
        ),
        .shortcut(\.shortcuts.globalToggle, "cotabbyGlobalToggle"),
        .value(\.shortcuts.tabLeavesSingleLineFields, "cotabbyTabLeavesSingleLineFields")
    ]

    // MARK: - Load, save, reset

    /// Resolves every preference from `UserDefaults` over the first-launch defaults (each row
    /// normalizes what it reads), then writes the resolved values back. The write-back is
    /// load-bearing: it persists normalized and capped values and the full-acceptance revision, so
    /// they hold on the next launch too.
    func load(configuration: SuggestionConfiguration) -> SuggestionSettingsData {
        var data = SuggestionSettingsData(configuration: configuration)
        for setting in Self.settings {
            setting.read(userDefaults, &data)
        }
        save(data)
        for key in Self.retiredDefaultsKeys {
            userDefaults.removeObject(forKey: key)
        }
        return data
    }

    /// Writes `data`: every row, or with `previous` only the rows whose field changed.
    func save(_ data: SuggestionSettingsData, changedFrom previous: SuggestionSettingsData? = nil) {
        for setting in Self.settings where previous.map({ setting.differs($0, data) }) ?? true {
            setting.write(data, userDefaults)
        }
    }

    /// Clears every key the resettable rows own, then loads, so a reset goes through the same
    /// resolution and write-back as a launch and holds on the next one. Unrelated app state
    /// (onboarding, the login-item flag, usage statistics, metrics) is not in the table and stays.
    func resetToDefaults(configuration: SuggestionConfiguration) -> SuggestionSettingsData {
        for setting in Self.settings where setting.resets {
            setting.keys.forEach(userDefaults.removeObject(forKey:))
        }
        return load(configuration: configuration)
    }

    /// `data` with every field brought within its allowed values. The settings model runs every
    /// write through this, so a control cannot store a value a launch would not load.
    static func normalized(_ data: SuggestionSettingsData) -> SuggestionSettingsData {
        var normalized = data
        for setting in settings {
            setting.normalize(&normalized)
        }
        return normalized
    }

    // MARK: - Disabled-app rule sanitizing

    private static func sanitizedDisabledAppRules(
        _ rules: [DisabledApplicationRule]
    ) -> [DisabledApplicationRule] {
        var rulesByBundleIdentifier: [String: DisabledApplicationRule] = [:]

        for rule in rules {
            guard let normalizedBundleIdentifier = normalizedBundleIdentifier(rule.bundleIdentifier)
            else {
                continue
            }

            rulesByBundleIdentifier[normalizedBundleIdentifier] = DisabledApplicationRule(
                bundleIdentifier: normalizedBundleIdentifier,
                displayName: normalizedDisplayName(
                    rule.displayName,
                    fallbackBundleIdentifier: normalizedBundleIdentifier
                )
            )
        }

        return sortedByDisplayName(Array(rulesByBundleIdentifier.values))
    }

    // MARK: - Pure value normalizers (shared with the facade's setters)

    /// Orders per-application entries the way Settings lists them: by display name ignoring case,
    /// with the bundle identifier breaking ties so equal names never reorder between launches.
    static func sortedByDisplayName<Entry: ApplicationScopedSetting>(_ entries: [Entry]) -> [Entry] {
        entries.sorted {
            if $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedSame {
                return $0.bundleIdentifier < $1.bundleIdentifier
            }

            return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    /// Adds `entry`, replacing any existing entry for the same app, and returns the list in its
    /// listed order. One entry per bundle identifier is the invariant every reader relies on.
    static func upserting<Entry: ApplicationScopedSetting>(_ entry: Entry, into entries: [Entry]) -> [Entry] {
        var entriesByBundleIdentifier = Dictionary(uniqueKeysWithValues: entries.map { ($0.bundleIdentifier, $0) })
        entriesByBundleIdentifier[entry.bundleIdentifier] = entry
        return sortedByDisplayName(Array(entriesByBundleIdentifier.values))
    }

    static func normalizedBundleIdentifier(_ bundleIdentifier: String?) -> String? {
        guard let bundleIdentifier else {
            return nil
        }

        let trimmed = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func normalizedDisplayName(
        _ displayName: String,
        fallbackBundleIdentifier: String
    ) -> String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallbackBundleIdentifier : trimmed
    }

    static func clampedGhostTextOpacity(_ value: Double) -> Double {
        guard value.isFinite else {
            return defaultGhostTextOpacity
        }

        return min(maximumGhostTextOpacity, max(minimumGhostTextOpacity, value))
    }

    /// Clears the retired plain-backtick default once for existing installs while preserving any
    /// custom keybind (including modified backtick such as `⌥``). Once the revision marker is
    /// recorded, explicitly choosing plain backtick again in Settings sticks across launches.
    private static func resolvedFullAcceptanceKeyBinding(
        persisted: SuggestionShortcutBindingSettings,
        appliedDefaultRevision: Int
    ) -> SuggestionShortcutBindingSettings {
        guard appliedDefaultRevision < currentFullAcceptanceDefaultRevision else {
            return persisted
        }
        if persisted.keyCode == legacyDefaultFullAcceptanceKeyCode && persisted.modifiers.isEmpty {
            return .unbound
        }
        return persisted
    }

    static func normalizedHexString(_ hex: String?) -> String? {
        guard let hex else {
            return nil
        }

        let trimmed = hex
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
            .uppercased()
        let validCharacters = CharacterSet(charactersIn: "0123456789ABCDEF")
        guard trimmed.count == 6,
              trimmed.unicodeScalars.allSatisfy(validCharacters.contains(_:))
        else {
            return nil
        }

        return trimmed
    }

    /// Length-cap the persisted body at `maximumExtendedContextCharacters` so an accidental paste
    /// of a huge document can't blow out the model's context window on every subsequent request.
    ///
    /// Whitespace is intentionally NOT trimmed here. The TextEditor binding writes back through
    /// `setExtendedContext` on every keystroke, so any trim — including a trailing-space trim —
    /// would strip whitespace the user is mid-way through typing, making it impossible to type a
    /// space at the end of a word. Whitespace-only content is collapsed back to "no value" in
    /// `SuggestionRequestFactory` instead, where the cost is paid once per request rather than once
    /// per keystroke.
    static func normalizedExtendedContext(_ context: String) -> String {
        guard context.count > maximumExtendedContextCharacters else {
            return context
        }
        return String(context.prefix(maximumExtendedContextCharacters))
    }
}

/// A persisted setting scoped to one application: identified by its bundle identifier and listed
/// under its display name. Lets the store sort and upsert disabled-app rules and per-app shortcut
/// overrides with one rule instead of a copy per type.
protocol ApplicationScopedSetting {
    var bundleIdentifier: String { get }
    var displayName: String { get }
}

extension DisabledApplicationRule: ApplicationScopedSetting {}

/// One persisted preference: the `SuggestionSettingsData` field it fills, the `UserDefaults` keys it
/// owns, and how the field reads, writes and stays in range. Built through the factories below so
/// each row in `SuggestionSettingsStore.settings` states only what is particular to it.
struct SettingKey {
    /// Every key the row reads or writes.
    let keys: [String]
    /// Whether Reset to Defaults clears the row's keys.
    let resets: Bool
    /// Reads the stored value into `data`, keeping the field's first-launch default when nothing
    /// usable is stored.
    let read: (UserDefaults, inout SuggestionSettingsData) -> Void
    let write: (SuggestionSettingsData, UserDefaults) -> Void
    let normalize: (inout SuggestionSettingsData) -> Void
    let differs: (SuggestionSettingsData, SuggestionSettingsData) -> Bool

    /// A row whose field is stored by custom code. `read` receives the first-launch default and
    /// returns the value to use; `normalize` runs after every read and every write from the model.
    static func field<Value: Equatable>(
        _ path: WritableKeyPath<SuggestionSettingsData, Value>,
        keys: [String],
        resets: Bool = true,
        read: @escaping (UserDefaults, Value) -> Value,
        write: @escaping (Value, UserDefaults) -> Void,
        normalize: @escaping (Value) -> Value = { $0 }
    ) -> SettingKey {
        SettingKey(
            keys: keys,
            resets: resets,
            read: { defaults, data in data[keyPath: path] = normalize(read(defaults, data[keyPath: path])) },
            write: { data, defaults in write(data[keyPath: path], defaults) },
            normalize: { data in data[keyPath: path] = normalize(data[keyPath: path]) },
            differs: { $0[keyPath: path] != $1[keyPath: path] }
        )
    }

    /// A property-list value (`Bool`, `Int`, `Double`, `String`, `[String]`) stored as is. A missing
    /// key, or a value of another type, keeps the default; `UserDefaults.bool` could not express
    /// that, since it reads a missing key as `false` and would switch default-on preferences off.
    static func value<Value: Equatable>(
        _ path: WritableKeyPath<SuggestionSettingsData, Value>,
        _ key: String,
        resets: Bool = true,
        normalize: @escaping (Value) -> Value = { $0 }
    ) -> SettingKey {
        field(
            path,
            keys: [key],
            resets: resets,
            read: { defaults, fallback in defaults.object(forKey: key) as? Value ?? fallback },
            write: { value, defaults in defaults.set(value, forKey: key) },
            normalize: normalize
        )
    }

    /// A string-backed enum. An unknown raw value (written by a newer build, edited by hand, or a
    /// removed engine) keeps the default rather than stranding the user.
    static func rawValue<Value: RawRepresentable & Equatable>(
        _ path: WritableKeyPath<SuggestionSettingsData, Value>,
        _ key: String
    ) -> SettingKey where Value.RawValue == String {
        field(
            path,
            keys: [key],
            read: { defaults, fallback in defaults.string(forKey: key).flatMap(Value.init(rawValue:)) ?? fallback },
            write: { value, defaults in defaults.set(value.rawValue, forKey: key) }
        )
    }

    /// A cadence in milliseconds, capped at the shipped default (the field's first-launch value) so
    /// that lowering a default reaches existing installs: the old 50ms debounce and 80ms focus poll
    /// were persisted as first-launch values, and no control sets these today.
    static func cadence(_ path: WritableKeyPath<SuggestionSettingsData, Int>, _ key: String) -> SettingKey {
        field(
            path,
            keys: [key],
            read: { defaults, shippedDefault in
                let stored = defaults.object(forKey: key) as? Int ?? shippedDefault
                return max(10, min(500, min(stored, shippedDefault)))
            },
            write: { value, defaults in defaults.set(value, forKey: key) }
        )
    }

    /// A key binding stored as three keys sharing `prefix`: key code, modifier mask and label.
    static func shortcut(
        _ path: WritableKeyPath<SuggestionSettingsData, SuggestionShortcutBindingSettings>,
        _ prefix: String
    ) -> SettingKey {
        field(
            path,
            keys: shortcutKeys(prefix),
            read: { defaults, fallback in readShortcut(defaults, prefix, fallback: fallback) },
            write: { binding, defaults in writeShortcut(binding, defaults, prefix) }
        )
    }

    static func shortcutKeys(_ prefix: String) -> [String] {
        ["\(prefix)KeyCode", "\(prefix)KeyModifiers", "\(prefix)KeyLabel"]
    }

    /// Missing modifiers read as none, so a binding saved before modifier support keeps working.
    static func readShortcut(
        _ defaults: UserDefaults,
        _ prefix: String,
        fallback: SuggestionShortcutBindingSettings
    ) -> SuggestionShortcutBindingSettings {
        let keys = shortcutKeys(prefix)
        return SuggestionShortcutBindingSettings(
            keyCode: (defaults.object(forKey: keys[0]) as? Int).map { CGKeyCode($0) } ?? fallback.keyCode,
            modifiers: ShortcutModifierMask(rawValue: UInt32(defaults.object(forKey: keys[1]) as? Int ?? 0)),
            label: defaults.string(forKey: keys[2]) ?? fallback.label
        )
    }

    /// Key code and modifier mask are stored as `Int` because that is the type every shipped build
    /// has read them back as.
    static func writeShortcut(_ binding: SuggestionShortcutBindingSettings, _ defaults: UserDefaults, _ prefix: String) {
        let keys = shortcutKeys(prefix)
        defaults.set(Int(binding.keyCode), forKey: keys[0])
        defaults.set(Int(binding.modifiers.rawValue), forKey: keys[1])
        defaults.set(binding.label, forKey: keys[2])
    }
}
