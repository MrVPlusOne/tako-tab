import Foundation
import XCTest
@testable import Cotabby

/// The ghost end-to-end scenario (`GhostTypingScenario`) in process: the production coordinator and
/// the real local model, with a simulated field standing in for the host app, the keyboard and the
/// ghost window. It needs no keyboard focus, so it runs in the background while the Mac is in use.
///
/// The field behaves like a host: a key reaches the coordinator first, as through Cotabby's event
/// tap, and the field publishes its new text a moment later, as Accessibility does. Tab takes the
/// same path as a real Tab, and what Cotabby inserts lands in the field the same way. Not covered:
/// real Accessibility reads and their app quirks, event-tap ordering, insertion into a real app, and
/// how the ghost is drawn; `scripts/e2e/run_ghost_e2e.sh` runs the same scenario with real keystrokes
/// for those.
///
/// Opt-in. Run `-only-testing:CotabbyTests/GhostTypingEndToEndTests` with
/// `TEST_RUNNER_COTABBY_GHOST_E2E_MODEL=<gguf>`, and optionally `..._TOKEN_LIMIT` (default 6),
/// `..._STREAM=1` (stream while generating), `..._KEY_MS` (between keys, default 90), `..._PHRASES=<n>`,
/// `..._SCRIPT=chinese` or `mixed` (Chinese, or Chinese with English words, typed through a simulated
/// input method) and
/// `..._OUT=<report.json>`. Use a Release build: Debug decodes too slowly to type against.
@MainActor
final class GhostTypingEndToEndTests: SuggestionCoordinatorRigTestCase {
    func testTypingScenarioShowsWholeStableGhosts() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let modelPath = environment["COTABBY_GHOST_E2E_MODEL"] else {
            throw XCTSkip("Set TEST_RUNNER_COTABBY_GHOST_E2E_MODEL to a GGUF model to run the ghost end-to-end test")
        }
        let model = URL(fileURLWithPath: modelPath)
        let defaults = LlamaRuntimeConfiguration.default
        let manager = LlamaRuntimeManager(
            configuration: LlamaRuntimeConfiguration(
                runtimeDirectoryPath: model.deletingLastPathComponent().path, preferredModelNames: [model.lastPathComponent],
                contextWindowTokens: defaults.contextWindowTokens, batchSize: defaults.batchSize, gpuLayerCount: defaults.gpuLayerCount
            ),
            runtimeLocator: BundledRuntimeLocator()
        )
        try await manager.prepare()
        defer { manager.shutdownSync(timeoutSeconds: 5) }

        let engine = GenerationLog(engine: LlamaSuggestionEngine(runtimeManager: manager))
        let script: GhostTypingScript = switch environment["COTABBY_GHOST_E2E_SCRIPT"] {
        case "chinese": .chinese
        case "mixed": .mixed
        default: .english
        }
        // The user's own settings where they shape what the ghost shows.
        let rig = retained(makeCoordinatorRig(
            snapshot: SimulatedGhostField.snapshot(script.prefill),
            settingsSnapshot: CotabbyTestFixtures.settingsSnapshot(
                suggestionTokenLimit: environment["COTABBY_GHOST_E2E_TOKEN_LIMIT"].flatMap(Int.init) ?? 6,
                debounceMilliseconds: 20,
                showsNextWordOnlyWhileTyping: true
            ),
            // The app answers from typing history before the model, as it does in the user's app.
            generationEngine: TypingHistoryPhraseEngine(wrapping: engine, history: ScenarioHistory(), engineKind: { .llamaOpenSource })
        ))
        rig.visualContext.excerptValue = "Notes from Thursday's sync. Onboarding flow launch checklist: welcome screen copy, analytics events."
        if script.usesInputMethod { rig.coordinator.composingInputSourceProvider = { true } }
        let field = SimulatedGhostField(rig: rig, text: script.prefill, reportsMarkedText: script.reportsMarkedText)
        let phraseLimit = environment["COTABBY_GHOST_E2E_PHRASES"].flatMap(Int.init)
        let typingInterval = environment["COTABBY_GHOST_E2E_KEY_MS"].flatMap(Double.init).map { $0 / 1000 } ?? 0.09
        let report = await GhostTypingScenario(
            surface: field, script: script, phraseLimit: phraseLimit, typingInterval: typingInterval,
            fullGhostDelay: Double(SuggestionCoordinator.typingPauseBeforeFollowingWords) / 1000
        ).run()
        rig.coordinator.stop()

        print(report.summary)
        if let outputPath = environment["COTABBY_GHOST_E2E_OUT"] {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(report).write(to: URL(fileURLWithPath: outputPath))
            try report.summary.write(toFile: outputPath + ".txt", atomically: true, encoding: .utf8)
            try engine.lines.joined(separator: "\n").write(toFile: outputPath + ".generations.txt", atomically: true, encoding: .utf8)
        }
        XCTAssertTrue(report.passed, report.summary)
    }
}

/// Typing history that knows how one of the scenario's sentences goes on, the way the user's own history
/// answered "me try to type" after "Ok let " in the keyboard run.
@MainActor
private final class ScenarioHistory: SuggestionHistoryProviding {
    func historyExamples(for context: FocusedInputContext, engine: SuggestionEngineKind) -> [String] { [] }

    func phraseContinuation(for request: SuggestionRequest, engine: SuggestionEngineKind) -> String? {
        request.context.precedingText.hasSuffix("Ok let ") ? "me try to type" : nil
    }
}

/// Forwards to the real engine and notes each answer, so a failed check can be traced to what the
/// model returned (`..._OUT` writes them next to the report).
@MainActor
private final class GenerationLog: SuggestionGenerating {
    private let engine: LlamaSuggestionEngine
    private(set) var lines: [String] = []

    init(engine: LlamaSuggestionEngine) { self.engine = engine }

    func generateSuggestion(for request: SuggestionRequest) async throws -> SuggestionResult {
        try await generateSuggestion(for: request, onPartial: nil)
    }

    func generateSuggestion(
        for request: SuggestionRequest, onPartial: (@MainActor (SuggestionResult) -> Void)?
    ) async throws -> SuggestionResult {
        let start = Date()
        do {
            let result = try await engine.generateSuggestion(for: request, onPartial: onPartial)
            note("generate", request.prefixText, result, since: start)
            return result
        } catch {
            lines.append("generate …\(request.prefixText.suffix(30).debugDescription) failed: \(error)")
            throw error
        }
    }

    func resetCachedGenerationContext() async { await engine.resetCachedGenerationContext() }
    func prewarm(for request: SuggestionRequest) async { await engine.prewarm(for: request) }

    func continueSuggestion(_ continuation: SuggestionContinuation, maxTokens: Int) async -> SuggestionResult? {
        let start = Date()
        let result = await engine.continueSuggestion(continuation, maxTokens: maxTokens)
        if let result {
            note("refill", continuation.request.prefixText, result, since: start)
        } else {
            lines.append("refill …\(continuation.request.prefixText.suffix(30).debugDescription) -> nil")
        }
        return result
    }

    func pinyinSuggestion(for request: SuggestionRequest, keys: String, scheme: PinyinScheme) async throws
        -> PinyinSuggestionOutput? {
        try await engine.pinyinSuggestion(for: request, keys: keys, scheme: scheme)
    }

    private func note(_ kind: String, _ prefix: String, _ result: SuggestionResult, since start: Date) {
        lines.append(String(
            format: "%@ %4.0f ms …%@ -> raw %@ text %@ tokens %d open %@", kind, Date().timeIntervalSince(start) * 1000,
            prefix.suffix(30).debugDescription, result.rawText.debugDescription, result.text.debugDescription,
            result.tokens.count, result.reachedTokenLimit ? "yes" : "no"
        ))
    }
}

/// A host field for the coordinator rig: it holds the text, publishes each edit to the focus
/// provider shortly after the key that made it, applies what Cotabby inserts, and records every
/// ghost the coordinator presents.
@MainActor
final class SimulatedGhostField: GhostTypingSurface {
    /// How long a host takes to publish an edit through Accessibility after the key event.
    private static let publishDelayNanoseconds: UInt64 = 15_000_000
    /// Between the keys that spell a word in an input method.
    private static let compositionKeyNanoseconds: UInt64 = 40_000_000

    private let rig: CoordinatorRig
    private let reportsMarkedText: Bool
    private var appliedInsertions = 0
    private(set) var presentations: [GhostPresentation] = []
    private(set) var textBeforeCaret: String

    init(rig: CoordinatorRig, text: String, reportsMarkedText: Bool = true) {
        self.rig = rig
        self.reportsMarkedText = reportsMarkedText
        textBeforeCaret = text
        // The coordinator installed its own handler when it was built; record, then pass it on.
        let coordinatorHandler = rig.overlayController.onStateChange
        rig.overlayController.onStateChange = { [weak self] state in
            if case .visible(let text, _, _) = state {
                self?.presentations.append(GhostPresentation(
                    time: Date().timeIntervalSince1970, text: text, ends: rig.coordinator.shownSuggestionEnds,
                    cut: rig.coordinator.shownSuggestionIsCutAtLimit
                ))
            } else {
                self?.presentations.append(GhostPresentation(time: Date().timeIntervalSince1970, text: nil))
            }
            coordinatorHandler?(state)
        }
    }

    /// A Tab held while Cotabby waits for more words inserts later, from a task; this picks it up.
    func refresh() {
        applyInsertions()
    }

    func press(_ character: Character) async throws {
        _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: String(character)))
        textBeforeCaret.append(character)
        publishSoon()
    }

    func pressTab() async throws {
        let consumed = rig.coordinator.handleInputEvent(
            CotabbyTestFixtures.inputEvent(kind: .acceptance, keyCode: 48, characters: "\t")
        )
        if !consumed {
            textBeforeCaret.append("\t")
            publishSoon()
        }
        applyInsertions()
    }

    /// An input method: one key per character composes the word, the field showing the letters as
    /// marked text, then a key commits it: Space for a Chinese word, Return for English letters.
    /// Punctuation, digits and spaces go in as typed, as a Chinese input method types them.
    func commit(_ word: String) async throws {
        guard GhostTypingScript.isComposed(word) else {
            for character in word { try await press(character) }
            return
        }
        let isChinese = word.contains(where: GhostTypingScript.isSpaceless)
        var spelling = ""
        for character in word {
            let key = isChinese ? "x" : String(character)
            spelling += key
            _ = rig.coordinator.handleInputEvent(CotabbyTestFixtures.inputEvent(kind: .textMutation, characters: key))
            publishSoon(composing: spelling)
            try await Task.sleep(nanoseconds: Self.compositionKeyNanoseconds)
        }
        _ = rig.coordinator.handleInputEvent(isChinese
            ? CotabbyTestFixtures.inputEvent(kind: .textMutation, keyCode: 49, characters: " ")
            : CotabbyTestFixtures.inputEvent(kind: .returnKey, keyCode: 36))
        textBeforeCaret += word
        publishSoon()
    }

    private func applyInsertions() {
        let chunks = rig.inserter.insertedChunks
        guard chunks.count > appliedInsertions else { return }
        textBeforeCaret += chunks[appliedInsertions...].joined()
        appliedInsertions = chunks.count
        publishSoon()
    }

    /// The field as Accessibility reports it: a multi-line text area with the caret at the end, after
    /// `composing`, the input method's marked text, when there is any.
    static func snapshot(_ text: String, composing: String = "") -> FocusedInputSnapshot {
        CotabbyTestFixtures.focusedInputSnapshot(
            role: "AXTextArea", precedingText: text + composing,
            hostMarkedTextRange: composing.isEmpty ? nil : NSRange(location: text.utf16.count, length: composing.utf16.count)
        )
    }

    /// Publishes the text as it is now after the host's delay, the way the focus poll would see it.
    /// A field that reports no marked text shows the composing letters as plain text.
    private func publishSoon(composing: String = "") {
        let text = textBeforeCaret
        let marked = reportsMarkedText
        Task { @MainActor [rig] in
            try? await Task.sleep(nanoseconds: Self.publishDelayNanoseconds)
            rig.publishFocusedInput(marked
                ? Self.snapshot(text, composing: composing)
                : CotabbyTestFixtures.focusedInputSnapshot(role: "AXTextArea", precedingText: text + composing))
        }
    }
}
