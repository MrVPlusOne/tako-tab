import XCTest
@testable import Cotabby

extension SuggestionSettingsData {
    /// Every field set to a value other than its first-launch default, and one a launch loads back
    /// unchanged (in range, already normalized, cadences below the shipped default). Shared by the
    /// store and model tests; `test_everyFieldChanged_differsFromTheDefaultsInEveryRow` keeps it
    /// covering a row added to the table later.
    static var everyFieldChanged: SuggestionSettingsData {
        SuggestionSettingsData(
            general: SuggestionGeneralSettings(
                isGloballyEnabled: false,
                pauseState: .indefinitely,
                disabledAppRules: [DisabledApplicationRule(bundleIdentifier: "com.example.app", displayName: "Example")],
                suggestInIntegratedTerminals: true,
                isDebugRecordingEnabled: true,
                isLowPowerModeAutoDisableEnabled: false
            ),
            engine: SuggestionEngineSettings(
                selectedEngine: .openAICompatible,
                openAICompatibleBaseURL: "https://example.com/v1",
                openAICompatibleModelName: "remote-model",
                openAICompatibleAPIMode: .completions,
                fillInTheMiddleOffModels: ["granite-4.0-micro-base-Q6_K.gguf"]
            ),
            completion: SuggestionCompletionSettings(
                suggestionTokenLimit: 20,
                debounceMilliseconds: 15,
                focusPollIntervalMilliseconds: 30,
                isMultiLineEnabled: true,
                suggestWithinWords: false,
                showsNextWordOnlyWhileTyping: false,
                pinyinSuggestions: .sogouShuangpin
            ),
            context: SuggestionContextSettings(
                isSurfaceContextEnabled: false,
                isFastModeEnabled: true,
                userName: "Ada",
                responseLanguages: ["French"],
                extendedContext: "glossary"
            ),
            correction: SuggestionCorrectionSettings(suppressCompletionsOnTypo: false),
            presentation: SuggestionPresentationSettings(
                showIndicator: false,
                showAcceptanceHint: false,
                customSuggestionTextColorHex: "A1B2C3",
                ghostTextOpacity: 0.4,
                isMenuBarIconVisible: false,
                mirrorPreference: .alwaysMirror,
                showsTabAcceptSparks: true,
                showDevelopmentDebugOverlays: true
            ),
            shortcuts: SuggestionShortcutSettings(
                acceptance: SuggestionShortcutBindingSettings(keyCode: 36, modifiers: [], label: "Return"),
                fullAcceptance: .doubleTapOfAcceptWord,
                globalToggle: SuggestionShortcutBindingSettings(keyCode: 47, modifiers: [.command], label: "⌘."),
                tabLeavesSingleLineFields: true
            )
        )
    }
}

/// Direct tests for `SuggestionSettingsStore` against an injected `UserDefaults` suite, without
/// standing up the observable model. The table rows are exercised together (every row round-trips,
/// resets and keeps its key name); the rows with read rules of their own (capping, migrations,
/// sanitizing, corrupt values) each get a test. Key strings are hardcoded on purpose: they mirror
/// the keys shipped builds wrote, so a rename that would orphan existing users trips a test.
@MainActor
final class SuggestionSettingsStoreTests: XCTestCase {

    // These run `async` (despite not awaiting) to match the other app-hosted tests: a synchronous
    // @MainActor test blocks the main actor while the host app is still doing its own main-actor
    // startup, which can crash the native runtime. Yielding cooperatively avoids that.

    private func load(_ defaults: UserDefaults) -> SuggestionSettingsData {
        SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)
    }

    // MARK: - The table as a whole

    func test_keyNames_matchWhatShippedBuildsWrote() async {
        let expected: Set<String> = [
            "cotabbyGloballyEnabled", "cotabbySuggestionPauseState", "cotabbyDisabledAppRules",
            "cotabbySuggestInIntegratedTerminals", "cotabbyRecordCompletions", "cotabbyLowPowerModeAutoDisableEnabled",
            "cotabbySelectedEngine", "cotabbyOpenAICompatibleBaseURL", "cotabbyOpenAICompatibleModelName",
            "cotabbyOpenAICompatibleAPIMode", "cotabbyFillInTheMiddleOffModels", "cotabbySuggestionTokenLimit",
            "cotabbyDebounceMilliseconds", "cotabbyFocusPollIntervalMilliseconds", "cotabbyMultiLineEnabled",
            "cotabbySuggestWithinWords", "cotabbyNextWordOnlyWhileTyping", "cotabbyPinyinSuggestions", "cotabbySurfaceContextEnabled",
            "cotabbyFastModeEnabled", "cotabbyUserName", "cotabbyResponseLanguages", "cotabbyExtendedContext",
            "cotabbySuppressCompletionsOnTypo", "cotabbySelectedIndicatorMode", "cotabbyShowAcceptanceHint",
            "cotabbyCustomSuggestionTextColorHex", "cotabbyGhostTextOpacity", "cotabbyMenuBarIconVisible",
            "cotabbyMirrorPreference", "cotabbyTabAcceptSparks", "cotabbyShowDevelopmentDebugOverlays",
            "cotabbyAcceptanceKeyCode", "cotabbyAcceptanceKeyModifiers", "cotabbyAcceptanceKeyLabel",
            "cotabbyFullAcceptanceKeyCode", "cotabbyFullAcceptanceKeyModifiers", "cotabbyFullAcceptanceKeyLabel",
            "cotabbyDoubleTapAcceptsEntireSuggestion", "cotabbyFullAcceptanceDefaultRevision",
            "cotabbyGlobalToggleKeyCode", "cotabbyGlobalToggleKeyModifiers", "cotabbyGlobalToggleKeyLabel",
            "cotabbyTabLeavesSingleLineFields"
        ]
        let keys = SuggestionSettingsStore.settings.flatMap(\.keys)
        XCTAssertEqual(Set(keys), expected)
        XCTAssertEqual(keys.count, expected.count, "no key may belong to two rows")
    }

    func test_everyFieldChanged_differsFromTheDefaultsInEveryRow() async {
        let fresh = load(IsolatedUserDefaults.make())
        for (index, setting) in SuggestionSettingsStore.settings.enumerated() {
            XCTAssertTrue(setting.differs(fresh, .everyFieldChanged), "row \(index) \(setting.keys)")
        }
    }

    func test_everyRow_roundTripsThroughSaveAndLoad() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)

        store.save(.everyFieldChanged)

        XCTAssertEqual(store.load(configuration: .standard), .everyFieldChanged)
        XCTAssertEqual(store.load(configuration: .standard), .everyFieldChanged, "the write-back changes nothing")
    }

    func test_freshLoad_hasTheFirstLaunchDefaults() async {
        let data = load(IsolatedUserDefaults.make())
        let expectations: [(String, Bool)] = [
            ("globally enabled", data.isGloballyEnabled),
            ("not paused", data.pauseState == nil),
            ("terminals off", !data.suggestInIntegratedTerminals),
            ("debug recording off", !data.isDebugRecordingEnabled),
            ("low power pause on", data.isLowPowerModeAutoDisableEnabled),
            ("open source engine", data.selectedEngine == .llamaOpenSource),
            ("default endpoint", data.openAICompatibleBaseURL == OpenAICompatibleEndpointConfiguration.defaultBaseURLString),
            ("no endpoint model", data.openAICompatibleModelName.isEmpty),
            ("chat completions", data.openAICompatibleAPIMode == .chatCompletions),
            ("fill-in-the-middle on for every model trained for it", data.fillInTheMiddleOffModels.isEmpty),
            ("8 tokens", data.suggestionTokenLimit == 8),
            ("shipped debounce", data.debounceMilliseconds == SuggestionConfiguration.standard.debounceMilliseconds),
            ("shipped focus poll", data.focusPollIntervalMilliseconds == SuggestionConfiguration.standard.focusPollIntervalMilliseconds),
            ("single line", !data.isMultiLineEnabled),
            ("within words", data.suggestWithinWords),
            ("next word while typing", data.showsNextWordOnlyWhileTyping),
            ("pinyin suggestions off", data.pinyinSuggestions == .off),
            ("surface context on", data.isSurfaceContextEnabled),
            ("fast mode off", !data.isFastModeEnabled),
            ("no name", data.userName.isEmpty),
            ("English", data.responseLanguages == LanguageCatalog.defaultLanguages),
            ("no extended context", data.extendedContext.isEmpty),
            ("typo pause on", data.suppressCompletionsOnTypo),
            ("indicator shown", data.showIndicator),
            ("hint shown", data.showAcceptanceHint),
            ("no custom color", data.customSuggestionTextColorHex == nil),
            ("opaque", data.ghostTextOpacity == 1.0),
            ("menu bar icon shown", data.isMenuBarIconVisible),
            ("mirror automatic", data.mirrorPreference == .auto),
            ("no sparks", !data.showsTabAcceptSparks),
            ("no debug overlays", !data.showDevelopmentDebugOverlays),
            ("Tab accepts a word", data.shortcuts.acceptance == .defaultAcceptWord),
            ("no full-accept shortcut", data.shortcuts.fullAcceptance == .unbound),
            ("no toggle hotkey", data.shortcuts.globalToggle == .unbound),
            ("Tab accepts in single-line fields", !data.tabLeavesSingleLineFields)
        ]
        for (name, holds) in expectations {
            XCTAssertTrue(holds, name)
        }
    }

    func test_saveChangedFrom_writesOnlyTheRowsThatChanged() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)
        let before = store.load(configuration: .standard)
        defaults.removeObject(forKey: "cotabbyUserName")
        var after = before
        after.context.isFastModeEnabled = true

        store.save(after, changedFrom: before)

        XCTAssertEqual(defaults.object(forKey: "cotabbyFastModeEnabled") as? Bool, true)
        XCTAssertNil(defaults.object(forKey: "cotabbyUserName"), "an unchanged row is not rewritten")
    }

    func test_resetToDefaults_clearsEveryRowButTheMenuBarIconAndPersists() async {
        let pristine = load(IsolatedUserDefaults.make())
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)
        store.save(.everyFieldChanged)

        var expected = pristine
        // A reset must leave a hidden menu bar icon hidden.
        expected.presentation.isMenuBarIconVisible = false

        XCTAssertEqual(store.resetToDefaults(configuration: .standard), expected)
        XCTAssertEqual(store.load(configuration: .standard), expected, "reset must persist for the next launch")
    }

    // MARK: - Rows with read rules of their own

    func test_load_indicatorIsShownUnlessItsModeIsHidden() async {
        let hidden = IsolatedUserDefaults.make()
        hidden.set(ActivationIndicatorMode.hidden.rawValue, forKey: "cotabbySelectedIndicatorMode")
        XCTAssertFalse(load(hidden).showIndicator)
        XCTAssertTrue(load(IsolatedUserDefaults.make()).showIndicator)
    }

    /// A stale high cadence (a previous default) is capped at the shipped default so a latency
    /// improvement reaches existing installs, and a corrupt low one is floored at 10 ms so it cannot
    /// turn debounce or focus polling into a busy loop.
    func test_load_capsCadencesAtTheShippedDefaultAndFloorsThemAtTenMilliseconds() async {
        let high = IsolatedUserDefaults.make()
        high.set(999, forKey: "cotabbyDebounceMilliseconds")
        high.set(999, forKey: "cotabbyFocusPollIntervalMilliseconds")
        XCTAssertEqual(load(high).debounceMilliseconds, SuggestionConfiguration.standard.debounceMilliseconds)
        XCTAssertEqual(load(high).focusPollIntervalMilliseconds, SuggestionConfiguration.standard.focusPollIntervalMilliseconds)

        let low = IsolatedUserDefaults.make()
        low.set(1, forKey: "cotabbyDebounceMilliseconds")
        low.set(-5, forKey: "cotabbyFocusPollIntervalMilliseconds")
        XCTAssertEqual(load(low).debounceMilliseconds, 10)
        XCTAssertEqual(load(low).focusPollIntervalMilliseconds, 10)
    }

    /// A binding saved before modifier support had no modifier key; it keeps working bare.
    func test_load_bindingWithoutModifiersKeepsTheBareKey() async {
        let defaults = IsolatedUserDefaults.make()
        defaults.set(36, forKey: "cotabbyAcceptanceKeyCode")
        defaults.set("Return", forKey: "cotabbyAcceptanceKeyLabel")

        XCTAssertEqual(load(defaults).shortcuts.acceptance, SuggestionShortcutBindingSettings(keyCode: 36, modifiers: [], label: "Return"))
    }

    func test_load_migratesLegacyShippedBacktickDefaultToUnboundOnce() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)
        // Older builds wrote plain backtick (keyCode 50, modifiers 0) on every launch.
        defaults.set(50, forKey: "cotabbyFullAcceptanceKeyCode")
        defaults.set(0, forKey: "cotabbyFullAcceptanceKeyModifiers")
        defaults.set("`", forKey: "cotabbyFullAcceptanceKeyLabel")

        let migrated = store.load(configuration: .standard)

        XCTAssertEqual(migrated.shortcuts.fullAcceptance, .unbound)
        XCTAssertEqual(defaults.object(forKey: "cotabbyFullAcceptanceKeyCode") as? Int, Int(SuggestionSettingsStore.disabledKeyCode))
        XCTAssertEqual(defaults.string(forKey: "cotabbyFullAcceptanceKeyLabel"), SuggestionSettingsStore.disabledKeyLabel)
        XCTAssertEqual(defaults.integer(forKey: "cotabbyFullAcceptanceDefaultRevision"), 1)

        // Explicitly rebinding plain backtick after the migration sticks across reloads.
        let explicitBacktick = SuggestionShortcutBindingSettings(keyCode: 50, modifiers: [], label: "`")
        var rebound = migrated
        rebound.shortcuts.fullAcceptance = .key(explicitBacktick)
        store.save(rebound)
        XCTAssertEqual(store.load(configuration: .standard).shortcuts.fullAcceptance, .key(explicitBacktick))
    }

    func test_load_preservesCustomFullAcceptanceBindingsDuringDefaultMigration() async {
        let customBindings: [SuggestionShortcutBindingSettings] = [
            SuggestionShortcutBindingSettings(keyCode: 50, modifiers: [.option], label: "⌥`"),
            SuggestionShortcutBindingSettings(keyCode: 42, modifiers: [], label: "\\")
        ]

        for binding in customBindings {
            let defaults = IsolatedUserDefaults.make()
            defaults.set(Int(binding.keyCode), forKey: "cotabbyFullAcceptanceKeyCode")
            defaults.set(Int(binding.modifiers.rawValue), forKey: "cotabbyFullAcceptanceKeyModifiers")
            defaults.set(binding.label, forKey: "cotabbyFullAcceptanceKeyLabel")

            XCTAssertEqual(load(defaults).shortcuts.fullAcceptance, .key(binding))
            XCTAssertEqual(defaults.integer(forKey: "cotabbyFullAcceptanceDefaultRevision"), 1)
        }
    }

    /// The slot is one enum in memory but the same four keys earlier builds wrote. Load must decode
    /// every combination they could write, and its write-back must leave those keys as it found them.
    func test_load_decodesEachPersistedFullAcceptanceSlotAndWritesItBackUnchanged() async {
        struct PersistedSlot {
            let keyCode: Int
            let modifiers: Int
            let label: String
            let doubleTap: Bool
            let expected: FullAcceptanceShortcut
        }
        let slots = [
            PersistedSlot(
                keyCode: 48,
                modifiers: Int(ShortcutModifierMask.option.rawValue),
                label: "⌥ Tab",
                doubleTap: false,
                expected: .key(SuggestionShortcutBindingSettings(keyCode: 48, modifiers: [.option], label: "⌥ Tab"))
            ),
            PersistedSlot(keyCode: 65_535, modifiers: 0, label: "None", doubleTap: true, expected: .doubleTapOfAcceptWord),
            PersistedSlot(keyCode: 65_535, modifiers: 0, label: "None", doubleTap: false, expected: .unbound)
        ]

        for slot in slots {
            let defaults = IsolatedUserDefaults.make()
            defaults.set(slot.keyCode, forKey: "cotabbyFullAcceptanceKeyCode")
            defaults.set(slot.modifiers, forKey: "cotabbyFullAcceptanceKeyModifiers")
            defaults.set(slot.label, forKey: "cotabbyFullAcceptanceKeyLabel")
            defaults.set(slot.doubleTap, forKey: "cotabbyDoubleTapAcceptsEntireSuggestion")

            XCTAssertEqual(load(defaults).shortcuts.fullAcceptance, slot.expected)
            XCTAssertEqual(defaults.object(forKey: "cotabbyFullAcceptanceKeyCode") as? Int, slot.keyCode)
            XCTAssertEqual(defaults.object(forKey: "cotabbyFullAcceptanceKeyModifiers") as? Int, slot.modifiers)
            XCTAssertEqual(defaults.string(forKey: "cotabbyFullAcceptanceKeyLabel"), slot.label)
            XCTAssertEqual(defaults.object(forKey: "cotabbyDoubleTapAcceptsEntireSuggestion") as? Bool, slot.doubleTap)
        }
    }

    func test_load_dropsAnExpiredTimedPause() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)
        var paused = store.load(configuration: .standard)
        paused.general.pauseState = .until(Date().addingTimeInterval(-1))
        store.save(paused)

        XCTAssertNil(store.load(configuration: .standard).pauseState)
        XCTAssertNil(defaults.object(forKey: "cotabbySuggestionPauseState"))
    }

    /// Removed settings are gone; a value a user saved under one must not survive to be read again
    /// if a later setting ever reuses the key.
    func test_load_removesRetiredSettings() async {
        let defaults = IsolatedUserDefaults.make()
        for key in SuggestionSettingsStore.retiredDefaultsKeys {
            defaults.set(1.5, forKey: key)
        }

        _ = load(defaults)

        for key in SuggestionSettingsStore.retiredDefaultsKeys {
            XCTAssertNil(defaults.object(forKey: key), key)
        }
    }

    /// Apple Intelligence was removed (Dec 5, 2026). A Mac that had it selected loads the Open
    /// Source default and keeps it.
    func test_load_movesARemovedAppleIntelligenceChoiceToTheLocalDefault() async {
        let defaults = IsolatedUserDefaults.make()
        defaults.set("appleIntelligence", forKey: "cotabbySelectedEngine")

        XCTAssertEqual(load(defaults).selectedEngine, .llamaOpenSource)
        XCTAssertEqual(defaults.string(forKey: "cotabbySelectedEngine"), SuggestionEngineKind.llamaOpenSource.rawValue)
    }

    func test_load_normalizesOrDiscardsAPersistedColorHexAndWritesTheResultBack() async {
        // Hand-written value: leading #, lowercase, stray whitespace. The overlay and the picker
        // must agree on one representation.
        let messy = IsolatedUserDefaults.make()
        messy.set("  #a1b2c3 ", forKey: "cotabbyCustomSuggestionTextColorHex")
        XCTAssertEqual(load(messy).customSuggestionTextColorHex, "A1B2C3")
        XCTAssertEqual(messy.string(forKey: "cotabbyCustomSuggestionTextColorHex"), "A1B2C3")

        let malformed = IsolatedUserDefaults.make()
        malformed.set("ZZZZZZ", forKey: "cotabbyCustomSuggestionTextColorHex")
        XCTAssertNil(load(malformed).customSuggestionTextColorHex)
        XCTAssertNil(malformed.object(forKey: "cotabbyCustomSuggestionTextColorHex"), "an unusable value is scrubbed")
    }

    /// Out-of-range stored values load within their bounds.
    func test_load_normalizesOutOfRangeValues() async {
        let defaults = IsolatedUserDefaults.make()
        let maximum = SuggestionSettingsStore.maximumExtendedContextCharacters
        defaults.set(0.01, forKey: "cotabbyGhostTextOpacity")
        defaults.set(500, forKey: "cotabbySuggestionTokenLimit")
        defaults.set(String(repeating: "x", count: maximum + 300), forKey: "cotabbyExtendedContext")

        let data = load(defaults)

        XCTAssertEqual(data.ghostTextOpacity, SuggestionSettingsStore.minimumGhostTextOpacity, accuracy: 0.0001)
        XCTAssertEqual(data.suggestionTokenLimit, SuggestionLength.tokenLimits.upperBound)
        XCTAssertEqual(data.extendedContext, String(repeating: "x", count: maximum))
    }

    /// Debug recording is off for a fresh install. It used to be "Record completions", on by
    /// default, so an install that has run before keeps recording unless it chose otherwise.
    func test_load_debugRecordingIsOffOnlyForAFreshInstall() async {
        XCTAssertFalse(load(IsolatedUserDefaults.make()).isDebugRecordingEnabled)

        let existing = IsolatedUserDefaults.make()
        existing.set(true, forKey: "cotabbyGloballyEnabled")
        XCTAssertTrue(load(existing).isDebugRecordingEnabled)
        XCTAssertTrue(CotabbyDebugOptions.isRecording(existing), "the resolved value is written back for readers off the main actor")

        existing.set(false, forKey: CotabbyDebugOptions.recordingDefaultsKey)
        XCTAssertFalse(load(existing).isDebugRecordingEnabled)
    }

    func test_load_startsWithTheDefaultDisabledAppsUntilTheListIsSaved() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)

        var data = store.load(configuration: .standard)
        XCTAssertEqual(
            Set(data.disabledAppRules.map(\.bundleIdentifier)),
            Set(SuggestionSettingsStore.defaultDisabledAppRules.map(\.bundleIdentifier))
        )

        // An emptied list is the user's choice, not "never chosen", so the defaults stay away.
        data.general.disabledAppRules = []
        store.save(data)
        XCTAssertTrue(store.load(configuration: .standard).disabledAppRules.isEmpty)
    }

    func test_load_dropsDisabledAppRulesWithBlankBundleIdentifiers() async throws {
        let defaults = IsolatedUserDefaults.make()
        // A rule without a bundle identifier can never match a focused app, so it must be dropped
        // on load instead of lingering as an unmatchable ghost row in Settings.
        let persisted = [
            DisabledApplicationRule(bundleIdentifier: "   ", displayName: "Ghost"),
            DisabledApplicationRule(bundleIdentifier: " com.example.keep ", displayName: "  ")
        ]
        defaults.set(try JSONEncoder().encode(persisted), forKey: "cotabbyDisabledAppRules")

        let data = load(defaults)

        XCTAssertEqual(data.disabledAppRules.map(\.bundleIdentifier), ["com.example.keep"])
        // A blank display name falls back to the bundle identifier so the row is never unlabeled.
        XCTAssertEqual(data.disabledAppRules.first?.displayName, "com.example.keep")
    }

    /// A hand-edited or corrupted plist can hold the wrong type under a key. Load treats it as
    /// absent and falls back to the default instead of crashing; Data is used for the user name
    /// because UserDefaults converts numbers to strings.
    func test_load_treatsAValueOfTheWrongTypeAsAbsent() async {
        let defaults = IsolatedUserDefaults.make()
        defaults.set(Data([0x01]), forKey: "cotabbyUserName")
        defaults.set("not-an-array", forKey: "cotabbyResponseLanguages")
        defaults.set("not-a-bool", forKey: "cotabbyGloballyEnabled")

        let data = load(defaults)

        XCTAssertEqual(data.userName, "")
        XCTAssertEqual(data.responseLanguages, LanguageCatalog.defaultLanguages)
        XCTAssertTrue(data.isGloballyEnabled)
    }

    // MARK: - Value normalizers

    func test_normalizedHexString_acceptsOnlySixHexDigits() async {
        XCTAssertNil(SuggestionSettingsStore.normalizedHexString(nil))
        XCTAssertEqual(SuggestionSettingsStore.normalizedHexString("#ffcc00"), "FFCC00")
        XCTAssertEqual(SuggestionSettingsStore.normalizedHexString(" 0011fF "), "0011FF")
        XCTAssertNil(SuggestionSettingsStore.normalizedHexString("FFF"), "Three-digit shorthand is not supported")
        XCTAssertNil(SuggestionSettingsStore.normalizedHexString("A1B2C3D"), "Seven digits is not a color")
        XCTAssertNil(SuggestionSettingsStore.normalizedHexString("GGGGGG"), "Non-hex characters must be rejected")
    }

    /// The opacity clamp pins out-of-range values to its bounds, passes in-range values through, and
    /// maps non-finite input (a corrupt or hand-edited default) to the shipped default rather than
    /// to a bound, so NaN can never reach layout.
    func test_clampedGhostTextOpacity_boundsFiniteValuesAndDefaultsNonFinite() async {
        typealias Store = SuggestionSettingsStore
        XCTAssertEqual(Store.clampedGhostTextOpacity(-100), Store.minimumGhostTextOpacity)
        XCTAssertEqual(Store.clampedGhostTextOpacity(100), Store.maximumGhostTextOpacity)
        XCTAssertEqual(Store.clampedGhostTextOpacity(0.5), 0.5)
        for nonFinite in [Double.nan, .infinity, -.infinity] {
            XCTAssertEqual(Store.clampedGhostTextOpacity(nonFinite), Store.defaultGhostTextOpacity, "\(nonFinite)")
        }
    }

    /// Extended context is capped at the advertised maximum but never trimmed: the editor writes
    /// back on every keystroke, so trimming would eat a space the user is in the middle of typing.
    func test_normalizedExtendedContext_capsLengthWithoutTrimming() async {
        let maximum = SuggestionSettingsStore.maximumExtendedContextCharacters
        let atCap = String(repeating: "a", count: maximum)
        XCTAssertEqual(SuggestionSettingsStore.normalizedExtendedContext(atCap), atCap)
        XCTAssertEqual(SuggestionSettingsStore.normalizedExtendedContext(atCap + "b"), atCap)
        XCTAssertEqual(SuggestionSettingsStore.normalizedExtendedContext("  word  "), "  word  ")
    }

    func test_normalizedDisplayName_trimsAndFallsBackToBundleIdentifier() async {
        XCTAssertEqual(
            SuggestionSettingsStore.normalizedDisplayName("  Mail \n", fallbackBundleIdentifier: "com.apple.mail"),
            "Mail"
        )
        XCTAssertEqual(
            SuggestionSettingsStore.normalizedDisplayName(" \t ", fallbackBundleIdentifier: "com.apple.mail"),
            "com.apple.mail"
        )
    }

    func test_normalizedBundleIdentifier_nilAndBlankCollapseToNil() async {
        XCTAssertNil(SuggestionSettingsStore.normalizedBundleIdentifier(nil))
        XCTAssertNil(SuggestionSettingsStore.normalizedBundleIdentifier("   "))
        XCTAssertEqual(SuggestionSettingsStore.normalizedBundleIdentifier(" com.example.app "), "com.example.app")
    }

    func test_sortedByDisplayName_tieBreaksEqualNamesByBundleIdentifier() async {
        let sorted = SuggestionSettingsStore.sortedByDisplayName([
            DisabledApplicationRule(bundleIdentifier: "com.z.notes", displayName: "Notes"),
            DisabledApplicationRule(bundleIdentifier: "com.a.notes", displayName: "notes")
        ])

        // Case-insensitively equal display names must order deterministically by identifier.
        XCTAssertEqual(sorted.map(\.bundleIdentifier), ["com.a.notes", "com.z.notes"])
    }

    func test_upserting_replacesTheEntryForTheSameAppAndKeepsListedOrder() async {
        let existing = [
            DisabledApplicationRule(bundleIdentifier: "com.example.alpha", displayName: "Alpha"),
            DisabledApplicationRule(bundleIdentifier: "com.example.mid", displayName: "Mid")
        ]

        let renamed = SuggestionSettingsStore.upserting(
            DisabledApplicationRule(bundleIdentifier: "com.example.alpha", displayName: "Zulu"),
            into: existing
        )
        XCTAssertEqual(renamed.map(\.displayName), ["Mid", "Zulu"], "one entry per app, re-sorted by name")

        let added = SuggestionSettingsStore.upserting(
            DisabledApplicationRule(bundleIdentifier: "com.example.beta", displayName: "beta"),
            into: existing
        )
        XCTAssertEqual(added.map(\.bundleIdentifier), ["com.example.alpha", "com.example.beta", "com.example.mid"])
    }
}
