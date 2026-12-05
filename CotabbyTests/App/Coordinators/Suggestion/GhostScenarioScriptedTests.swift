import Foundation
import XCTest
@testable import Cotabby

/// The ghost scenario (`GhostTypingScenario`) against the real coordinator and llama engine, with a
/// scripted model (`ScriptedLlamaRuntime`) in place of the GGUF, so its checks run in the ordinary
/// suite: shown words only grow, typing through and Tab keep the rest of the ghost, one Tab takes
/// one word and exactly what was shown, a used-up ghost refills, and settled ghosts are longer than
/// one word. The scripted model gets some carets wrong on purpose, so diverging also happens.
///
/// The keyboard run (`scripts/e2e/run_ghost_e2e.sh`) and the opt-in in-process run with a real
/// model (`GhostTypingEndToEndTests`) check the same scenario against real model output and timing.
@MainActor
final class GhostScenarioScriptedTests: SuggestionCoordinatorRigTestCase {
    func testEnglishWithStreamingOff() async {
        await run(.english, phrases: 4, streaming: false, seed: 1)
    }

    func testEnglishWithAnimatedStreaming() async {
        await run(.english, phrases: 3, streaming: true, seed: 2)
    }

    /// Typed through an input method, as Jiayi types Chinese: every offer is taken by Tab.
    func testChineseThroughInputMethod() async {
        // Known failure until suggestions grow and refill through one path: a cached suggestion
        // restored after an input-method commit can leave an empty, open session that nothing refills.
        XCTExpectFailure("A restored open suggestion can show nothing after an input-method commit", strict: false)
        await run(.chinese, phrases: nil, streaming: false, seed: 3)
    }

    private func run(_ script: GhostTypingScript, phrases: Int?, streaming: Bool, seed: UInt64) async {
        let document = script.prefill + script.sentences.map { script.separator + $0.replacingOccurrences(of: "|", with: "") }.joined()
        let runtime = ScriptedLlamaRuntime(document: document, seed: seed)
        let rig = retained(makeCoordinatorRig(
            snapshot: SimulatedGhostField.snapshot(script.prefill),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(
                suggestionTokenLimit: 8,
                debounceMilliseconds: 20,
                streamSuggestionsWhileGenerating: streaming,
                predictAheadWhileTyping: true
            ),
            generationEngine: LlamaSuggestionEngine(runtimeManager: runtime)
        ))
        let field = SimulatedGhostField(rig: rig, text: script.prefill)
        let report = await GhostTypingScenario(
            surface: field, script: script, phraseLimit: phrases, typingInterval: 0.03, timeScale: 0.5
        ).run()
        rig.coordinator.stop()
        guard !report.passed else { return }
        let steps = report.steps.map { "\($0.kind) \($0.shownBefore.debugDescription) +\($0.input.debugDescription) -> \($0.shownAfter.debugDescription)" }
        var lines = [report.summary, "Steps:"] + steps
        lines += ["Model:"] + runtime.log
        lines += ["Last hides:"] + rig.overlayController.hideReasons.suffix(12)
        XCTFail(lines.joined(separator: "\n"))
    }
}
