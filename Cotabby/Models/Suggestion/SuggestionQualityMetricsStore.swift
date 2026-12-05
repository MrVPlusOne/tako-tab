import Combine
import Foundation

/// Local, always-on counters that answer "is suggestion quality improving for real use": how many
/// completions were generated, how many were shown, why the withheld ones were withheld, and how
/// many shown suggestions the user actually accepted.
///
/// Latency tracking (`PerformanceMetricsStore`) stays opt-in because it records per-request rows;
/// these are lifetime counters with zero content, so they run unconditionally and survive restarts.
/// Acceptance rate (accepted / shown) is the closest thing to ground truth the app can measure on
/// device, and the suppression histogram tells the difference between "the model produced nothing"
/// and "a specific guard fired", which otherwise only exists scattered through debug-only JSONL.
@MainActor
final class SuggestionQualityMetricsStore: ObservableObject {
    struct Counters: Codable, Equatable {
        var generated = 0
        var shown = 0
        /// Sessions the user accepted at least once. Counted per suggestion, not per Tab press,
        /// so word-by-word acceptance of one suggestion is one acceptance.
        var acceptedSuggestions = 0
        /// Words taken with Tab whose fate is known (the completion log saw the text the user kept
        /// after them), and how many of those the user kept rather than deleting or rewriting.
        /// Only suggestions the completion log records count.
        var tabbedWordsJudged = 0
        var tabbedWordsKept = 0
        /// The same, per suggestion, for the last `recentWindow` judged suggestions, oldest first:
        /// the menu bar's recent kept rate.
        var recentJudgments: [TabbedWordsJudgment] = []
        /// Keyed by `CompletionSuppressionReason` raw values plus coordinator-level reasons
        /// (the seam guard verdicts). String-keyed so new reasons never need a schema migration.
        var suppressedByReason: [String: Int] = [:]
        var firstRecordedAt: Date?

        static let recentWindow = 500

        init() {}

        /// Tolerates counters saved before a field existed: a missing field starts at its default
        /// instead of failing the whole decode and resetting every counter.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            generated = try container.decodeIfPresent(Int.self, forKey: .generated) ?? 0
            shown = try container.decodeIfPresent(Int.self, forKey: .shown) ?? 0
            acceptedSuggestions = try container.decodeIfPresent(Int.self, forKey: .acceptedSuggestions) ?? 0
            tabbedWordsJudged = try container.decodeIfPresent(Int.self, forKey: .tabbedWordsJudged) ?? 0
            tabbedWordsKept = try container.decodeIfPresent(Int.self, forKey: .tabbedWordsKept) ?? 0
            suppressedByReason = try container.decodeIfPresent([String: Int].self, forKey: .suppressedByReason) ?? [:]
            firstRecordedAt = try container.decodeIfPresent(Date.self, forKey: .firstRecordedAt)
            recentJudgments = try container.decodeIfPresent([TabbedWordsJudgment].self, forKey: .recentJudgments) ?? []
        }

        var suppressedTotal: Int { suppressedByReason.values.reduce(0, +) }

        var acceptanceRate: Double? {
            guard shown > 0 else { return nil }
            return Double(acceptedSuggestions) / Double(shown)
        }

        /// The share of words taken with Tab that the user kept.
        var keptRate: Double? {
            guard tabbedWordsJudged > 0 else { return nil }
            return Double(tabbedWordsKept) / Double(tabbedWordsJudged)
        }

        /// The kept rate over `recentJudgments` (fewer suggestions until that many were judged since
        /// the window was added).
        var recentKeptRate: Double? {
            let tabbed = recentJudgments.reduce(0) { $0 + $1.tabbed }
            guard tabbed > 0 else { return nil }
            return Double(recentJudgments.reduce(0) { $0 + $1.kept }) / Double(tabbed)
        }
    }

    /// One judged suggestion: how many words were taken from it with Tab and how many were kept.
    struct TabbedWordsJudgment: Codable, Equatable {
        let tabbed: Int
        let kept: Int
    }

    @Published private(set) var counters: Counters

    private let userDefaults: UserDefaults
    private static let defaultsKey = "cotabbyQualityMetricsCounters"

    /// Stored-property @MainActor classes deallocated inside app-hosted tests double-free without
    /// an explicitly nonisolated deinit (the isolated-deinit runtime path over-releases). Same
    /// workaround as the other main-actor stores exercised by tests.
    nonisolated deinit {}

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        if let data = userDefaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode(Counters.self, from: data) {
            counters = decoded
        } else {
            counters = Counters()
        }
    }

    func recordGenerated() {
        mutate { $0.generated += 1 }
    }

    /// A local word ending can recover an engine-suppressed request. Reclassify that same request
    /// instead of counting it as both hidden and shown; the raw engine outcome remains in logs.
    func recordShown(recoveringSuppression reason: String? = nil) {
        mutate {
            if let reason, let count = $0.suppressedByReason[reason], count > 0 {
                if count == 1 { $0.suppressedByReason.removeValue(forKey: reason) } else { $0.suppressedByReason[reason] = count - 1 }
            }
            $0.shown += 1
        }
    }

    func recordAcceptedSuggestion() {
        mutate { $0.acceptedSuggestions += 1 }
    }

    func recordTabbedWords(_ tabbed: Int, kept: Int) {
        mutate {
            $0.tabbedWordsJudged += tabbed
            $0.tabbedWordsKept += min(kept, tabbed)
            $0.recentJudgments = Array($0.recentJudgments.suffix(Counters.recentWindow - 1))
                + [TabbedWordsJudgment(tabbed: tabbed, kept: min(kept, tabbed))]
        }
    }

    func recordSuppressed(reason: String) {
        mutate { $0.suppressedByReason[reason, default: 0] += 1 }
    }

    func reset() {
        counters = Counters()
        userDefaults.removeObject(forKey: Self.defaultsKey)
    }

    private func mutate(_ change: (inout Counters) -> Void) {
        var updated = counters
        change(&updated)
        if updated.firstRecordedAt == nil {
            updated.firstRecordedAt = Date()
        }
        counters = updated
        if let data = try? JSONEncoder().encode(updated) {
            userDefaults.set(data, forKey: Self.defaultsKey)
        }
    }
}
