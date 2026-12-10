import XCTest
@testable import Cotabby

/// What a suggestion's Tab presses saved, judged against the text the user kept: every kept
/// character counts (spaces and punctuation too), the presses themselves are not counted against
/// it, and text deleted after its Tab saves nothing.
final class TabKeystrokeSavingsTests: XCTestCase {
    /// A Tab saves the characters it inserted that the user kept: three letters finishing a word
    /// save three keystrokes, a long word all of its letters and its space.
    func test_aTabSavesTheCharactersItInserted() {
        let tail = TabKeystrokeSavings(displayed: "ant", tabbed: [0..<3], kept: "ant is")
        XCTAssertEqual(tail, TabKeystrokeSavings(tabPresses: 1, keptTabPresses: 1, keptCharacters: 3))
        XCTAssertEqual(tail.keystrokesSaved, 3)

        let word = TabKeystrokeSavings(displayed: " pleasant to use.", tabbed: [0..<9], kept: " pleasant to use. Thanks")
        XCTAssertEqual(word.keptCharacters, 9, "the leading space was inserted too")
        XCTAssertEqual(word.keystrokesSaved, 9)
    }

    /// A deleted word's characters are not kept, but the letters still there are: the kept part is
    /// the longest common prefix with the kept text.
    func test_textDeletedAfterItsTabSavesNothing() {
        let rewritten = TabKeystrokeSavings(
            displayed: " set the defaults", tabbed: [0..<4, 4..<8, 8..<17], kept: " set the it to work"
        )
        XCTAssertEqual(rewritten, TabKeystrokeSavings(tabPresses: 3, keptTabPresses: 2, keptCharacters: 9))
        XCTAssertEqual(rewritten.keystrokesSaved, 9)

        let deleted = TabKeystrokeSavings(displayed: " defaults", tabbed: [0..<9], kept: ", values here")
        XCTAssertEqual(deleted.keystrokesSaved, 0, "the word and its space were deleted: the Tab saved nothing")
        XCTAssertEqual(deleted.keptTabPresses, 0)

        let shortened = TabKeystrokeSavings(displayed: "nificant", tabbed: [0..<8], kept: "nificance is")
        XCTAssertEqual(shortened.keptCharacters, 7, "nifican")
        XCTAssertEqual(shortened.keptTabPresses, 0)
    }

    /// When the field already held the space a suggestion starts with, the Tab did not insert it;
    /// a trailing space a Tab added does not decide whether its word was kept.
    func test_spacesAreCountedOnlyWhereTheTabInsertedThem() {
        let afterSpace = TabKeystrokeSavings(displayed: " set", tabbed: [0..<4], kept: "set the table")
        XCTAssertEqual(afterSpace.keptCharacters, 3)

        let trailingSpace = TabKeystrokeSavings(displayed: " see you", tabbed: [0..<5], kept: " see, you")
        XCTAssertEqual(trailingSpace.keptCharacters, 4)
        XCTAssertEqual(trailingSpace.keptTabPresses, 1)
    }
}
