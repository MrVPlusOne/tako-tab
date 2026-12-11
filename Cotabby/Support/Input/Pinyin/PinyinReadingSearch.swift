import Foundation

/// File overview:
/// The search behind a pinyin suggestion: for each reading of the typed keys (Chinese and English),
/// the likeliest token path whose text meets `PinyinReadingConstraint`, and which reading wins.
///
/// A finished path is scored by its full-distribution log probability. Complete Chinese
/// characters and incomplete UTF-8 prefixes have separate beam slots: a probable initial
/// byte represents many characters, most of which may not match the typed syllable. A scalar
/// assembled over several tokens must meet the same likelihood floor as a whole-token
/// character at that position. Filtering precedes beam pruning, so a valid token cannot
/// disappear merely because unrelated vocabulary entries have higher logits.
///
/// The model is reached only through `PinyinTokenScoring`, so the search is pure and testable with a
/// scripted scorer; `LlamaRuntimeCore` provides the real one.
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

    /// A sparse mask over the loaded model's complete vocabulary, grouped so a byte fragment
    /// cannot take a whole character's beam slot. Ends are exclusive indexes into tokenIDs.
    struct Mask {
        let tokenIDs: [Int32]
        let ends: [Int32]
    }

    struct Pieces {
        let ids: [Int32]
        let ends: [Int32]
        let bytes: [UInt8]
    }

    /// Per-request transition cache. Native lookup uses its per-model sorted byte index and
    /// returns complete pieces together, without one Swift/C++ call per vocabulary entry.
    nonisolated final class Masks {
        private var byPosition: [PinyinReadingConstraint.Position: Mask] = [:]
        private var prefixCache: [PinyinReadingConstraint.Position: [[UInt8]]] = [:]

        func mask(for state: PinyinReadingConstraint, lookup: ([[UInt8]]) -> Pieces) -> Mask {
            if let known = byPosition[state.position] { return known }
            let pieces = lookup(prefixes(for: state))
            var finished: [Int32] = [], whole: [Int32] = [], partial: [Int32] = []
            var start = 0
            for (id, end) in zip(pieces.ids, pieces.ends) {
                let bytes = Array(pieces.bytes[start..<Int(end)])
                start = Int(end)
                guard let next = state.feeding(bytes) else { continue }
                if next.isSatisfied {
                    finished.append(id)
                } else if !next.hasPartialCharacter {
                    whole.append(id)
                } else if !prefixes(for: next).isEmpty {
                    partial.append(id)
                }
            }
            let ids = finished + whole + partial
            let result = Mask(tokenIDs: ids, ends: [Int32(finished.count), Int32(finished.count + whole.count), Int32(ids.count)])
            byPosition[state.position] = result
            return result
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
        let matcher = PinyinKeyMatcher(keys: keys, scheme: scheme, readings: readings)
        let chineseStart = PinyinReadingConstraint(reading: .chinese, matcher: matcher, literal: literal)
        let chinese = try search(from: chineseStart, limits: limits, scoreToBeat: -.infinity, scorer: scorer)
        guard !keys.contains(";") else { return chinese }
        let englishStart = PinyinReadingConstraint(reading: .english, matcher: matcher, literal: literal)
        return try search(from: englishStart, limits: limits, scoreToBeat: chinese?.logprob ?? -.infinity, scorer: scorer) ?? chinese
    }

    /// The other reading or a finished path can already beat a prefix. Its remaining token
    /// probabilities cannot increase its score, so no native decode is needed for that branch.
    private static func search(
        from start: PinyinReadingConstraint, limits: Limits, scoreToBeat: Float, scorer: Scorer
    ) rethrows -> Result? {
        struct Path {
            let logprob: Float
            let tokens: [Int32]
            let constraint: PinyinReadingConstraint
            let partialFloor: Float?
        }
        let reading = start.reading
        let tokenFloor = limits.floor(for: reading)
        var beam = [Path(logprob: 0, tokens: [], constraint: start, partialFloor: nil)]
        var best: Result?
        // Each token consumes literal bytes, keys or bytes of the next legal UTF-8 scalar.
        // This finite constraint needs no depth cutoff to handle longer readings.
        while !beam.isEmpty {
            var complete: [Path] = []
            var partial: [Path] = []
            for path in beam where path.logprob > (best?.logprob ?? scoreToBeat) {
                for candidate in try scorer(path.tokens, path.constraint) {
                    guard candidate.logprob >= tokenFloor, let next = path.constraint.feeding(candidate.bytes) else { continue }
                    let logprob = path.logprob + candidate.logprob
                    guard logprob > (best?.logprob ?? scoreToBeat), logprob >= (path.partialFloor ?? -.infinity) else { continue }
                    let tokens = path.tokens + [candidate.token]
                    if next.isSatisfied {
                        best = Result(reading: reading, logprob: logprob, tokens: tokens, matched: next.matched)
                    } else if next.hasPartialCharacter {
                        // Only charge bytes for the same unfinished character together. A token
                        // that already completed text may also carry the start of the next one.
                        let floor = path.logprob + limits.minimumLogprob
                        let minimum = reading == .chinese && next.matched == path.constraint.matched ? path.partialFloor ?? floor : nil
                        partial.append(Path(logprob: logprob, tokens: tokens, constraint: next, partialFloor: minimum))
                    } else {
                        complete.append(Path(logprob: logprob, tokens: tokens, constraint: next, partialFloor: nil))
                    }
                }
            }
            beam = Array(complete.sorted { $0.logprob > $1.logprob }.prefix(limits.beamWidth))
            beam += partial.sorted { $0.logprob > $1.logprob }.prefix(limits.beamWidth)

        }
        return best
    }
}
