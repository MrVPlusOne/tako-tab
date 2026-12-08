import XCTest
@testable import Cotabby

/// How many cached prompt tokens a request keeps. On checkpoint-restored models the last few
/// tokens are read again, so the resume point stays a few tokens before the prompt's end and
/// typing inside a word (which re-splits the last token) can still restore it.
final class LlamaPromptReuseTests: XCTestCase {
    func test_withoutCheckpointsEverythingSharedIsKept() {
        XCTAssertEqual(LlamaRuntimeCore.reusableTokenCount(commonTokenPrefix: 100, newPromptTokenCount: 101, checkpoint: nil), 100)
        // At least one token is always read, so the read ends with fresh logits.
        XCTAssertEqual(LlamaRuntimeCore.reusableTokenCount(commonTokenPrefix: 101, newPromptTokenCount: 101, checkpoint: nil), 100)
        XCTAssertEqual(LlamaRuntimeCore.reusableTokenCount(commonTokenPrefix: 5, newPromptTokenCount: 1, checkpoint: nil), 0)
    }

    func test_theLastFewTokensAreReadAgainWhenTheCheckpointAllows() {
        // The previous read saved its resume point at 96, four tokens before its end at 100.
        XCTAssertEqual(LlamaRuntimeCore.reusableTokenCount(commonTokenPrefix: 99, newPromptTokenCount: 101, checkpoint: 96), 97)
        // An edit before the four-token tail is kept as it is.
        XCTAssertEqual(LlamaRuntimeCore.reusableTokenCount(commonTokenPrefix: 97, newPromptTokenCount: 105, checkpoint: 96), 97)
    }

    func test_fallsBackWhenTheTailIsOutsideTheCheckpointsReach() {
        // Before the checkpoint: nothing to restore from, keep the plain prefix.
        XCTAssertEqual(LlamaRuntimeCore.reusableTokenCount(commonTokenPrefix: 100, newPromptTokenCount: 101, checkpoint: 99), 100)
        // More than eight tokens past the checkpoint: only the exact cached end can be kept.
        XCTAssertEqual(LlamaRuntimeCore.reusableTokenCount(commonTokenPrefix: 100, newPromptTokenCount: 120, checkpoint: 80), 100)
    }

    /// An infill ends at the first line break after some text; a leading one is not an end.
    func test_anInfillEndsAtTheFirstLineBreakAfterText() {
        XCTAssertEqual(LlamaRuntimeCore.textBeforeLineEnd(" FIM\n</user"), " FIM")
        XCTAssertNil(LlamaRuntimeCore.textBeforeLineEnd("\n FIM"))
        XCTAssertEqual(LlamaRuntimeCore.textBeforeLineEnd("\n FIM\nmore"), "\n FIM")
        XCTAssertNil(LlamaRuntimeCore.textBeforeLineEnd(" FIM mode"))
    }
}
