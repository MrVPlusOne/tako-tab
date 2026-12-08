import XCTest
@testable import Cotabby

/// A suggestion starts only after a key typed where the caret is; placing the caret never starts one.
final class CaretTypingGateTests: XCTestCase {
    func testPlacingTheCaretClosesTheGateUntilAKeyWrites() {
        var gate = CaretTypingGate()
        XCTAssertTrue(gate.allowsSuggestion)
        gate.caretPlaced()
        XCTAssertFalse(gate.allowsSuggestion)

        for kind: CapturedInputEvent.Kind in [.dismissal, .other] {
            gate.note(kind)
            XCTAssertFalse(gate.allowsSuggestion, "\(kind) neither writes nor moves the caret")
        }
        for kind: CapturedInputEvent.Kind in [.textMutation, .shortcutMutation, .returnKey, .acceptance, .fullAcceptance] {
            gate.caretPlaced()
            gate.note(kind)
            XCTAssertTrue(gate.allowsSuggestion, "\(kind) writes at the caret")
        }
    }

    func testANavigationKeyPlacesTheCaret() {
        var gate = CaretTypingGate()
        gate.note(.navigation)
        XCTAssertFalse(gate.allowsSuggestion)
    }
}
