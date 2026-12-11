import Foundation

/// File overview:
/// The one definition of the pieces a suggestion is shown and taken in. A unit is a word with the
/// punctuation and spaces that end it: what one Tab inserts, what the ghost underlines as the
/// next Tab, what the token-limit window adds whole, and what the completion log judges. Every rule
/// that asks "where does a word end here" asks this file, so they cannot disagree: the Tab
/// (`SuggestionInteractionState`), the window (`SuggestionWindow`), the underline (`NextTabUnit`),
/// a streamed buffer's settled end, the first-word timing, the completion log, which scripts
/// the seam guard and the caret word leave to their own path, and the words typing history counts
/// and matches (`words(inChunk:)`).
///
/// Scripts written without spaces between words (Chinese, Japanese, Thai, ...) split with ICU word
/// segmentation (`String.enumerateSubstrings(.byWords)`); others at whitespace.
///
/// Pure, and `nonisolated` so sessions, tests and the decode thread can call it.
nonisolated enum SuggestionUnits {
    /// Accepts optional leading whitespace, the next word, and everything that ends it: the
    /// punctuation right after the word and the spaces after that (`you? ` then `Yes`, `資料、` then
    /// `内容`). Taking the word usually means wanting the space after it too, so one Tab inserts it,
    /// and the rare wrong space or period is one Delete (Dec 9; until then a unit never ended in
    /// punctuation or whitespace, and both led the next unit instead). A line break is not taken: it
    /// starts the next unit. Punctuation with no word before it in the unit (". I'll" after a word
    /// the user typed) binds to the word after it, since alone it is not worth a keypress.
    /// Punctuation inside a word ("don't", "U.S.A") and opening brackets ("(hello)", "「資料」")
    /// stay with their word.
    ///
    /// This is intentionally a user-facing chunking rule rather than a model-token rule.
    static func next(in remainingText: String) -> String {
        guard !remainingText.isEmpty else {
            return ""
        }

        var index = remainingText.startIndex
        while index < remainingText.endIndex, remainingText[index].isWhitespace {
            index = remainingText.index(after: index)
        }

        let tokenStart = index
        while index < remainingText.endIndex, !remainingText[index].isWhitespace {
            index = remainingText.index(after: index)
        }
        if tokenStart < index {
            index = wordEnd(in: remainingText, token: tokenStart..<index)
        }

        // The spaces that end the unit; a line break starts the next one.
        if tokenStart < index {
            while index < remainingText.endIndex, remainingText[index].isWhitespace, !remainingText[index].isNewline {
                index = remainingText.index(after: index)
            }
        }

        return String(remainingText[..<index])
    }

    /// The shortest prefix of whole Tab units covering a match. Pinyin can explain more than one
    /// segmented word, and a partial English spelling can end in the middle of its first word.
    static func prefix(in text: String, covering minimumCharacters: Int) -> String? {
        guard minimumCharacters > 0, minimumCharacters <= text.count else { return nil }
        var end = text.startIndex
        var count = 0
        while count < minimumCharacters {
            let unit = next(in: String(text[end...]))
            guard !unit.isEmpty else { return nil }
            count += unit.count
            end = text.index(end, offsetBy: unit.count)
        }
        return String(text[..<end])
    }

    /// Where the unit's word ends inside the whitespace-delimited `token`, the punctuation that ends
    /// the word included: the whole token in space-delimited text; the first ICU word in a run
    /// without spaces. A token with no word in it (". I'll", ", and") runs on to the word after it.
    private static func wordEnd(in text: String, token: Range<String.Index>) -> String.Index {
        var end = token.upperBound
        // Space-less scripts (CJK, Japanese, Korean, Thai, ...) put no whitespace between words, so the
        // token is a whole run. Segment it with ICU word breaking and take only the first word with the
        // punctuation that ends it, so one Tab advances by a single word as in space-delimited text.
        if isSpaceless(text[token.lowerBound]),
           let segmented = firstSegmentedWordEnd(in: text, from: token.lowerBound, notPast: token.upperBound) {
            end = endOfTrailingPunctuation(in: text, from: segmented, notPast: token.upperBound)
        } else if text[token.lowerBound].bindsToPrecedingSpacelessWord || text[token.lowerBound].isCJKOpeningBracket {
            // A token can also begin with CJK punctuation: opening brackets, which belong to the word
            // after them, or a comma or full stop the user's own word left behind. Chunk it without
            // taking everything up to the next whitespace.
            end = endOfPunctuationLedChunk(in: text, from: token.lowerBound, notPast: token.upperBound)
        }
        return wordBoundToLeadingPunctuation(in: text, punctuation: token.lowerBound..<end) ?? end
    }

    /// The end of the whitespace-delimited word after a punctuation-only token, or nil when the
    /// token holds a word character, belongs to a space-less script, or nothing word-like follows.
    private static func wordBoundToLeadingPunctuation(
        in text: String,
        punctuation: Range<String.Index>
    ) -> String.Index? {
        let first = text[punctuation.lowerBound]
        guard !text[punctuation].contains(where: \.isAcceptanceWordCharacter),
              !isSpaceless(first), !first.bindsToPrecedingSpacelessWord, !first.isCJKOpeningBracket
        else { return nil }
        var next = punctuation.upperBound
        while next < text.endIndex, text[next].isWhitespace {
            next = text.index(after: next)
        }
        let wordStart = next
        while next < text.endIndex, !text[next].isWhitespace {
            next = text.index(after: next)
        }
        guard wordStart < next, text[wordStart..<next].contains(where: \.isAcceptanceWordCharacter),
              !isSpaceless(text[wordStart])
        else { return nil }
        return next
    }

    /// The end of a chunk that starts with a run of CJK punctuation. Like ", and" in space-delimited
    /// text, the run binds to the word after it ("，当我"): alone it is not worth a keypress.
    private static func endOfPunctuationLedChunk(
        in text: String,
        from start: String.Index,
        notPast limit: String.Index
    ) -> String.Index {
        let punctuationEnd = endOfCJKPunctuationRun(in: text, from: start, notPast: limit, includingOpeners: true)
        guard punctuationEnd < limit, isSpaceless(text[punctuationEnd]),
              let wordEnd = firstSegmentedWordEnd(in: text, from: punctuationEnd, notPast: limit)
        else { return punctuationEnd }
        return endOfTrailingPunctuation(in: text, from: wordEnd, notPast: limit)
    }

    /// The index past the punctuation that ends a space-less word ("、", "。", "」", or a period
    /// typed in Latin), stopping at the next word and at an opening bracket, which belongs to it.
    private static func endOfTrailingPunctuation(
        in text: String, from start: String.Index, notPast limit: String.Index
    ) -> String.Index {
        var cursor = start
        while cursor < limit {
            let character = text[cursor]
            guard character.bindsToPrecedingSpacelessWord
                || (!character.isAcceptanceWordCharacter && !isSpaceless(character)
                    && !character.isCJKOpeningBracket && !"([{\"'\u{201C}\u{2018}".contains(character)) else { break }
            cursor = text.index(after: cursor)
        }
        return cursor
    }

    /// The index just past the first ICU word in `text[from..<limit]`, or nil when segmentation finds
    /// no word there. Only the space-less-script branch of `next(in:)` calls this; the result
    /// is clamped to `limit` so it can never extend past the non-whitespace token the caller already
    /// bounded. `.substringNotRequired` skips materializing the word string we don't need.
    private static func firstSegmentedWordEnd(
        in text: String,
        from start: String.Index,
        notPast limit: String.Index
    ) -> String.Index? {
        var wordEnd: String.Index?
        text.enumerateSubstrings(in: start..<limit, options: [.byWords, .substringNotRequired]) { _, range, _, stop in
            wordEnd = range.upperBound
            stop = true
        }
        guard let wordEnd, wordEnd > start else {
            return nil
        }
        return min(wordEnd, limit)
    }

    /// The index just past the contiguous run of CJK punctuation starting at `start`, clamped to
    /// `limit`. Returns `start` unchanged when the character there is not such punctuation, so the
    /// word-binding call site degrades to "no extension". `includingOpeners` is true only for the
    /// peel path: a trailing extension must stop before an opening bracket (it belongs to the next
    /// word), while a punctuation-led peel takes the whole mixed run.
    private static func endOfCJKPunctuationRun(
        in text: String,
        from start: String.Index,
        notPast limit: String.Index,
        includingOpeners: Bool = false
    ) -> String.Index {
        var cursor = start
        while cursor < limit {
            let character = text[cursor]
            guard character.bindsToPrecedingSpacelessWord
                || (includingOpeners && character.isCJKOpeningBracket) else {
                break
            }
            cursor = text.index(after: cursor)
        }
        return cursor
    }

    /// The units of `text` in order. Joined, they give back `text`; whitespace after the last word
    /// is a unit of its own.
    static func all(in text: String) -> [String] {
        var units: [String] = []
        var rest = Substring(text)
        while !rest.isEmpty {
            let unit = next(in: String(rest))
            guard !unit.isEmpty else {
                units.append(String(rest))
                break
            }
            units.append(unit)
            rest = rest.dropFirst(unit.count)
        }
        return units
    }

    /// Whether `text` holds a whole first unit: something follows it (a space, punctuation, the next
    /// word), so more decoding cannot change it.
    static func hasCompleteFirstUnit(_ text: String) -> Bool {
        let first = next(in: text)
        return !first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && isComplete(first, in: text)
    }

    /// Whether `unit`, the first unit of `text`, is whole: text follows it, or it ends in a space or
    /// punctuation rather than in the middle of a word. The ending itself may still grow (a second
    /// space, "..." after "."), which changes no word.
    static func isComplete(_ unit: String, in text: String) -> Bool {
        unit.count < text.count || unit.last.map { !$0.isAcceptanceWordCharacter } ?? false
    }

    /// `text` without the word still being written at its end when it may still grow (it ends in a
    /// letter, a digit, `_`, or a joining apostrophe or hyphen), keeping at least `minimumCount`
    /// characters. That word is everything after the last whitespace (`state-` is one word in the
    /// making), or in a script without spaces its last unit. A closing quote completes the word it
    /// closes.
    static func settled(_ text: String, keepingAtLeast minimumCount: Int) -> String {
        let keep = min(max(minimumCount, 0), text.count)
        guard keep < text.count, let last = text.last,
              last.isLetter || last.isNumber || last == "_" || CaretWordContext.isConnector(last) else { return text }
        let trailing = text.reversed().prefix { !$0.isWhitespace }
        let token = trailing.contains(where: isSpaceless)
            ? Substring(all(in: text).last ?? "").drop(while: \.isWhitespace)
            : Substring(String(trailing.reversed()))
        if (last == "'" && token.first == "'") || (last == "\u{2019}" && token.first == "\u{2018}") {
            return text
        }
        return String(text.prefix(max(keep, text.count - token.count)))
    }

    /// The words of `chunk`, a run of text without whitespace, for features that count or match
    /// words (typing-history phrases and search). A run of a script without spaces splits at ICU word
    /// boundaries ("我们明天" is "我们", "明天"); every other run stays whole, so a chunk with no such
    /// script comes back unchanged ("regards,", "rc-3465"). Punctuation joins the word before it
    /// ("一下。", "的，"), or the word after it when nothing precedes it ("（测试）"). Joined, the words
    /// give back `chunk`.
    static func words(inChunk chunk: Substring) -> [Substring] {
        guard chunk.contains(where: isSpaceless) else { return [chunk] }
        var pieces: [Substring] = []
        var runStart = chunk.startIndex
        while runStart < chunk.endIndex {
            let spaceless = isSpaceless(chunk[runStart])
            let runEnd = chunk[runStart...].firstIndex { isSpaceless($0) != spaceless } ?? chunk.endIndex
            if spaceless {
                // Each ICU word takes whatever precedes it in the run, so the pieces cover the run
                // even where ICU leaves a character out of every word.
                var pieceStart = runStart
                chunk.enumerateSubstrings(in: runStart..<runEnd, options: [.byWords, .substringNotRequired]) { _, range, _, _ in
                    pieces.append(chunk[pieceStart..<range.upperBound])
                    pieceStart = range.upperBound
                }
                if pieceStart < runEnd { pieces.append(chunk[pieceStart..<runEnd]) }
            } else {
                pieces.append(chunk[runStart..<runEnd])
            }
            runStart = runEnd
        }
        // Attach each piece with no letter or digit (punctuation) to a neighboring word.
        var words: [Substring] = []
        var pendingStart: String.Index?
        for piece in pieces {
            let isWord = piece.contains { $0.isLetter || $0.isNumber }
            if !isWord, let last = words.last {
                words[words.count - 1] = chunk[last.startIndex..<piece.endIndex]
            } else if !isWord {
                pendingStart = pendingStart ?? piece.startIndex
            } else {
                words.append(chunk[(pendingStart ?? piece.startIndex)..<piece.endIndex])
                pendingStart = nil
            }
        }
        if let pendingStart { words.append(chunk[pendingStart...]) }
        return words
    }

    /// Han, Kana, Hangul, Thai, Lao, Khmer and Myanmar: scripts without a space between words, which
    /// split with ICU, count one token per character, and have no spelling the seam guard can judge.
    static func isSpaceless(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        if scalar.properties.isIdeographic { return true }
        switch scalar.value {
        case 0x3040...0x30FF,   // Hiragana + Katakana
             0xFF65...0xFF9F,   // halfwidth Katakana
             0xAC00...0xD7AF,   // Hangul syllables
             0x1100...0x11FF,   // Hangul Jamo
             0x0E00...0x0EFF,   // Thai + Lao
             0x1780...0x17FF,   // Khmer
             0x1000...0x109F:   // Myanmar
            return true
        default:
            return false
        }
    }
}

/// The CJK punctuation primitives the unit rules above bind by, in one place.
nonisolated extension Character {
    /// The CJK sentence terminators: ideographic full stop `。`, fullwidth `！` `？`, and the halfwidth
    /// ideographic stop `｡`. Unlike the ASCII period these are unambiguous (they never mark decimals,
    /// list numbers, or abbreviations), so every consumer treats them as terminal without classifier
    /// disambiguation.
    var isCJKSentenceTerminator: Bool {
        self == "\u{3002}" || self == "\u{FF01}" || self == "\u{FF1F}" || self == "\u{FF61}"
    }

    /// The CJK closing punctuation: corner brackets `」` `』` (and the halfwidth corner `｣`),
    /// fullwidth parenthesis `）`, lenticular bracket `】`, and angle brackets `〉` `》`. Walk-backs
    /// skip a run of these to find the real terminator underneath, and chunk binding attaches them to
    /// the word they close.
    var isCJKClosingPunctuation: Bool {
        self == "\u{300D}" || self == "\u{300F}" || self == "\u{FF09}"
            || self == "\u{3011}" || self == "\u{3009}" || self == "\u{300B}" || self == "\u{FF63}"
    }
}

nonisolated extension Character {
    /// Alphanumerics form the core of a "word"; everything else trailing a word is punctuation that
    /// can be peeled into its own acceptance part when auto-accept is disabled.
    var isAcceptanceWordCharacter: Bool {
        isLetter || isNumber
    }

    /// The CJK opening brackets: corner brackets `「` `『` (and the halfwidth corner `｢`), fullwidth
    /// parenthesis `（`, lenticular bracket `【`, and angle brackets `〈` `《`. These lead the word
    /// they quote, so the trailing-binding rule stops before them while the punctuation-led peel
    /// takes them; without the peel a chunk starting at `「` would skip ICU segmentation and swallow
    /// the rest of a flat quoted run to the next whitespace.
    var isCJKOpeningBracket: Bool {
        self == "\u{300C}" || self == "\u{300E}" || self == "\u{FF08}"
            || self == "\u{3010}" || self == "\u{3008}" || self == "\u{300A}" || self == "\u{FF62}"
    }

    /// Sentence-ending punctuation in ASCII and CJK forms: `.` `!` `?` and `。！？｡`.
    var isSentenceTerminator: Bool {
        self == "." || self == "!" || self == "?" || isCJKSentenceTerminator
    }

    /// The CJK clause commas: the ideographic comma `、` (and its halfwidth form `､`) and the
    /// fullwidth comma `，`. All three codepoints occur only in CJK text; ASCII "," is excluded.
    var isCJKClauseComma: Bool {
        self == "\u{3001}" || self == "\u{FF0C}" || self == "\u{FF64}"
    }

    /// CJK punctuation that binds to the space-less word it follows for acceptance chunking: clause
    /// commas, sentence terminators, and closing brackets/quotes. One Tab then accepts `読み、` as a
    /// unit, and a chunk can never start at a punctuation cliff that would swallow the rest of the
    /// run. Opening brackets are excluded because they belong to the next word, and every contributing
    /// set is CJK-only (ASCII punctuation is never a member), so this can never affect space-delimited
    /// text.
    var bindsToPrecedingSpacelessWord: Bool {
        isCJKClauseComma || isCJKSentenceTerminator || isCJKClosingPunctuation
    }
}
