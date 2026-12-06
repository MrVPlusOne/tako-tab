import XCTest
@testable import Cotabby

/// Direct tests for `SuggestionSettingsStore`, the load / migrate / persist engine extracted out of
/// the `@MainActor` `SuggestionSettingsModel` facade.
///
/// These exercise the correctness-sensitive migrations against an injected `UserDefaults` suite
/// without standing up the `ObservableObject`, so a regression in a migration (which would silently
/// strand an existing user's settings across an app update) fails here loudly. Key strings are
/// hardcoded on purpose: they mirror the store's private defaults keys, so a rename that would orphan
/// existing users trips a test.
@MainActor
final class SuggestionSettingsStoreTests: XCTestCase {

    // These run `async` (despite not awaiting) to match the other app-hosted tests: a synchronous
    // @MainActor test blocks the main actor while the host app is still doing its own main-actor
    // startup, which can crash the native runtime. Yielding cooperatively avoids that.

    func test_nextWordOnlyWhileTypingIsOnByDefaultAndKeepsTheUserChoice() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)
        XCTAssertTrue(store.load(configuration: .standard).showsNextWordOnlyWhileTyping)

        store.saveShowsNextWordOnlyWhileTyping(false)
        XCTAssertFalse(store.load(configuration: .standard).showsNextWordOnlyWhileTyping)
        XCTAssertEqual(defaults.object(forKey: "cotabbyNextWordOnlyWhileTyping") as? Bool, false)

        XCTAssertTrue(store.resetToDefaults(configuration: .standard).showsNextWordOnlyWhileTyping)
    }

    func test_predictAheadPreservesDefaultUserChoiceAndReset() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)
        XCTAssertTrue(store.load(configuration: .standard).predictAheadWhileTyping)
        XCTAssertEqual(defaults.object(forKey: "cotabbyPredictAheadWhileTyping") as? Bool, true)

        store.savePredictAheadWhileTyping(false)
        XCTAssertFalse(store.load(configuration: .standard).predictAheadWhileTyping)
        XCTAssertEqual(defaults.object(forKey: "cotabbyPredictAheadWhileTyping") as? Bool, false)

        XCTAssertTrue(store.resetToDefaults(configuration: .standard).predictAheadWhileTyping)
        XCTAssertEqual(defaults.object(forKey: "cotabbyPredictAheadWhileTyping") as? Bool, true)
    }

    /// Bold and italic suggestions are opt-in: a fresh install draws plain ghost text, each choice
    /// persists on its own key, and a reset returns both to plain.
    func test_ghostTextStyle_defaultsPlainPersistsAndResets() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)
        let fresh = store.load(configuration: .standard)
        XCTAssertFalse(fresh.isGhostTextBold)
        XCTAssertFalse(fresh.isGhostTextItalic)

        store.saveGhostTextBold(true)
        store.saveGhostTextItalic(true)
        let saved = store.load(configuration: .standard)
        XCTAssertTrue(saved.isGhostTextBold)
        XCTAssertTrue(saved.isGhostTextItalic)
        XCTAssertEqual(defaults.object(forKey: "cotabbyGhostTextBold") as? Bool, true)
        XCTAssertEqual(defaults.object(forKey: "cotabbyGhostTextItalic") as? Bool, true)

        let reset = store.resetToDefaults(configuration: .standard)
        XCTAssertFalse(reset.isGhostTextBold)
        XCTAssertFalse(reset.isGhostTextItalic)
    }

    /// Tab-accept sparks are opt-in (Jiayi, Dec 5): off for a fresh install, saved when turned on,
    /// and off again after a reset.
    func test_tabAcceptSparks_defaultsOffPersistsAndResets() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)
        XCTAssertFalse(store.load(configuration: .standard).showsTabAcceptSparks)

        store.saveTabAcceptSparks(true)
        XCTAssertTrue(store.load(configuration: .standard).showsTabAcceptSparks)
        XCTAssertEqual(defaults.object(forKey: "cotabbyTabAcceptSparks") as? Bool, true)

        XCTAssertFalse(store.resetToDefaults(configuration: .standard).showsTabAcceptSparks)
    }

    func test_tabLeavesSingleLineFields_defaultsOffPersistsChoiceAndResets() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)
        XCTAssertFalse(store.load(configuration: .standard).tabLeavesSingleLineFields)

        store.saveTabLeavesSingleLineFields(true)
        XCTAssertTrue(store.load(configuration: .standard).tabLeavesSingleLineFields)
        XCTAssertEqual(defaults.object(forKey: "cotabbyTabLeavesSingleLineFields") as? Bool, true)

        XCTAssertFalse(store.resetToDefaults(configuration: .standard).tabLeavesSingleLineFields)
        XCTAssertNotEqual(defaults.object(forKey: "cotabbyTabLeavesSingleLineFields") as? Bool, true)
    }

    // MARK: - Suggestion timing

    func test_suggestWithinWords_preservesDefaultUserChoiceAndReset() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)

        XCTAssertTrue(store.load(configuration: .standard).suggestWithinWords)
        XCTAssertEqual(defaults.object(forKey: "cotabbySuggestWithinWords") as? Bool, true)

        store.saveSuggestWithinWords(false)
        XCTAssertFalse(store.load(configuration: .standard).suggestWithinWords)
        XCTAssertEqual(defaults.object(forKey: "cotabbySuggestWithinWords") as? Bool, false)

        XCTAssertTrue(store.resetToDefaults(configuration: .standard).suggestWithinWords)
        XCTAssertEqual(defaults.object(forKey: "cotabbySuggestWithinWords") as? Bool, true)
    }

    func test_suggestionTokenLimit_defaultsSavesClampedAndResets() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)

        XCTAssertEqual(store.load(configuration: .standard).suggestionTokenLimit, 8)
        store.saveSuggestionTokenLimit(10)
        XCTAssertEqual(store.load(configuration: .standard).suggestionTokenLimit, 10)
        store.saveSuggestionTokenLimit(500)
        XCTAssertEqual(store.load(configuration: .standard).suggestionTokenLimit, SuggestionLength.tokenLimits.upperBound)
        XCTAssertEqual(store.resetToDefaults(configuration: .standard).suggestionTokenLimit, 8)
    }

    // MARK: - Retired word-count length settings

    /// A length chosen before the token limit carries over: a preset as its equivalent, a custom
    /// range by its upper bound, and the pre-split "3-7" preset like "4-7".
    func test_load_carriesARetiredWordCountLengthOverToTheTokenLimit() async {
        let cases: [(preset: String?, custom: (using: Bool, high: Int)?, expected: Int)] = [
            ("1", nil, 3),
            ("2-4", nil, 6),
            ("3-7", nil, 10),
            ("12-20", nil, 26),
            ("4-7", (true, 15), 20),
            ("4-7", (false, 15), 10)
        ]
        for testCase in cases {
            let defaults = IsolatedUserDefaults.make()
            defaults.set(testCase.preset, forKey: "cotabbySelectedWordCountPreset")
            if let custom = testCase.custom {
                defaults.set(custom.using, forKey: "cotabbyUsingCustomWordCountRange")
                defaults.set(custom.high, forKey: "cotabbyCustomWordCountHighWords")
            }
            let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)
            XCTAssertEqual(data.suggestionTokenLimit, testCase.expected, "\(testCase)")
        }
    }

    /// Once a token limit is saved, the retired settings no longer decide it.
    func test_load_prefersTheSavedTokenLimitOverRetiredSettings() async {
        let defaults = IsolatedUserDefaults.make()
        defaults.set("12-20", forKey: "cotabbySelectedWordCountPreset")
        defaults.set(4, forKey: "cotabbySuggestionTokenLimit")
        XCTAssertEqual(SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard).suggestionTokenLimit, 4)
    }

    // MARK: - Indicator mode vs legacy bool

    func test_load_prefersIndicatorModeOverLegacyBool() async {
        let defaults = IsolatedUserDefaults.make()
        // Conflicting values: the newer mode key says hidden, the legacy bool says shown. The mode
        // key must win so users who toggled the indicator off in a newer build keep it off.
        defaults.set(ActivationIndicatorMode.hidden.rawValue, forKey: "cotabbySelectedIndicatorMode")
        defaults.set(true, forKey: "cotabbyShowCaretIndicator")

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertFalse(data.showIndicator)
    }

    func test_load_fallsBackToLegacyBoolWhenModeAbsent() async {
        let defaults = IsolatedUserDefaults.make()
        defaults.set(false, forKey: "cotabbyShowCaretIndicator")

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertFalse(data.showIndicator)
    }

    func test_load_writesBothIndicatorKeysBack() async {
        let defaults = IsolatedUserDefaults.make()

        _ = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        // The write-back keeps the legacy bool in sync with the mode so an older build reading the
        // legacy key still sees the right value.
        XCTAssertNotNil(defaults.string(forKey: "cotabbySelectedIndicatorMode"))
        XCTAssertNotNil(defaults.object(forKey: "cotabbyShowCaretIndicator"))
    }

    // MARK: - Debounce / focus-poll capping

    func test_load_capsPersistedDebounceAtShippedDefault() async {
        let defaults = IsolatedUserDefaults.make()
        defaults.set(999, forKey: "cotabbyDebounceMilliseconds")

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        // A stale high value (a previous default) must be capped so the latency improvement reaches
        // existing installs.
        XCTAssertEqual(data.debounceMilliseconds, SuggestionConfiguration.standard.debounceMilliseconds)
    }

    func test_load_capsPersistedFocusPollAtShippedDefault() async {
        let defaults = IsolatedUserDefaults.make()
        defaults.set(999, forKey: "cotabbyFocusPollIntervalMilliseconds")

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertEqual(
            data.focusPollIntervalMilliseconds,
            SuggestionConfiguration.standard.focusPollIntervalMilliseconds
        )
    }

    /// Below the shipped default, persisted timings are honored down to a 10 ms floor so a corrupt
    /// value cannot turn debounce or focus polling into a busy loop.
    func test_load_floorsPersistedDebounceAndFocusPollAtTenMilliseconds() async {
        let defaults = IsolatedUserDefaults.make()
        defaults.set(1, forKey: "cotabbyDebounceMilliseconds")
        defaults.set(-5, forKey: "cotabbyFocusPollIntervalMilliseconds")

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertEqual(data.debounceMilliseconds, 10)
        XCTAssertEqual(data.focusPollIntervalMilliseconds, 10)
    }

    // MARK: - Keybinding defaults

    func test_load_acceptanceKeyModifiersAbsentDefaultsToEmpty() async {
        let defaults = IsolatedUserDefaults.make()

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        // Absence means a pre-modifier-support install: the bare-key binding must keep working.
        XCTAssertTrue(data.shortcuts.acceptance.modifiers.isEmpty)
        XCTAssertEqual(data.shortcuts.acceptance.keyCode, SuggestionSettingsStore.defaultAcceptanceKeyCode)
    }

    func test_load_globalToggleAbsentDefaultsToDisabledSentinel() async {
        let defaults = IsolatedUserDefaults.make()

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        // The global-toggle hotkey is opt-in; an absent entry must NOT bind a real key.
        XCTAssertEqual(data.shortcuts.globalToggle, .unbound)
    }

    func test_load_absentFullAcceptanceKeysDecodeAsUnbound() async {
        let defaults = IsolatedUserDefaults.make()

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        // Accept Entire Suggestion is opt-in; an absent entry must NOT bind a real key.
        XCTAssertEqual(data.shortcuts.fullAcceptance, .unbound)
        XCTAssertEqual(defaults.integer(forKey: "cotabbyFullAcceptanceDefaultRevision"), 1)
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
        store.saveFullAcceptance(.key(explicitBacktick))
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

            let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

            XCTAssertEqual(data.shortcuts.fullAcceptance, .key(binding))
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

            let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

            XCTAssertEqual(data.shortcuts.fullAcceptance, slot.expected)
            XCTAssertEqual(defaults.object(forKey: "cotabbyFullAcceptanceKeyCode") as? Int, slot.keyCode)
            XCTAssertEqual(defaults.object(forKey: "cotabbyFullAcceptanceKeyModifiers") as? Int, slot.modifiers)
            XCTAssertEqual(defaults.string(forKey: "cotabbyFullAcceptanceKeyLabel"), slot.label)
            XCTAssertEqual(defaults.object(forKey: "cotabbyDoubleTapAcceptsEntireSuggestion") as? Bool, slot.doubleTap)
        }
    }

    // MARK: - Custom rules: absent seeds defaults, present is honored

    func test_load_customRulesAbsentSeedsBaseline() async {
        let defaults = IsolatedUserDefaults.make()

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertEqual(data.customRules, CustomRulesCatalog.defaultRules)
    }

    func test_load_customRulesPresentHonoredVerbatim() async {
        let defaults = IsolatedUserDefaults.make()
        defaults.set(["Write in the user's voice"], forKey: "cotabbyCustomRules")

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertEqual(data.customRules, CustomRulesCatalog.normalize(["Write in the user's voice"]))
    }

    // MARK: - Legacy custom-indicator PNG scrub

    func test_load_scrubsLegacyCustomIndicatorImageData() async {
        let defaults = IsolatedUserDefaults.make()
        defaults.set(Data([0x1, 0x2, 0x3]), forKey: "cotabbyCustomIndicatorImageData")

        _ = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertNil(defaults.data(forKey: "cotabbyCustomIndicatorImageData"))
    }

    // MARK: - Save / load round-trips

    func test_load_automaticTypoFixingDefaultsOff() async {
        let defaults = IsolatedUserDefaults.make()

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertFalse(data.automaticallyFixTypos)
    }

    func test_load_menuBarIconDefaultsVisible() async {
        let defaults = IsolatedUserDefaults.make()

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertTrue(data.isMenuBarIconVisible)
    }

    func test_load_lowPowerModeAutoDisableDefaultsOn() async {
        let defaults = IsolatedUserDefaults.make()

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertTrue(data.isLowPowerModeAutoDisableEnabled)
    }

    func test_saveThenLoad_roundTripsScalarFields() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)

        store.saveGloballyEnabled(false)
        store.saveUserName("Ada Lovelace")
        store.saveGhostTextOpacity(0.5)
        store.saveFastModeEnabled(true)
        store.saveAutomaticallyFixTypos(true)
        store.saveMenuBarIconVisible(false)
        store.saveFadeInSuggestions(false)
        store.saveFadeInDurationSeconds(0.25)
        store.saveLowPowerModeAutoDisableEnabled(false)

        let data = store.load(configuration: .standard)

        XCTAssertFalse(data.isGloballyEnabled)
        XCTAssertEqual(data.userName, "Ada Lovelace")
        XCTAssertEqual(data.ghostTextOpacity, 0.5, accuracy: 0.0001)
        XCTAssertTrue(data.isFastModeEnabled)
        XCTAssertTrue(data.automaticallyFixTypos)
        XCTAssertFalse(data.isMenuBarIconVisible)
        XCTAssertFalse(data.fadeInSuggestions)
        XCTAssertEqual(data.fadeInDurationSeconds, 0.25, accuracy: 0.0001)
        XCTAssertFalse(data.isLowPowerModeAutoDisableEnabled)
    }

    func test_saveThenLoad_roundTripsIndefinitePause() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)

        store.savePauseState(.indefinitely)

        XCTAssertEqual(store.load(configuration: .standard).pauseState, .indefinitely)
    }

    func test_loadDropsExpiredTimedPause() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)

        store.savePauseState(.until(Date().addingTimeInterval(-1)))

        XCTAssertNil(store.load(configuration: .standard).pauseState)
        XCTAssertNil(defaults.object(forKey: "cotabbySuggestionPauseState"))
    }

    func test_load_fadeInSuggestionsDefaultsOn() async {
        let defaults = IsolatedUserDefaults.make()

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertTrue(data.fadeInSuggestions)
    }

    /// The ghost size settings are gone; a value a user saved under one must not survive to be
    /// read again if a later setting ever reuses the key.
    func test_load_removesRetiredGhostSizeSettings() async {
        let defaults = IsolatedUserDefaults.make()
        for key in SuggestionSettingsStore.retiredGhostSizeDefaultsKeys {
            defaults.set(1.5, forKey: key)
        }

        _ = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        for key in SuggestionSettingsStore.retiredGhostSizeDefaultsKeys {
            XCTAssertNil(defaults.object(forKey: key), key)
        }
    }

    func test_load_fadeInDurationDefaultsToSecondFastestTick() async {
        let defaults = IsolatedUserDefaults.make()

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        // The UI reflects duration across the slider range, so 0.10s maps to speed-axis 0.25:
        // the second-fastest tick in the 0.05...0.30 band shown in Appearance settings.
        XCTAssertEqual(
            SuggestionSettingsStore.minimumFadeInDuration
                + SuggestionSettingsStore.maximumFadeInDuration
                - SuggestionSettingsStore.defaultFadeInDuration,
            0.25,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            data.fadeInDurationSeconds,
            SuggestionSettingsStore.defaultFadeInDuration,
            accuracy: 0.0001
        )
    }

    func test_load_migratesShippedFastestDefaultWithoutReenablingFade() async {
        let defaults = IsolatedUserDefaults.make()
        // v0.6.1-beta wrote its 0.05s default during every load, even when the slider was untouched.
        defaults.set(0.05, forKey: "cotabbyFadeInDurationSeconds")
        defaults.set(false, forKey: "cotabbyFadeInSuggestions")

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertEqual(data.fadeInDurationSeconds, 0.10, accuracy: 0.0001)
        XCTAssertFalse(data.fadeInSuggestions, "speed migration must not re-enable a disabled fade")
        XCTAssertEqual(defaults.integer(forKey: "cotabbyFadeInDurationDefaultRevision"), 1)
    }

    func test_load_preservesCustomizedFadeInDurationDuringDefaultMigration() async {
        let defaults = IsolatedUserDefaults.make()
        defaults.set(0.25, forKey: "cotabbyFadeInDurationSeconds")

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertEqual(data.fadeInDurationSeconds, 0.25, accuracy: 0.0001)
        XCTAssertEqual(defaults.integer(forKey: "cotabbyFadeInDurationDefaultRevision"), 1)
    }

    func test_load_preservesFastestTickChosenAfterDefaultMigration() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)
        // First launch upgrades the shipped default and records the one-time revision.
        defaults.set(0.05, forKey: "cotabbyFadeInDurationSeconds")
        XCTAssertEqual(store.load(configuration: .standard).fadeInDurationSeconds, 0.10, accuracy: 0.0001)

        // The same numeric value now comes from an explicit slider selection and must remain fastest.
        store.saveFadeInDurationSeconds(0.05)

        let data = store.load(configuration: .standard)

        XCTAssertEqual(data.fadeInDurationSeconds, 0.05, accuracy: 0.0001)
    }

    func test_load_clampsOutOfRangeFadeInDuration() async {
        let defaults = IsolatedUserDefaults.make()
        // Above the ceiling: must clamp down so a hand-edited default can't strand the user on a fade
        // long enough to read as the suggestion lagging the caret.
        defaults.set(5.0, forKey: "cotabbyFadeInDurationSeconds")

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertEqual(
            data.fadeInDurationSeconds,
            SuggestionSettingsStore.maximumFadeInDuration,
            accuracy: 0.0001
        )
    }

    func test_saveThenLoad_roundTripsAcceptanceKey() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)

        store.saveAcceptanceKey(SuggestionShortcutBindingSettings(keyCode: 36, modifiers: [], label: "Return"))

        let data = store.load(configuration: .standard)

        XCTAssertEqual(data.shortcuts.acceptance, SuggestionShortcutBindingSettings(keyCode: 36, modifiers: [], label: "Return"))
    }

    func test_load_clampsOutOfRangeGhostTextOpacity() async {
        let defaults = IsolatedUserDefaults.make()
        // Below the floor: must clamp up rather than render the suggestion invisible.
        defaults.set(0.01, forKey: "cotabbyGhostTextOpacity")

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertEqual(data.ghostTextOpacity, SuggestionSettingsStore.minimumGhostTextOpacity, accuracy: 0.0001)
    }

    // MARK: - Spelling dictionaries

    func test_load_spellingDictionariesAbsentDefaultsToEnglish() async {
        let defaults = IsolatedUserDefaults.make()

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertEqual(
            data.enabledSpellingDictionaryCodes,
            SpellingDictionaryCatalog.defaultEnabledCodes
        )
    }

    func test_load_spellingDictionariesFiltersUnknownCodesAndStabilizesOrder() async {
        let defaults = IsolatedUserDefaults.make()
        defaults.set([" ru ", "unknown", "de", "ru"], forKey: "cotabbyEnabledSpellingDictionaryCodes")

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertEqual(data.enabledSpellingDictionaryCodes, ["de", "ru"])
        XCTAssertEqual(
            defaults.stringArray(forKey: "cotabbyEnabledSpellingDictionaryCodes"),
            ["de", "ru"]
        )
    }

    func test_load_spellingDictionariesPreservesExplicitEmptySelection() async {
        let defaults = IsolatedUserDefaults.make()
        defaults.set([String](), forKey: "cotabbyEnabledSpellingDictionaryCodes")

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertTrue(data.enabledSpellingDictionaryCodes.isEmpty)
    }

    // MARK: - Power-based switching profiles

    func test_load_powerProfileEnginesDefaultToOpenSourceWhenAbsent() async {
        let defaults = IsolatedUserDefaults.make()

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        // A fresh install has no per-power-source engine stored: both default to Open Source so the
        // pre-engine behavior (local model switching only) is preserved.
        XCTAssertEqual(data.batteryEngine, .llamaOpenSource)
        XCTAssertEqual(data.pluggedInEngine, .llamaOpenSource)
    }

    func test_saveThenLoad_roundTripsPowerProfileEngines() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)

        store.saveBatteryEngine(.appleIntelligence)
        store.savePluggedInEngine(.llamaOpenSource)
        store.savePluggedInModelFilename("big-model.gguf")
        store.saveBatteryEndpointModelName("battery-endpoint")
        store.savePluggedInEndpointModelName("plugged-endpoint")

        let data = store.load(configuration: .standard)

        XCTAssertEqual(data.batteryEngine, .appleIntelligence)
        XCTAssertEqual(data.pluggedInEngine, .llamaOpenSource)
        XCTAssertEqual(data.pluggedInModelFilename, "big-model.gguf")
        XCTAssertEqual(data.batteryEndpointModelName, "battery-endpoint")
        XCTAssertEqual(data.pluggedInEndpointModelName, "plugged-endpoint")
    }

    func test_endpointDefaultsAndSettingsRoundTrip() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)

        let initial = store.load(configuration: .standard)
        XCTAssertEqual(
            initial.openAICompatibleBaseURL,
            OpenAICompatibleEndpointConfiguration.defaultBaseURLString
        )
        XCTAssertEqual(initial.openAICompatibleModelName, "")
        XCTAssertEqual(initial.openAICompatibleAPIMode, .chatCompletions)

        store.saveOpenAICompatibleBaseURL("https://example.com/v1")
        store.saveOpenAICompatibleModelName("custom")
        store.saveOpenAICompatibleAPIMode(.completions)
        let reloaded = store.load(configuration: .standard)

        XCTAssertEqual(reloaded.openAICompatibleBaseURL, "https://example.com/v1")
        XCTAssertEqual(reloaded.openAICompatibleModelName, "custom")
        XCTAssertEqual(reloaded.openAICompatibleAPIMode, .completions)
    }

    func test_load_legacyModelOnlyProfilePreservedWithOpenSourceEngine() async {
        let defaults = IsolatedUserDefaults.make()
        // A user upgrading from the model-only release has filenames but no engine keys. The model
        // selections must survive and the engine must resolve to Open Source so their setup is intact.
        defaults.set("small-model.gguf", forKey: "cotabbyBatteryModelFilename")
        defaults.set("big-model.gguf", forKey: "cotabbyPluggedInModelFilename")

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertEqual(data.batteryEngine, .llamaOpenSource)
        XCTAssertEqual(data.batteryModelFilename, "small-model.gguf")
        XCTAssertEqual(data.pluggedInEngine, .llamaOpenSource)
        XCTAssertEqual(data.pluggedInModelFilename, "big-model.gguf")
    }

    // MARK: - Custom suggestion text color

    func test_load_normalizesPersistedColorHexAndWritesItBack() async {
        let defaults = IsolatedUserDefaults.make()
        // Hand-written value: leading #, lowercase, stray whitespace. The store must canonicalize it
        // so the overlay and the picker agree on one representation.
        defaults.set("  #a1b2c3 ", forKey: "cotabbyCustomSuggestionTextColorHex")

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertEqual(data.customSuggestionTextColorHex, "A1B2C3")
        XCTAssertEqual(defaults.string(forKey: "cotabbyCustomSuggestionTextColorHex"), "A1B2C3")
    }

    func test_load_discardsMalformedColorHex() async {
        let defaults = IsolatedUserDefaults.make()
        defaults.set("ZZZZZZ", forKey: "cotabbyCustomSuggestionTextColorHex")

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertNil(data.customSuggestionTextColorHex)
        // The write-back must scrub the unusable value rather than re-persisting it.
        XCTAssertNil(defaults.string(forKey: "cotabbyCustomSuggestionTextColorHex"))
    }

    func test_saveCustomSuggestionTextColorHex_persistsValueAndNilRemoves() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)

        store.saveCustomSuggestionTextColorHex("AABBCC")
        XCTAssertEqual(defaults.string(forKey: "cotabbyCustomSuggestionTextColorHex"), "AABBCC")

        store.saveCustomSuggestionTextColorHex(nil)
        XCTAssertNil(defaults.object(forKey: "cotabbyCustomSuggestionTextColorHex"))
    }

    func test_normalizedHexString_acceptsOnlySixHexDigits() async {
        XCTAssertNil(SuggestionSettingsStore.normalizedHexString(nil))
        XCTAssertEqual(SuggestionSettingsStore.normalizedHexString("#ffcc00"), "FFCC00")
        XCTAssertEqual(SuggestionSettingsStore.normalizedHexString(" 0011fF "), "0011FF")
        XCTAssertNil(SuggestionSettingsStore.normalizedHexString("FFF"), "Three-digit shorthand is not supported")
        XCTAssertNil(SuggestionSettingsStore.normalizedHexString("A1B2C3D"), "Seven digits is not a color")
        XCTAssertNil(SuggestionSettingsStore.normalizedHexString("GGGGGG"), "Non-hex characters must be rejected")
    }

    // MARK: - Clamp guards

    /// Every presentation clamp pins out-of-range values to its own bounds, passes in-range values
    /// through, and maps non-finite input (a corrupt or hand-edited default) to the shipped default
    /// rather than to a bound, so NaN can never reach layout.
    func test_clampFunctions_boundFiniteValuesAndDefaultNonFinite() async {
        typealias Store = SuggestionSettingsStore
        let clamps: [(name: String, clamp: @MainActor (Double) -> Double, min: Double, max: Double, fallback: Double)] = [
            ("opacity", Store.clampedGhostTextOpacity,
             Store.minimumGhostTextOpacity, Store.maximumGhostTextOpacity, Store.defaultGhostTextOpacity),
            ("fade duration", Store.clampedFadeInDuration,
             Store.minimumFadeInDuration, Store.maximumFadeInDuration, Store.defaultFadeInDuration)
        ]
        for entry in clamps {
            XCTAssertEqual(entry.clamp(entry.min - 100), entry.min, entry.name)
            XCTAssertEqual(entry.clamp(entry.max + 100), entry.max, entry.name)
            let midpoint = (entry.min + entry.max) / 2
            XCTAssertEqual(entry.clamp(midpoint), midpoint, entry.name)
            for nonFinite in [Double.nan, .infinity, -.infinity] {
                XCTAssertEqual(entry.clamp(nonFinite), entry.fallback, "\(entry.name) \(nonFinite)")
            }
        }
    }

    // MARK: - Extended context and display names

    /// Extended context is capped at the advertised maximum but never trimmed: the editor writes
    /// back on every keystroke, so trimming would eat a space the user is in the middle of typing.
    func test_normalizedExtendedContext_capsLengthWithoutTrimming() async {
        let maximum = SuggestionSettingsStore.maximumExtendedContextCharacters
        let atCap = String(repeating: "a", count: maximum)
        XCTAssertEqual(SuggestionSettingsStore.normalizedExtendedContext(atCap), atCap)
        XCTAssertEqual(SuggestionSettingsStore.normalizedExtendedContext(atCap + "b"), atCap)
        XCTAssertEqual(SuggestionSettingsStore.normalizedExtendedContext("  word  "), "  word  ")
    }

    func test_load_capsPersistedExtendedContext() async {
        let defaults = IsolatedUserDefaults.make()
        let maximum = SuggestionSettingsStore.maximumExtendedContextCharacters
        defaults.set(String(repeating: "x", count: maximum + 300), forKey: "cotabbyExtendedContext")

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertEqual(data.extendedContext, String(repeating: "x", count: maximum))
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

    // MARK: - Disabled-app rule sanitization

    /// Debug recording is off for a fresh install. It used to be "Record completions", on by
    /// default, so an install that has run before keeps recording unless it chose otherwise.
    func test_load_debugRecordingIsOffOnlyForAFreshInstall() async {
        let fresh = IsolatedUserDefaults.make()
        XCTAssertFalse(SuggestionSettingsStore(userDefaults: fresh).load(configuration: .standard).isDebugRecordingEnabled)

        let existing = IsolatedUserDefaults.make()
        existing.set(true, forKey: "cotabbyGloballyEnabled")
        XCTAssertTrue(SuggestionSettingsStore(userDefaults: existing).load(configuration: .standard).isDebugRecordingEnabled)
        XCTAssertTrue(CotabbyDebugOptions.isRecording(existing), "the resolved value is written back for readers off the main actor")

        existing.set(false, forKey: CotabbyDebugOptions.recordingDefaultsKey)
        XCTAssertFalse(SuggestionSettingsStore(userDefaults: existing).load(configuration: .standard).isDebugRecordingEnabled)
    }

    func test_load_startsWithTheDefaultDisabledAppsUntilTheListIsSaved() async {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)

        let fresh = store.load(configuration: .standard).disabledAppRules
        XCTAssertEqual(
            Set(fresh.map(\.bundleIdentifier)),
            Set(SuggestionSettingsStore.defaultDisabledAppRules.map(\.bundleIdentifier))
        )

        // An emptied list is the user's choice, not "never chosen", so the defaults stay away.
        store.saveDisabledAppRules([])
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

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertEqual(data.disabledAppRules.map(\.bundleIdentifier), ["com.example.keep"])
        // A blank display name falls back to the bundle identifier so the row is never unlabeled.
        XCTAssertEqual(data.disabledAppRules.first?.displayName, "com.example.keep")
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

    func test_normalizedBundleIdentifier_nilAndBlankCollapseToNil() async {
        XCTAssertNil(SuggestionSettingsStore.normalizedBundleIdentifier(nil))
        XCTAssertNil(SuggestionSettingsStore.normalizedBundleIdentifier("   "))
        XCTAssertEqual(SuggestionSettingsStore.normalizedBundleIdentifier(" com.example.app "), "com.example.app")
    }

    // MARK: - Corrupt persisted types degrade gracefully

    func test_load_recoversFromWrongValueTypesInDefaults() async {
        let defaults = IsolatedUserDefaults.make()
        // A hand-edited or corrupted plist can hold the wrong type under our keys. Load must treat
        // each one as "present but unusable" and degrade to a safe value instead of crashing.
        // Data is used for the user name because UserDefaults converts numbers to strings.
        defaults.set(Data([0x01]), forKey: "cotabbyUserName")
        defaults.set("not-an-array", forKey: "cotabbyCustomRules")
        defaults.set("not-an-array", forKey: "cotabbyResponseLanguages")
        defaults.set("not-an-array", forKey: "cotabbyEnabledSpellingDictionaryCodes")

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertEqual(data.userName, "")
        XCTAssertEqual(data.customRules, [])
        XCTAssertEqual(data.responseLanguages, [])
        XCTAssertEqual(data.enabledSpellingDictionaryCodes, [])
    }

    // MARK: - Reset to defaults

    func test_resetToDefaults_clearsAllKeysAndReloadsDefaults() async {
        // Baseline: defaults resolved from a clean suite.
        let pristine = SuggestionSettingsStore(userDefaults: IsolatedUserDefaults.make())
            .load(configuration: .standard)

        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionSettingsStore(userDefaults: defaults)

        // Dirty every persisted field with a genuine non-default (correct types, through the same save
        // methods the facade uses), plus the legacy single-language key. If `resetToDefaults` misses
        // any key, the reloaded data stays != pristine and the Equatable check below fails loudly.
        store.saveGloballyEnabled(false)
        store.savePauseState(.indefinitely)
        store.saveDisabledAppRules(
            [DisabledApplicationRule(bundleIdentifier: "com.example.app", displayName: "Example")]
        )
        store.saveSuggestInIntegratedTerminals(true)
        store.saveShowIndicator(false)
        store.saveShowAcceptanceHint(false)
        store.saveCustomSuggestionTextColorHex("A1B2C3")
        store.saveGhostTextOpacity(0.4)
        store.saveSelectedEngine(.appleIntelligence)
        store.saveOpenAICompatibleBaseURL("https://example.com/v1")
        store.saveOpenAICompatibleModelName("remote-model")
        store.saveOpenAICompatibleAPIMode(.completions)
        store.saveSuggestionTokenLimit(20)
        defaults.set("12-20", forKey: "cotabbySelectedWordCountPreset")
        store.saveSurfaceContextEnabled(false)
        store.saveFastModeEnabled(true)
        store.saveSuppressCompletionsOnTypo(false)
        store.saveOfferTypoCorrections(false)
        store.saveEnabledSpellingDictionaryCodes([])
        store.saveAutomaticallyFixTypos(true)
        store.saveDebugRecordingEnabled(true)
        store.saveLowPowerModeAutoDisableEnabled(false)
        store.saveMirrorPreference(.alwaysMirror)
        store.saveUserName("Ada")
        store.saveCustomRules(["Be terse"])
        store.saveExtendedContext("glossary")
        store.saveResponseLanguages([])
        store.saveDebounceMilliseconds(15)
        store.saveFocusPollIntervalMilliseconds(30)
        store.saveMultiLineEnabled(true)
        store.saveEmojiPickerEnabled(false)
        store.saveMacroExpansionEnabled(false)
        store.savePreferredEmojiSkinTone(.mediumDark)
        store.savePreferredEmojiGender(.female)
        store.saveAddSpaceAfterAccept(true)
        store.saveStreamSuggestionsWhileGenerating(true)
        store.savePredictAheadWhileTyping(false)
        store.saveFadeInSuggestions(false)
        store.saveFadeInDurationSeconds(0.25)
        store.saveAcceptanceKey(SuggestionShortcutBindingSettings(keyCode: 36, modifiers: [], label: "Return"))
        store.saveFullAcceptance(.doubleTapOfAcceptWord)
        store.saveGlobalToggleKey(SuggestionShortcutBindingSettings(keyCode: 47, modifiers: [], label: "."))
        store.saveAcceptanceGranularity(.phrase)
        store.savePowerBasedModelSwitchingEnabled(true)
        store.saveBatteryEngine(.appleIntelligence)
        store.saveBatteryModelFilename("small.gguf")
        store.saveBatteryEndpointModelName("small-endpoint")
        store.savePluggedInEngine(.appleIntelligence)
        store.savePluggedInModelFilename("big.gguf")
        store.savePluggedInEndpointModelName("big-endpoint")
        defaults.set("Spanish", forKey: "cotabbyResponseLanguage")

        // Sanity: the dirty values really landed, so the assertions below aren't vacuous.
        XCTAssertNotEqual(store.load(configuration: .standard), pristine)

        let afterReset = store.resetToDefaults(configuration: .standard)

        XCTAssertEqual(afterReset, pristine)
        XCTAssertEqual(store.load(configuration: .standard), pristine, "reset must persist for the next launch")
        XCTAssertNil(defaults.object(forKey: "cotabbyResponseLanguage"), "the legacy key must be scrubbed too")
        XCTAssertNil(defaults.object(forKey: "cotabbySelectedWordCountPreset"), "a retired length must not come back")
    }
}
