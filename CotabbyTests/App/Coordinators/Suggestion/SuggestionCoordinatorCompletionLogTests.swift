import Combine
import XCTest
@testable import Cotabby

/// The completion log through the real coordinator: Tabs reach the record of the suggestion they
/// were taken from, and a word taken with Tab and deleted right after is judged as removed once
/// the user has written past the suggestion.
final class SuggestionCoordinatorCompletionLogTests: SuggestionCoordinatorRigTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    func test_aWordTabbedThenDeletedIsRecordedAsRemoved() async throws {
        let store = CompletionLogStore(directory: directory)
        let defaults = IsolatedUserDefaults.make()
        defaults.set(true, forKey: CotabbyDebugOptions.recordingDefaultsKey)
        let recorder = CompletionLogRecorder(store: store, focusPublisher: Empty().eraseToAnyPublisher(), defaults: defaults)
        var judged: [TabKeystrokeSavings] = []
        recorder.onTabsJudged = { savings, _, _ in judged.append(savings) }
        let typed = "I've already manually"
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: typed), completionLog: recorder
        ))
        rig.engine.resultProvider = { request in
            SuggestionResult(generation: request.generation, rawText: " set the defaults", text: " set the defaults", latency: 0.01)
        }
        rig.coordinator.schedulePrediction()
        await waitUntil("Suggestion never became ready") { rig.coordinator.state == .ready }
        await waitUntil("The completion was never recorded") { !store.records.isEmpty }

        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks, [" set", " the", " defaults"])

        // The user deletes "defaults" and writes on differently.
        for text in [typed + " set the defaults", typed + " set the", typed + " set the it to work again."] {
            recorder.observe(CotabbyTestFixtures.focusedInputSnapshot(precedingText: text))
        }

        let record = try XCTUnwrap(store.records.first)
        XCTAssertEqual(record.outcome.acceptedText, " set the defaults")
        XCTAssertEqual(record.outcome.tabbedSpans?.count, 3)
        XCTAssertEqual(record.outcome.typedNext, " set the it to work again.")
        XCTAssertEqual(record.parts.map(\.outcome), [.accepted, .accepted, .removed])
        XCTAssertEqual(judged, [TabKeystrokeSavings(tabPresses: 3, keptTabPresses: 2, keptCharacters: 9)])
        XCTAssertEqual(rig.coordinator.qualityMetricsStore.counters.total.keystrokesPressed, 3, "each accepting Tab")
    }
}
