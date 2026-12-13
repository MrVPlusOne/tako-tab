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
        await assertEachTabTakesOneWord(rawText: Self.completion, tokens: Self.tokens, open: false)
    }

    /// The report's own decode, from Gemma 4 E4B: the caret's "这" was read again as the token "这个",
    /// so the raw output starts at "模型" while the shown text starts at "个", the tokens do not cover
    /// the shown text, and the decode ran to its budget (open, with " 3D" after "到").
    func testEachTabTakesOneChineseWordWithGemmaTokens() async {
        await assertEachTabTakesOneWord(
            rawText: "模型，然后把这个模型上传到 3D",
            tokens: ["模型", "，", "然后", "把", "这个", "模型", "上传", "到", " ", "3", "D"], open: true
        )
    }

    private func assertEachTabTakesOneWord(rawText: String, tokens: [String], open: Bool) async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: Self.preceding),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(suggestionTokenLimit: 8, debounceMilliseconds: 1)
        ))
        rig.engine.resultProvider = { request in
            var result = SuggestionResult(
                generation: request.generation, rawText: rawText, text: Self.completion, latency: 0.01, spacingIsExact: true
            )
            result.tokens = tokens.map { GenerationTrace.Token(text: $0, probability: 1) }
            result.reachedTokenLimit = open
            if open {
                result.continuation = SuggestionContinuation(
                    generation: GenerationContinuation(id: UUID(), promptTokens: [], outputTokens: [], outputBytes: Array(rawText.utf8)),
                    request: request, normalizedText: Self.completion
                )
            }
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
        // A Tab on the noun stops before the proposed clause separator.
        XCTAssertEqual(inserted, ["个", "模型", "，然后", "把"])
    }

    /// With streaming off, each finished word shows as soon as it is decoded (the half-decoded last
    /// one waits), in Chinese as in English.
    func testChinesePartialsShowFinishedWords() async {
        let rig = retained(makeCoordinatorRig(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: Self.preceding),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(
                suggestionTokenLimit: 8, debounceMilliseconds: 1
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
