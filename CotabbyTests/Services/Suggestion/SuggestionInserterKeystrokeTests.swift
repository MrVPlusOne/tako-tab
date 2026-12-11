import XCTest
@testable import Cotabby

/// The key presses an accepted chunk is typed with: its text in one press, then one space-bar
/// press per space that ends it, because an editor can drop the trailing space of a
/// multi-character insert while it keeps a typed one.
@MainActor
final class SuggestionInserterKeystrokeTests: XCTestCase {
    func test_trailingSpacesArePressedOnTheSpaceBar() {
        XCTAssertEqual(SuggestionInserter.keystrokes(for: "report, "), [
            .init(text: "report,", virtualKey: 0),
            .init(text: " ", virtualKey: 49)
        ])
        XCTAssertEqual(SuggestionInserter.keystrokes(for: "you?  ").map(\.text), ["you?", " ", " "])
    }

    func test_spacesInsideTheChunkStayInItsText() {
        XCTAssertEqual(SuggestionInserter.keystrokes(for: ". I'll ").map(\.text), [". I'll", " "])
        XCTAssertEqual(SuggestionInserter.keystrokes(for: " world").map(\.text), [" world"])
    }

    func test_chunkWithoutTrailingSpaceIsOnePress() {
        XCTAssertEqual(SuggestionInserter.keystrokes(for: "資料、"), [.init(text: "資料、", virtualKey: 0)])
        XCTAssertEqual(SuggestionInserter.keystrokes(for: "word\n").map(\.text), ["word\n"])
    }

    func test_spaceOnlyChunkIsSpaceBarPresses() {
        XCTAssertEqual(SuggestionInserter.keystrokes(for: "  ").map(\.virtualKey), [49, 49])
    }
}
