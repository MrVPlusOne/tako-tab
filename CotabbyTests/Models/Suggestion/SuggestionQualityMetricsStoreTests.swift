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

    /// Keystrokes saved are the kept characters Tab inserted minus its presses, and their share
    /// is taken of what typing everything would have taken: the keys pressed plus the ones saved.
    func testKeystrokesSavedAndTheirShare() throws {
        let store = SuggestionQualityMetricsStore(userDefaults: IsolatedUserDefaults.make())
        XCTAssertNil(store.counters.savedShare)
        XCTAssertNil(store.counters.tabKeptRate)
        for _ in 0..<80 { store.recordKeystroke() }
        store.recordJudgedTabs(TabKeystrokeSavings(tabPresses: 3, keptTabPresses: 2, keptCharacters: 23))
        store.recordJudgedTabs(TabKeystrokeSavings(tabPresses: 0, keptTabPresses: 0, keptCharacters: 0))

        XCTAssertEqual(store.counters.keystrokesSaved, 20)
        XCTAssertEqual(try XCTUnwrap(store.counters.savedShare), 20.0 / 100.0, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(store.counters.tabKeptRate), 2.0 / 3.0, accuracy: 0.0001)
    }

    /// Keystrokes are saved in batches rather than at every key, and any other change saves them.
    func testKeystrokesAreSavedInBatches() throws {
        let defaults = IsolatedUserDefaults.make()
        let store = SuggestionQualityMetricsStore(userDefaults: defaults)
        func saved() -> Int {
            SuggestionQualityMetricsStore(userDefaults: defaults).counters.keystrokesPressed
        }
        for _ in 0..<19 { store.recordKeystroke() }
        XCTAssertEqual(saved(), 0)
        store.recordKeystroke()
        XCTAssertEqual(saved(), 20)
        store.recordKeystroke()
        store.recordShown()
        XCTAssertEqual(saved(), 21)
    }

    /// The menu's one line of numbers.
    func testMenuBarUsageLine() {
        var counters = SuggestionQualityMetricsStore.Counters()
        XCTAssertEqual(MenuBarUsageStats(counters: counters).line, "No Tab presses judged yet")
        counters.keystrokesPressed = 3_800
        counters.tabPressesJudged = 400
        counters.tabPressesKept = 300
        counters.keptTabCharacters = 1_600
        XCTAssertEqual(MenuBarUsageStats(counters: counters).line, "\(1_200.formatted()) keystrokes saved (24%) · 75% of Tabs kept")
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

    /// Counters saved before the keystroke fields existed still load, their retired fields ignored.
    func testOlderSavedCountersStillLoad() {
        let defaults = IsolatedUserDefaults.make()
        defaults.set(Data(#"{"generated":3,"shown":2,"acceptedSuggestions":1,"tabbedWordsJudged":4,"suppressedByReason":{}}"#.utf8),
                     forKey: Self.countersKey)
        let store = SuggestionQualityMetricsStore(userDefaults: defaults)
        XCTAssertEqual(store.counters.generated, 3)
        XCTAssertEqual(store.counters.shown, 2)
        XCTAssertEqual(store.counters.keystrokesPressed, 0)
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
