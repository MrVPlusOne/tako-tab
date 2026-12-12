import Foundation

/// File overview:
/// The search behind a pinyin suggestion: for each reading of the typed keys (Chinese and English),
/// the likeliest token path whose text meets `PinyinReadingConstraint`, and which reading wins.
///
/// Each path's full-distribution log probability is an upper bound on every continuation.
/// Expand the most probable path first and share a beam only among paths at the same
/// constraint position. Two different unfinished UTF-8 prefixes admit different characters:
/// pruning them against each other before the model sees the next byte can discard the
/// most likely word. A split character must still clear the same joint probability floor.
///
/// The scorer is injected so the same search can run against llama.cpp or scripted logits.
nonisolated enum PinyinReadingSearch {
    /// One next-token candidate: its id, bytes and log-probability.
    struct ScoredToken: Equatable, Sendable {
        let token: Int32
        let bytes: [UInt8]
        let logprob: Float
    }

    /// The best path of one reading.
    struct Result: Equatable, Sendable {
        let reading: PinyinReadingConstraint.Reading
        let logprob: Float
        let tokens: [Int32]
        /// The text that explains the keys (the converted characters, or the letters).
        let matched: String
    }

    /// Compare against the original model distribution. Re-normalizing after masking would
    /// give a forced but implausible character an artificially high probability.
    struct Limits: Sendable {
        var beamWidth = 4
        var minimumLogprob: Float = log(0.00001)
        // A Latin word inside Chinese text can have a lower prior. It remains required to
        // reproduce the literal keys; it cannot assemble an arbitrary low-probability Han word.
        var englishMinimumLogprob: Float = log(0.0000001)

        func floor(for reading: PinyinReadingConstraint.Reading) -> Float {
            reading == .chinese ? minimumLogprob : englishMinimumLogprob
        }
    }

    struct Pieces {
        let ids: [Int32]
        let ends: [Int32]
        let bytes: [UInt8]
    }

    /// Per-request transition cache. Native lookup uses its per-model sorted byte index and
    /// returns complete pieces together, without one Swift/C++ call per vocabulary entry.
    nonisolated final class Masks {
        private var byPosition: [PinyinReadingConstraint.Position: [Int32]] = [:]
        private var prefixCache: [PinyinReadingConstraint.Position: [[UInt8]]] = [:]

        func mask(for state: PinyinReadingConstraint, lookup: ([[UInt8]]) -> Pieces) -> [Int32] {
            if let known = byPosition[state.position] { return known }
            let pieces = lookup(prefixes(for: state))
            var ids: [Int32] = []
            var start = 0
            for (id, end) in zip(pieces.ids, pieces.ends) {
                let bytes = Array(pieces.bytes[start..<Int(end)])
                start = Int(end)
                guard let next = state.feeding(bytes) else { continue }
                if !next.hasPartialCharacter || !prefixes(for: next).isEmpty { ids.append(id) }
            }
            byPosition[state.position] = ids
            return ids
        }

        private func prefixes(for state: PinyinReadingConstraint) -> [[UInt8]] {
            let position = state.position
            if let cached = prefixCache[position] { return cached }
            let bytes = state.nextPrefixes()
            prefixCache[position] = bytes
            return bytes
        }
    }

    typealias Scorer = (_ path: [Int32], _ constraint: PinyinReadingConstraint) throws -> [ScoredToken]

    /// The likelier reading of `keys` after the prompt (whose healed bytes `literal` the output must
    /// first regenerate), or nil when no reading is consistent with the keys. English is not tried
    /// when the keys hold `;` (a Shuangpin final key, never an English letter).
    static func best(
        keys: String, scheme: PinyinScheme, literal: [UInt8], limits: Limits = Limits(),
        readings: PinyinReadings = .shared, scorer: Scorer
    ) rethrows -> Result? {
        struct Path {
            let logprob: Float
            let tokens: [Int32]
            let constraint: PinyinReadingConstraint
            let partialFloor: Float?
        }
        let matcher = PinyinKeyMatcher(keys: keys, scheme: scheme, readings: readings)
        let readingsToTry: [PinyinReadingConstraint.Reading] = keys.contains(";") ? [.chinese] : [.english, .chinese]
        var frontier = readingsToTry.map { reading in
            Path(logprob: 0, tokens: [], constraint: .init(reading: reading, matcher: matcher, literal: literal), partialFloor: nil)
        }
        var expanded: [PinyinReadingConstraint.Position: Int] = [:]
        var best: Result?
        // The two readings share a frontier: a likely English word can bound the Chinese
        // search (and vice versa) as soon as either finishes. Preserve Chinese on exact ties.
        func competitive(_ logprob: Float, _ reading: PinyinReadingConstraint.Reading) -> Bool {
            guard let best else { return true }
            return logprob > best.logprob || (logprob == best.logprob && reading == .chinese && best.reading == .english)
        }
        while let path = frontier.popLast() {
            if let best, path.logprob < best.logprob { break }
            let reading = path.constraint.reading
            let tokenFloor = limits.floor(for: reading)
            guard competitive(path.logprob, reading) else { continue }
            let position = path.constraint.position
            guard expanded[position, default: 0] < limits.beamWidth else { continue }
            expanded[position, default: 0] += 1
            for candidate in try scorer(path.tokens, path.constraint) {
                guard candidate.logprob >= tokenFloor, let next = path.constraint.feeding(candidate.bytes) else { continue }
                let logprob = path.logprob + candidate.logprob
                guard competitive(logprob, reading), logprob >= (path.partialFloor ?? -.infinity) else { continue }
                let tokens = path.tokens + [candidate.token]
                if next.isSatisfied {
                    best = Result(reading: reading, logprob: logprob, tokens: tokens, matched: next.matched)
                } else {
                    // A piece ending mid-character after completing other text cannot charge
                    // that whole token to the unfinished character alone.
                    let continuesScalar = next.hasPartialCharacter && next.matched == path.constraint.matched
                    let floor = continuesScalar ? path.partialFloor ?? (path.logprob + tokenFloor) : nil
                    frontier.append(Path(logprob: logprob, tokens: tokens, constraint: next, partialFloor: floor))
                }
            }
            frontier.sort { $0.logprob < $1.logprob }
        }
        return best
    }
}
