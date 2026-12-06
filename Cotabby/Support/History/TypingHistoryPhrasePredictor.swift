import Foundation

/// Predicts the rest of a phrase the user has typed many times before, without a model.
///
/// The idea: after "Best regards," the user writes "Senad" nearly every time; after "let me know"
/// they usually write "if you have any questions." A word-level n-gram table built from history
/// answers those instantly and in the user's exact wording, which a general model can only guess.
///
/// It is intentionally strict. A continuation is offered only when the same three words were
/// followed by the same next word at least `minimumCount` times and in at least `minimumShare` of
/// cases, and the chain stops at the first word history is unsure about. Anything less confident
/// falls through to the model, so a shortcut is either clearly right or absent.
///
/// Built off the main actor; `continuation(after:)` runs on the main actor per request and is a
/// handful of dictionary lookups.
nonisolated struct TypingHistoryPhrasePredictor: Sendable {
    struct Limits: Equatable, Sendable {
        var maxWords: Int
        var allowsNewlines: Bool
    }

    private static let contextLength = 3
    private static let minimumCount: Int32 = 3
    private static let minimumShare = 0.6
    /// When the last three words were never seen together, the last two are tried instead. Two
    /// words predict less, so that fallback needs more evidence and a clearer winner.
    private static let backoffMinimumCount: Int32 = 5
    private static let backoffMinimumShare = 0.7
    /// Marks a context word history has never seen, so the three-word lookup misses cleanly.
    private static let unknownToken: Int32 = -1
    /// A one-word shortcut ("Senad" after "Best regards,") needs more evidence than a longer chain,
    /// because a single common word is more likely to be a coincidence.
    private static let minimumSingleWordCount: Int32 = 5
    private static let newlineToken = "\n"

    private struct Context: Hashable, Sendable {
        let first: Int32
        let second: Int32
        let third: Int32
    }

    private struct ShortContext: Hashable, Sendable {
        let first: Int32
        let second: Int32
    }

    /// A word as written: its spelling and whether it followed the word before it with no space
    /// between (Chinese "明天" after "我们", or "Gemma" in "用Gemma跑").
    struct Token: Equatable, Sendable {
        let text: String
        let isJoined: Bool
    }

    /// Lowercased token -> id. Ids index `displayForms` and `isJoined`.
    private let vocabulary: [String: Int32]
    /// The spelling to insert for each token, as the user last wrote it ("Senad", "POC").
    private let displayForms: [String]
    /// Whether the user usually writes each token right after the word before it, with no space.
    /// It is a habit of the word, not part of its identity: a Chinese word opening a message
    /// follows nothing, and must still match the same word inside a sentence.
    private let isJoined: [Bool]
    /// Next-token counts for contexts seen at least `minimumCount` times.
    private let continuations: [Context: [Int32: Int32]]
    /// Two-word fallback, kept only for pairs seen at least `backoffMinimumCount` times.
    private let shortContinuations: [ShortContext: [Int32: Int32]]

    init(records: [TypingHistoryRecord]) {
        var vocabulary: [String: Int32] = [:]
        var displayForms: [String] = []
        var joinedMinusSpaced: [Int32] = []
        var sequences: [[Int32]] = []
        sequences.reserveCapacity(records.count)
        for record in records {
            var ids: [Int32] = []
            // Learn only from what the user typed, so names and phrasing in quoted replies below the
            // caret never become the user's shortcuts.
            var followsWord = false
            for token in Self.tokens(in: record.typedText) {
                let key = token.text.lowercased()
                let id: Int32
                if let known = vocabulary[key] {
                    id = known
                    displayForms[Int(id)] = token.text
                } else {
                    id = Int32(displayForms.count)
                    vocabulary[key] = id
                    displayForms.append(token.text)
                    joinedMinusSpaced.append(0)
                }
                // Only a word after another word on its line says how the user spaces it.
                if followsWord { joinedMinusSpaced[Int(id)] += token.isJoined ? 1 : -1 }
                followsWord = token.text != Self.newlineToken
                ids.append(id)
            }
            sequences.append(ids)
        }

        self.vocabulary = vocabulary
        self.displayForms = displayForms
        isJoined = joinedMinusSpaced.map { $0 > 0 }
        continuations = Self.continuationCounts(
            in: sequences, contextLength: Self.contextLength, minimumCount: Self.minimumCount
        ) { ids, index in
            Context(first: ids[index - 3], second: ids[index - 2], third: ids[index - 1])
        }
        shortContinuations = Self.continuationCounts(
            in: sequences, contextLength: 2, minimumCount: Self.backoffMinimumCount
        ) { ids, index in
            ShortContext(first: ids[index - 2], second: ids[index - 1])
        }
    }

    /// Next-token counts for every context of `contextLength` words seen at least `minimumCount`
    /// times; `context` builds the key for the words just before `index`.
    ///
    /// Two passes keep memory bounded: count every context first, then collect next-token counts
    /// only for contexts frequent enough to ever produce a shortcut.
    private static func continuationCounts<Key: Hashable>(
        in sequences: [[Int32]],
        contextLength: Int,
        minimumCount: Int32,
        context: ([Int32], Int) -> Key
    ) -> [Key: [Int32: Int32]] {
        var contextCounts: [Key: Int32] = [:]
        for ids in sequences where ids.count > contextLength {
            for index in contextLength..<ids.count {
                contextCounts[context(ids, index), default: 0] += 1
            }
        }
        var continuations: [Key: [Int32: Int32]] = [:]
        for ids in sequences where ids.count > contextLength {
            for index in contextLength..<ids.count {
                let key = context(ids, index)
                guard let count = contextCounts[key], count >= minimumCount else { continue }
                continuations[key, default: [:]][ids[index], default: 0] += 1
            }
        }
        return continuations
    }

    /// The exact text to insert after `precedingText`, or nil when history is not confident.
    ///
    /// When the caret is inside a word ("Best reg"), the typed letters filter the first word and
    /// only its untyped remainder is returned ("ards, Senad"). Otherwise the result starts with
    /// the separating space, or with none where the user writes words together (Chinese). After
    /// Chinese the caret is never known to end a word ("明" may become "明天"), so its last word
    /// is always treated as one being typed; a finished word then matches itself whole.
    func continuation(after precedingText: String, limits: Limits) -> String? {
        let endsAtBoundary = precedingText.last.map { $0.isWhitespace } ?? true
        var tokens = Self.tokens(in: String(precedingText.suffix(400)))
        let partial = endsAtBoundary ? nil : tokens.popLast()?.text
        guard tokens.count >= 2, var ids = contextIDs(for: tokens) else { return nil }

        var output = ""
        var words = 0
        var weakestCount = Int32.max
        var isFirstStep = true
        while words < limits.maxWords {
            let prefixFilter = isFirstStep ? partial?.lowercased() : nil
            guard let (nextID, count) = confidentNextToken(after: ids, prefix: prefixFilter) else { break }
            let token = displayForms[Int(nextID)]
            let joinsPrevious = isJoined[Int(nextID)]

            if token == Self.newlineToken {
                guard limits.allowsNewlines, !isFirstStep || partial == nil else { break }
                output += "\n"
            } else if isFirstStep, let partial {
                output += String(token.dropFirst(partial.count))
                words += 1
            } else {
                // A space separates words, except right after a line break, at the very start
                // when the field already ends in whitespace the user typed, or before a word the
                // user writes joined to the one before it.
                let separator = joinsPrevious || output.hasSuffix("\n") || (output.isEmpty && endsAtBoundary) ? "" : " "
                output += separator + token
                words += 1
            }
            weakestCount = min(weakestCount, count)
            ids.append(nextID)
            isFirstStep = false
            if token.last?.isPhraseSentenceTerminator == true { break }
        }

        let visible = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !visible.isEmpty else { return nil }
        if words < 2, weakestCount < Self.minimumSingleWordCount { return nil }
        return output.hasSuffix("\n") ? String(output.dropLast()) : output
    }

    /// The ids of the three words before the caret, or nil when history cannot answer.
    ///
    /// The two words nearest the caret must be known; the third may be new (it only selects the
    /// three-word table), in which case the two-word fallback answers.
    private func contextIDs(for tokens: [Token]) -> [Int32]? {
        var ids: [Int32] = tokens.count >= Self.contextLength ? [] : [Self.unknownToken]
        for (offset, token) in tokens.suffix(Self.contextLength).enumerated() {
            let isNearCaret = offset >= min(tokens.count, Self.contextLength) - 2
            if let id = vocabulary[token.text.lowercased()] {
                ids.append(id)
            } else if isNearCaret {
                return nil
            } else {
                ids.append(Self.unknownToken)
            }
        }
        return ids
    }

    /// The next token history is confident about (its id and count): from the three-word table
    /// when it knows the context, otherwise from the stricter two-word fallback.
    private func confidentNextToken(after ids: [Int32], prefix: String?) -> (Int32, Int32)? {
        let context = Context(first: ids[ids.count - 3], second: ids[ids.count - 2], third: ids[ids.count - 1])
        if let candidates = continuations[context] {
            return Self.confidentCandidate(
                in: candidates, displayForms: displayForms, prefix: prefix,
                minimumCount: Self.minimumCount, minimumShare: Self.minimumShare
            )
        }
        let shortContext = ShortContext(first: ids[ids.count - 2], second: ids[ids.count - 1])
        guard let candidates = shortContinuations[shortContext] else { return nil }
        return Self.confidentCandidate(
            in: candidates, displayForms: displayForms, prefix: prefix,
            minimumCount: Self.backoffMinimumCount, minimumShare: Self.backoffMinimumShare
        )
    }

    private static func confidentCandidate(
        in candidates: [Int32: Int32],
        displayForms: [String],
        prefix: String?,
        minimumCount: Int32,
        minimumShare: Double
    ) -> (Int32, Int32)? {
        let eligible = prefix.map { prefix in
            candidates.filter { id, _ in
                let form = displayForms[Int(id)].lowercased()
                return form != newlineToken && form.hasPrefix(prefix)
            }
        } ?? candidates
        let total = eligible.values.reduce(0, +)
        guard let best = eligible.max(by: { $0.value < $1.value }), total > 0,
              best.value >= minimumCount, Double(best.value) / Double(total) >= minimumShare
        else { return nil }
        return (best.key, best.value)
    }

    /// Splits on spaces and tabs, keeping punctuation attached ("regards,") and turning each line
    /// break into its own token so sign-offs that span lines can be learned. Chinese and other
    /// scripts without spaces split further into their words (`SuggestionUnits.words(inChunk:)`),
    /// each after the first marked as joined to the word before it.
    static func tokens(in text: String) -> [Token] {
        var tokens: [Token] = []
        var current = ""
        func flush() {
            guard !current.isEmpty else { return }
            for (index, word) in SuggestionUnits.words(inChunk: Substring(current)).enumerated() {
                tokens.append(Token(text: String(word), isJoined: index > 0))
            }
            current = ""
        }
        for character in text {
            if character.isNewline {
                flush()
                if tokens.last?.text != newlineToken { tokens.append(Token(text: newlineToken, isJoined: false)) }
            } else if character.isWhitespace {
                flush()
            } else {
                current.append(character)
            }
        }
        flush()
        return tokens
    }
}
