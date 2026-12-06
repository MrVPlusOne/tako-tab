import Foundation

/// File overview:
/// The one definition of the pieces a suggestion is shown and taken in. A unit is a word with the
/// spaces and punctuation that lead it: what one Tab inserts, what the ghost underlines as the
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
    /// Accepts optional leading whitespace plus the next visible token.
    ///
    /// A chunk never ends with punctuation (Jiayi's rule, every length mode): punctuation after a
    /// word starts the next chunk instead, bound to the word that follows it (`you` then `? Yes`,
    /// `資料` then `、内容`), so a Tab never takes a period or comma the writer did not choose; it
    /// comes only together with the next word. Punctuation with no word after it is the last chunk
    /// on its own. Punctuation inside a word (the apostrophe in "don't", the interior dots in
    /// "U.S.A") stays with the word, and so do closing brackets and quotes right after it
    /// ("(hello)", "「資料」"), which end nothing.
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

        // Space-less scripts (CJK, Japanese, Korean, Thai, ...) put no whitespace between words, so the
        // whitespace scan above swallows an entire run as a single "word". When the token begins with
        // such a script, segment it with ICU word breaking and accept only the first word, so one Tab
        // advances by a single word the way it does in space-delimited text. Space-delimited scripts
        // never enter this branch, so Latin / Cyrillic / Arabic acceptance stays byte-for-byte unchanged.
        if tokenStart < index,
           isSpaceless(remainingText[tokenStart]),
           let wordEnd = firstSegmentedWordEnd(in: remainingText, from: tokenStart, notPast: index) {
            index = endOfClosingRun(in: remainingText, from: wordEnd, notPast: index)
        } else if tokenStart < index,
                  remainingText[tokenStart].bindsToPrecedingSpacelessWord
                  || remainingText[tokenStart].isCJKOpeningBracket {
            // A token can also begin with CJK punctuation: the comma or full stop after the previous
            // chunk's word, and opening brackets always, because an opener belongs to the *next*
            // word. Chunk it without falling through to the whitespace scan, which would swallow
            // everything up to the next whitespace.
            index = endOfPunctuationLedChunk(in: remainingText, from: tokenStart, notPast: index)
        }

        // A token with no word in it (". I'll", ", and") binds to the word that follows: on its own
        // it is not worth a keypress, and it must not end the previous chunk.
        if tokenStart < index,
           let bound = wordBoundToLeadingPunctuation(in: remainingText, punctuation: tokenStart..<index) {
            index = bound
        }

        // Punctuation after the chunk's last word waits for the next chunk (`you?` accepts as `you`),
        // unless it is only closing brackets or quotes. A punctuation-only token survives whole
        // because `wordEndTrimmingTrailingPunctuation` returns nil when there is no word character
        // to trim back to, so the chunk is never empty.
        if let wordEnd = wordEndTrimmingTrailingPunctuation(in: remainingText, from: tokenStart, to: index),
           !remainingText[wordEnd..<index].allSatisfy(\.isPhraseClosingPunctuation) {
            index = wordEnd
        }

        return String(remainingText[..<index])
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
        return endOfClosingRun(in: text, from: wordEnd, notPast: limit)
    }

    /// The index past the closing brackets and quotes right at `start` ("」" after "資料"), which
    /// stay with the word they close.
    private static func endOfClosingRun(in text: String, from start: String.Index, notPast limit: String.Index) -> String.Index {
        var cursor = start
        while cursor < limit, text[cursor].isPhraseClosingPunctuation {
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

    /// Accepts a full phrase up to the next phrase boundary or the end of the buffered suggestion
    /// tail. Boundaries are sentence terminators (`.`, `!`, `?`, their CJK forms `。！？｡`, `\n`)
    /// and the CJK clause commas (`、，`), so Japanese/Chinese phrase accepts advance clause by
    /// clause instead of swallowing a whole space-less sentence in one Tab. Composes over
    /// `next(in:)` so word-boundary, internal-punctuation, and leading-whitespace policy
    /// stay identical across the seams of a multi-word accept.
    ///
    /// Newlines need an extra rule: `next(in:)` returns leading whitespace as part of
    /// the next chunk, so a tail like `Hello\nworld` would surface `\n` as the leading character
    /// of the second chunk rather than the trailing character of the first. The in-chunk newline
    /// scan below catches that — without it, phrase mode would silently cross paragraph breaks.
    ///
    /// Sentence-terminating `.!?` are detected via the tail's end after walking
    /// past any closing-punctuation run. This catches both the plain case (`done.`) and the
    /// quoted-prose case (`"done." Next` → stop after the closing quote). Without the walk-back,
    /// the chunk's last character would be `"` rather than `.` and phrase mode would over-accept
    /// the next sentence. Token-interior punctuation like the dots in `U.S.A` does NOT trigger
    /// an early break because the chunk's tail (after walking) is `A`, not `.`. Periods are further
    /// disambiguated by `SentenceBoundaryClassifier`, so decimals ("1.2"), list numbers ("1."),
    /// single-letter initials, and common abbreviations ("e.g.", "U.S.") do not end a phrase. Truly
    /// ambiguous cases (a real sentence ending in an abbreviation) lean toward continuing, which is
    /// the safe default for phrase acceptance.
    ///
    /// Like a word chunk, a phrase never ends with punctuation: the punctuation that ends it leads
    /// the next phrase. Chunks carry punctuation at their start (`you` then `? Yes`), so the walker
    /// stops before a chunk whose leading punctuation would end the phrase.
    static func nextPhrase(in remainingText: String) -> String {
        guard !remainingText.isEmpty else {
            return ""
        }

        var accumulated = ""
        var working = remainingText

        while !working.isEmpty {
            let chunk = next(in: working)
            guard !chunk.isEmpty else {
                break
            }

            let leadingPunctuation = chunk.drop(while: \.isWhitespace)
                .prefix(while: { !$0.isAcceptanceWordCharacter && !$0.isWhitespace })
            if !accumulated.isEmpty, !leadingPunctuation.isEmpty,
               endsAtPhraseBoundary(accumulated + leadingPunctuation) {
                return accumulated
            }

            if let newlineIndex = chunk.firstIndex(of: "\n") {
                accumulated += chunk[...newlineIndex]
                return accumulated
            }

            accumulated += chunk
            working = String(working.dropFirst(chunk.count))

            if endsAtPhraseBoundary(accumulated) {
                return accumulated
            }
        }

        return accumulated
    }

    /// Tail-end check for phrase boundaries that survives closing quotes and brackets, so
    /// `"done."`, `(yes!)`, and `終わり。」` are recognized as phrase ends even though their final
    /// character is a closer rather than the terminator itself. Walks back past any run of closing
    /// punctuation, then checks whether the character immediately before that run ends a sentence or
    /// a CJK clause.
    private static func endsAtPhraseBoundary(_ text: String) -> Bool {
        var index = text.endIndex
        while index > text.startIndex {
            let prev = text.index(before: index)
            if text[prev].isPhraseClosingPunctuation {
                index = prev
            } else {
                break
            }
        }
        guard index > text.startIndex else {
            return false
        }
        let prev = text.index(before: index)
        // The ideographic / fullwidth comma marks a clause boundary in CJK prose. Space-less scripts
        // have no whitespace rhythm, so without this stop a Japanese phrase accept swallows an entire
        // sentence in one Tab; with it, Tab advances clause by clause. ASCII "," is deliberately NOT
        // a boundary, so English phrase cadence is unchanged.
        if text[prev].isPhraseClauseBoundary {
            return true
        }
        guard text[prev].isPhraseSentenceTerminator else {
            return false
        }
        // `!`/`?` and the CJK terminators always end a sentence. An ASCII period is ambiguous:
        // decimals, list/ordinal numbers, single-letter initials, and common abbreviations are not
        // sentence ends, so consult the classifier rather than treating every "." as terminal. The
        // ideographic `。` has no such ambiguity (it never marks decimals or abbreviations).
        if text[prev] == "." {
            return SentenceBoundaryClassifier.isTerminalPeriod(in: text, at: prev)
        }
        return true
    }

    /// Returns the index just past a word token's final alphanumeric character when that token has
    /// trailing punctuation worth splitting off. Returns `nil` — meaning "accept the whole token" —
    /// for punctuation-only tokens and for words that already end in an alphanumeric character.
    private static func wordEndTrimmingTrailingPunctuation(
        in text: String,
        from tokenStart: String.Index,
        to tokenEnd: String.Index
    ) -> String.Index? {
        var lastWordCharacterEnd: String.Index?
        var cursor = tokenStart
        while cursor < tokenEnd {
            if text[cursor].isAcceptanceWordCharacter {
                lastWordCharacterEnd = text.index(after: cursor)
            }
            cursor = text.index(after: cursor)
        }

        guard let wordEnd = lastWordCharacterEnd, wordEnd < tokenEnd else {
            return nil
        }

        return wordEnd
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
        return !first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && first.count < text.count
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
    /// script comes back unchanged ("regards,", "q-3465"). Punctuation joins the word before it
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

/// The CJK punctuation primitives, the single source of truth shared by the unit rules above and
/// `SentenceBoundaryClassifier`'s sentence-end detection. Adding a codepoint here updates phrase
/// boundaries, unit binding, and the generation stop in one edit.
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

    /// Sentence-ending punctuation for phrase mode, in both ASCII and CJK forms: `.` `!` `?` plus the
    /// ideographic full stop `。`, fullwidth `！` `？`, and the halfwidth ideographic stop `｡`. `\n` is
    /// handled separately because it can appear inside a leading-whitespace prefix of a composed chunk
    /// rather than at the chunk's tail end.
    var isPhraseSentenceTerminator: Bool {
        self == "." || self == "!" || self == "?" || isCJKSentenceTerminator
    }

    /// Clause-boundary punctuation for phrase mode: the ideographic comma `、` (and its halfwidth
    /// form `､`) and the fullwidth comma `，`. CJK prose marks its natural pause points with these
    /// rather than whitespace, so phrase acceptance treats them as boundaries to advance clause by
    /// clause instead of swallowing a whole sentence per Tab. All three codepoints occur only in CJK
    /// text, and ASCII "," is deliberately excluded, so space-delimited scripts never stop at a comma.
    var isPhraseClauseBoundary: Bool {
        self == "\u{3001}" || self == "\u{FF0C}" || self == "\u{FF64}"
    }

    /// Closing punctuation that may follow a sentence terminator in prose: straight + curly
    /// quotes, parentheses, square brackets, and braces, plus the CJK closers (corner brackets,
    /// fullwidth parenthesis, lenticular and angle brackets). The phrase scanner walks back past a
    /// run of these to find the real sentence terminator underneath, so `"done."` and `終わり。」`
    /// stop as complete sentences even though their final character is the closer.
    var isPhraseClosingPunctuation: Bool {
        self == "\"" || self == "'" || self == ")" || self == "]" || self == "}"
            || self == "\u{201D}" || self == "\u{2019}" || isCJKClosingPunctuation
    }

    /// CJK punctuation that binds to the space-less word it follows for acceptance chunking: clause
    /// commas, sentence terminators, and closing brackets/quotes. One Tab then accepts `読み、` as a
    /// unit, and a chunk can never start at a punctuation cliff that would swallow the rest of the
    /// run. Opening brackets are excluded because they belong to the next word, and every contributing
    /// set is CJK-only (ASCII punctuation is never a member), so this can never affect space-delimited
    /// text.
    var bindsToPrecedingSpacelessWord: Bool {
        isPhraseClauseBoundary || isCJKSentenceTerminator || isCJKClosingPunctuation
    }
}
