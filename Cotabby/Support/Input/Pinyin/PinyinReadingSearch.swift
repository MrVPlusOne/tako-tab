import Foundation

/// File overview:
/// The search behind a pinyin suggestion: for each reading of the typed keys (Chinese and English),
/// the likeliest token path whose text meets `PinyinReadingConstraint`, and which reading wins.
///
/// Each reading gets a small beam over the model's next-token candidates (the top 200 for Chinese,
/// whose candidates are dense; the top 2,000 for English, since an English word inside Chinese text
/// can rank low). A path finishes once its text explains every key, and its score is the sum of its
/// tokens' log-probabilities under the full distribution: the model's probability that the text
/// continues with that reading of the keys. The two readings' scores are therefore comparable even
/// though Chinese turns several keys into several characters; the likelier one is shown. These
/// settings are the ones the offline prototype measured on the writer's own fields (beam 4, depth
/// 16): about 71% of next Chinese words right with Sogou Shuangpin, against 21% with nothing typed.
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

    struct Limits: Sendable {
        var beamWidth = 4
        var chineseCandidates = 200
        var englishCandidates = 2_000
        var maxDepth = 16
    }

    /// The likelier reading of `keys` after the prompt (whose healed bytes `literal` the output must
    /// first regenerate), or nil when no reading is consistent with the keys. English is not tried
    /// when the keys hold `;` (a Shuangpin final key, never an English letter).
    static func best(
        keys: String, scheme: PinyinScheme, literal: [UInt8], limits: Limits = Limits(),
        readings: PinyinReadings = .shared, scorer: (_ path: [Int32], _ count: Int) throws -> [ScoredToken]
    ) rethrows -> Result? {
        let matcher = PinyinKeyMatcher(keys: keys, scheme: scheme, readings: readings)
        var candidates: [Result] = []
        if let chinese = try search(.chinese, matcher: matcher, literal: literal, limits: limits, scorer: scorer) {
            candidates.append(chinese)
        }
        if !keys.contains(";"),
           let english = try search(.english, matcher: matcher, literal: literal, limits: limits, scorer: scorer) {
            candidates.append(english)
        }
        return candidates.max { $0.logprob < $1.logprob }
    }

    /// The best path of one reading, or nil when the beam finds none within the limits.
    static func search(
        _ reading: PinyinReadingConstraint.Reading, matcher: PinyinKeyMatcher, literal: [UInt8], limits: Limits,
        scorer: (_ path: [Int32], _ count: Int) throws -> [ScoredToken]
    ) rethrows -> Result? {
        struct Path {
            let logprob: Float
            let tokens: [Int32]
            let constraint: PinyinReadingConstraint
        }
        let count = reading == .chinese ? limits.chineseCandidates : limits.englishCandidates
        var beam = [Path(logprob: 0, tokens: [], constraint: PinyinReadingConstraint(reading: reading, matcher: matcher, literal: literal))]
        var best: Result?
        for _ in 0..<limits.maxDepth {
            var extended: [Path] = []
            for path in beam {
                for candidate in try scorer(path.tokens, count) {
                    guard let next = path.constraint.feeding(candidate.bytes) else { continue }
                    let logprob = path.logprob + candidate.logprob
                    let tokens = path.tokens + [candidate.token]
                    if next.isSatisfied {
                        if best.map({ logprob > $0.logprob }) ?? true {
                            best = Result(reading: reading, logprob: logprob, tokens: tokens, matched: next.matched)
                        }
                    } else {
                        extended.append(Path(logprob: logprob, tokens: tokens, constraint: next))
                    }
                }
            }
            beam = Array(extended.sorted { $0.logprob > $1.logprob }.prefix(limits.beamWidth))
            // Log-probabilities only fall, so no open path can overtake a finished one ahead of it.
            guard let leader = beam.first, best.map({ $0.logprob < leader.logprob }) ?? true else { break }
        }
        return best
    }
}
