import XCTest
@testable import Cotabby

/// Tests for the typo pause decision made before each prediction. Spell checking is stubbed, so
/// each case pins one rule.
final class TypoGateTests: XCTestCase {
    private func suppresses(_ precedingText: String, enabled: Bool = true, typos: Set<String> = ["nmae"]) -> Bool {
        TypoGate.suppresses(precedingText: precedingText, suppressCompletionsOnTypo: enabled, isTypo: { typos.contains($0) })
    }

    func test_unfinishedWordIsNeverSpellChecked() {
        for prefix in ["wri", "becau", "recomm", "car"] {
            XCTAssertFalse(TypoGate.suppresses(
                precedingText: "I typed " + prefix, suppressCompletionsOnTypo: true,
                isTypo: { _ in XCTFail("Unfinished words must not be spell-checked"); return true }
            ))
        }
    }

    func test_proceedsWhenTheSettingIsOff() {
        XCTAssertFalse(suppresses("hi nmae ", enabled: false))
    }

    func test_proceedsWhenTrailingTokenIsNotAWord() {
        // A non-natural trailing token (digits/code) yields no word to check, even with a space.
        XCTAssertFalse(suppresses("ping 99 ", typos: ["99"]))
    }

    func test_proceedsWhenCommittedWordIsNotATypo() {
        // The trailing space commits "name", so the gate does consult the checker; it just says no.
        var checkedWords: [String] = []
        XCTAssertFalse(TypoGate.suppresses(
            precedingText: "hi name ", suppressCompletionsOnTypo: true, isTypo: { checkedWords.append($0); return false }
        ))
        XCTAssertEqual(checkedWords, ["name"])
    }

    func test_suppressesWhenTheCommittedWordIsATypo() {
        XCTAssertTrue(suppresses("hi my nmae "))
        // A comma commits the word as a space does.
        XCTAssertTrue(suppresses("hi my nmae,"))
    }

    func test_proceedsWhenTypoFollowedByTwoSpaces() {
        // Two spaces means the user moved on; there is no current word.
        XCTAssertFalse(suppresses("hi my nmae  "))
    }
}
