import Foundation
import XCTest
@testable import Cotabby

/// One Tab takes one Chinese word, from the report that a Tab after "看一下这" took several
/// characters of "个模型，然后把这个模型上传到" at once, and Chinese streams word by word like English.
@MainActor
final class SuggestionChineseUnitTests: SuggestionCoordinatorRigTestCase {
    private static let preceding = "load 到 bambu studio里面，看一下这"
    private static let completion = "个模型，然后把这个模型上传到"
    private static let tokens = ["个", "模型", "，", "然后", "把", "这个", "模型", "上传", "到"]

    func testEachTabTakesOneChineseWord() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: Self.preceding),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(suggestionTokenLimit: 8, debounceMilliseconds: 1)
        ))
        rig.engine.resultProvider = { request in
            var result = SuggestionResult(
                generation: request.generation, rawText: Self.completion, text: Self.completion, latency: 0.01, spacingIsExact: true
            )
            result.tokens = Self.tokens.map { GenerationTrace.Token(text: $0, probability: 1) }
            return result
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.interactionState.activeSession != nil }

        var field = Self.preceding
        var inserted: [String] = []
        for _ in 0..<4 {
            let before = rig.inserter.insertedChunks.count
            XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
            let chunk = rig.inserter.insertedChunks.dropFirst(before).joined()
            inserted.append(chunk)
            field += chunk
            rig.setFocusedInput(CotabbyTestFixtures.focusedInputSnapshot(precedingText: field))
        }
        XCTAssertEqual(inserted, ["个", "模型", "，然后", "把"])
    }

    /// With streaming off, each finished word shows as soon as it is decoded (the half-decoded last
    /// one waits), in Chinese as in English.
    func testChinesePartialsShowFinishedWords() async {
        // Known failure until the buffer trim and the window share one unit definition: the trim cuts
        // a Chinese partial back to its first word, which the open window then holds back.
        XCTExpectFailure("A Chinese partial shows nothing until the final result", strict: false)
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: Self.preceding),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(
                suggestionTokenLimit: 8, debounceMilliseconds: 1, streamSuggestionsWhileGenerating: false
            )
        ))
        rig.engine.partialTexts = ["个模", "个模型，然后"]
        let gate = AsyncGate()
        rig.engine.resultProvider = { request in
            await gate.wait()
            return SuggestionResult(
                generation: request.generation, rawText: Self.completion, text: Self.completion, latency: 0.01, spacingIsExact: true
            )
        }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.overlayController.shownTexts.contains { $0.hasPrefix("个模型") } }
        XCTAssertFalse(rig.overlayController.shownTexts.contains("个模型，然后"), "the last word of a partial may still grow")
        gate.open()
    }
}

/// Holds an async caller until `open()`, so a test can look at the state partials left behind before
/// the final result lands.
@MainActor
final class AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}
