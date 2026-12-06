import XCTest
@testable import Cotabby

/// The roles keys play in an input method's composition, told from the keys alone.
final class InputMethodCompositionTests: XCTestCase {
    func testLettersComposeAndTheCommitKeysEndTheComposition() {
        var composition = InputMethodComposition()
        XCTAssertEqual(role(&composition, .textMutation, characters: "o"), .composes)
        XCTAssertEqual(role(&composition, .textMutation, keyCode: 51), .composes, "Backspace edits the letters")
        XCTAssertEqual(role(&composition, .navigation, keyCode: 125), .composes, "arrows move in the candidate list")
        XCTAssertEqual(role(&composition, .returnKey, keyCode: 36), .commitsLetters)
        XCTAssertFalse(composition.isComposing)

        XCTAssertEqual(role(&composition, .textMutation, characters: "k"), .composes)
        XCTAssertEqual(role(&composition, .textMutation, keyCode: 49, characters: " "), .picksCandidate)
        XCTAssertEqual(role(&composition, .textMutation, characters: "k"), .composes)
        XCTAssertEqual(role(&composition, .textMutation, characters: "2"), .picksCandidate)
        XCTAssertEqual(role(&composition, .textMutation, characters: "k"), .composes)
        XCTAssertEqual(role(&composition, .dismissal, keyCode: 53), .cancels)
    }

    /// Outside a composition, and with no composing input source selected, keys are ordinary input.
    func testKeysAreOrdinaryOutsideAComposition() {
        var composition = InputMethodComposition()
        XCTAssertEqual(role(&composition, .returnKey, keyCode: 36), .ordinary)
        XCTAssertEqual(role(&composition, .textMutation, keyCode: 49, characters: " "), .ordinary)
        XCTAssertEqual(role(&composition, .textMutation, characters: "o", composing: false), .ordinary)
        XCTAssertEqual(role(&composition, .returnKey, keyCode: 36, composing: false), .ordinary)
        XCTAssertEqual(role(&composition, .textMutation, characters: "o"), .composes)
        XCTAssertEqual(role(&composition, .textMutation, characters: "，"), .ordinary, "punctuation goes in directly")
        XCTAssertFalse(composition.isComposing)
    }

    private func role(
        _ composition: inout InputMethodComposition, _ kind: CapturedInputEvent.Kind, keyCode: CGKeyCode = 0,
        characters: String = "", composing: Bool = true
    ) -> InputMethodComposition.KeyRole {
        composition.role(of: kind, keyCode: keyCode, characters: characters, composingSourceActive: composing)
    }
}
