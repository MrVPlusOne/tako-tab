import XCTest
@testable import Cotabby

/// Which prompt a replay runs on the chosen model: never the recorded tokens, always the record's
/// prompt rendered in a format that model reads.
@MainActor
final class CompletionReplayerTests: XCTestCase {
    private func record(fillInTheMiddle: Bool, keepsSource: Bool = true) -> CompletionRecord {
        let request = SuggestionRequestFactory.buildRequest(
            context: CotabbyTestFixtures.focusedInputContext(precedingText: "Sure, I'll send the ", trailingText: " today."),
            settings: CotabbyTestFixtures.settingsSnapshot(), configuration: .standard,
            visualContextSummary: "Sam: send the budget?", usesFillInTheMiddle: fillInTheMiddle
        ).request
        return CompletionRecord(
            id: "r", dedupeKey: "k", createdAt: Date(), lastSeenAt: Date(),
            applicationName: "Mail", bundleIdentifier: "com.apple.mail", windowTitle: nil, prompt: request.prompt,
            promptSource: keepsSource ? request.promptSource : nil,
            inputs: .init(typedText: request.prefixText, textAfterCaret: " today."),
            settings: .init(model: nil, temperature: 0.1, topK: 20, topP: 0.7, minP: 0.08, repetitionPenalty: 1, maxTokens: 10),
            output: .init(raw: "", shown: nil, hiddenReason: nil, latencyMilliseconds: 10, trace: nil)
        )
    }

    /// An infill record replays as an infill on a model with infill tokens and as the normal prompt,
    /// rebuilt from the same inputs, on one without them.
    func testAnInfillRecordUsesTheFormatTheModelReads() throws {
        let infill = record(fillInTheMiddle: true)
        let normal = record(fillInTheMiddle: false)
        XCTAssertEqual(try CompletionReplayer.prompt(for: infill, editedPrompt: nil, fillInTheMiddleAvailable: true), infill.prompt)
        XCTAssertEqual(try CompletionReplayer.prompt(for: infill, editedPrompt: nil, fillInTheMiddleAvailable: false), normal.prompt)
        // A normal record stays normal on a model with infill tokens.
        XCTAssertEqual(try CompletionReplayer.prompt(for: normal, editedPrompt: nil, fillInTheMiddleAvailable: true), normal.prompt)
    }

    func testAnEditedPromptRunsAsWritten() throws {
        XCTAssertEqual(try CompletionReplayer.prompt(for: record(fillInTheMiddle: true), editedPrompt: "x", fillInTheMiddleAvailable: false), "x")
    }

    /// A record from before prompt sources were kept replays its prompt as is, which cannot be
    /// rebuilt for a model without infill tokens.
    func testAnOldInfillRecordNeedsAModelWithInfillTokens() throws {
        let old = record(fillInTheMiddle: true, keepsSource: false)
        XCTAssertEqual(try CompletionReplayer.prompt(for: old, editedPrompt: nil, fillInTheMiddleAvailable: true), old.prompt)
        XCTAssertThrowsError(try CompletionReplayer.prompt(for: old, editedPrompt: nil, fillInTheMiddleAvailable: false))
        let oldNormal = record(fillInTheMiddle: false, keepsSource: false)
        XCTAssertEqual(try CompletionReplayer.prompt(for: oldNormal, editedPrompt: nil, fillInTheMiddleAvailable: false), oldNormal.prompt)
    }
}
