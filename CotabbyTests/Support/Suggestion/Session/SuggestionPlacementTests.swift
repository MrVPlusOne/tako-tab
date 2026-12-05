import XCTest
@testable import Cotabby

/// The one rule for whether an answer still fits the caret (`SuggestionPlacement`), and the record
/// of text in transit it consults (`TextInTransit`).
final class SuggestionPlacementTests: XCTestCase {
    private func context(_ preceding: String, trailing: String = "", window: String? = nil) -> FocusedInputContext {
        FocusedInputContext(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: preceding, trailingText: trailing, windowTitle: window),
            generation: 1
        )
    }

    func testFitsAtItsAnchorAndPastLettersTypedIntoIt() {
        XCTAssertEqual(SuggestionPlacement.fit(" world", anchor: context("Hello"), live: context("Hello"), expected: nil), .fits(typed: 0))
        XCTAssertEqual(SuggestionPlacement.fit(" world", anchor: context("Hello"), live: context("Hello wo"), expected: nil), .fits(typed: 3))
        XCTAssertEqual(SuggestionPlacement.fit(" world", anchor: context("Hello"), live: context("Hello\u{00A0}wo"), expected: nil),
                       .fits(typed: 3), "a non-breaking space is the space the user typed")
    }

    func testIsStaleWhereTheFieldWentElsewhere() {
        XCTAssertEqual(SuggestionPlacement.fit(" world", anchor: context("Hello"), live: context("Hello x"), expected: nil), .stale)
        XCTAssertEqual(SuggestionPlacement.fit(" world", anchor: context("Hello"), live: context("Hell"), expected: nil), .stale)
        XCTAssertEqual(SuggestionPlacement.fit(" world", anchor: context("Hello", trailing: "!"), live: context("Hello"), expected: nil), .stale)
        XCTAssertEqual(SuggestionPlacement.fit(" world", anchor: context("Hello", window: "Alice"), live: context("Hello", window: "Bob"),
                                               expected: nil), .stale, "the same draft in another conversation")
    }

    /// Built for text the host has not shown yet (a speculative request): it waits while the field is
    /// on its way there, and only while something in transit says it will get there.
    func testWaitsForTheTextItWasBuiltFor() {
        XCTAssertEqual(SuggestionPlacement.fit(" there", anchor: context("Hello"), live: context("Hell"), expected: "Hello"), .pending)
        XCTAssertEqual(SuggestionPlacement.fit(" there", anchor: context("Hello"), live: context("Hell"), expected: nil), .stale)
        XCTAssertEqual(SuggestionPlacement.fit(" there", anchor: context("Hello"), live: context("Hell"), expected: "Hellx"), .stale)
    }

    /// Two quick keys: the field shows the first; the answer waits for the second instead of being
    /// judged against the first key's text.
    func testWaitsForKeysStillInTransit() {
        XCTAssertEqual(SuggestionPlacement.fit("l do", anchor: context("I wil"), live: context("I wil"), expected: "I will"), .pending)
        XCTAssertEqual(SuggestionPlacement.fit("l do", anchor: context("I wil"), live: context("I will"), expected: "I will"), .fits(typed: 1))
        XCTAssertEqual(SuggestionPlacement.fit(" do", anchor: context("I will"), live: context("I wil"), expected: "I will"), .pending)
    }

    func testTextInTransitFollowsWhatTheHostPublishes() {
        var transit = TextInTransit()
        transit.note("l", publishedPrecedingText: "I wi")
        transit.note("l", publishedPrecedingText: "I wi")
        XCTAssertEqual(transit.expected(livePrecedingText: "I wi"), "I will")
        XCTAssertEqual(transit.expected(livePrecedingText: "I wil"), "I will")
        XCTAssertTrue(transit.isInTransit(livePrecedingText: "I wil"))
        transit.observe(livePrecedingText: "I wil")
        XCTAssertTrue(transit.isInTransit(livePrecedingText: "I wil"))
        transit.observe(livePrecedingText: "I will")
        XCTAssertFalse(transit.isInTransit(livePrecedingText: "I will"))

        // A publish off the record (an autocorrection, another edit) makes it unknown.
        transit.note("x", publishedPrecedingText: "I will")
        transit.observe(livePrecedingText: "I wont")
        XCTAssertNil(transit.expected(livePrecedingText: "I wont"))
        XCTAssertFalse(transit.isInTransit(livePrecedingText: "I wont"))
    }
}
