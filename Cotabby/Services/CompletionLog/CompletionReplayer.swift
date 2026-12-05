import Foundation

/// File overview:
/// Reruns a logged completion's prompt with other settings, or an edited prompt, on the model that
/// is loaded now, and stores the result on the record for side-by-side comparison. Replays share the
/// live runtime, so the next live suggestion may rebuild its prompt cache once.
@MainActor
final class CompletionReplayer {
    // Deinit runs off the main actor: see `OverlayController` on the macOS 15 back-deploy abort.
    nonisolated deinit {}

    struct Request {
        var tokenLimit: Int
        var maxTokens: Int
        /// Nil replays the recorded prompt.
        var editedPrompt: String?
    }

    private let runtimeManager: LlamaRuntimeManager
    private let store: CompletionLogStore

    init(runtimeManager: LlamaRuntimeManager, store: CompletionLogStore) {
        self.runtimeManager = runtimeManager
        self.store = store
    }

    func replay(_ recordID: String, with request: Request) async throws {
        guard let record = store.record(withID: recordID) else { return }
        var options = LlamaGenerationOptions(
            maxPredictionTokens: request.maxTokens,
            temperature: record.settings.temperature,
            topK: record.settings.topK,
            topP: record.settings.topP,
            minP: record.settings.minP,
            repetitionPenalty: record.settings.repetitionPenalty,
            seed: 42
        )
        options.singleLine = true
        options.recordsTrace = true
        let started = Date()
        let output = try await runtimeManager.generate(
            prompt: request.editedPrompt ?? record.prompt, options: options, onPartialRawText: nil
        )
        // What the ghost would show of it: the same window a live suggestion gets.
        let text = output.text.trimmingCharacters(in: .newlines)
        let shown = SuggestionWindow.visibleText(
            in: text, from: 0, tokens: SuggestionToken.spans(for: text, from: output.tokens),
            length: SuggestionLength(tokenLimit: request.tokenLimit),
            isOpen: output.reachedTokenLimit
        )
        let replay = CompletionRecord.Replay(
            createdAt: Date(), model: runtimeManager.currentModelFilename,
            tokenLimit: request.tokenLimit,
            maxTokens: request.maxTokens, editedPrompt: request.editedPrompt,
            raw: output.text, shown: shown,
            latencyMilliseconds: Int(Date().timeIntervalSince(started) * 1000), trace: output.trace
        )
        store.update(recordID) { $0.replays.append(replay) }
    }
}
