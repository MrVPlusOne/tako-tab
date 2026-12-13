import XCTest
@testable import Cotabby

/// Word-granularity Tab acceptance: which slice of the visible tail one accept commits. A unit is
/// a word with the punctuation and spaces that end it (Dec 9: taking a word usually means wanting the
/// space after it too), and space-less scripts split with ICU segmentation.
final class SuggestionWordAcceptanceTests: XCTestCase {
    func test_unit_takesTheWordWithTheSpacesThatEndIt() {
        XCTAssertEqual(SuggestionUnits.next(in: "  world again"), "  world ")
        XCTAssertEqual(SuggestionUnits.next(in: "world again"), "world ")
        XCTAssertEqual(SuggestionUnits.next(in: "world  again"), "world  ")
        XCTAssertEqual(SuggestionUnits.next(in: "world"), "world", "the last word has nothing after it")
    }

    func test_unit_takesThePunctuationThatEndsTheWord() {
        XCTAssertEqual(SuggestionUnits.next(in: "you? Yes."), "you? ")
        XCTAssertEqual(SuggestionUnits.next(in: " office, then"), " office, ")
        XCTAssertEqual(SuggestionUnits.next(in: "you?!"), "you?!")
        XCTAssertEqual(SuggestionUnits.next(in: " world!"), " world!")
        XCTAssertEqual(SuggestionUnits.next(in: "\"done.\" Next"), "\"done.\" ")
        XCTAssertEqual(SuggestionUnits.next(in: "U.S.A. today"), "U.S.A. ")
    }

    func test_unit_bindsLeadingPunctuationToTheNextWord() {
        // A tail that opens with the punctuation ending the user's own word (". I'll be in touch")
        // would cost a Tab for the lone period; it comes with the word after it.
        XCTAssertEqual(SuggestionUnits.next(in: ". I'll be in touch"), ". I'll ")
        XCTAssertEqual(SuggestionUnits.next(in: ", and then"), ", and ")
        XCTAssertEqual(SuggestionUnits.next(in: "!"), "!", "a lone mark is the whole tail")
        XCTAssertEqual(SuggestionUnits.next(in: " ... maybe"), " ... maybe")
        XCTAssertEqual(SuggestionUnits.next(in: ". Done."), ". Done.")
        XCTAssertEqual(SuggestionUnits.next(in: ".\" Next"), ".\" Next")
    }

    func test_unit_returnsEmptyForEmptyTail() {
        XCTAssertEqual(SuggestionUnits.next(in: ""), "")
    }

    /// A line break is not taken with the word before it: it starts the next unit. A
    /// whitespace-only tail is accepted whole rather than returning an empty chunk that would stall
    /// the acceptance loop.
    func test_unit_lineBreaksAndWhitespaceOnlyTails() {
        XCTAssertEqual(SuggestionUnits.next(in: "word\nnext"), "word")
        XCTAssertEqual(SuggestionUnits.next(in: "word \nnext"), "word ")
        XCTAssertEqual(SuggestionUnits.next(in: "\n\nbody text"), "\n\nbody ")
        XCTAssertEqual(SuggestionUnits.next(in: "  \t"), "  \t")
    }

    func test_unit_preservesInternalPunctuation() {
        XCTAssertEqual(SuggestionUnits.next(in: "don't stop now"), "don't ")
        XCTAssertEqual(SuggestionUnits.next(in: "U.S.A today"), "U.S.A ")
        XCTAssertEqual(SuggestionUnits.next(in: "1.5 times"), "1.5 ")
        XCTAssertEqual(SuggestionUnits.next(in: "café René"), "café ")
        XCTAssertEqual(SuggestionUnits.next(in: "(hello) there"), "(hello) ")
        XCTAssertEqual(SuggestionUnits.next(in: "world 你好"), "world ")
    }

    // MARK: - Space-less-script word acceptance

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

    /// A clause comma and an opening bracket start the following word; the sentence terminator stays with the
    /// preceding word.
    func test_unit_spacelessWordTakesThePunctuationThatEndsIt() {
        XCTAssertEqual(SuggestionUnits.all(in: "資料、内容。"), ["資料", "、内容。"])
        XCTAssertEqual(SuggestionUnits.all(in: "看「資料」吧"), ["看", "「資料」", "吧"])
        XCTAssertEqual(SuggestionUnits.next(in: "好 world"), "好 ", "the space after it too, not the next word")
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
