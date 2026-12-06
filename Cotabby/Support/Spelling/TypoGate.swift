import Foundation

/// File overview:
/// Pure decision rule for the typo pause that runs before each prediction: hide the continuation
/// while the word just committed looks misspelled, so completions never pile onto a broken word.
/// Extracted from `SuggestionCoordinator` so the rule is unit-testable without `NSSpellChecker` or a
/// live AX snapshot: the coordinator passes the spell check in as a closure, and tests pass a stub.
enum TypoGate {
    /// Whether the trailing word of `precedingText` should pause suggestions.
    ///
    /// `isTypo` is injected so this stays pure: in production it wraps `CurrentWordSpellChecker`.
    /// Only a word committed by a delimiter is judged (see `CaretWordContext.committedWord`): a
    /// partial word must reach the completion engine unchanged, and a still-growing word is never
    /// flagged.
    static func suppresses(
        precedingText: String,
        suppressCompletionsOnTypo: Bool,
        isTypo: (String) -> Bool
    ) -> Bool {
        guard suppressCompletionsOnTypo,
              let current = CaretWordContext.committedWord(in: precedingText) else { return false }
        return isTypo(current.word)
    }
}
