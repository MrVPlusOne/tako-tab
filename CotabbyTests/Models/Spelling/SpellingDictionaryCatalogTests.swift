import XCTest
@testable import Cotabby

/// Tests for which bundled word lists apply: those of the user's languages, matched by English name.
final class SpellingDictionaryCatalogTests: XCTestCase {
    func test_languages_followTheUsersLanguagesInCatalogOrder() {
        XCTAssertEqual(
            SpellingDictionaryCatalog.languages(forResponseLanguages: [" hebrew ", "French", "French"]),
            [.french, .hebrew]
        )
        XCTAssertEqual(
            SpellingDictionaryCatalog.languages(forResponseLanguages: LanguageCatalog.defaultLanguages),
            [.english]
        )
    }

    /// A language without a bundled list adds none, so a user who writes only in such languages
    /// gets no list rather than English.
    func test_languages_skipLanguagesWithoutAList() {
        XCTAssertEqual(SpellingDictionaryCatalog.languages(forResponseLanguages: ["Simplified Chinese", "Japanese"]), [])
        XCTAssertEqual(SpellingDictionaryCatalog.languages(forResponseLanguages: []), [])
    }

    func test_allCases_keepISOCodesInStableCatalogOrder() {
        XCTAssertEqual(
            SpellingDictionaryLanguage.allCases.map(\.rawValue),
            ["en", "de", "es", "fr", "he", "it", "ru", "tr", "mk"]
        )
    }
}
