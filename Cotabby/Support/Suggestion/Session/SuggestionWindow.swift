import Foundation

/// File overview:
/// How much of a decoded suggestion the ghost offers (see `SuggestionLength`). The model decodes
/// further than the ghost shows; the window offers the whole acceptance units (a word with the
/// punctuation and spaces that end it, `SuggestionUnits.next(in:)`) that fit within
/// the token limit counted from the caret, always at least one. The limit counts from the caret, so
/// accepting a word makes room for the next ones without changing any word already shown.
///
/// Pure, and `nonisolated` so tests and sessions can call it from anywhere.

/// One decoded token's share of a suggestion: how many characters of the text it covers.
nonisolated struct SuggestionToken: Equatable, Sendable {
    let characterCount: Int
}

nonisolated enum SuggestionWindow {
    /// The part of `text` from character `offset` the ghost offers. `tokens` cover `text` exactly
    /// (see `SuggestionToken.spans`). While `isOpen`, more text may follow, so a unit that reaches
    /// the end of `text` may still be a word in progress and is not offered yet.
    static func visibleText(
        in text: String, from offset: Int, tokens: [SuggestionToken], length: SuggestionLength, isOpen: Bool
    ) -> String {
        let total = text.count
        var shown = ""
        var rest = Substring(text.dropFirst(offset))
        while !rest.isEmpty {
            let unit = SuggestionUnits.next(in: String(rest))
            guard !unit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { break }
            let end = offset + shown.count + unit.count
            // A unit reaching the end of an open buffer may be a word still being decoded; one that
            // already ends in a space or punctuation is whole.
            if isOpen, end >= total, !SuggestionUnits.isComplete(unit, in: String(rest)) { break }
            // The spaces that end a unit are counted with the next word's token (" you"), so the
            // unit's own tokens stop at its last visible character.
            let wordEnd = end - unit.reversed().prefix(while: \.isWhitespace).count
            if !shown.isEmpty, tokenCount(tokens, from: offset, to: wordEnd) > length.tokenLimit { break }
            shown += unit
            rest = rest.dropFirst(unit.count)
        }
        return shown
    }

    /// How many of `tokens` the characters `start..<end` touch.
    static func tokenCount(_ tokens: [SuggestionToken], from start: Int, to end: Int) -> Int {
        var count = 0
        var tokenStart = 0
        for token in tokens {
            let tokenEnd = tokenStart + token.characterCount
            if tokenEnd > start, tokenStart < end { count += 1 }
            if tokenEnd >= end { break }
            tokenStart = tokenEnd
        }
        return count
    }
}

extension SuggestionToken {
    /// Spans that cover `text` exactly, from the model's tokens when `text` can be found in their
    /// concatenation (a normalized or re-spaced completion), else estimated. Leading whitespace
    /// added to `text` joins the first token; text past the tokens gets estimated spans.
    static func spans(for text: String, from tokens: [GenerationTrace.Token]) -> [SuggestionToken] {
        let raw = tokens.map(\.text).joined()
        let trimmed = text.drop(while: \.isWhitespace)
        guard !tokens.isEmpty, !trimmed.isEmpty,
              let match = raw.range(of: text) ?? raw.range(of: trimmed) else {
            return estimated(for: text)
        }
        let start = raw.distance(from: raw.startIndex, to: match.lowerBound)
        let end = start + raw.distance(from: match.lowerBound, to: match.upperBound)
        var spans: [SuggestionToken] = []
        var tokenStart = 0
        for token in tokens {
            let tokenEnd = tokenStart + token.text.count
            let overlap = min(tokenEnd, end) - max(tokenStart, start)
            if overlap > 0 { spans.append(SuggestionToken(characterCount: overlap)) }
            tokenStart = tokenEnd
        }
        let leading = text.count - (end - start)
        if leading > 0, let first = spans.first {
            spans[0] = SuggestionToken(characterCount: first.characterCount + leading)
        }
        return covering(text, spans)
    }

    /// Spans for text without model tokens: about four characters per token, one per character of a
    /// script written without spaces (`SuggestionUnits.isSpaceless`).
    static func estimated(for text: String) -> [SuggestionToken] {
        var spans: [SuggestionToken] = []
        var run = 0
        func flush() {
            while run > 0 {
                let size = min(run, 4)
                spans.append(SuggestionToken(characterCount: size))
                run -= size
            }
        }
        for character in text {
            if SuggestionUnits.isSpaceless(character) {
                flush()
                spans.append(SuggestionToken(characterCount: 1))
            } else {
                run += 1
            }
        }
        flush()
        return spans
    }

    /// `spans` trimmed or extended (with estimates) to cover exactly `text`.
    static func covering(_ text: String, _ spans: [SuggestionToken]) -> [SuggestionToken] {
        var covered: [SuggestionToken] = []
        var count = 0
        for span in spans where count < text.count {
            let size = min(span.characterCount, text.count - count)
            covered.append(SuggestionToken(characterCount: size))
            count += size
        }
        if count < text.count {
            covered += estimated(for: String(text.dropFirst(count)))
        }
        return covered
    }
}
