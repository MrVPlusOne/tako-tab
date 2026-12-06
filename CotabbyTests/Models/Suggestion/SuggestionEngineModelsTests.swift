import Foundation
import XCTest
@testable import Cotabby

/// Tests for the engine-choice domain models: the product-facing engine labels and persisted raw
/// values, the power-profile bridge back to an engine kind, the persisted app-blocklist entry shape,
/// and the snapshot's single word-range chokepoint.
final class SuggestionEngineModelsTests: XCTestCase {
    func test_suggestionEngineKind_rawValuesArePersistedIdentifiers() {
        // Stored under `cotabbySelectedEngine` and the battery/plugged-in engine keys; a rename
        // would silently reset every saved engine choice.
        XCTAssertEqual(
            SuggestionEngineKind.allCases.map(\.rawValue),
            ["appleIntelligence", "llamaOpenSource", "openAICompatible"]
        )
    }

    func test_suggestionEngineKind_onlyOpenSourceManagesLocalModels() {
        // Apple Intelligence has no GGUF files to manage; the OS owns its model.
        XCTAssertFalse(SuggestionEngineKind.appleIntelligence.supportsLocalModelManagement)
        XCTAssertTrue(SuggestionEngineKind.llamaOpenSource.supportsLocalModelManagement)
        XCTAssertFalse(SuggestionEngineKind.openAICompatible.supportsLocalModelManagement)
    }

    func test_disabledApplicationRule_decodesThePersistedKeyShapeAndUsesBundleAsIdentity() throws {
        // `cotabbyDisabledAppRules` stores a JSON array of these rows. Decoding a literal pins the
        // key names, so renaming a property cannot silently drop every user's blocklist.
        let json = Data(#"[{"bundleIdentifier":"com.example.app","displayName":"Example"}]"#.utf8)

        let rules = try JSONDecoder().decode([DisabledApplicationRule].self, from: json)

        XCTAssertEqual(rules, [DisabledApplicationRule(bundleIdentifier: "com.example.app", displayName: "Example")])
        XCTAssertEqual(rules.first?.id, "com.example.app")
    }
}
