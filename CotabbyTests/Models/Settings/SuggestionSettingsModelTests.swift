import Combine
import CoreGraphics
import XCTest
@testable import Cotabby

/// Locks the settings facade: `set` normalizes, persists and publishes once (a fresh model reload
/// sees the value, a repeat write is a no-op), reset restores the defaults durably, and the
/// cross-field policies (keybinding conflicts, hint-label fallback, pauses, disabled apps) hold.
/// The table of keys is tested in `SuggestionSettingsStoreTests`; these tests cover the facade.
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

    private func makePristineModel() -> SuggestionSettingsModel {
        SuggestionSettingsModel(configuration: .standard, userDefaults: IsolatedUserDefaults.make())
    }

    // MARK: - Writes, persistence and reset

    func test_set_persistsPublishesOnceAndReadsThroughTheFlatName() {
        let model = makeModel()
        var values: [Bool] = []
        let subscription = model.publisher(for: \.context.isFastModeEnabled).sink { values.append($0) }
        defer { subscription.cancel() }

        model.set(\.context.isFastModeEnabled, true)
        model.set(\.context.isFastModeEnabled, true)
        model.set(\.context.userName, "Ada")

        XCTAssertEqual(values, [false, true], "a repeat write and an unrelated write do not re-emit")
        XCTAssertTrue(model.isFastModeEnabled)
        XCTAssertTrue(makeModel().isFastModeEnabled)
        XCTAssertEqual(makeModel().userName, "Ada")
    }

    func test_load_andResetToDefaults_coverEveryField() {
        SuggestionSettingsStore(userDefaults: defaults).save(.everyFieldChanged)
        let model = makeModel()
        XCTAssertEqual(model.data, .everyFieldChanged)

        model.resetToDefaults()

        var expected = makePristineModel().data
        // A reset must leave a hidden menu bar icon hidden.
        expected.presentation.isMenuBarIconVisible = false
        XCTAssertEqual(model.data, expected)
        XCTAssertEqual(makeModel().data, expected, "the reset persists for the next launch")
    }

    func test_debugOverlays_neverReachTheInferenceSnapshot() {
        let model = makeModel()
        let inferenceSettings = model.snapshot
        var snapshots = 0
        let subscription = model.snapshotPublisher.sink { _ in snapshots += 1 }
        defer { subscription.cancel() }

        model.set(\.presentation.showDevelopmentDebugOverlays, true)

        XCTAssertEqual(model.snapshot, inferenceSettings)
        XCTAssertEqual(snapshots, 1, "a presentation-only change must not restart suggestion work")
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

    /// `AppDelegate` starts or stops the runtime from these emissions: only the Open Source engine
    /// keeps the local model loaded, and a repeated write of the same engine is not a change.
    func test_localRuntimeResidencyPublisher_followsTheEngine() {
        let model = makeModel()
        var decisions: [Bool] = []
        let subscription = model.localRuntimeResidencyPublisher.sink { decisions.append($0) }
        defer { subscription.cancel() }
        XCTAssertEqual(decisions, [true], "Open Source is the default engine")

        model.set(\.engine.selectedEngine, .openAICompatible)
        model.set(\.engine.selectedEngine, .openAICompatible)
        XCTAssertEqual(decisions, [true, false])
        XCTAssertFalse(model.keepsLocalRuntimeLoaded)

        model.set(\.engine.selectedEngine, .llamaOpenSource)
        XCTAssertEqual(decisions, [true, false, true])
        XCTAssertTrue(model.keepsLocalRuntimeLoaded)
    }

    // MARK: - Snapshot

    func test_snapshotPublisher_emitsTheCurrentSnapshotThenDistinctChanges() {
        let model = makeModel()
        var snapshots: [SuggestionSettingsSnapshot] = []
        let subscription = model.snapshotPublisher.sink { snapshots.append($0) }
        defer { subscription.cancel() }
        XCTAssertEqual(snapshots, [model.snapshot])

        model.set(\.completion.suggestWithinWords, false)
        model.set(\.completion.suggestWithinWords, false)
        model.pauseSuggestions(for: .indefinitely)
        model.setDoubleTapFullAcceptance()
        model.disableApplication(bundleIdentifier: "com.example.app", displayName: "Example")

        XCTAssertEqual(snapshots.count, 5, "a repeated value must not restart suggestion work")
        XCTAssertEqual(snapshots.last, model.snapshot)
        XCTAssertEqual(snapshots.last?.isTemporarilyPaused, true)
        XCTAssertEqual(snapshots.last?.doubleTapAcceptsEntireSuggestion, true)
        XCTAssertTrue(snapshots.last?.disabledAppBundleIdentifiers.contains("com.example.app") == true)

        model.resetToDefaults()
        XCTAssertEqual(snapshots.last, makePristineModel().snapshot)
    }

    // MARK: - Endpoint configuration

    func test_openAICompatibleConfiguration_validatesTheStoredEndpointFields() throws {
        let model = makeModel()
        model.set(\.engine.openAICompatibleBaseURL, "http://localhost:1234/")
        model.set(\.engine.openAICompatibleModelName, "  local-model  ")
        model.set(\.engine.openAICompatibleAPIMode, .chatCompletions)

        let configuration = try model.openAICompatibleConfiguration

        XCTAssertEqual(configuration.baseURL.absoluteString, "http://localhost:1234/v1")
        XCTAssertEqual(configuration.modelName, "local-model")
        XCTAssertEqual(configuration.apiMode, .chatCompletions)

        model.set(\.engine.openAICompatibleBaseURL, "ftp://example.com/v1")
        XCTAssertThrowsError(try model.openAICompatibleConfiguration) { error in
            XCTAssertEqual(error as? OpenAICompatibleEndpointError, .invalidBaseURL)
        }
    }

    func test_openAICompatibleConfigurationError_namesWhatBlocksTheEndpoint() {
        let model = makeModel()
        model.set(\.engine.openAICompatibleBaseURL, "http://localhost:1234/v1")

        // A valid URL with no model chosen still cannot serve a request.
        XCTAssertEqual(
            model.openAICompatibleConfigurationError,
            OpenAICompatibleEndpointError.emptyModelName.localizedDescription
        )

        model.set(\.engine.openAICompatibleModelName, "local-model")
        XCTAssertNil(model.openAICompatibleConfigurationError)

        model.set(\.engine.openAICompatibleBaseURL, "ftp://example.com/v1")
        XCTAssertEqual(
            model.openAICompatibleConfigurationError,
            OpenAICompatibleEndpointError.invalidBaseURL.localizedDescription
        )
    }

    // MARK: - Disabled application rules

    /// The rule tests below start from an empty list so they see only the apps they add; the default
    /// list itself is covered by the two tests that follow them.
    private func makeModelWithNoDisabledApps() -> SuggestionSettingsModel {
        let model = makeModel()
        model.set(\.general.disabledAppRules, [])
        return model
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
        model.set(\.presentation.showAcceptanceHint, false)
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

    // MARK: - Normalization

    func test_set_normalizesValuesOutsideTheirRange() {
        let model = makeModel()

        model.set(\.completion.suggestionTokenLimit, -10)
        XCTAssertEqual(model.suggestionTokenLimit, SuggestionLength.tokenLimits.lowerBound)
        model.set(\.completion.suggestionTokenLimit, 9_999)
        XCTAssertEqual(model.suggestionTokenLimit, SuggestionLength.tokenLimits.upperBound)

        model.set(\.presentation.ghostTextOpacity, 5.0)
        XCTAssertEqual(model.ghostTextOpacity, SuggestionSettingsStore.maximumGhostTextOpacity)
        model.set(\.presentation.ghostTextOpacity, -1)
        XCTAssertEqual(model.ghostTextOpacity, SuggestionSettingsStore.minimumGhostTextOpacity)

        model.set(\.presentation.customSuggestionTextColorHex, "#a1b2c3")
        XCTAssertEqual(model.customSuggestionTextColorHex, "A1B2C3")
        model.set(\.presentation.customSuggestionTextColorHex, nil)
        XCTAssertNil(model.customSuggestionTextColorHex)
    }
}
