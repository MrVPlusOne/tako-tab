import Combine
import CoreGraphics
import XCTest
@testable import Cotabby

/// Locks the settings facade: every setter persists through the store (so a fresh model reload
/// sees the value), every guard makes repeat writes no-ops, and the cross-field policies
/// (keybinding conflicts, hint-label fallback, power-profile seeding) hold. The pure store is
/// tested in isolation in `SuggestionSettingsStoreTests`; these tests cover the facade wiring,
/// which is exactly the layer a renamed defaults key or a dropped save call would break.
@MainActor
final class SuggestionSettingsModelTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = IsolatedUserDefaults.make()
    }

    override func tearDown() {
        defaults = nil
        super.tearDown()
    }

    private func makeModel() -> SuggestionSettingsModel {
        SuggestionSettingsModel(configuration: .standard, userDefaults: defaults)
    }

    // MARK: - Setter persistence round-trip

    func test_debugOverlaysDefaultOffPublishPersistAndResetWithoutChangingInference() {
        let model = makeModel()
        let inferenceSettings = model.snapshot
        var values: [Bool] = []
        let subscription = model.$showDevelopmentDebugOverlays.sink { values.append($0) }
        defer { subscription.cancel() }
        XCTAssertFalse(model.showDevelopmentDebugOverlays)

        model.setShowDevelopmentDebugOverlays(true)
        model.setShowDevelopmentDebugOverlays(true)
        XCTAssertEqual(values, [false, true])
        XCTAssertTrue(model.domainSettings.presentation.showDevelopmentDebugOverlays)
        XCTAssertTrue(makeModel().showDevelopmentDebugOverlays)
        XCTAssertEqual(model.snapshot, inferenceSettings)

        model.resetToDefaults()
        XCTAssertEqual(values.last, false)
        XCTAssertFalse(makeModel().showDevelopmentDebugOverlays)
    }

    func test_setters_persistThroughStoreAndReloadInAFreshModel() {
        let model = makeModel()

        // Each setter runs twice with the same value: the first call exercises the mutate+save
        // path, the second the same-value guard. A silent guard regression (saving anyway) is
        // invisible here, but a broken save or a load/save key mismatch fails the reload below.
        for _ in 0..<2 {
            model.setGloballyEnabled(false)
            model.pauseSuggestions(for: .indefinitely)
            model.selectEngine(.appleIntelligence)
            model.setOpenAICompatibleBaseURL("https://models.example.com/v1")
            model.setOpenAICompatibleModelName("endpoint-model")
            model.setOpenAICompatibleAPIMode(.completions)
            model.setSuggestionTokenLimit(20)
            model.setFastModeEnabled(true)
            model.setSuppressCompletionsOnTypo(true)
            model.setDebugRecordingEnabled(true)
            model.setLowPowerModeAutoDisableEnabled(false)
            model.setMenuBarIconVisible(false)
            model.setMirrorPreference(.alwaysMirror)
            model.setMultiLineEnabled(true)
            model.setSuggestWithinWords(false)
            model.setSuggestInIntegratedTerminals(true)
            model.setShowIndicator(false)
            model.setShowAcceptanceHint(false)
            model.setUserName("Ada")
            model.setExtendedContext("Glossary: cotabby means tea whisk")
            // Mid-range values: a load path that re-clamped to a bound would fail the reload below.
            model.setGhostTextOpacity(0.5)
            model.setCustomSuggestionTextColorHex("#a1b2c3")
        }

        let reloaded = makeModel()
        XCTAssertFalse(reloaded.isGloballyEnabled)
        XCTAssertTrue(reloaded.isTemporarilyPaused)
        XCTAssertEqual(reloaded.selectedEngine, .appleIntelligence)
        XCTAssertEqual(reloaded.openAICompatibleBaseURL, "https://models.example.com/v1")
        XCTAssertEqual(reloaded.openAICompatibleModelName, "endpoint-model")
        XCTAssertEqual(reloaded.openAICompatibleAPIMode, .completions)
        XCTAssertEqual(reloaded.suggestionTokenLimit, 20)
        XCTAssertTrue(reloaded.isFastModeEnabled)
        XCTAssertTrue(reloaded.suppressCompletionsOnTypo)
        XCTAssertTrue(reloaded.isDebugRecordingEnabled)
        XCTAssertFalse(reloaded.isLowPowerModeAutoDisableEnabled)
        XCTAssertFalse(reloaded.isMenuBarIconVisible)
        XCTAssertEqual(reloaded.mirrorPreference, .alwaysMirror)
        XCTAssertTrue(reloaded.isMultiLineEnabled)
        XCTAssertFalse(reloaded.suggestWithinWords)
        XCTAssertTrue(reloaded.suggestInIntegratedTerminals)
        XCTAssertFalse(reloaded.showIndicator)
        XCTAssertFalse(reloaded.showAcceptanceHint)
        XCTAssertEqual(reloaded.userName, "Ada")
        XCTAssertEqual(reloaded.extendedContext, "Glossary: cotabby means tea whisk")
        XCTAssertEqual(reloaded.ghostTextOpacity, 0.5)
        XCTAssertEqual(reloaded.customSuggestionTextColorHex, "A1B2C3")
    }

    // MARK: - Reset to defaults

    func test_resetToDefaults_restoresEveryFieldToItsDefault() {
        // Seed the fields that have no facade setter (keybindings, debounce/poll, list-valued prefs)
        // straight through a store on the same suite, so the model loads them non-default and the
        // assertions below would catch a missing line in `resetToDefaults`'s fan-out for any of them.
        let seed = SuggestionSettingsStore(userDefaults: defaults)
        seed.saveAcceptanceKey(SuggestionShortcutBindingSettings(keyCode: 36, modifiers: [], label: "Return"))
        seed.saveFullAcceptance(.key(SuggestionShortcutBindingSettings(keyCode: 49, modifiers: [], label: "Space")))
        seed.saveGlobalToggleKey(SuggestionShortcutBindingSettings(keyCode: 47, modifiers: [], label: "."))
        seed.saveDebounceMilliseconds(15)
        seed.saveFocusPollIntervalMilliseconds(30)
        seed.saveResponseLanguages(["French"])
        seed.saveDisabledAppRules(
            [DisabledApplicationRule(bundleIdentifier: "com.example.app", displayName: "Example")]
        )

        let model = makeModel()

        // Dirty every field reachable through a setter with a genuine non-default value.
        model.setGloballyEnabled(false)
        model.selectEngine(.appleIntelligence)
        model.setOpenAICompatibleBaseURL("https://models.example.com/v1")
        model.setOpenAICompatibleModelName("endpoint-model")
        model.setOpenAICompatibleAPIMode(.completions)
        model.setSuggestionTokenLimit(20)
        model.setSurfaceContextEnabled(false)
        model.setFastModeEnabled(true)
        model.setSuppressCompletionsOnTypo(false)
        model.setDebugRecordingEnabled(true)
        model.setLowPowerModeAutoDisableEnabled(false)
        model.setMirrorPreference(.alwaysMirror)
        model.setMultiLineEnabled(true)
        model.setSuggestWithinWords(false)
        model.setSuggestInIntegratedTerminals(true)
        model.setShowIndicator(false)
        model.setShowAcceptanceHint(false)
        model.setUserName("Ada")
        model.setExtendedContext("Glossary: cotabby means tea whisk")
        model.setGhostTextOpacity(SuggestionSettingsStore.minimumGhostTextOpacity)
        model.setCustomSuggestionTextColorHex("#a1b2c3")

        model.resetToDefaults()

        // A model freshly loaded on a clean suite IS the default state; compare field-for-field so a
        // dropped assignment in `resetToDefaults` (or a missed store key) fails here.
        let pristine = SuggestionSettingsModel(configuration: .standard, userDefaults: IsolatedUserDefaults.make())

        XCTAssertEqual(model.isGloballyEnabled, pristine.isGloballyEnabled)
        XCTAssertEqual(model.selectedEngine, pristine.selectedEngine)
        XCTAssertEqual(model.openAICompatibleBaseURL, pristine.openAICompatibleBaseURL)
        XCTAssertEqual(model.openAICompatibleModelName, pristine.openAICompatibleModelName)
        XCTAssertEqual(model.openAICompatibleAPIMode, pristine.openAICompatibleAPIMode)
        XCTAssertEqual(model.suggestionTokenLimit, pristine.suggestionTokenLimit)
        XCTAssertEqual(model.isSurfaceContextEnabled, pristine.isSurfaceContextEnabled)
        XCTAssertEqual(model.isFastModeEnabled, pristine.isFastModeEnabled)
        XCTAssertEqual(model.suppressCompletionsOnTypo, pristine.suppressCompletionsOnTypo)
        XCTAssertEqual(model.isDebugRecordingEnabled, pristine.isDebugRecordingEnabled)
        XCTAssertEqual(model.isLowPowerModeAutoDisableEnabled, pristine.isLowPowerModeAutoDisableEnabled)
        XCTAssertEqual(model.mirrorPreference, pristine.mirrorPreference)
        XCTAssertEqual(model.isMultiLineEnabled, pristine.isMultiLineEnabled)
        XCTAssertEqual(model.suggestWithinWords, pristine.suggestWithinWords)
        XCTAssertEqual(model.suggestInIntegratedTerminals, pristine.suggestInIntegratedTerminals)
        XCTAssertEqual(model.showIndicator, pristine.showIndicator)
        XCTAssertEqual(model.showAcceptanceHint, pristine.showAcceptanceHint)
        XCTAssertEqual(model.userName, pristine.userName)
        XCTAssertEqual(model.extendedContext, pristine.extendedContext)
        XCTAssertEqual(model.ghostTextOpacity, pristine.ghostTextOpacity)
        XCTAssertEqual(model.customSuggestionTextColorHex, pristine.customSuggestionTextColorHex)
        // Seeded (no-setter) fields:
        XCTAssertEqual(model.acceptanceKeyCode, pristine.acceptanceKeyCode)
        XCTAssertEqual(model.acceptanceKeyLabel, pristine.acceptanceKeyLabel)
        XCTAssertEqual(model.fullAcceptanceKeyCode, pristine.fullAcceptanceKeyCode)
        XCTAssertEqual(model.fullAcceptanceKeyLabel, pristine.fullAcceptanceKeyLabel)
        XCTAssertEqual(model.globalToggleKeyCode, pristine.globalToggleKeyCode)
        XCTAssertEqual(model.globalToggleKeyLabel, pristine.globalToggleKeyLabel)
        XCTAssertEqual(model.debounceMilliseconds, pristine.debounceMilliseconds)
        XCTAssertEqual(model.focusPollIntervalMilliseconds, pristine.focusPollIntervalMilliseconds)
        XCTAssertEqual(model.responseLanguages, pristine.responseLanguages)
        XCTAssertEqual(model.disabledAppRules, pristine.disabledAppRules)

        // Durable: a fresh model on the same suite reads the defaults the reset persisted.
        let reloaded = makeModel()
        XCTAssertEqual(reloaded.isGloballyEnabled, pristine.isGloballyEnabled)
        XCTAssertEqual(reloaded.userName, pristine.userName)
        XCTAssertEqual(reloaded.mirrorPreference, pristine.mirrorPreference)
        XCTAssertEqual(reloaded.acceptanceKeyCode, pristine.acceptanceKeyCode)
        XCTAssertEqual(reloaded.disabledAppRules, pristine.disabledAppRules)
    }

    func test_endpointCredentialReset() throws {
        let credentials = InMemoryOpenAICompatibleCredentialStore(apiKey: "secret")
        let model = SuggestionSettingsModel(
            configuration: .standard,
            userDefaults: defaults,
            endpointCredentialStore: credentials
        )

        XCTAssertEqual(try model.openAICompatibleAPIKey(), "secret")

        try model.saveOpenAICompatibleAPIKey("replacement")
        XCTAssertEqual(model.endpointCredentialRevision, 1)

        model.resetToDefaults()

        XCTAssertNil(try model.openAICompatibleAPIKey())
        XCTAssertEqual(model.endpointCredentialRevision, 2)
    }

    // MARK: - Local runtime residency

    /// `AppDelegate` starts or stops the runtime from these emissions. Each one must reflect the
    /// setting that was just written, not the value it replaced: `@Published` sends from `willSet`,
    /// so a decision built by reading the properties back would turn "Keep Fallback Model Loaded"
    /// into its opposite.
    func test_localRuntimeResidencyPublisher_emitsTheDecisionForTheNewSettings() {
        let model = makeModel()
        model.selectEngine(.appleIntelligence)
        var decisions: [Bool] = []
        let subscription = model.localRuntimeResidencyPublisher.sink { decisions.append($0) }
        defer { subscription.cancel() }
        XCTAssertEqual(decisions, [false], "Defaults keep the fallback on but do not preload its model")

        model.setKeepsFallbackModelLoaded(true)
        XCTAssertEqual(decisions, [false, true])
        XCTAssertTrue(model.keepsLocalRuntimeLoaded)

        model.setAppleLanguageFallbackEnabled(false)
        XCTAssertEqual(decisions, [false, true, false], "Keep-loaded means nothing once the fallback is off")

        model.setAppleLanguageFallbackEnabled(true)
        model.selectEngine(.openAICompatible)
        XCTAssertEqual(decisions, [false, true, false, true, false])
        XCTAssertFalse(model.keepsLocalRuntimeLoaded)

        model.selectEngine(.llamaOpenSource)
        XCTAssertEqual(decisions.last, true)
        XCTAssertTrue(model.keepsLocalRuntimeLoaded)
    }

    func test_localRuntimeResidencyPublisher_repeatsAnUnchangedDecisionOnEngineSwitch() {
        // Apple Intelligence without keep-loaded and the endpoint both answer "not resident". The
        // repeat must still arrive: it is what stops a model the fallback loaded on demand.
        let model = makeModel()
        model.selectEngine(.appleIntelligence)
        var decisions: [Bool] = []
        let subscription = model.localRuntimeResidencyPublisher.sink { decisions.append($0) }
        defer { subscription.cancel() }

        model.selectEngine(.openAICompatible)
        model.selectEngine(.openAICompatible)

        XCTAssertEqual(decisions, [false, false], "A repeated write of the same engine is not a change")
    }

    /// `snapshot` and `snapshotPublisher` build the same value from two hand-written field lists.
    /// Dirtying a field from every publisher group and comparing the two catches a setting that was
    /// added to one list but not the other, or wired to the wrong slot in the publisher's tuples.
    func test_snapshotPublisher_emitsTheSameSnapshotTheModelReports() {
        let model = makeModel()
        var latest: SuggestionSettingsSnapshot?
        let subscription = model.snapshotPublisher.sink { latest = $0 }
        defer { subscription.cancel() }

        model.setGloballyEnabled(false)
        model.pauseSuggestions(for: .indefinitely)
        model.disableApplication(bundleIdentifier: "com.example.app", displayName: "Example")
        model.selectEngine(.appleIntelligence)
        model.setSuggestionTokenLimit(20)
        model.setSurfaceContextEnabled(false)
        model.setFastModeEnabled(true)
        model.setMirrorPreference(.alwaysMirror)
        model.setSuppressCompletionsOnTypo(false)
        model.setUserName("Ada")
        model.setLanguages(["French"])
        model.setExtendedContext("Glossary")
        model.setMultiLineEnabled(true)
        model.setSuggestWithinWords(false)
        model.setDoubleTapFullAcceptance()
        model.setTabLeavesSingleLineFields(true)
        model.setSuggestInIntegratedTerminals(true)
        model.setLowPowerModeAutoDisableEnabled(false)

        XCTAssertEqual(latest, model.snapshot)
        // Guards against the comparison passing only because nothing above reached the snapshot.
        XCTAssertNotEqual(latest, makePristineModel().snapshot)
    }

    private func makePristineModel() -> SuggestionSettingsModel {
        SuggestionSettingsModel(configuration: .standard, userDefaults: IsolatedUserDefaults.make())
    }

    // MARK: - Endpoint configuration

    func test_openAICompatibleConfiguration_validatesTheStoredEndpointFields() throws {
        let model = makeModel()
        model.setOpenAICompatibleBaseURL("http://localhost:1234/")
        model.setOpenAICompatibleModelName("  local-model  ")
        model.setOpenAICompatibleAPIMode(.chatCompletions)

        let configuration = try model.openAICompatibleConfiguration

        XCTAssertEqual(configuration.baseURL.absoluteString, "http://localhost:1234/v1")
        XCTAssertEqual(configuration.modelName, "local-model")
        XCTAssertEqual(configuration.apiMode, .chatCompletions)

        model.setOpenAICompatibleBaseURL("ftp://example.com/v1")
        XCTAssertThrowsError(try model.openAICompatibleConfiguration) { error in
            XCTAssertEqual(error as? OpenAICompatibleEndpointError, .invalidBaseURL)
        }
    }

    func test_openAICompatibleConfigurationError_namesWhatBlocksTheEndpoint() {
        let model = makeModel()
        model.setOpenAICompatibleBaseURL("http://localhost:1234/v1")

        // A valid URL with no model chosen still cannot serve a request.
        XCTAssertEqual(
            model.openAICompatibleConfigurationError,
            OpenAICompatibleEndpointError.emptyModelName.localizedDescription
        )

        model.setOpenAICompatibleModelName("local-model")
        XCTAssertNil(model.openAICompatibleConfigurationError)

        model.setOpenAICompatibleBaseURL("ftp://example.com/v1")
        XCTAssertEqual(
            model.openAICompatibleConfigurationError,
            OpenAICompatibleEndpointError.invalidBaseURL.localizedDescription
        )
    }

    // MARK: - Defaults

    /// A fresh install starts with fast mode off and the mirror automatic, both in the model and
    /// in the snapshot the request factory reads.
    func test_freshModel_keepsFastModeOffAndMirrorAutomatic() {
        let model = makeModel()

        XCTAssertFalse(model.isFastModeEnabled)
        XCTAssertFalse(model.snapshot.isFastModeEnabled)
        XCTAssertEqual(model.mirrorPreference, .auto)
        XCTAssertEqual(model.snapshot.mirrorPreference, .auto)
    }

    // MARK: - Disabled application rules

    /// The rule tests below start from an empty list so they see only the apps they add; the default
    /// list itself is covered by the two tests that follow them.
    private func makeModelWithNoDisabledApps() -> SuggestionSettingsModel {
        SuggestionSettingsStore(userDefaults: defaults).saveDisabledAppRules([])
        return makeModel()
    }

    func test_disableApplication_addsNormalizedRuleAndDedupesByBundleIdentifier() {
        let model = makeModelWithNoDisabledApps()

        model.disableApplication(bundleIdentifier: "  com.example.app  ", displayName: "   ")
        XCTAssertTrue(model.isApplicationDisabled(bundleIdentifier: "com.example.app"))
        // A blank display name falls back to the bundle identifier.
        XCTAssertEqual(model.disabledAppRules.first?.displayName, "com.example.app")

        // Re-disabling the same bundle replaces the rule instead of appending a duplicate.
        model.disableApplication(bundleIdentifier: "com.example.app", displayName: "Example")
        XCTAssertEqual(model.disabledAppRules.count, 1)
        XCTAssertEqual(model.disabledAppRules.first?.displayName, "Example")
    }

    func test_disableAndRemoveApplication_ignoreInvalidBundles() {
        let model = makeModelWithNoDisabledApps()

        model.disableApplication(bundleIdentifier: "   ", displayName: "Blank")
        XCTAssertTrue(model.disabledAppRules.isEmpty)

        model.disableApplication(bundleIdentifier: "com.example.one", displayName: "One")
        XCTAssertTrue(model.isApplicationDisabled(bundleIdentifier: "com.example.one"))

        model.removeDisabledApplication(bundleIdentifier: "com.example.one")
        XCTAssertFalse(model.isApplicationDisabled(bundleIdentifier: "com.example.one"))

        // Removing a bundle that was never disabled must not dirty the rule list.
        model.removeDisabledApplication(bundleIdentifier: "com.example.never")
        model.removeDisabledApplication(bundleIdentifier: nil)
        XCTAssertTrue(model.disabledAppRules.isEmpty)
    }

    func test_isApplicationDisabled_nilOrUnknownBundleIsNotDisabled() {
        let model = makeModel()
        XCTAssertFalse(model.isApplicationDisabled(bundleIdentifier: nil))
        XCTAssertFalse(model.isApplicationDisabled(bundleIdentifier: "com.example.unknown"))
    }

    func test_disabledAppRules_surviveModelRecreation() {
        makeModelWithNoDisabledApps().disableApplication(bundleIdentifier: "com.apple.Safari", displayName: "Safari")

        XCTAssertEqual(
            makeModel().disabledAppRules,
            [DisabledApplicationRule(bundleIdentifier: "com.apple.Safari", displayName: "Safari")]
        )
    }

    func test_removeDisabledApplication_deletesOnlyMatchingBundleIdentifier() {
        let model = makeModelWithNoDisabledApps()
        model.disableApplication(bundleIdentifier: "com.apple.Safari", displayName: "Safari")
        model.disableApplication(bundleIdentifier: "com.tinyspeck.slackmacgap", displayName: "Slack")

        model.removeDisabledApplication(bundleIdentifier: "com.apple.Safari")

        XCTAssertFalse(model.isApplicationDisabled(bundleIdentifier: "com.apple.Safari"))
        XCTAssertTrue(model.isApplicationDisabled(bundleIdentifier: "com.tinyspeck.slackmacgap"))
        XCTAssertEqual(model.disabledAppRules.map(\.bundleIdentifier), ["com.tinyspeck.slackmacgap"])
    }

    func test_freshInstall_disablesTheDefaultCodeEditors() {
        let model = makeModel()

        XCTAssertTrue(model.isApplicationDisabled(bundleIdentifier: "com.microsoft.VSCode"))
        XCTAssertTrue(model.isApplicationDisabled(bundleIdentifier: "com.apple.dt.Xcode"))
        XCTAssertFalse(model.isApplicationDisabled(bundleIdentifier: "com.apple.Safari"))
        XCTAssertEqual(
            Set(model.disabledAppRules.map(\.bundleIdentifier)),
            Set(SuggestionSettingsStore.defaultDisabledAppRules.map(\.bundleIdentifier))
        )
    }

    /// Turning a default app back on, or emptying the list, must survive a relaunch: the defaults
    /// fill in only a list the user never changed.
    func test_removedDefaultApps_stayRemovedAfterRelaunch() {
        let model = makeModel()
        model.removeDisabledApplication(bundleIdentifier: "com.microsoft.VSCode")
        XCTAssertFalse(makeModel().isApplicationDisabled(bundleIdentifier: "com.microsoft.VSCode"))
        XCTAssertTrue(makeModel().isApplicationDisabled(bundleIdentifier: "com.apple.dt.Xcode"))

        for rule in model.disabledAppRules {
            model.removeDisabledApplication(bundleIdentifier: rule.bundleIdentifier)
        }
        XCTAssertTrue(makeModel().disabledAppRules.isEmpty)
    }

    // MARK: - Acceptance hint label

    func test_acceptanceHintLabel_prefersWordKeyThenFullKeyThenNil() {
        let model = makeModel()
        model.setFullAcceptanceKey(keyCode: 36, modifiers: [.command], label: "⌘Return")

        // Default state: word-accept key bound, hint shown.
        XCTAssertEqual(model.acceptanceHintLabel, model.acceptanceKeyLabel)

        // Word key cleared: the hint falls back to the full-accept key so it still teaches a
        // working gesture.
        model.clearAcceptanceKey()
        XCTAssertEqual(model.acceptanceHintLabel, model.fullAcceptanceKeyLabel)

        // Both cleared: nothing to teach.
        model.clearFullAcceptanceKey()
        XCTAssertNil(model.acceptanceHintLabel)
    }

    func test_acceptanceHintLabel_hiddenWhenHintDisabled() {
        let model = makeModel()
        model.setShowAcceptanceHint(false)
        XCTAssertNil(model.acceptanceHintLabel)
    }

    func test_acceptanceHint_defaultsToOnAndFollowsARebind() {
        let model = makeModel()
        XCTAssertTrue(model.showAcceptanceHint)
        XCTAssertEqual(model.acceptanceHintLabel, SuggestionSettingsStore.defaultAcceptanceKeyLabel)

        model.setAcceptanceKey(keyCode: 49, modifiers: [], label: "Space")
        XCTAssertEqual(model.acceptanceHintLabel, "Space", "Hint should follow the rebound word-accept key")
    }

    // MARK: - Keybinding rules

    func test_setAcceptanceKey_stealingTheFullAcceptComboClearsFullAccept() {
        let model = makeModel()
        model.setFullAcceptanceKey(keyCode: 36, modifiers: [.command], label: "⌘Return")

        model.setAcceptanceKey(keyCode: 36, modifiers: [.command], label: "⌘Return")

        XCTAssertEqual(model.acceptanceKeyCode, 36)
        XCTAssertEqual(model.fullAcceptanceKeyCode, SuggestionSettingsStore.disabledKeyCode)
        XCTAssertEqual(model.fullAcceptanceKeyLabel, SuggestionSettingsStore.disabledKeyLabel)
    }

    func test_setFullAcceptanceKey_stealingTheAcceptComboClearsAccept() {
        let model = makeModel()
        model.setAcceptanceKey(keyCode: 48, modifiers: [], label: "Tab")

        model.setFullAcceptanceKey(keyCode: 48, modifiers: [], label: "Tab")

        XCTAssertEqual(model.fullAcceptanceKeyCode, 48)
        XCTAssertEqual(model.acceptanceKeyCode, SuggestionSettingsStore.disabledKeyCode)
    }

    func test_setAcceptanceKey_sameKeyDifferentModifiersCoexists() {
        // Tab and Shift-Tab are distinct bindings; only an exact (keyCode, modifiers) match is a
        // conflict.
        let model = makeModel()
        model.setFullAcceptanceKey(keyCode: 48, modifiers: [.shift], label: "⇧Tab")
        model.setAcceptanceKey(keyCode: 48, modifiers: [], label: "Tab")

        XCTAssertEqual(model.acceptanceKeyCode, 48)
        XCTAssertEqual(model.fullAcceptanceKeyCode, 48)
        XCTAssertEqual(model.fullAcceptanceKeyModifiers, [.shift])
    }

    func test_resetAcceptanceKey_restoresAndPersistsPlainTab() {
        let model = makeModel()
        XCTAssertTrue(model.isAcceptanceShortcutDefault)
        model.setAcceptanceKey(keyCode: 48, modifiers: [.shift], label: "⇧Tab")
        XCTAssertFalse(model.isAcceptanceShortcutDefault)

        model.resetAcceptanceKey()

        XCTAssertTrue(model.isAcceptanceShortcutDefault)
        XCTAssertEqual(model.acceptanceKeyLabel, SuggestionSettingsStore.defaultAcceptanceKeyLabel)
        XCTAssertTrue(makeModel().isAcceptanceShortcutDefault)
    }

    func test_disabledKeyCode_normalizesModifiersToEmpty() {
        let model = makeModel()
        model.setAcceptanceKey(
            keyCode: SuggestionSettingsStore.disabledKeyCode,
            modifiers: [.command, .shift],
            label: SuggestionSettingsStore.disabledKeyLabel
        )
        XCTAssertEqual(model.acceptanceKeyModifiers, [])

        model.setGlobalToggleKey(
            keyCode: SuggestionSettingsStore.disabledKeyCode,
            modifiers: [.option],
            label: SuggestionSettingsStore.disabledKeyLabel
        )
        XCTAssertEqual(model.globalToggleKeyModifiers, [])
    }

    func test_globalToggleKey_setAndClearPersist() {
        let model = makeModel()
        model.setGlobalToggleKey(keyCode: 11, modifiers: [.command, .option], label: "⌘⌥B")

        let reloaded = makeModel()
        XCTAssertEqual(reloaded.globalToggleKeyCode, 11)
        XCTAssertEqual(reloaded.globalToggleKeyModifiers, [.command, .option])
        XCTAssertEqual(reloaded.globalToggleKeyLabel, "⌘⌥B")

        model.clearGlobalToggleKey()
        XCTAssertEqual(model.globalToggleKeyCode, SuggestionSettingsStore.disabledKeyCode)
        XCTAssertEqual(model.globalToggleKeyLabel, SuggestionSettingsStore.disabledKeyLabel)
    }

    func test_toggleGloballyEnabled_flipsAndPersists() {
        let model = makeModel()
        let initial = model.isGloballyEnabled

        model.toggleGloballyEnabled()
        XCTAssertEqual(model.isGloballyEnabled, !initial)
        XCTAssertEqual(makeModel().isGloballyEnabled, !initial)

        model.toggleGloballyEnabled()
        XCTAssertEqual(model.isGloballyEnabled, initial)
    }

    func test_toggleGloballyEnabled_whilePausedResumesInsteadOfDisabling() {
        let model = makeModel()
        model.pauseSuggestions(for: .indefinitely)
        XCTAssertTrue(model.isTemporarilyPaused)

        // The hotkey's job while paused is "turn Cotabby back on"; flipping the global switch off
        // would leave the user with no suggestions after pressing it.
        model.toggleGloballyEnabled()

        XCTAssertFalse(model.isTemporarilyPaused)
        XCTAssertTrue(model.isGloballyEnabled)
    }

    func test_timedPause_persistsWhileActiveAndClearPauseRemovesIt() {
        let model = makeModel()

        model.pauseSuggestions(for: .oneHour)

        XCTAssertNotNil(model.pauseState?.expirationDate)
        XCTAssertTrue(model.isTemporarilyPaused)
        XCTAssertEqual(model.pauseStatusText?.hasPrefix("Paused until"), true)
        let reloaded = makeModel()
        XCTAssertTrue(reloaded.isTemporarilyPaused, "An unexpired pause must survive a relaunch")
        reloaded.clearPause()

        model.clearPause()

        XCTAssertNil(model.pauseState)
        XCTAssertFalse(model.isTemporarilyPaused)
        XCTAssertNil(model.pauseStatusText)
        XCTAssertFalse(makeModel().isTemporarilyPaused)
    }

    // MARK: - Normalization funnels

    func test_languages_addRemoveResetFunnelThroughNormalization() {
        let model = makeModel()

        model.addLanguage("French")
        model.addLanguage("French")
        XCTAssertEqual(model.responseLanguages.filter { $0 == "French" }.count, 1)

        model.removeLanguage("French")
        XCTAssertFalse(model.responseLanguages.contains("French"))

        model.addLanguage("Japanese")
        model.resetLanguages()
        XCTAssertEqual(model.responseLanguages, LanguageCatalog.defaultLanguages)
    }

    // MARK: - Clamps

    func test_setSuggestionTokenLimit_clampsToTheAllowedRange() {
        let model = makeModel()

        model.setSuggestionTokenLimit(-10)
        XCTAssertEqual(model.suggestionTokenLimit, SuggestionLength.tokenLimits.lowerBound)
        model.setSuggestionTokenLimit(9_999)
        XCTAssertEqual(model.suggestionTokenLimit, SuggestionLength.tokenLimits.upperBound)
    }

    func test_ghostTextAppearanceSetters_clampToDocumentedBounds() {
        let model = makeModel()

        model.setGhostTextOpacity(5.0)
        XCTAssertEqual(model.ghostTextOpacity, SuggestionSettingsStore.maximumGhostTextOpacity)
        model.setGhostTextOpacity(-1)
        XCTAssertEqual(model.ghostTextOpacity, SuggestionSettingsStore.minimumGhostTextOpacity)
    }

    func test_ghostTextOpacityDefaultsToFullyOpaque() {
        XCTAssertEqual(makeModel().ghostTextOpacity, 1.0)
    }

    func test_setCustomSuggestionTextColorHex_normalizesAndClears() {
        let model = makeModel()

        model.setCustomSuggestionTextColorHex("#a1b2c3")
        XCTAssertEqual(model.customSuggestionTextColorHex, "A1B2C3")

        model.setCustomSuggestionTextColorHex(nil)
        XCTAssertNil(model.customSuggestionTextColorHex)
    }

    // MARK: - Snapshot publisher

    func test_suggestWithinWords_publishesLivePolicyAndResetWithoutDuplicateEmissions() {
        let model = makeModel()
        var snapshots: [SuggestionSettingsSnapshot] = []
        let subscription = model.snapshotPublisher.sink { snapshots.append($0) }
        defer { subscription.cancel() }

        XCTAssertEqual(snapshots.map(\.suggestWithinWords), [true])
        model.setSuggestWithinWords(false)
        XCTAssertEqual(snapshots.map(\.suggestWithinWords), [true, false])
        XCTAssertEqual(snapshots.last, model.snapshot)
        XCTAssertFalse(model.domainSettings.completion.suggestWithinWords)

        model.setSuggestWithinWords(false)
        XCTAssertEqual(snapshots.count, 2, "A repeated toggle value must not restart suggestion work")

        model.resetToDefaults()
        XCTAssertEqual(snapshots.map(\.suggestWithinWords), [true, false, true])
        XCTAssertEqual(snapshots.last, model.snapshot)
        XCTAssertTrue(makeModel().suggestWithinWords)
    }

    func test_suggestionTokenLimit_publishesLiveLengthAndResetWithoutDuplicateEmissions() {
        let model = makeModel()
        var snapshots: [SuggestionSettingsSnapshot] = []
        let subscription = model.snapshotPublisher.sink { snapshots.append($0) }
        defer { subscription.cancel() }

        XCTAssertEqual(snapshots.map(\.suggestionTokenLimit), [8])
        model.setSuggestionTokenLimit(10)
        XCTAssertEqual(snapshots.map(\.suggestionTokenLimit), [8, 10])
        XCTAssertEqual(snapshots.last, model.snapshot)

        model.setSuggestionTokenLimit(10)
        XCTAssertEqual(snapshots.count, 2, "A repeated value must not restart suggestion work")

        model.resetToDefaults()
        XCTAssertEqual(snapshots.map(\.suggestionTokenLimit), [8, 10, 8])
    }

    func test_snapshotPublisher_emitsCurrentStateThenDistinctChangesOnly() {
        let model = makeModel()
        var snapshots: [SuggestionSettingsSnapshot] = []
        var cancellables = Set<AnyCancellable>()
        model.snapshotPublisher
            .sink { snapshots.append($0) }
            .store(in: &cancellables)

        XCTAssertEqual(snapshots.count, 1, "CombineLatest must emit the current state on subscribe")
        XCTAssertEqual(snapshots.last?.isGloballyEnabled, model.isGloballyEnabled)
        XCTAssertEqual(snapshots.last?.isTemporarilyPaused, false)

        let countBeforeNoOp = snapshots.count
        model.setGloballyEnabled(model.isGloballyEnabled)
        XCTAssertEqual(snapshots.count, countBeforeNoOp, "a same-value write must not re-emit")

        model.setGloballyEnabled(!model.isGloballyEnabled)
        XCTAssertEqual(snapshots.count, countBeforeNoOp + 1)
        XCTAssertEqual(snapshots.last?.isGloballyEnabled, model.isGloballyEnabled)

        model.pauseSuggestions(for: .indefinitely)
        XCTAssertEqual(snapshots.last?.isTemporarilyPaused, true)

        model.enableCotabby()
        XCTAssertEqual(snapshots.last?.isTemporarilyPaused, false)
        XCTAssertTrue(model.isGloballyEnabled)

        // A length edit flows into the snapshot pre-clamped.
        model.setSuggestionTokenLimit(200)
        XCTAssertEqual(snapshots.last?.suggestionTokenLimit, SuggestionLength.tokenLimits.upperBound)

        // The fourth grouped publisher must map to the matching snapshot field.
        XCTAssertEqual(snapshots.last?.isLowPowerModeAutoDisableEnabled, true)
        model.setLowPowerModeAutoDisableEnabled(false)
        XCTAssertEqual(snapshots.last?.isLowPowerModeAutoDisableEnabled, false)
    }

    func test_snapshot_reflectsDisabledBundlesAndExtendedContext() {
        let model = makeModel()
        model.disableApplication(bundleIdentifier: "com.example.app", displayName: "Example")
        model.setExtendedContext("context body")

        let snapshot = model.snapshot
        XCTAssertEqual(
            snapshot.disabledAppBundleIdentifiers,
            Set(SuggestionSettingsStore.defaultDisabledAppRules.map(\.bundleIdentifier)).union(["com.example.app"])
        )
        XCTAssertEqual(snapshot.extendedContext, "context body")
    }

    /// `snapshotPublisher` rebuilds the snapshot from a deeply nested `CombineLatest` tuple while
    /// `snapshot` reads the properties directly. Mixed true/false values inside each tuple group mean
    /// a swapped destructuring binding produces a mismatch here instead of shipping silently.
    func test_snapshotPublisher_matchesDirectSnapshotAfterEveryGroupedFieldChanges() throws {
        let model = makeModel()
        var latest: SuggestionSettingsSnapshot?
        let subscription = model.snapshotPublisher.sink { latest = $0 }
        defer { subscription.cancel() }

        model.selectEngine(.appleIntelligence)
        model.setSuggestionTokenLimit(10)
        model.disableApplication(bundleIdentifier: "com.example.blocked", displayName: "Blocked")
        model.pauseSuggestions(for: .indefinitely)
        model.setFastModeEnabled(false)
        model.setMirrorPreference(.alwaysMirror)
        model.setSuppressCompletionsOnTypo(true)
        model.setUserName("Ada")
        model.addLanguage("German")
        model.setMultiLineEnabled(true)
        model.setSuggestWithinWords(false)
        model.setDoubleTapFullAcceptance()
        model.setExtendedContext("notes")
        model.setSuggestInIntegratedTerminals(true)
        model.setSurfaceContextEnabled(false)
        model.setLowPowerModeAutoDisableEnabled(false)

        let published = try XCTUnwrap(latest)
        XCTAssertEqual(published, model.snapshot)

        XCTAssertEqual(published.selectedEngine, .appleIntelligence)
        XCTAssertEqual(published.suggestionTokenLimit, 10)
        XCTAssertEqual(
            published.disabledAppBundleIdentifiers,
            Set(SuggestionSettingsStore.defaultDisabledAppRules.map(\.bundleIdentifier)).union(["com.example.blocked"])
        )
        XCTAssertEqual(published.isGloballyEnabled, true)
        XCTAssertEqual(published.isTemporarilyPaused, true)
        XCTAssertEqual(published.isFastModeEnabled, false)
        XCTAssertEqual(published.mirrorPreference, .alwaysMirror)
        XCTAssertEqual(published.suppressCompletionsOnTypo, true)
        XCTAssertEqual(published.userName, "Ada")
        XCTAssertEqual(published.responseLanguages, LanguageCatalog.defaultLanguages + ["German"])
        XCTAssertEqual(published.isMultiLineEnabled, true)
        XCTAssertEqual(published.suggestWithinWords, false)
        XCTAssertEqual(published.doubleTapAcceptsEntireSuggestion, true)
        XCTAssertEqual(published.extendedContext, "notes")
        XCTAssertEqual(published.suggestInIntegratedTerminals, true)
        XCTAssertEqual(published.isSurfaceContextEnabled, false)
        XCTAssertEqual(published.isLowPowerModeAutoDisableEnabled, false)
    }
}
