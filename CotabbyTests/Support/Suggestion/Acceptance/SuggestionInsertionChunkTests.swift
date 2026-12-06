import XCTest
@testable import Cotabby

/// Covers the accept-time text shaping in `SuggestionSessionReconciler`: how an acceptance chunk's
/// leading whitespace is reconciled against the live field, how the opt-in trailing space is added,
/// and how accepted words are counted for metrics.
final class SuggestionInsertionChunkTests: XCTestCase {
    private struct ChunkCase {
        let chunk: String
        let preceding: String
        let expected: String
        let reason: String
    }

    // MARK: - insertionChunk(forAcceptedChunk:precedingText:)

    func test_insertionChunk_dropsLeadingHorizontalWhitespaceWhenFieldAlreadyEndsInIt() {
        let cases = [
            ChunkCase(chunk: " you", preceding: "How are ", expected: "you",
                      reason: "field space plus chunk space must not stack"),
            ChunkCase(chunk: "  you", preceding: "How are ", expected: "you",
                      reason: "the reported 'bunch of spaces' case: the whole leading run collapses"),
            ChunkCase(chunk: " you", preceding: "How are\t", expected: "you",
                      reason: "a tab is horizontal boundary whitespace"),
            ChunkCase(chunk: " you", preceding: "How are\u{00A0}", expected: "you",
                      reason: "Mail publishes a typed space as NBSP, which is still horizontal whitespace"),
            ChunkCase(chunk: " ", preceding: "Hello ", expected: "",
                      reason: "a whitespace-only chunk against a field space types nothing"),
            ChunkCase(chunk: "\nnext", preceding: "first ", expected: "\nnext",
                      reason: "the drop predicate mirrors the guard, so a structural leading newline survives")
        ]
        for testCase in cases {
            XCTAssertEqual(
                SuggestionSessionReconciler.insertionChunk(forAcceptedChunk: testCase.chunk, precedingText: testCase.preceding),
                testCase.expected,
                testCase.reason
            )
        }
    }

    /// Trust-the-model: when the field does not end in horizontal whitespace, the chunk is typed
    /// verbatim. A genuine new word arrives with the model's own leading space; when the model
    /// omits it the words glue, which is exactly what the ghost text showed, so accept stays WYSIWYG.
    func test_insertionChunk_typesChunkVerbatimWhenFieldDoesNotEndInHorizontalWhitespace() {
        let cases = [
            ChunkCase(chunk: " you", preceding: "How are", expected: " you",
                      reason: "the model's leading space is the real word boundary"),
            ChunkCase(chunk: " are", preceding: "How are you", expected: " are",
                      reason: "mid-suggestion inter-word space survives"),
            ChunkCase(chunk: " you", preceding: "", expected: " you",
                      reason: "an empty field has no whitespace to reconcile against"),
            ChunkCase(chunk: "World", preceding: "", expected: "World",
                      reason: "no boundary is synthesized at the start of an empty field"),
            ChunkCase(chunk: " you", preceding: "line\n", expected: " you",
                      reason: "a newline is not horizontal whitespace"),
            ChunkCase(chunk: "World", preceding: "line\n", expected: "World",
                      reason: "no indent space is synthesized after a line break"),
            ChunkCase(chunk: "noon", preceding: "after", expected: "noon",
                      reason: "issue #621: 'after' + 'noon' must glue into 'afternoon'"),
            ChunkCase(chunk: "World", preceding: "Hello", expected: "World",
                      reason: "no boundary is synthesized between letters"),
            ChunkCase(chunk: "abc", preceding: "123", expected: "abc",
                      reason: "no boundary is synthesized across a digit/letter seam"),
            ChunkCase(chunk: "1st", preceding: "Hello", expected: "1st",
                      reason: "no boundary is synthesized across a letter/digit seam"),
            ChunkCase(chunk: ".", preceding: "Hello", expected: ".",
                      reason: "sentence punctuation hugs the prior word"),
            ChunkCase(chunk: "'s", preceding: "John", expected: "'s",
                      reason: "a possessive hugs the prior word"),
            ChunkCase(chunk: ", more", preceding: "first", expected: ", more",
                      reason: "a list continuation hugs the prior word"),
            ChunkCase(chunk: "World", preceding: "Hello (", expected: "World",
                      reason: "opening punctuation in the prefix is hugged, not separated")
        ]
        for testCase in cases {
            XCTAssertEqual(
                SuggestionSessionReconciler.insertionChunk(forAcceptedChunk: testCase.chunk, precedingText: testCase.preceding),
                testCase.expected,
                testCase.reason
            )
        }
    }

}
