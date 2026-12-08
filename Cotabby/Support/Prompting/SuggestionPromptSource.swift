import Foundation

/// File overview:
/// Everything a suggestion's prompt is rendered from, after the request factory has applied the
/// settings and the engine's limits. The factory renders the live prompt from it, and the completion
/// log keeps it with each record so a replay can render the same prompt again for another model:
/// the base prompt for a model without infill tokens, the fill-in-the-middle prompt for one with
/// them.
///
/// The rendered prompt is text plus marks, never token IDs: whichever model runs it tokenizes it
/// with its own vocabulary and turns the marks into its own infill tokens (`LlamaRuntimeCore`). So
/// one source renders the same prompt for every model that can read its format; only the format
/// can differ.
nonisolated struct SuggestionPromptSource: Codable, Equatable, Sendable {
    /// The text before the caret, already cut to the prompt's window.
    var prefixText: String
    /// The text after the caret, already cut to its allowance; empty when the engine sends none.
    var trailingText: String
    var userName: String?
    /// The user's notes (Extended Context), trimmed; nil when unset.
    var notes: String?
    var languageInstruction: String?
    /// The bounded screen excerpt; nil when there is none.
    var screenText: String?
    var surface: SurfaceContext?
    /// Passages of the user's own past writing; empty for the endpoint engine.
    var pastWriting: [String]
    /// Estimated tokens the whole prompt may take.
    var tokenBudget: Int
    /// The base prompt's character budget for its preface sections and screen text.
    var contextBudget: Int
    var maxScreenCharacters: Int
    var screenPriority: Int
    /// Whether the live prompt used the fill-in-the-middle format.
    var fillInTheMiddle: Bool

    /// The prompt in the format the live request used.
    var prompt: String { prompt(fillInTheMiddle: fillInTheMiddle) }

    /// The prompt in the given format: `FillInTheMiddlePrompt` or `BaseCompletionPromptRenderer`.
    func prompt(fillInTheMiddle: Bool) -> String {
        if fillInTheMiddle {
            return FillInTheMiddlePrompt.prompt(
                .init(
                    task: FillInTheMiddlePrompt.task(
                        surface: surface.map { SurfaceContextComposer.prefaceLines(for: $0).joined(separator: " ") },
                        languageInstruction: languageInstruction, notes: notes, hasPastWriting: !pastWriting.isEmpty
                    ),
                    screen: screenText ?? "", pastWriting: pastWriting, prefix: prefixText, suffix: trailingText
                ),
                tokenBudget: tokenBudget
            )
        }
        return BaseCompletionPromptRenderer.prompt(
            prefixText: prefixText,
            userName: userName,
            trailingText: trailingText,
            maxSuffixCharacters: trailingText.count,
            extendedContext: notes,
            languageInstruction: languageInstruction,
            visualContextSummary: screenText,
            surfaceContext: surface,
            historyExamples: pastWriting,
            contextBudget: contextBudget,
            maxScreenCharacters: maxScreenCharacters,
            screenPriority: screenPriority,
            tokenBudget: tokenBudget
        )
    }
}
