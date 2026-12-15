import XCTest
@testable import Cotabby

/// The opt-in fill-in-the-middle prompt: its exact layout, the marks the runtime turns into the
/// model's infill tokens, and the per-section budget.
final class FillInTheMiddlePromptTests: XCTestCase {
    private let sections = FillInTheMiddlePrompt.Sections(
        task: "This document records one message.", screen: "Sam: send the budget?", pastWriting: ["See you soon."],
        prefix: "Sure, I'll send the ", suffix: " today."
    )

    /// Everything before the caret follows the prefix token; the text after the caret and the
    /// closing tag, on its own line, follow the suffix token; the middle token ends the prompt.
    func testLayoutAsTheModelReadsIt() {
        let prompt = FillInTheMiddlePrompt.prompt(sections, tokenBudget: 1000)
        let guide = FillInTheMiddlePrompt.sectionGuide(hasScreen: true, hasPastWriting: true)
        XCTAssertEqual(
            FillInTheMiddlePrompt.displayText(prompt),
            "<|fim_prefix|><your_task>\nThis document records one message.\n" + guide + "\n</your_task>\n"
                + "<screen_context>\nSam: send the budget?\n</screen_context>\n"
                + "<past_writing>\n“See you soon.”\n</past_writing>\n"
                + "<user_message>\nSure, I'll send the <|fim_suffix|> today.\n</user_message><|fim_middle|>"
        )
        XCTAssertTrue(FillInTheMiddlePrompt.isFillInTheMiddle(prompt))
    }

    func testNothingAfterTheCaretStillClosesTheMessageOnItsOwnLine() {
        var atEnd = sections
        atEnd.suffix = ""
        let prompt = FillInTheMiddlePrompt.displayText(FillInTheMiddlePrompt.prompt(atEnd, tokenBudget: 1000))
        XCTAssertTrue(prompt.hasSuffix("<user_message>\nSure, I'll send the <|fim_suffix|>\n</user_message><|fim_middle|>"))
    }

    /// The runtime reads the prompt as text and marks; the caret mark sits right before the suffix.
    func testPiecesSplitTheMarksOut() {
        let pieces = FillInTheMiddlePrompt.pieces(of: FillInTheMiddlePrompt.prompt(sections, tokenBudget: 1000))
        XCTAssertEqual(pieces.first, .mark(.prefix))
        XCTAssertEqual(pieces.last, .mark(.middle))
        let caret = pieces.firstIndex(of: .mark(.caret))
        XCTAssertNotNil(caret)
        XCTAssertEqual(caret.map { pieces[$0 + 1] }, .mark(.suffix))
        guard let caret, case .text(let before) = pieces[caret - 1] else { return XCTFail("no text before the caret") }
        XCTAssertTrue(before.hasSuffix("<user_message>\nSure, I'll send the "))
    }

    /// Text that contains a mark's character cannot pose as an infill token.
    func testUserTextCannotPoseAsAMark() {
        var spoofed = sections
        spoofed.prefix = "a" + String(FillInTheMiddlePrompt.Mark.suffix.character) + "b " + String(FillInTheMiddlePrompt.Mark.middle.character)
        let prompt = FillInTheMiddlePrompt.prompt(spoofed, tokenBudget: 1000)
        XCTAssertEqual(prompt.filter { FillInTheMiddlePrompt.Mark(character: $0) != nil }.count, 4)
        XCTAssertTrue(FillInTheMiddlePrompt.displayText(prompt).contains("<user_message>\nab <|fim_suffix|>"))
    }

    func testDefaultPromptIsShownUnchanged() {
        XCTAssertEqual(FillInTheMiddlePrompt.displayText("Context on screen:\nx\n\nHuman: hi"), "Context on screen:\nx\n\nHuman: hi")
        XCTAssertFalse(FillInTheMiddlePrompt.isFillInTheMiddle("Human: hi"))
    }

    /// An infill that writes past its gap into the text after the caret is cut where it begins.
    func testOutputIsCutWhereItRunsIntoTheTextAfterTheCaret() {
        let after = " mode. Now it's time to try it out."
        XCTAssertEqual(FillInTheMiddlePrompt.trimmedBeforeSuffix(" FIM mode. Now it's", trailingText: after), " FIM")
        XCTAssertEqual(FillInTheMiddlePrompt.trimmedBeforeSuffix(" FIM prompt. I'm", trailingText: after), " FIM prompt. I'm")
        // Only a whole-word match counts, and output that is nothing but the suffix is left to the
        // trailing-duplication check.
        XCTAssertEqual(FillInTheMiddlePrompt.trimmedBeforeSuffix(" FIMmode. Now", trailingText: after), " FIMmode. Now")
        XCTAssertEqual(FillInTheMiddlePrompt.trimmedBeforeSuffix(" mode. Now", trailingText: after), " mode. Now")
        XCTAssertEqual(FillInTheMiddlePrompt.trimmedBeforeSuffix(" FIM\nmore", trailingText: "\n[x]"), " FIM\nmore")
    }

    /// A line opening with a closing tag, whatever its name, is the model writing the message's
    /// closing line; text before it stays.
    func testOutputIsCutAtALineThatOpensWithAClosingTag() {
        XCTAssertEqual(FillInTheMiddlePrompt.trimmedBeforeClosingTag("</screen_message>"), "")
        XCTAssertEqual(FillInTheMiddlePrompt.trimmedBeforeClosingTag("\n</scr"), "")
        XCTAssertEqual(FillInTheMiddlePrompt.trimmedBeforeClosingTag(" it.\n  </user_message>"), " it.")
        XCTAssertEqual(FillInTheMiddlePrompt.trimmedBeforeClosingTag(" a </b> tag"), " a </b> tag")
        XCTAssertEqual(FillInTheMiddlePrompt.trimmedBeforeClosingTag(" 3 </ 4"), " 3 </ 4")
    }

    func testTaskDescribesTheDocument() {
        let task = FillInTheMiddlePrompt.task(surface: "Format: chat; App: Slack.", languageInstruction: nil, notes: nil)
        XCTAssertEqual(task, "This document records one message a person wrote on their computer.\n"
                       + "Where it was written: Format: chat; App: Slack.")
    }

    /// The task names each section present without angle brackets: a name written as a tag reads as
    /// a tag left open, which the model then closed after a finished message.
    func testTaskDescribesOnlyTheSectionsPresentWithoutTags() {
        var bare = sections
        bare.screen = " \n"
        bare.pastWriting = []
        let prompt = FillInTheMiddlePrompt.displayText(FillInTheMiddlePrompt.prompt(bare, tokenBudget: 1000))
        let task = prompt.components(separatedBy: "</your_task>")[0]
        XCTAssertEqual(task, "<|fim_prefix|><your_task>\nThis document records one message.\n"
                       + "The user_message section is the message exactly as they wrote it, in their own words and voice.\n")
        XCTAssertFalse(prompt.contains("<screen_context>"))
        let full = FillInTheMiddlePrompt.sectionGuide(hasScreen: true, hasPastWriting: true)
        XCTAssertTrue(full.hasPrefix("The screen_context section is the text"))
        XCTAssertTrue(full.contains("\nThe past_writing section is earlier writing"))
        XCTAssertFalse(full.contains("<"))
    }

    /// Each section first gets what it needs up to its floor; the rest goes to the text before the
    /// caret, then the screen, then the text after the caret.
    func testAllocationGivesFloorsThenPriority() {
        XCTAssertEqual(FillInTheMiddlePrompt.allocate(remaining: 1000, screen: 200, prefix: 300, suffix: 40),
                       .init(screen: 200, prefix: 300, suffix: 40))
        XCTAssertEqual(FillInTheMiddlePrompt.allocate(remaining: 1000, screen: 600, prefix: 5000, suffix: 40),
                       .init(screen: 250, prefix: 710, suffix: 40))
        XCTAssertEqual(FillInTheMiddlePrompt.allocate(remaining: 1000, screen: 5000, prefix: 100, suffix: 0),
                       .init(screen: 900, prefix: 100, suffix: 0))
    }

    func testAnOverlongScreenKeepsItsEndAndAnOverlongPrefixKeepsTheCaretSide() {
        let long = FillInTheMiddlePrompt.Sections(
            task: "Task.", screen: (0..<400).map { "row \($0) of the thread" }.joined(separator: "\n"), pastWriting: [],
            prefix: (0..<600).map { "word\($0)" }.joined(separator: " ") + " end", suffix: ""
        )
        let prompt = FillInTheMiddlePrompt.displayText(FillInTheMiddlePrompt.prompt(long, tokenBudget: 1200))
        XCTAssertTrue(prompt.contains("row 399 of the thread\n</screen_context>"))
        XCTAssertFalse(prompt.contains("row 0 of"))
        XCTAssertTrue(prompt.contains("word599 end<|fim_suffix|>"))
        XCTAssertFalse(prompt.contains("<user_message>\nword0 "))
    }
}
