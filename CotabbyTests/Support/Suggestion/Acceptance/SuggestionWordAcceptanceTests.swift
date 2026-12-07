import XCTest
@testable import Cotabby

/// Word-granularity Tab acceptance: which slice of the visible tail one accept commits, including
/// the punctuation rule (a chunk never ends with punctuation; it leads the next chunk) and ICU
/// segmentation for space-less scripts.
final class SuggestionWordAcceptanceTests: XCTestCase {
    func test_unit_includesLeadingWhitespaceAndNextVisibleToken() {
        XCTAssertEqual(
            SuggestionUnits.next(in: "  world again"),
            "  world"
        )
    }

    func test_unit_returnsSingleTokenWhenNoLeadingWhitespace() {
        XCTAssertEqual(
            SuggestionUnits.next(in: "world again"),
            "world"
        )
    }

    func test_unit_bindsLeadingPunctuationToTheNextWord() {
        // A completion that opens with the sentence's closing punctuation (". I'll be in touch")
        // used to cost a Tab for the lone period; it now comes with the word after it.
        XCTAssertEqual(SuggestionUnits.next(in: ". I'll be in touch"), ". I'll")
        XCTAssertEqual(SuggestionUnits.next(in: ", and then"), ", and")
        XCTAssertEqual(SuggestionUnits.next(in: "!"), "!", "a lone mark is the whole tail")
        XCTAssertEqual(SuggestionUnits.next(in: " ... maybe"), " ... maybe")
        XCTAssertEqual(SuggestionUnits.next(in: ". Done."), ". Done",
                       "the chunk's own trailing period waits for the next chunk")
    }

    func test_unit_returnsEmptyForEmptyTail() {
        XCTAssertEqual(SuggestionUnits.next(in: ""), "")
    }

    /// A Tab never takes punctuation the writer did not choose: it comes only with the next word
    /// (a design rule, every length mode).
    func test_unit_neverEndsWithPunctuation() {
        XCTAssertEqual(SuggestionUnits.next(in: "you? Yes."), "you")
        XCTAssertEqual(SuggestionUnits.next(in: "? Yes."), "? Yes")
        XCTAssertEqual(SuggestionUnits.next(in: " office, then"), " office")
        XCTAssertEqual(SuggestionUnits.next(in: ", then"), ", then")
        XCTAssertEqual(SuggestionUnits.next(in: "\"done.\" Next"), "\"done")
        XCTAssertEqual(SuggestionUnits.next(in: ".\" Next"), ".\" Next")
    }

    /// Leading whitespace is scanned with `Character.isWhitespace`, so newlines ride with the next
    /// token (phrase mode cuts them separately), and a whitespace-only tail is accepted whole rather
    /// than returning an empty chunk that would stall the acceptance loop.
    func test_unit_leadingNewlinesAndWhitespaceOnlyTails() {
        XCTAssertEqual(SuggestionUnits.next(in: "\n\nbody text"), "\n\nbody")
        XCTAssertEqual(SuggestionUnits.next(in: "  \t"), "  \t")
    }

    func test_unit_splitsTrailingPunctuation() {
        XCTAssertEqual(
            SuggestionUnits.next(in: "you?"),
            "you"
        )
    }

    func test_unit_returnsLeftoverPunctuationAsItsOwnPart() {
        // After "you" is accepted, the remaining tail is the bare punctuation, taken whole next.
        XCTAssertEqual(
            SuggestionUnits.next(in: "?"),
            "?"
        )
    }

    func test_unit_splitsMultipleTrailingMarksAsOnePart() {
        XCTAssertEqual(
            SuggestionUnits.next(in: "you?!"),
            "you"
        )
        XCTAssertEqual(
            SuggestionUnits.next(in: "?!"),
            "?!"
        )
    }

    func test_unit_preservesInternalPunctuationWhenSplitting() {
        // Apostrophes and interior dots are not trailing, so the word stays whole.
        XCTAssertEqual(
            SuggestionUnits.next(in: "don't"),
            "don't"
        )
        XCTAssertEqual(
            SuggestionUnits.next(in: "U.S.A"),
            "U.S.A"
        )
    }

    func test_unit_splitsOnlyFinalPeriodAfterInteriorDots() {
        XCTAssertEqual(
            SuggestionUnits.next(in: "U.S.A."),
            "U.S.A"
        )
    }

    func test_unit_keepsLeadingWhitespaceWhenSplittingPunctuation() {
        XCTAssertEqual(
            SuggestionUnits.next(in: " world!"),
            " world"
        )
    }

    func test_unit_splittingStopsAtFirstWhitespaceBoundary() {
        // The first token has no trailing punctuation, so splitting leaves it whole and never
        // reaches the punctuation on the following word.
        XCTAssertEqual(
            SuggestionUnits.next(in: "hello world?"),
            "hello"
        )
    }

    // MARK: - Space-less-script word acceptance

    func test_unit_latinAcceptanceIsUnchangedBySpacelessBranch() {
        // Regression guard: the space-less branch must never alter space-delimited acceptance.
        XCTAssertEqual(SuggestionUnits.next(in: "hello world"), "hello")
        XCTAssertEqual(SuggestionUnits.next(in: "don't stop now"), "don't")
        XCTAssertEqual(SuggestionUnits.next(in: "U.S.A today"), "U.S.A")
        XCTAssertEqual(SuggestionUnits.next(in: "1.5 times"), "1.5")
        XCTAssertEqual(SuggestionUnits.next(in: "café René"), "café")
        // A space-less script appearing later in the tail must not pull the first Latin token early.
        XCTAssertEqual(SuggestionUnits.next(in: "world 你好"), "world")
    }

    func test_unit_segmentsSpacelessRunsBelowWholeLength() {
        // ICU word segmentation may be per-character or dictionary-based depending on the OS, so this
        // asserts the robust property (accept one segment, not the whole run) rather than a pinned word.
        for run in ["你好世界", "今日はいい天気です", "สวัสดีครับ"] {
            let chunk = SuggestionUnits.next(in: run)
            XCTAssertFalse(chunk.isEmpty, run)
            XCTAssertTrue(run.hasPrefix(chunk), run)
            XCTAssertLessThan(chunk.count, run.count, "a space-less run must segment, not accept whole: \(run)")
        }
    }

    func test_unit_chineseAcceptanceStaysWithinRunBeforeSpace() {
        let chunk = SuggestionUnits.next(in: "你好 world")
        XCTAssertFalse(chunk.isEmpty)
        XCTAssertTrue("你好".hasPrefix(chunk), "acceptance must stay within the CJK run and not cross the space")
        XCTAssertFalse(chunk.contains(" "))
    }

    func test_unit_keepsLeadingWhitespaceBeforeSpacelessWord() {
        let chunk = SuggestionUnits.next(in: " 你好世界")
        XCTAssertTrue(chunk.hasPrefix(" "), "leading whitespace is preserved before the segmented word")
        let afterSpace = String(chunk.dropFirst())
        XCTAssertFalse(afterSpace.isEmpty)
        XCTAssertTrue("你好世界".hasPrefix(afterSpace))
        XCTAssertLessThan(afterSpace.count, 4, "only the first segment is accepted, not the whole run")
    }
}
