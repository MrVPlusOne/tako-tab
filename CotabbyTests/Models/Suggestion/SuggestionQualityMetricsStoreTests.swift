import XCTest
@testable import Cotabby

/// Tests for the lifetime suggestion-quality counters: accumulation, keystrokes saved and the Tab
/// kept rate, the suppression-recovery reclassification, and durable persistence under a stable
/// defaults key.
@MainActor
final class SuggestionQualityMetricsStoreTests: XCTestCase {
    /// Persisted-blob key, mirrored from the production constant so a silent rename fails here.
    private static let countersKey = "cotabbyQualityMetricsCounters"

    func testCountersAccumulate() {
        let store = SuggestionQualityMetricsStore(userDefaults: IsolatedUserDefaults.make())
        XCTAssertNil(store.counters.firstRecordedAt)

        store.recordGenerated()
        store.recordGenerated()
        store.recordShown()
        store.recordSuppressed(reason: "lowConfidence")
        store.recordSuppressed(reason: "lowConfidence")
        store.recordSuppressed(reason: "seamMisspelling")

        XCTAssertEqual(store.counters.generated, 2)
        XCTAssertEqual(store.counters.shown, 1)
        XCTAssertEqual(store.counters.suppressedByReason, ["lowConfidence": 2, "seamMisspelling": 1])
        XCTAssertEqual(store.counters.suppressedTotal, 3)
        XCTAssertNotNil(store.counters.firstRecordedAt)
    }

    func testFirstRecordedAtIsStampedOnceAndNeverMoves() throws {
        let store = SuggestionQualityMetricsStore(userDefaults: IsolatedUserDefaults.make())
        store.recordGenerated()
        let first = try XCTUnwrap(store.counters.firstRecordedAt)

        store.recordShown()

        XCTAssertEqual(store.counters.firstRecordedAt, first)
    }

    /// Keystrokes saved are the kept characters Tab inserted, and their share is taken of what typing
    /// everything would have taken: the keys typed apart from the judged Tab presses, plus the ones
    /// saved.
    func testKeystrokesSavedAndTheirShare() throws {
        let store = SuggestionQualityMetricsStore(userDefaults: IsolatedUserDefaults.make())
        XCTAssertNil(store.counters.total.savedShare)
        XCTAssertNil(store.counters.total.tabKeptRate)
        for _ in 0..<80 { store.recordKeystroke(in: nil) }
        store.recordJudgedTabs(TabKeystrokeSavings(tabPresses: 3, keptTabPresses: 2, keptCharacters: 23), in: nil, model: nil)
        store.recordJudgedTabs(TabKeystrokeSavings(tabPresses: 0, keptTabPresses: 0, keptCharacters: 0), in: nil, model: nil)

        XCTAssertEqual(store.counters.total.keystrokesSaved, 23)
        XCTAssertEqual(store.counters.total.keysTyped, 77)
        XCTAssertEqual(try XCTUnwrap(store.counters.total.savedShare), 23.0 / 100.0, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(store.counters.total.tabKeptRate), 2.0 / 3.0, accuracy: 0.0001)
    }

    /// Keystrokes are saved in batches rather than at every key, and any other change saves them.
    func testKeystrokesAreSavedInBatches() throws {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionQualityMetricsStore(userDefaults: defaults)
        func saved() -> Int {
            SuggestionQualityMetricsStore(userDefaults: defaults).counters.total.keystrokesPressed
        }
        for _ in 0..<19 { store.recordKeystroke(in: nil) }
        XCTAssertEqual(saved(), 0)
        store.recordKeystroke(in: nil)
        XCTAssertEqual(saved(), 20)
        store.recordKeystroke(in: nil)
        store.recordShown()
        XCTAssertEqual(saved(), 21)
    }

    /// The menu's one line of numbers: keystrokes saved and their share, without the Tab kept rate.
    func testMenuBarUsageLine() {
        var counters = SuggestionQualityMetricsStore.Counters()
        XCTAssertEqual(MenuBarUsageStats(counters: counters).line, "No Tab presses judged yet")
        counters.total = UsageTally(keystrokesPressed: 3_800, tabPressesJudged: 400, tabPressesKept: 300, keptTabCharacters: 1_600)
        XCTAssertEqual(MenuBarUsageStats(counters: counters).line, "\(1_600.formatted()) keystrokes saved (32%)")
    }

    // MARK: - Suppression recovery

    func testLocalFallbackReclassifiesSuppressedRequestAsShown() {
        let store = SuggestionQualityMetricsStore(userDefaults: IsolatedUserDefaults.make())
        store.recordGenerated()
        store.recordSuppressed(reason: "emptyGeneration")
        store.recordShown(recoveringSuppression: "emptyGeneration")
        XCTAssertEqual(store.counters.generated, 1)
        XCTAssertEqual(store.counters.shown, 1)
        XCTAssertEqual(store.counters.suppressedTotal, 0)
        XCTAssertNil(store.counters.suppressedByReason["emptyGeneration"], "An emptied bucket is removed")
    }

    func testRecoveryDecrementsOnlyOneOfSeveralSuppressions() {
        let store = SuggestionQualityMetricsStore(userDefaults: IsolatedUserDefaults.make())
        store.recordSuppressed(reason: "emptyGeneration")
        store.recordSuppressed(reason: "emptyGeneration")

        store.recordShown(recoveringSuppression: "emptyGeneration")

        XCTAssertEqual(store.counters.suppressedByReason["emptyGeneration"], 1)
        XCTAssertEqual(store.counters.shown, 1)
    }

    func testRecoveringAnUnrecordedReasonStillCountsShownWithoutGoingNegative() {
        let store = SuggestionQualityMetricsStore(userDefaults: IsolatedUserDefaults.make())

        store.recordShown(recoveringSuppression: "neverRecorded")

        XCTAssertEqual(store.counters.shown, 1)
        XCTAssertTrue(store.counters.suppressedByReason.isEmpty)
    }

    // MARK: - Persistence

    func testPersistsAcrossInstancesUnderStableKey() {
        let defaults = IsolatedUserDefaults.make()
        let first = SuggestionQualityMetricsStore(userDefaults: defaults)
        first.recordShown()
        first.recordSuppressed(reason: "emptyGeneration")

        XCTAssertNotNil(defaults.data(forKey: Self.countersKey))
        let second = SuggestionQualityMetricsStore(userDefaults: defaults)
        XCTAssertEqual(second.counters.shown, 1)
        XCTAssertEqual(second.counters.suppressedByReason, ["emptyGeneration": 1])
        XCTAssertNotNil(second.counters.firstRecordedAt)
    }

    func testCorruptPersistedBlobStartsFresh() {
        let defaults = IsolatedUserDefaults.make()
        defaults.set(Data("not json".utf8), forKey: Self.countersKey)

        XCTAssertEqual(SuggestionQualityMetricsStore(userDefaults: defaults).counters, SuggestionQualityMetricsStore.Counters())
    }

    /// Each key and judged suggestion also counts toward its day and its app, and the trend sums
    /// the days asked for.
    func testUsageIsTalliedPerDayAndPerApp() throws {
        let store = SuggestionQualityMetricsStore(userDefaults: IsolatedUserDefaults.make())
        let mail = UsageApp(bundleIdentifier: "com.apple.mail", name: "Mail")
        let notes = UsageApp(bundleIdentifier: "com.apple.Notes", name: "Notes")
        let today = Date()
        let yesterday = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: today))
        for _ in 0..<10 { store.recordKeystroke(in: mail, at: yesterday) }
        for _ in 0..<5 { store.recordKeystroke(in: notes, at: today) }
        store.recordJudgedTabs(TabKeystrokeSavings(tabPresses: 2, keptTabPresses: 1, keptCharacters: 9), in: mail, model: nil, at: today)

        let counters = store.counters
        XCTAssertEqual(counters.total.keystrokesPressed, 15)
        XCTAssertEqual(counters.byApp["com.apple.mail"]?.tally.keystrokesSaved, 9)
        XCTAssertEqual(counters.byApp["com.apple.Notes"]?.name, "Notes")
        XCTAssertEqual(counters.tally(lastDays: 1, endingOn: today).keystrokesPressed, 5)
        XCTAssertEqual(counters.tally(lastDays: 2, endingOn: today).keystrokesPressed, 15)
        XCTAssertEqual(counters.byDay.count, 2)
    }

    /// Every event also counts for a model: the one in use when it happened, except a judged Tab,
    /// which counts for the model that made its suggestion. The overall counters hold everything,
    /// and the model counters survive a save.
    func testEventsCountForTheirModelToo() throws {
        let defaults = IsolatedUserDefaults.make()
        var model: String? = "granite.gguf"
        let store = SuggestionQualityMetricsStore(userDefaults: defaults, currentModel: { model })
        let mail = UsageApp(bundleIdentifier: "com.apple.mail", name: "Mail")
        for _ in 0..<10 { store.recordKeystroke(in: mail) }
        store.recordGenerated()
        store.recordShown()
        model = "qwen.gguf"
        for _ in 0..<4 { store.recordKeystroke(in: mail) }
        store.recordSuppressed(reason: "lowConfidence")
        // Judged after the switch, for the suggestion Granite made.
        store.recordJudgedTabs(TabKeystrokeSavings(tabPresses: 2, keptTabPresses: 2, keptCharacters: 12), in: mail, model: "granite.gguf")
        model = nil
        for _ in 0..<20 { store.recordKeystroke(in: mail) }

        let counters = store.counters
        XCTAssertEqual(counters.total.keystrokesPressed, 34)
        XCTAssertEqual(counters.total.keystrokesSaved, 12)
        let granite = try XCTUnwrap(counters.byModel["granite.gguf"])
        XCTAssertEqual(granite.total.keystrokesPressed, 10)
        XCTAssertEqual(granite.total.keystrokesSaved, 12)
        XCTAssertEqual(granite.byApp["com.apple.mail"]?.tally.tabPressesJudged, 2)
        XCTAssertEqual([granite.generated, granite.shown], [1, 1])
        XCTAssertNotNil(granite.firstRecordedAt)
        let qwen = try XCTUnwrap(counters.byModel["qwen.gguf"])
        XCTAssertEqual(qwen.total.keystrokesPressed, 4)
        XCTAssertEqual(qwen.total.tabPressesJudged, 0)
        XCTAssertEqual(qwen.suppressedByReason, ["lowConfidence": 1])
        XCTAssertEqual(counters.byModel.count, 2)

        store.recordGenerated()
        XCTAssertEqual(SuggestionQualityMetricsStore(userDefaults: defaults).counters.byModel, store.counters.byModel)
    }

    /// Insights speak only with enough data behind them: the app typed in most, the app where Tab
    /// saves the most, the one whose Tabs are kept least, and this week against the last.
    func testInsightsNeedEnoughDataAndNameTheApps() throws {
        var counters = SuggestionQualityMetricsStore.Counters()
        let today = Date()
        XCTAssertEqual(UsageInsights.make(from: counters, today: today), [])
        counters.total = UsageTally(keystrokesPressed: 2_000, tabPressesJudged: 100, tabPressesKept: 80, keptTabCharacters: 600)
        counters.byApp = [
            "a": AppUsage(name: "Mail", tally: UsageTally(keystrokesPressed: 1_200, tabPressesJudged: 70, tabPressesKept: 65, keptTabCharacters: 500)),
            "b": AppUsage(name: "Slack", tally: UsageTally(keystrokesPressed: 800, tabPressesJudged: 30, tabPressesKept: 15, keptTabCharacters: 100))
        ]
        let lastWeek = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -8, to: today))
        counters.byDay = [
            SuggestionQualityMetricsStore.Counters.dayKey(today): UsageTally(keystrokesPressed: 900, tabPressesJudged: 40, tabPressesKept: 30, keptTabCharacters: 300),
            SuggestionQualityMetricsStore.Counters.dayKey(lastWeek): UsageTally(keystrokesPressed: 900, tabPressesJudged: 20, tabPressesKept: 15, keptTabCharacters: 100)
        ]
        XCTAssertEqual(UsageInsights.make(from: counters, today: today), [
            "You type the most in Mail: 60% of your keys.",
            "Tab saves the most typing in Mail: 31% of it.",
            "In Slack you keep 50% of Tab presses, against 80% overall: suggestions there go wrong more often.",
            "In the last 7 days Tab saved 26% of your typing, up from 10% the week before."
        ])
    }

    /// Apps are compared by usage-weighted rates: a little-used app with a better raw rate does not
    /// beat a much-used one, and a few unkept Tabs do not single an app out.
    func testInsightsWeighAppsByHowMuchTheyAreUsed() {
        var counters = SuggestionQualityMetricsStore.Counters()
        counters.total = UsageTally(keystrokesPressed: 3_000, tabPressesJudged: 200, tabPressesKept: 160, keptTabCharacters: 1_000)
        counters.byApp = [
            // Raw saved share 31%, over a lot of typing.
            "a": AppUsage(name: "Mail", tally: UsageTally(keystrokesPressed: 1_200, tabPressesJudged: 70, tabPressesKept: 60, keptTabCharacters: 500)),
            // Raw saved share 33% and 60% of Tabs kept, over little use.
            "b": AppUsage(name: "Notes", tally: UsageTally(keystrokesPressed: 300, tabPressesJudged: 20, tabPressesKept: 12, keptTabCharacters: 140))
        ]
        let insights = UsageInsights.make(from: counters, today: Date())
        XCTAssertTrue(insights.contains("Tab saves the most typing in Mail: 31% of it."), "\(insights)")
        XCTAssertFalse(insights.contains { $0.hasPrefix("In Notes you keep") }, "\(insights)")
    }

    /// Counters saved before the keystroke fields existed still load, their retired fields ignored.
    func testOlderSavedCountersStillLoad() {
        let defaults = IsolatedUserDefaults.make()
        defaults.set(Data(#"{"generated":3,"shown":2,"acceptedSuggestions":1,"tabbedWordsJudged":4,"suppressedByReason":{}}"#.utf8),
                     forKey: Self.countersKey)
        let store = SuggestionQualityMetricsStore(userDefaults: defaults)
        XCTAssertEqual(store.counters.generated, 3)
        XCTAssertEqual(store.counters.shown, 2)
        XCTAssertEqual(store.counters.total.keystrokesPressed, 0)
    }

    func testResetClearsEverything() {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionQualityMetricsStore(userDefaults: defaults)
        store.recordShown()
        store.reset()
        XCTAssertEqual(store.counters, SuggestionQualityMetricsStore.Counters())
        XCTAssertNil(defaults.data(forKey: Self.countersKey))
    }
}
