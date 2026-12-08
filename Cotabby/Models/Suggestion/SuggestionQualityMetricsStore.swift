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
///
/// Every event also counts for the model that was making suggestions (`Counters.byModel`), so the
/// Statistics page can compare models in real use. A judged Tab press counts for the model of the
/// suggestion it took, the rest for the model in use when it happened. Counts from before Dec 8,
/// 2026 have no model and stay in the overall numbers only.
@MainActor
final class SuggestionQualityMetricsStore: ObservableObject {
    struct Counters: Codable, Equatable {
        var generated = 0
        var shown = 0
        /// Typing and Tab numbers since the counters started (`UsageTally`), and the same per local
        /// day ("yyyy-MM-dd", the last `daysKept` days) and per app (keyed by bundle identifier),
        /// for the Statistics page's trend and per-app breakdown.
        var total = UsageTally()
        var byDay: [String: UsageTally] = [:]
        var byApp: [String: AppUsage] = [:]
        /// Keyed by `CompletionSuppressionReason` raw values plus coordinator-level reasons
        /// (the seam guard verdicts). String-keyed so new reasons never need a schema migration.
        var suppressedByReason: [String: Int] = [:]
        var firstRecordedAt: Date?
        /// The same counters for each model (the GGUF file name, or the endpoint's model name), for
        /// the events counted since Dec 8, 2026. Empty inside a model's own counters.
        var byModel: [String: Counters] = [:]

        static let daysKept = 120

        init() {}

        /// Tolerates counters saved before a field existed: a missing field starts at its default
        /// instead of failing the whole decode and resetting every counter. Retired fields (the
        /// accepted-suggestion and Tabbed-word counts) are ignored.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            generated = try container.decodeIfPresent(Int.self, forKey: .generated) ?? 0
            shown = try container.decodeIfPresent(Int.self, forKey: .shown) ?? 0
            byDay = try container.decodeIfPresent([String: UsageTally].self, forKey: .byDay) ?? [:]
            byApp = try container.decodeIfPresent([String: AppUsage].self, forKey: .byApp) ?? [:]
            suppressedByReason = try container.decodeIfPresent([String: Int].self, forKey: .suppressedByReason) ?? [:]
            firstRecordedAt = try container.decodeIfPresent(Date.self, forKey: .firstRecordedAt)
            byModel = try container.decodeIfPresent([String: Counters].self, forKey: .byModel) ?? [:]
            if let total = try container.decodeIfPresent(UsageTally.self, forKey: .total) {
                self.total = total
            } else {
                let legacy = try decoder.container(keyedBy: LegacyCounterKeys.self)
                total = UsageTally(
                    keystrokesPressed: try legacy.decodeIfPresent(Int.self, forKey: .keystrokesPressed) ?? 0,
                    tabPressesJudged: try legacy.decodeIfPresent(Int.self, forKey: .tabPressesJudged) ?? 0,
                    tabPressesKept: try legacy.decodeIfPresent(Int.self, forKey: .tabPressesKept) ?? 0,
                    keptTabCharacters: try legacy.decodeIfPresent(Int.self, forKey: .keptTabCharacters) ?? 0
                )
            }
        }

        var suppressedTotal: Int { suppressedByReason.values.reduce(0, +) }

        /// The tally of the `days` days up to and including `today` (fewer when fewer were kept).
        func tally(lastDays days: Int, endingOn today: Date, calendar: Calendar = .current) -> UsageTally {
            (0..<days).compactMap { offset in
                calendar.date(byAdding: .day, value: -offset, to: today).flatMap { byDay[Self.dayKey($0, calendar: calendar)] }
            }.reduce(UsageTally(), +)
        }

        /// The day bucket a date falls in, in the user's calendar and time zone.
        static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        }

        /// Applies `change` to these counters and to `model`'s own (when known), stamping when each
        /// started.
        mutating func apply(model: String?, at date: Date, _ change: (inout Counters) -> Void) {
            change(&self)
            if firstRecordedAt == nil { firstRecordedAt = date }
            guard let model else { return }
            // Taken out while it changes, so its tables are not copied on every keystroke.
            var counters = byModel.removeValue(forKey: model) ?? Counters()
            change(&counters)
            if counters.firstRecordedAt == nil { counters.firstRecordedAt = date }
            byModel[model] = counters
        }

        /// Applies `change` to the all-time tally, today's and the app's (when known).
        mutating func update(at date: Date, app: UsageApp?, _ change: (inout UsageTally) -> Void) {
            change(&total)
            let day = Self.dayKey(date)
            change(&byDay[day, default: UsageTally()])
            if byDay.count > Self.daysKept, let oldest = byDay.keys.min() { byDay.removeValue(forKey: oldest) }
            guard let app else { return }
            byApp[app.bundleIdentifier, default: AppUsage(name: app.name)].name = app.name
            change(&byApp[app.bundleIdentifier, default: AppUsage(name: app.name)].tally)
        }
    }

    @Published private(set) var counters: Counters

    private let userDefaults: UserDefaults
    /// The model making suggestions now, which events count for.
    private let currentModel: () -> String?
    private static let defaultsKey = "cotabbyQualityMetricsCounters"

    /// Stored-property @MainActor classes deallocated inside app-hosted tests double-free without
    /// an explicitly nonisolated deinit (the isolated-deinit runtime path over-releases). Same
    /// workaround as the other main-actor stores exercised by tests.
    nonisolated deinit {}

    init(userDefaults: UserDefaults = .standard, currentModel: @escaping () -> String? = { nil }) {
        self.userDefaults = userDefaults
        self.currentModel = currentModel
        if let data = userDefaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode(Counters.self, from: data) {
            counters = decoded
        } else {
            counters = Counters()
        }
    }

    func recordGenerated() {
        mutate(model: currentModel()) { $0.generated += 1 }
    }

    /// A local word ending can recover an engine-suppressed request. Reclassify that same request
    /// instead of counting it as both hidden and shown; the raw engine outcome remains in logs.
    func recordShown(recoveringSuppression reason: String? = nil) {
        mutate(model: currentModel()) {
            if let reason, let count = $0.suppressedByReason[reason], count > 0 {
                if count == 1 { $0.suppressedByReason.removeValue(forKey: reason) } else { $0.suppressedByReason[reason] = count - 1 }
            }
            $0.shown += 1
        }
    }

    /// A key that typing the text takes (see `UsageTally.keystrokesPressed`), in `app`. Saved in
    /// batches, so a typing burst does not rewrite the defaults at every key; at most a few keys
    /// are lost if the app quits between saves.
    func recordKeystroke(in app: UsageApp?, at date: Date = Date()) {
        var updated = counters
        updated.apply(model: currentModel(), at: date) { $0.update(at: date, app: app) { $0.keystrokesPressed += 1 } }
        counters = updated
        unsavedKeystrokes += 1
        if unsavedKeystrokes >= Self.keystrokesPerSave { save() }
    }

    /// One suggestion's Tab presses in `app`, judged against the text the user kept after it, for
    /// `model`, the model that made the suggestion (judged later, maybe after a switch).
    func recordJudgedTabs(_ savings: TabKeystrokeSavings, in app: UsageApp?, model: String?, at date: Date = Date()) {
        guard savings.tabPresses > 0 else { return }
        mutate(model: model, at: date) { $0.update(at: date, app: app) { $0.add(savings) } }
    }

    func recordSuppressed(reason: String) {
        mutate(model: currentModel()) { $0.suppressedByReason[reason, default: 0] += 1 }
    }

    func reset() {
        unsavedKeystrokes = 0
        counters = Counters()
        userDefaults.removeObject(forKey: Self.defaultsKey)
    }

    /// Applies `change` to the overall counters and `model`'s, then saves.
    private func mutate(model: String?, at date: Date = Date(), _ change: (inout Counters) -> Void) {
        var updated = counters
        updated.apply(model: model, at: date, change)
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

/// The all-time numbers `SuggestionQualityMetricsStore.Counters` saved at the top level, before
/// per-day and per-app tallies (Dec 5).
nonisolated private enum LegacyCounterKeys: String, CodingKey {
    case keystrokesPressed, tabPressesJudged, tabPressesKept, keptTabCharacters
}
