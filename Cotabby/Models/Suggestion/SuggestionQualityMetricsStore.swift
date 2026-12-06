import Combine
import Foundation

/// Local, always-on counters that answer "is suggestion quality improving for real use": how many
/// completions were generated and shown, why the withheld ones were withheld, and how much typing
/// Tab saved.
///
/// The main measure is keystrokes saved (`TabKeystrokeSavings`): characters Tab inserted that the
/// user kept, minus one keystroke per Tab press, judged after the fact against the text they kept.
/// Counting accepted suggestions or words instead (as before Dec 5, 2026) gave a Tab that finishes
/// a word's last letters the same credit as one that inserts a long word. Latency tracking
/// (`PerformanceMetricsStore`) stays opt-in because it records per-request rows; these are lifetime
/// counters with zero content, so they run unconditionally and survive restarts.
@MainActor
final class SuggestionQualityMetricsStore: ObservableObject {
    struct Counters: Codable, Equatable {
        var generated = 0
        var shown = 0
        /// Keys pressed in fields where suggestions are on, that typing the text takes: characters,
        /// Backspace and Delete, Return, and Tab presses that accepted text (typo corrections and
        /// input-method composition aside). Shortcuts and navigation do not count.
        var keystrokesPressed = 0
        /// Tab presses whose suggestion has been judged against the text the user kept, how many
        /// of those the user kept, and the characters they inserted that were kept.
        var tabPressesJudged = 0
        var tabPressesKept = 0
        var keptTabCharacters = 0
        /// Keyed by `CompletionSuppressionReason` raw values plus coordinator-level reasons
        /// (the seam guard verdicts). String-keyed so new reasons never need a schema migration.
        var suppressedByReason: [String: Int] = [:]
        var firstRecordedAt: Date?

        init() {}

        /// Tolerates counters saved before a field existed: a missing field starts at its default
        /// instead of failing the whole decode and resetting every counter. Retired fields (the
        /// accepted-suggestion and Tabbed-word counts) are ignored.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            generated = try container.decodeIfPresent(Int.self, forKey: .generated) ?? 0
            shown = try container.decodeIfPresent(Int.self, forKey: .shown) ?? 0
            keystrokesPressed = try container.decodeIfPresent(Int.self, forKey: .keystrokesPressed) ?? 0
            tabPressesJudged = try container.decodeIfPresent(Int.self, forKey: .tabPressesJudged) ?? 0
            tabPressesKept = try container.decodeIfPresent(Int.self, forKey: .tabPressesKept) ?? 0
            keptTabCharacters = try container.decodeIfPresent(Int.self, forKey: .keptTabCharacters) ?? 0
            suppressedByReason = try container.decodeIfPresent([String: Int].self, forKey: .suppressedByReason) ?? [:]
            firstRecordedAt = try container.decodeIfPresent(Date.self, forKey: .firstRecordedAt)
        }

        var suppressedTotal: Int { suppressedByReason.values.reduce(0, +) }

        /// Keystrokes the judged Tab presses saved: kept characters minus the presses.
        var keystrokesSaved: Int { keptTabCharacters - tabPressesJudged }

        /// The share of keystrokes Tab saved: saved over what typing everything would have taken
        /// (the keys pressed plus the ones saved). Nil before any key was counted.
        var savedShare: Double? {
            let withoutTab = keystrokesPressed + keystrokesSaved
            guard keystrokesPressed > 0, withoutTab > 0 else { return nil }
            return Double(keystrokesSaved) / Double(withoutTab)
        }

        /// The secondary rate: of the judged Tab presses, the share whose text (apart from trailing
        /// spaces) the user kept. A Tab that finishes a word counts the same as one that inserts a
        /// long word, so this says how often a Tab was right, not how much it saved.
        var tabKeptRate: Double? {
            guard tabPressesJudged > 0 else { return nil }
            return Double(tabPressesKept) / Double(tabPressesJudged)
        }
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

    /// A key that typing the text takes (see `Counters.keystrokesPressed`). Saved in batches, so
    /// a typing burst does not rewrite the defaults at every key; at most a few keys are lost if
    /// the app quits between saves.
    func recordKeystroke() {
        var updated = counters
        updated.keystrokesPressed += 1
        if updated.firstRecordedAt == nil { updated.firstRecordedAt = Date() }
        counters = updated
        unsavedKeystrokes += 1
        if unsavedKeystrokes >= Self.keystrokesPerSave { save() }
    }

    /// One suggestion's Tab presses, judged against the text the user kept after it.
    func recordJudgedTabs(_ savings: TabKeystrokeSavings) {
        guard savings.tabPresses > 0 else { return }
        mutate {
            $0.tabPressesJudged += savings.tabPresses
            $0.tabPressesKept += savings.keptTabPresses
            $0.keptTabCharacters += savings.keptCharacters
        }
    }

    func recordSuppressed(reason: String) {
        mutate { $0.suppressedByReason[reason, default: 0] += 1 }
    }

    func reset() {
        unsavedKeystrokes = 0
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
        save()
    }

    private func save() {
        unsavedKeystrokes = 0
        if let data = try? JSONEncoder().encode(counters) {
            userDefaults.set(data, forKey: Self.defaultsKey)
        }
    }

    private var unsavedKeystrokes = 0
    private static let keystrokesPerSave = 20
}
