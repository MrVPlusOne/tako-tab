import Foundation

/// File overview:
/// The opt-in fill-in-the-middle (FIM) prompt for the Open Source path (Settings > Engine & Model).
/// The prompt is a document with a missing part, which a model trained for infilling restores:
///
///     <fim_prefix><your_task> what this document is and what each section holds </your_task>
///     <screen_context> screen text, nearest the field last </screen_context>
///     <past_writing> the writer's earlier sentences </past_writing>
///     <user_message>
///     text before the caret<fim_suffix>text after the caret
///     </user_message><fim_middle>
///
/// The task describes the document instead of instructing the model, because the model fills a
/// broken document rather than following an instruction. Stable sections come first, so a change
/// re-decodes as little cached prompt as possible, and the message sits on its own lines between its
/// tags. Measured on the user's own fields with Qwen3.5 2B it saved fewer keystrokes than
/// `BaseCompletionPromptRenderer`'s prompt (27% against 34%), which is why it is off by default.
///
/// The model's infill tokens are special tokens, which the engine never parses out of text, so the
/// prompt marks them with Unicode noncharacters (reserved for a program's internal use and removed
/// from every section's text here). `LlamaRuntimeCore` turns them into the loaded model's own token
/// IDs (`FillInTheMiddleTokens`); the caret mark is where it heals the text before the caret, and it
/// never reaches the model. `displayText` shows a prompt with the tokens written out, for the logs.
nonisolated enum FillInTheMiddlePrompt {
    /// Marks in the prompt string, noncharacters U+FDD0 to U+FDD3: no text a user types or a screen
    /// shows reaches the prompt with them (`sanitized`).
    enum Mark: CaseIterable, Sendable {
        case prefix
        case suffix
        case middle
        /// Not a token: the point the runtime heals at, removed before tokenizing.
        case caret

        /// The noncharacter standing for this mark in the prompt string. Built from its scalar value:
        /// Swift accepts no noncharacter in a string literal.
        var character: Character {
            let value: UInt32
            switch self {
            case .prefix: value = 0xFDD0
            case .suffix: value = 0xFDD1
            case .middle: value = 0xFDD2
            case .caret: value = 0xFDD3
            }
            return Character(Unicode.Scalar(value) ?? " ")
        }

        /// The mark `character` stands for, if any.
        init?(character: Character) {
            guard let mark = Self.allCases.first(where: { $0.character == character }) else { return nil }
            self = mark
        }

        /// How logs show the mark: the conventional token names (the model's own spelling may differ).
        var displayName: String {
            switch self {
            case .prefix: return "<|fim_prefix|>"
            case .suffix: return "<|fim_suffix|>"
            case .middle: return "<|fim_middle|>"
            case .caret: return ""
            }
        }
    }

    /// One request's content, before budgeting.
    struct Sections: Equatable, Sendable {
        /// What the document is. Short; never cut. The rendered task adds a line describing each
        /// section the prompt holds (`sectionGuide`).
        var task: String
        /// Screen text, ordered so the text nearest the field comes last; cut from its far start.
        var screen: String
        /// The writer's earlier sentences, each kept whole or left out. Short; never cut.
        var pastWriting: [String]
        /// Text before the caret; cut from its start, keeping the caret side.
        var prefix: String
        /// Text after the caret; cut from its end, keeping the caret side.
        var suffix: String
    }

    /// Token allowances for the three sections that can be long.
    struct Allowance: Equatable, Sendable {
        var screen: Int
        var prefix: Int
        var suffix: Int
    }

    /// Minimum shares of the budget left after the fixed sections. The text before the caret is
    /// what the model continues, and in a long document it is also what grows, so it gets the
    /// largest floor. Screen text helps through words near the field and saturates near 2,000
    /// characters (about 500 tokens), well inside its floor of a ~3,700-token budget, so a long
    /// document cannot crowd it out. Text after the caret is short (192 characters) and only needs
    /// a small floor. The remaining 25% goes to the sections in this same order.
    static let prefixShare = 0.40
    static let screenShare = 0.25
    static let suffixShare = 0.10

    /// The task section's opening: a description of the document, never an instruction.
    static func task(surface: String?, languageInstruction: String?, notes: String?) -> String {
        [
            "This document records one message a person wrote on their computer.",
            surface.map { "Where it was written: \($0)" },
            languageInstruction,
            notes.map { "Notes the writer keeps in mind: \($0)" }
        ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// The task's lines describing the sections that follow it, one per section present, named
    /// without angle brackets. Written as tags ("<screen_context> is the text..."), the names read
    /// to the model as opened tags never closed, and it closed them in the gap after a finished
    /// message ("\n</screen_context>"); a description of a section the prompt lacks (screen text
    /// is often empty) drew it to open that section there instead.
    static func sectionGuide(hasScreen: Bool, hasPastWriting: Bool) -> String {
        [
            hasScreen ? "The screen_context section is the text that was on the screen around the message box "
                + "while they wrote, the lines closest to the box last." : nil,
            hasPastWriting ? "The past_writing section is earlier writing by the same person." : nil,
            "The user_message section is the message exactly as they wrote it, in their own words and voice."
        ].compactMap { $0 }.joined(separator: "\n")
    }

    /// The rendered prompt. `tokenBudget` bounds the whole prompt in estimated tokens.
    static func prompt(
        _ sections: Sections,
        tokenBudget: Int,
        estimate: (String) -> Int = TokenCountEstimator.estimate
    ) -> String {
        let history = pastWritingSection(sections.pastWriting.map(sanitized))
        let screenText = sanitized(sections.screen)
        let prefixText = sanitized(sections.prefix)
        let suffixText = sanitized(sections.suffix)
        // The guide is budgeted as if the screen were present: a screen cut to nothing is rare, and
        // its line is short.
        let taskText = sanitized(sections.task).trimmingCharacters(in: .whitespacesAndNewlines)
        let fixed = estimate(taskText) + estimate(sectionGuide(hasScreen: true, hasPastWriting: !history.isEmpty))
            + estimate(history) + framingTokens
        let allowance = allocate(
            remaining: max(0, tokenBudget - fixed),
            screen: estimate(screenText), prefix: estimate(prefixText), suffix: estimate(suffixText)
        )
        let screen = cut(screenText, toTokens: allowance.screen, keepingEnd: true, estimate: estimate)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = cut(prefixText, toTokens: allowance.prefix, keepingEnd: true, estimate: estimate)
        let suffix = cut(suffixText, toTokens: allowance.suffix, keepingEnd: false, estimate: estimate)

        let guide = sectionGuide(hasScreen: !screen.isEmpty, hasPastWriting: !history.isEmpty)
        var head = [tagged("your_task", [taskText, guide].filter { !$0.isEmpty }.joined(separator: "\n"))]
        if !screen.isEmpty { head.append(tagged("screen_context", screen)) }
        if !history.isEmpty { head.append(history) }
        // The closing tag follows the text after the caret on its own line, mirroring the line
        // break after the opening tag, also when nothing follows the caret.
        return String(Mark.prefix.character) + head.joined(separator: "\n") + "\n<user_message>\n" + prefix
            + String(Mark.caret.character) + String(Mark.suffix.character) + suffix + "\n</user_message>"
            + String(Mark.middle.character)
    }

    /// Whether `prompt` is a fill-in-the-middle prompt.
    static func isFillInTheMiddle(_ prompt: String) -> Bool {
        prompt.contains(Mark.prefix.character)
    }

    /// The prompt as the model reads it, for logs and the completion viewer: each infill mark
    /// written as its token name, the caret mark removed.
    static func displayText(_ prompt: String) -> String {
        guard isFillInTheMiddle(prompt) else { return prompt }
        var text = ""
        for character in prompt {
            if let mark = Mark(character: character) {
                text += mark.displayName
            } else {
                text.append(character)
            }
        }
        return text
    }

    /// One piece of a prompt for tokenization: plain text, or an infill mark.
    enum Piece: Equatable, Sendable {
        case text(String)
        case mark(Mark)
    }

    /// `prompt` split at its marks, in order. Empty text between marks is left out.
    static func pieces(of prompt: String) -> [Piece] {
        var pieces: [Piece] = []
        var text = ""
        for character in prompt {
            if let mark = Mark(character: character) {
                if !text.isEmpty { pieces.append(.text(text)) }
                text = ""
                pieces.append(.mark(mark))
            } else {
                text.append(character)
            }
        }
        if !text.isEmpty { pieces.append(.text(text)) }
        return pieces
    }

    /// `output` cut before the point where it starts repeating the text after the caret: a word
    /// start, after some output, from which the output matches that text's line through at least
    /// its first word and the character after it (4 characters at least). An infill model that
    /// writes past its gap re-creates the suffix there ("FIM mode. Now" for the gap in
    /// "the | mode. Now"); unchanged when it does not.
    static func trimmedBeforeSuffix(_ output: String, trailingText: String) -> String {
        let line = Array(trailingText.drop(while: \.isWhitespace).prefix(while: { !$0.isNewline }))
        let firstWord = line.prefix(while: { !$0.isWhitespace }).count
        let needed = min(line.count, max(4, firstWord + 1))
        guard firstWord >= 2, needed >= 4 else { return output }
        let characters = Array(output)
        for start in characters.indices where start > 0 && characters[start - 1].isWhitespace {
            guard characters[..<start].contains(where: { !$0.isWhitespace }) else { continue }
            let common = zip(characters[start...], line).prefix { $0 == $1 }.count
            if common >= needed {
                return String(String(characters[..<start]).reversed().drop(while: \.isWhitespace).reversed())
            }
        }
        return output
    }

    /// `output` cut before the first line that opens with a closing tag. In this prompt the message
    /// ends with its closing tag on its own line, so a model that sees nothing left to fill after a
    /// finished message rarely stops at once: it writes that closing line itself, often under a
    /// name blended from the prompt's sections ("\n</screen_message>", "\n</screen_context>").
    /// A line opening with "</" and a letter is such a closing line, whatever its name, also while
    /// it is still streaming in ("\n</scr").
    static func trimmedBeforeClosingTag(_ output: String) -> String {
        guard let tag = output.range(of: #"(^|\n)[ \t]*</[A-Za-z_]"#, options: .regularExpression) else { return output }
        return String(output[..<tag.lowerBound])
    }

    /// `text` without any of the marks' characters (the whole noncharacter block U+FDD0 to U+FDEF),
    /// so nothing typed or read from the screen can pose as a mark.
    static func sanitized(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isNoncharacter) else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.filter { !isNoncharacter($0) }))
    }

    /// Splits `remaining` estimated tokens: each section first gets what it needs up to its
    /// minimum share, then what is left goes to the text before the caret, the screen text and the
    /// text after the caret, in that order, up to what each needs.
    static func allocate(remaining: Int, screen: Int, prefix: Int, suffix: Int) -> Allowance {
        let total = Double(max(0, remaining))
        var allowance = Allowance(
            screen: min(screen, Int(total * screenShare)),
            prefix: min(prefix, Int(total * prefixShare)),
            suffix: min(suffix, Int(total * suffixShare))
        )
        var left = max(0, remaining) - allowance.screen - allowance.prefix - allowance.suffix
        let extraPrefix = min(left, prefix - allowance.prefix)
        allowance.prefix += extraPrefix
        left -= extraPrefix
        let extraScreen = min(left, screen - allowance.screen)
        allowance.screen += extraScreen
        left -= extraScreen
        allowance.suffix += min(left, suffix - allowance.suffix)
        return allowance
    }

    /// Tags and separators outside the sections, in estimated tokens.
    private static let framingTokens = 40
    private static let pastWritingMaxCharacters = 760

    private static func isNoncharacter(_ scalar: Unicode.Scalar) -> Bool {
        (0xFDD0...0xFDEF).contains(scalar.value)
    }

    private static func tagged(_ name: String, _ content: String) -> String {
        "<\(name)>\n\(content)\n</\(name)>"
    }

    /// Quoted examples, dropped whole once the section would pass its cap (as the shipped
    /// prompt's history section is), so no example is cut mid-sentence.
    private static func pastWritingSection(_ examples: [String]) -> String {
        var lines: [String] = []
        var count = 0
        for example in examples {
            let trimmed = example.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, count + trimmed.count + 3 <= pastWritingMaxCharacters else { continue }
            lines.append("“\(trimmed)”")
            count += trimmed.count + 3
        }
        return lines.isEmpty ? "" : tagged("past_writing", lines.joined(separator: "\n"))
    }

    /// `text` cut to about `tokens` estimated tokens at the section's own character density, on the
    /// stable grid the shipped prompt uses so a cut holds still while the user types.
    private static func cut(_ text: String, toTokens tokens: Int, keepingEnd: Bool, estimate: (String) -> Int) -> String {
        let needed = estimate(text)
        guard needed > tokens else { return text }
        guard tokens > 0 else { return "" }
        let characters = Int(Double(text.count) * Double(tokens) / Double(needed))
        return keepingEnd
            ? StableTextWindow.suffix(text, keepingAtMost: characters, chunk: BaseCompletionPromptRenderer.screenChunkCharacters)
            : StableTextWindow.prefix(text, keepingAtMost: characters, chunk: BaseCompletionPromptRenderer.screenChunkCharacters)
    }
}
