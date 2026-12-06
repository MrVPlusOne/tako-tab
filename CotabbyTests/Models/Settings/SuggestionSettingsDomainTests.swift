import XCTest
@testable import Cotabby

/// Verifies that domain grouping is an in-memory ownership change, not a persistence migration:
/// the existing flat UserDefaults keys load into the general, engine, completion, context,
/// correction, presentation, inline-feature, and shortcut values that own them.
@MainActor
final class SuggestionSettingsDomainTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = IsolatedUserDefaults.make()
    }

    override func tearDown() {
        defaults = nil
        super.tearDown()
    }

    func test_storeLoad_groupsExistingPersistenceKeysByOwningDomain() {
        defaults.set(false, forKey: "cotabbyGloballyEnabled")
        defaults.set(SuggestionEngineKind.appleIntelligence.rawValue, forKey: "cotabbySelectedEngine")
        defaults.set(false, forKey: "cotabbyShowAcceptanceHint")
        defaults.set(false, forKey: "cotabbyLowPowerModeAutoDisableEnabled")
        defaults.set(false, forKey: "cotabbySuggestWithinWords")
        defaults.set(10, forKey: "cotabbySuggestionTokenLimit")

        let data = SuggestionSettingsStore(userDefaults: defaults).load(configuration: .standard)

        XCTAssertFalse(data.general.isGloballyEnabled)
        XCTAssertEqual(data.engine.selectedEngine, .appleIntelligence)
        XCTAssertFalse(data.presentation.showAcceptanceHint)
        XCTAssertFalse(data.general.isLowPowerModeAutoDisableEnabled)
        XCTAssertFalse(data.completion.suggestWithinWords)
        XCTAssertEqual(data.completion.suggestionTokenLimit, 10)
        XCTAssertEqual(data.shortcuts.acceptance.keyCode, SuggestionSettingsStore.defaultAcceptanceKeyCode)
    }

    func test_modelDomainProjection_preservesFlatPropertiesAndGenerationSnapshot() {
        let model = SuggestionSettingsModel(configuration: .standard, userDefaults: defaults)
        model.selectEngine(.openAICompatible)
        model.setOpenAICompatibleModelName("domain-model")
        model.setFastModeEnabled(true)
        model.setSuggestionTokenLimit(10)

        let domains = model.domainSettings

        XCTAssertEqual(domains.engine.selectedEngine, model.selectedEngine)
        XCTAssertEqual(domains.engine.openAICompatibleModelName, "domain-model")
        XCTAssertTrue(domains.context.isFastModeEnabled)
        XCTAssertEqual(model.snapshot.selectedEngine, .openAICompatible)
        XCTAssertEqual(domains.completion.suggestionTokenLimit, 10)
        XCTAssertEqual(model.snapshot.suggestionTokenLimit, 10)
    }
}
