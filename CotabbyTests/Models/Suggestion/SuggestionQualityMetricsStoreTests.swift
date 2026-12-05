import XCTest
@testable import Cotabby

/// Tests for the lifetime suggestion-quality counters: accumulation, the acceptance rate, the
/// suppression-recovery reclassification, and durable persistence under a stable defaults key.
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
        store.recordAcceptedSuggestion()
        store.recordSuppressed(reason: "lowConfidence")
        store.recordSuppressed(reason: "lowConfidence")
        store.recordSuppressed(reason: "seamMisspelling")

        XCTAssertEqual(store.counters.generated, 2)
        XCTAssertEqual(store.counters.shown, 1)
        XCTAssertEqual(store.counters.acceptedSuggestions, 1)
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

    func testAcceptanceRate() {
        let store = SuggestionQualityMetricsStore(userDefaults: IsolatedUserDefaults.make())
        XCTAssertNil(store.counters.acceptanceRate, "no rate without shown suggestions")
        for _ in 0..<4 {
            store.recordShown()
        }
        store.recordAcceptedSuggestion()
        XCTAssertEqual(store.counters.acceptanceRate ?? 0, 0.25, accuracy: 0.0001)
    }

    /// The menu's recent kept rate covers the last `recentWindow` judged suggestions.
    func testRecentKeptRateCoversTheLastJudgedSuggestions() throws {
        let store = SuggestionQualityMetricsStore(userDefaults: IsolatedUserDefaults.make())
        XCTAssertNil(store.counters.recentKeptRate)
        store.recordTabbedWords(3, kept: 1)
        store.recordTabbedWords(1, kept: 1)
        XCTAssertEqual(try XCTUnwrap(store.counters.recentKeptRate), 0.5, accuracy: 0.0001)

        for _ in 0..<SuggestionQualityMetricsStore.Counters.recentWindow { store.recordTabbedWords(1, kept: 0) }
        XCTAssertEqual(store.counters.recentJudgments.count, SuggestionQualityMetricsStore.Counters.recentWindow)
        XCTAssertEqual(store.counters.recentKeptRate, 0)
        XCTAssertEqual(store.counters.tabbedWordsKept, 2, "the lifetime count keeps everything")
    }

    /// The menu's one line of numbers.
    func testMenuBarUsageLine() {
        var counters = SuggestionQualityMetricsStore.Counters()
        XCTAssertEqual(MenuBarUsageStats(acceptedWords: 0, counters: counters).line, "No words accepted yet")
        XCTAssertEqual(MenuBarUsageStats(acceptedWords: 12, counters: counters).line, "12 words accepted")
        counters.tabbedWordsJudged = 50
        counters.tabbedWordsKept = 41
        counters.recentJudgments = [.init(tabbed: 4, kept: 3)]
        XCTAssertEqual(
            MenuBarUsageStats(acceptedWords: 1204, counters: counters).line,
            "\(1204.formatted()) words accepted · 82% kept · last 1: 75%"
        )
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

    /// Counters saved before the kept-word fields existed still load, and words taken with Tab
    /// add up into a kept share.
    func testKeptWordsAddUpAndOlderSavedCountersStillLoad() throws {
        let defaults = IsolatedUserDefaults.make()
        defaults.set(Data(#"{"generated":3,"shown":2,"acceptedSuggestions":1,"suppressedByReason":{}}"#.utf8), forKey: Self.countersKey)
        let store = SuggestionQualityMetricsStore(userDefaults: defaults)
        XCTAssertEqual(store.counters.shown, 2)
        XCTAssertNil(store.counters.keptRate)

        store.recordTabbedWords(3, kept: 2)
        store.recordTabbedWords(1, kept: 1)
        XCTAssertEqual(store.counters.tabbedWordsJudged, 4)
        XCTAssertEqual(store.counters.tabbedWordsKept, 3)
        XCTAssertEqual(try XCTUnwrap(store.counters.keptRate), 0.75, accuracy: 0.0001)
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
