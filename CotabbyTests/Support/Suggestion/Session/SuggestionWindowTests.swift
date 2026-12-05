import XCTest
@testable import Cotabby

/// The ghost's window over a decoded suggestion (`SuggestionWindow`): whole words within the token
/// limit, always at least one, never a word an open buffer may
/// still be extending, and stable as words are accepted (a shown word never disappears).
final class SuggestionWindowTests: XCTestCase {
    func test_showsTheWholeWordsThatFitTheTokenLimit() {
        let (text, tokens) = decoded([" see", " you", " at", " the", " office"])
        XCTAssertEqual(visible(text, tokens, limit: 3), " see you at")
        XCTAssertEqual(visible(text, tokens, limit: 5), " see you at the office")
    }

    /// A word split over several tokens counts every one of them, so a long word ends the window.
    func test_countsEveryTokenOfAWord() {
        let (text, tokens) = decoded([" see", " tom", "orrow", " at"])
        XCTAssertEqual(visible(text, tokens, limit: 2), " see")
        XCTAssertEqual(visible(text, tokens, limit: 3), " see tomorrow")
    }

    /// Minimum one word: a degenerate long word is shown alone rather than nothing.
    func test_alwaysShowsTheFirstWordEvenPastTheLimit() {
        let (text, tokens) = decoded([" anti", "dis", "establish", "ment", "arian", "ism", " is"])
        XCTAssertEqual(visible(text, tokens, limit: 2), " antidisestablishmentarianism")
    }

    /// Decoding that ran to its budget may have stopped inside a word, so the last word waits for
    /// a refill, even when it is the only one.
    func test_openBufferHoldsBackItsLastWord() {
        let (text, tokens) = decoded([" see", " tom"])
        XCTAssertEqual(visible(text, tokens, limit: 6, isOpen: true), " see")
        XCTAssertEqual(visible(text, tokens, limit: 6, isOpen: false), " see tom")
        let (half, halfTokens) = decoded([" tom"])
        XCTAssertEqual(visible(half, halfTokens, limit: 6, isOpen: true), "")
    }

    /// Jiayi's stability rule: accepting a word only makes room. Everything still shown after it
    /// is what was shown before, then possibly more, for every accept along the suggestion.
    func test_acceptingAWordNeverChangesTheWordsAfterIt() {
        let (text, tokens) = decoded(
            [" I", "'ll", " send", " the", " report", ",", " and", " the", " notes", " tomorrow", "."]
        )
        var offset = 0
        var shown = visible(text, tokens, limit: 4)
        while !shown.isEmpty {
            let accepted = SuggestionSessionReconciler.nextAcceptanceChunk(from: shown)
            offset += accepted.count
            let next = visible(text, tokens, from: offset, limit: 4)
            XCTAssertTrue(next.hasPrefix(String(shown.dropFirst(accepted.count))), "after \(offset)")
            shown = next
        }
        XCTAssertEqual(offset, text.count)
    }

    func test_trailingPunctuationShowsAsTheLastUnit() {
        let (text, tokens) = decoded([" see", " you", "."])
        XCTAssertEqual(visible(text, tokens, limit: 6), " see you.")
    }

    // MARK: - Token spans

    /// A completion whose leading space the normalizer added still lines up with the model's
    /// tokens; the space joins the first one.
    func test_spansAlignWithTheModelTokens() {
        let spans = SuggestionToken.spans(
            for: " Hello world",
            from: [.init(text: "Hello", probability: 0.5), .init(text: " world", probability: 0.25)]
        )
        XCTAssertEqual(spans, [.init(characterCount: 6), .init(characterCount: 6)])
    }

    /// Without model tokens (other engines, cached suggestions) the count is estimated: about four
    /// characters a token, one per Chinese character.
    func test_spansWithoutModelTokensAreEstimated() {
        XCTAssertEqual(SuggestionToken.spans(for: " report", from: []).map(\.characterCount), [4, 3])
        XCTAssertEqual(SuggestionToken.spans(for: "明天见", from: []).map(\.characterCount), [1, 1, 1])
        XCTAssertEqual(SuggestionToken.spans(for: "text", from: [.init(text: "other", probability: 0.1)]).map(\.characterCount), [4])
    }

    // MARK: - Helpers

    private func decoded(_ pieces: [String]) -> (String, [SuggestionToken]) {
        (pieces.joined(), pieces.map { SuggestionToken(characterCount: $0.count) })
    }

    private func visible(
        _ text: String, _ tokens: [SuggestionToken], from offset: Int = 0, limit: Int, isOpen: Bool = false
    ) -> String {
        SuggestionWindow.visibleText(
            in: text, from: offset, tokens: tokens, length: SuggestionLength(tokenLimit: limit), isOpen: isOpen
        )
    }
}
