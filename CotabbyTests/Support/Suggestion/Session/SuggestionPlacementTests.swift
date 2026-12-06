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
        XCTAssertEqual(SuggestionPlacement.fit(" world", anchor: context("Hello"), live: context("Hello"), inTransit: .published), .fits(typed: 0))
        XCTAssertEqual(SuggestionPlacement.fit(" world", anchor: context("Hello"), live: context("Hello wo"), inTransit: .published), .fits(typed: 3))
        XCTAssertEqual(SuggestionPlacement.fit(" world", anchor: context("Hello"), live: context("Hello\u{00A0}wo"), inTransit: .published),
                       .fits(typed: 3), "a non-breaking space is the space the user typed")
    }

    func testIsStaleWhereTheFieldWentElsewhere() {
        XCTAssertEqual(SuggestionPlacement.fit(" world", anchor: context("Hello"), live: context("Hello x"), inTransit: .published), .stale)
        XCTAssertEqual(SuggestionPlacement.fit(" world", anchor: context("Hello"), live: context("Hell"), inTransit: .published), .stale)
        XCTAssertEqual(SuggestionPlacement.fit(" world", anchor: context("Hello", trailing: "!"), live: context("Hello"), inTransit: .published), .stale)
        XCTAssertEqual(SuggestionPlacement.fit(" world", anchor: context("Hello", window: "Alice"), live: context("Hello", window: "Bob"),
                                               inTransit: .published), .stale, "the same draft in another conversation")
    }

    /// Built for text the host has not shown yet (a speculative request): it waits while the field is
    /// on its way there, and only while something in transit says it will get there.
    func testWaitsForTheTextItWasBuiltFor() {
        XCTAssertEqual(SuggestionPlacement.fit(" there", anchor: context("Hello"), live: context("Hell"), inTransit: .reads("Hello")),
                       .pending)
        XCTAssertEqual(SuggestionPlacement.fit(" there", anchor: context("Hello"), live: context("Hell"), inTransit: .published), .stale)
        XCTAssertEqual(SuggestionPlacement.fit(" there", anchor: context("Hello"), live: context("Hell"), inTransit: .reads("Hellx")),
                       .stale)
    }

    /// Two quick keys: the field shows the first; the answer is judged where the caret will be and
    /// waits for the second key instead of being judged against the first key's text.
    func testIsJudgedAgainstWhatTheFieldWillRead() {
        XCTAssertEqual(SuggestionPlacement.fit("l do", anchor: context("I wil"), live: context("I wil"), inTransit: .reads("I will")),
                       .pending)
        XCTAssertEqual(SuggestionPlacement.fit("l do", anchor: context("I wil"), live: context("I will"), inTransit: .published),
                       .fits(typed: 1))
        XCTAssertEqual(SuggestionPlacement.fit(" do", anchor: context("I will"), live: context("I wil"), inTransit: .reads("I will")),
                       .pending)
        // Typed, then deleted before the host showed either key: an answer for the typed letter does
        // not fit where the caret will be, though the field reads its text for a moment.
        XCTAssertEqual(SuggestionPlacement.fit(" there", anchor: context("Helloo"), live: context("Helloo"), inTransit: .reads("Hello")),
                       .stale)
        XCTAssertEqual(SuggestionPlacement.fit(" there", anchor: context("Hello"), live: context("Hello"), inTransit: .unknown),
                       .pending, "an edit whose result is unknown is waited for")
    }

    func testTextInTransitFollowsWhatTheHostPublishes() {
        var transit = TextInTransit()
        transit.note(.insert("l"), publishedPrecedingText: "I wi")
        transit.note(.insert("l"), publishedPrecedingText: "I wi")
        XCTAssertEqual(transit.target(livePrecedingText: "I wi"), .reads("I will"))
        XCTAssertEqual(transit.target(livePrecedingText: "I wil"), .reads("I will"))
        transit.observe(livePrecedingText: "I wil")
        XCTAssertTrue(transit.isInTransit(livePrecedingText: "I wil"))
        transit.observe(livePrecedingText: "I will")
        XCTAssertFalse(transit.isInTransit(livePrecedingText: "I will"))

        // A publish off the record (an autocorrection, another edit) makes it unknown.
        transit.note(.insert("x"), publishedPrecedingText: "I will")
        transit.observe(livePrecedingText: "I wont")
        XCTAssertEqual(transit.target(livePrecedingText: "I wont"), .published)
    }

    /// A letter typed and deleted before the host shows either: the publish of the letter is on the
    /// way, not the end of it (model checking #23).
    func testBackspaceIsTrackedNotForgotten() {
        var transit = TextInTransit()
        transit.note(.insert("o"), publishedPrecedingText: "Hello")
        transit.note(.deleteOne, publishedPrecedingText: "Hello")
        XCTAssertEqual(transit.target(livePrecedingText: "Helloo"), .reads("Hello"))
        transit.observe(livePrecedingText: "Hello")
        XCTAssertEqual(transit.target(livePrecedingText: "Hello"), .reads("Hello"),
                       "a re-read of the old text is not the end, though the end reads the same")
        transit.observe(livePrecedingText: "Helloo")
        XCTAssertTrue(transit.isInTransit(livePrecedingText: "Helloo"), "re-reading the old text forgot nothing")
        transit.observe(livePrecedingText: "Hello")
        XCTAssertFalse(transit.isInTransit(livePrecedingText: "Hello"))
    }

    /// Return after a letter the host has not shown, then a space: until the field shows something
    /// it did not read before the Return, what it will read is unknown, and the space waits with it
    /// (model checking #24).
    func testAnEditWithAnUnknownResultIsWaitedFor() {
        var transit = TextInTransit()
        transit.note(.insert("a"), publishedPrecedingText: "H")
        transit.note(.unknown, publishedPrecedingText: "H")
        transit.note(.insert(" "), publishedPrecedingText: "H")
        XCTAssertEqual(transit.target(livePrecedingText: "H"), .unknown)
        transit.observe(livePrecedingText: "Ha")
        XCTAssertEqual(transit.target(livePrecedingText: "Ha"), .unknown, "the letter's publish comes before the Return's")
        XCTAssertEqual(transit.target(livePrecedingText: "Ha "), .published)

        // The edit shows (a candidate replaced the letter) without the space typed after it.
        var picked = TextInTransit()
        picked.note(.insert("a"), publishedPrecedingText: "H")
        picked.note(.unknown, publishedPrecedingText: "H")
        picked.note(.insert(" "), publishedPrecedingText: "H")
        XCTAssertEqual(picked.target(livePrecedingText: "H啊"), .reads("H啊 "))
        picked.observe(livePrecedingText: "H啊")
        XCTAssertTrue(picked.isInTransit(livePrecedingText: "H啊"))
        picked.observe(livePrecedingText: "H啊 ")
        XCTAssertFalse(picked.isInTransit(livePrecedingText: "H啊 "))
    }

    /// A Return is waited for like any edit with an unknown result, and the record says one is
    /// pending until the field shows something it did not read before it, or the record is given up.
    func testAReturnIsAwaitedUntilTheFieldShowsWhatItDid() {
        var transit = TextInTransit()
        transit.note(.returnKey, publishedPrecedingText: "Hi")
        transit.note(.insert("a"), publishedPrecedingText: "Hi")
        XCTAssertTrue(transit.awaitsReturn)
        XCTAssertEqual(transit.target(livePrecedingText: "Hi"), .unknown)
        XCTAssertTrue(transit.awaitsReturn(livePrecedingText: "Hi"), "the text from before Return shows nothing yet")
        XCTAssertFalse(transit.awaitsReturn(livePrecedingText: ""), "a sent, emptied field is what Return did")

        transit.observe(livePrecedingText: "Hi\n")
        XCTAssertFalse(transit.awaitsReturn)
        XCTAssertEqual(transit.target(livePrecedingText: "Hi\n"), .reads("Hi\na"), "the letter typed after it replays")

        transit.note(.returnKey, publishedPrecedingText: "Hi\na")
        transit.forget()
        XCTAssertFalse(transit.awaitsReturn)
    }

    /// A Tab inserts "a", then a space is typed and deleted, before the host shows any of it: the
    /// record passes through "aa" twice, and the Tab's publish ("aa") is not the end of it (model
    /// checking #25).
    func testATextTheRecordReachesTwiceIsNotTheEndTheFirstTime() {
        var transit = TextInTransit()
        transit.note(.insert("a"), publishedPrecedingText: "a")
        transit.note(.insert(" "), publishedPrecedingText: "a")
        transit.note(.deleteOne, publishedPrecedingText: "a")
        XCTAssertEqual(transit.target(livePrecedingText: "aa"), .reads("aa"))
        transit.observe(livePrecedingText: "aa")
        XCTAssertEqual(transit.target(livePrecedingText: "aa "), .reads("aa"))
        transit.observe(livePrecedingText: "aa ")
        transit.observe(livePrecedingText: "aa")
        XCTAssertEqual(transit.target(livePrecedingText: "aa"), .published)
    }

    /// Two candidates picked in quick succession, each after a composing letter, before the host
    /// shows either: the first pick's publish leaves the second still in transit, and so does the
    /// second letter's (model checking #26).
    func testEditsWithUnknownResultsAreEachWaitedFor() {
        var transit = TextInTransit()
        transit.note(.insert("a"), publishedPrecedingText: "H")
        transit.note(.unknown, publishedPrecedingText: "H")
        transit.note(.insert("a"), publishedPrecedingText: "H")
        transit.note(.unknown, publishedPrecedingText: "H")
        XCTAssertEqual(transit.target(livePrecedingText: "HH"), .unknown, "the second pick is still in transit")
        transit.observe(livePrecedingText: "HH")
        XCTAssertEqual(transit.target(livePrecedingText: "HHa"), .unknown, "the second letter comes before the second pick")
        transit.observe(livePrecedingText: "HHa")
        XCTAssertEqual(transit.target(livePrecedingText: "HHH"), .published)
    }
}
