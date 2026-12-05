import XCTest
@testable import Cotabby

/// Phrase-granularity Tab acceptance: where a multi-word accept stops (before sentence terminators
/// and CJK clause commas, which lead the next phrase; after newlines) and how closers,
/// abbreviations, and CJK punctuation affect that.
final class SuggestionPhraseAcceptanceTests: XCTestCase {
    func test_phrase_returnsEmptyForEmptyTail() {
        XCTAssertEqual(SuggestionUnits.nextPhrase(in: ""), "")
    }

    func test_phrase_returnsWholeTailWhenNoTerminatorPresent() {
        XCTAssertEqual(
            SuggestionUnits.nextPhrase(in: "hello world again"),
            "hello world again"
        )
    }

    func test_phrase_stopsAtFirstASCIISentenceTerminator() {
        let cases: [(tail: String, expected: String)] = [
            ("hello world. foo bar.", "hello world"),
            ("how are you? fine.", "how are you"),
            ("stop! go back", "stop")
        ]
        for (tail, expected) in cases {
            XCTAssertEqual(SuggestionUnits.nextPhrase(in: tail), expected, tail)
        }
    }

    /// `SuggestionUnits.next(in:)` returns leading whitespace (including newlines) with the next token, so
    /// a newline would otherwise ride inside the following chunk; the in-chunk newline scan must cut
    /// the phrase right after the first newline wherever it sits.
    func test_phrase_stopsJustAfterTheFirstNewline() {
        let cases: [(tail: String, expected: String)] = [
            ("hello\nworld", "hello\n"),
            ("\nworld", "\n"),
            ("\n\nbody", "\n"),
            ("  \n", "  \n"),
            ("hello world\nmore", "hello world\n"),
            // A terminator that closes the line ends the phrase first; the newline then leads the
            // next Tab's phrase instead of being swallowed with this one.
            ("done.\nNext", "done")
        ]
        for (tail, expected) in cases {
            XCTAssertEqual(SuggestionUnits.nextPhrase(in: tail), expected, tail.debugDescription)
        }
    }

    /// Periods are disambiguated by `SentenceBoundaryClassifier`: list numbers, dotted initials, and
    /// known abbreviations do not end a phrase, so a phrase accept walks on to the real sentence end.
    func test_phrase_walksPastNonTerminalPeriods() {
        let cases: [(tail: String, expected: String)] = [
            ("Step 1. Open the app. Then", "Step 1. Open the app"),
            ("e.g. this works. Next", "e.g. this works"),
            ("Ask Dr. Smith today. Then", "Ask Dr. Smith today")
        ]
        for (tail, expected) in cases {
            XCTAssertEqual(SuggestionUnits.nextPhrase(in: tail), expected, tail)
        }
    }

    func test_phrase_includesLeadingWhitespaceUpToTerminator() {
        XCTAssertEqual(
            SuggestionUnits.nextPhrase(in: "  hello. world."),
            "  hello"
        )
    }

    func test_phrase_preservesInteriorPunctuationWithinTokens() {
        XCTAssertEqual(
            SuggestionUnits.nextPhrase(in: "don't go. yes"),
            "don't go"
        )
    }

    // MARK: - CJK phrase boundaries

    /// The reported case: a space-less Japanese sentence must not arrive as one giant Tab. The
    /// ideographic comma is a clause boundary, so phrase accepts advance clause by clause.
    func test_phrase_stopsAtIdeographicComma() {
        XCTAssertEqual(
            SuggestionUnits.nextPhrase(in: "理解し、その内容を自分の言葉で表現する。"),
            "理解し"
        )
    }

    func test_phrase_stopsAtIdeographicFullStop() {
        XCTAssertEqual(
            SuggestionUnits.nextPhrase(in: "その内容を自分の言葉で表現する。次の文"),
            "その内容を自分の言葉で表現する"
        )
    }

    func test_phrase_stopsAtFullwidthExclamationAndQuestion() {
        XCTAssertEqual(SuggestionUnits.nextPhrase(in: "すごい！次へ"), "すごい")
        XCTAssertEqual(SuggestionUnits.nextPhrase(in: "いいですか？はい"), "いいですか")
    }

    /// The closer-walk must work for CJK quotes too: the accumulated tail is `」`, and the
    /// terminator underneath is the ideographic full stop.
    func test_phrase_walksPastCJKClosingQuote() {
        XCTAssertEqual(
            SuggestionUnits.nextPhrase(in: "終わり。」次の文"),
            "終わり"
        )
    }

    /// ASCII commas must stay non-boundaries so English phrase cadence is unchanged by the CJK rules.
    func test_phrase_doesNotStopAtAsciiComma() {
        XCTAssertEqual(
            SuggestionUnits.nextPhrase(in: "hello, world. next"),
            "hello, world"
        )
    }

    // MARK: - CJK punctuation binding in word chunks

    /// CJK punctuation after a word waits for the next chunk, like ASCII punctuation: a Tab never
    /// ends with a comma or full stop.
    func test_unit_leavesTrailingIdeographicCommaForTheNextChunk() {
        XCTAssertEqual(SuggestionUnits.next(in: "資料、内容"), "資料")
    }

    /// A punctuation-led tail binds the punctuation run to the word after it, as ", and" does in
    /// English: the model often puts a comma first ("，当我"), and a comma alone is not worth a Tab.
    /// Before the punctuation rules the token skipped ICU segmentation (punctuation does not begin
    /// a space-less-script word) and the accept swallowed everything up to the next whitespace.
    func test_unit_bindsLeadingCJKPunctuationRunToTheNextWord() {
        XCTAssertEqual(SuggestionUnits.next(in: "、資料、内容"), "、資料")
        XCTAssertEqual(SuggestionUnits.next(in: "。」資料"), "。」資料")
    }

    /// CJK opening brackets lead the word they quote, so they bind to it the same way; without a
    /// rule a quoted run in flat text would be swallowed whole (`「資料」と言った` in one Tab).
    func test_unit_bindsLeadingCJKOpeningBracketToTheQuotedWord() {
        XCTAssertEqual(SuggestionUnits.next(in: "「資料」と言った"), "「資料」", "a closing quote ends nothing and stays")
        XCTAssertEqual(SuggestionUnits.next(in: "【資料】次"), "【資料】")
    }

    /// A mixed close-then-open run (`。」「`) is one punctuation run before the word.
    func test_unit_bindsMixedCloserOpenerRunAsOneRun() {
        XCTAssertEqual(SuggestionUnits.next(in: "。」「資料」"), "。」「資料」")
    }

    /// The katakana middle dot lives in the kana block, so it enters the ICU branch, but a run of
    /// middle dots contains no segmentable word. The chunker must fall back to the whole
    /// whitespace-bounded token rather than producing an empty chunk and stalling.
    func test_unit_kanaPunctuationRunWithoutWordsAcceptsWholeToken() {
        XCTAssertEqual(SuggestionUnits.next(in: "・・・ あと"), "・・・")
        XCTAssertEqual(SuggestionUnits.next(in: "・・・"), "・・・")
    }

    /// The full stop and the next quote's opener both lead the next chunk.
    func test_unit_fullStopAndOpenerLeadTheNextChunk() {
        XCTAssertEqual(SuggestionUnits.next(in: "内容。「次"), "内容")
    }

    /// Halfwidth kana punctuation (legacy SJIS contexts) behaves like its fullwidth counterparts:
    /// the halfwidth comma is a clause boundary and the halfwidth corner bracket binds and walks.
    func test_halfwidthKanaPunctuation_matchesFullwidthBehavior() {
        XCTAssertEqual(SuggestionUnits.nextPhrase(in: "資料を読み､次へ"), "資料を読み")
        XCTAssertEqual(SuggestionUnits.nextPhrase(in: "終わり｡｣次の文"), "終わり")
    }

    /// ASCII brackets and quotes must keep their existing whole-token behavior: the CJK opener peel
    /// is scoped to CJK codepoints, so space-delimited scripts stay byte-for-byte unchanged.
    func test_unit_asciiBracketsUnchangedByOpenerPeel() {
        XCTAssertEqual(SuggestionUnits.next(in: "(hello) world"), "(hello)")
        XCTAssertEqual(SuggestionUnits.next(in: "\"quote\" next"), "\"quote\"")
    }

    func test_phrase_walksPastDottedInitialsToRealSentenceEnd() {
        // "U.S.A." is a run of single-letter initials, so its interior periods are not sentence
        // ends. SentenceBoundaryClassifier keeps phrase acceptance going until the real terminator
        // after "great" (see SentenceBoundaryClassifierTests for the period-disambiguation rules).
        XCTAssertEqual(
            SuggestionUnits.nextPhrase(in: "U.S.A. is great."),
            "U.S.A. is great"
        )
    }

    /// A phrase never ends with punctuation either: the "?" leads the next phrase.
    func test_phrase_leavesItsEndingPunctuationForTheNextPhrase() {
        XCTAssertEqual(SuggestionUnits.nextPhrase(in: "you? Yes."), "you")
        XCTAssertEqual(SuggestionUnits.nextPhrase(in: "? Yes."), "? Yes")
    }

    func test_phrase_stopsAtSentenceEndInsideStraightQuotes() {
        XCTAssertEqual(
            SuggestionUnits.nextPhrase(in: "\"done.\" Next sentence."),
            "\"done"
        )
    }

    func test_phrase_stopsAtSentenceEndInsideCurlyQuotes() {
        XCTAssertEqual(
            SuggestionUnits.nextPhrase(in: "\u{201C}done.\u{201D} Next."),
            "\u{201C}done"
        )
    }

    func test_phrase_stopsAtSentenceEndInsideParentheses() {
        XCTAssertEqual(
            SuggestionUnits.nextPhrase(in: "(yes!) keep going"),
            "(yes"
        )
    }

    func test_phrase_walksPastMultipleClosingPunctuation() {
        // Nested closers — quote inside parens, sentence ends inside both.
        XCTAssertEqual(
            SuggestionUnits.nextPhrase(in: "(\"done.\") next"),
            "(\"done"
        )
    }

    func test_phrase_doesNotBreakOnBareClosingQuote() {
        // Closing quote with no preceding sentence terminator is not a phrase boundary.
        XCTAssertEqual(
            SuggestionUnits.nextPhrase(in: "\"hi\" there"),
            "\"hi\" there"
        )
    }

    func test_phrase_chunkOfOnlyClosingPunctuationIsNotABoundary() {
        // The closer walk-back can consume the entire accumulated chunk; with no character left
        // underneath there is no terminator, so the phrase must keep accumulating.
        XCTAssertEqual(
            SuggestionUnits.nextPhrase(in: "\"\" hello"),
            "\"\" hello"
        )
    }
}
