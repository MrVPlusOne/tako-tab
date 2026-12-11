import Foundation

/// File overview:
/// Reruns a logged completion with other settings, an edited prompt or another installed model,
/// and stores the result on the record for side-by-side comparison.
///
/// A replay never reuses the recorded tokens: it renders the prompt again from the record's prompt
/// source, in the format the chosen model reads (fill-in-the-middle only when the record used it and
/// the model has infill tokens), and that model tokenizes it with its own vocabulary and infill
/// tokens. A replay on the model in use shares the live runtime, so the next live suggestion may
/// rebuild its prompt cache once. Another model is loaded beside it for the one replay and released
/// after, so live suggestions keep their model; the two take both models' memory meanwhile.
@MainActor
final class CompletionReplayer {
    // Deinit runs off the main actor: see `OverlayController` on the macOS 15 back-deploy abort.
    nonisolated deinit {}

    struct Request {
        var tokenLimit: Int
        var maxTokens: Int
        /// Nil replays the recorded prompt.
        var editedPrompt: String?
        /// File name of the installed model to run it on; nil for the model in use.
        var model: String?
    }

    private let runtimeManager: LlamaRuntimeManager
    private let store: CompletionLogStore
    private var isReplaying = false

    init(runtimeManager: LlamaRuntimeManager, store: CompletionLogStore) {
        self.runtimeManager = runtimeManager
        self.store = store
    }

    /// The models a replay can pick from: every installed model.
    var installedModels: [RuntimeModelOption] { runtimeManager.availableModels }
    /// File name of the model live suggestions use.
    var currentModel: String? { runtimeManager.currentModelFilename }

    func replay(_ recordID: String, with request: Request) async throws {
        guard let record = store.record(withID: recordID) else { return }
        // One at a time: a second replay on another model would unload the first one's model.
        guard !isReplaying else { throw LlamaRuntimeError.unavailable("Another replay is still running.") }
        isReplaying = true
        defer { isReplaying = false }

        let runtime = try await preparedRuntime(for: request.model)
        defer { if runtime !== runtimeManager { runtime.stop() } }
        let prompt = try Self.prompt(
            for: record, editedPrompt: request.editedPrompt, fillInTheMiddleAvailable: runtime.supportsFillInTheMiddle
        )
        let isFillInTheMiddle = FillInTheMiddlePrompt.isFillInTheMiddle(prompt)
        var options = LlamaGenerationOptions(
            maxPredictionTokens: request.maxTokens,
            temperature: record.settings.temperature,
            topK: record.settings.topK,
            topP: record.settings.topP,
            minP: record.settings.minP,
            repetitionPenalty: record.settings.repetitionPenalty,
            seed: 42
        )
        // The line rules a live single-line request gets (`LlamaSuggestionEngine`): an infill may
        // end at a line break, so it stops there instead of having line breaks masked.
        options.singleLine = !isFillInTheMiddle
        options.endsAtLineBreak = isFillInTheMiddle
        options.forceWordContinuation = MidWordContinuationPolicy.shouldForceContinuation(
            precedingText: record.inputs.typedText, trailingText: record.inputs.textAfterCaret
        )
        options.recordsTrace = true
        let started = Date()
        let raw: String
        let shown: String
        let trace: GenerationTrace?
        if let search = record.pinyin {
            let output = try await runtime.pinyinSuggestion(
                prompt: prompt, keys: search.keys, scheme: search.scheme,
                healsPromptEnd: LlamaSuggestionEngine.pinyinHealsPromptEnd(precedingText: record.inputs.typedText), options: options
            )
            raw = output?.text ?? ""
            shown = output.map(SuggestionCoordinator.pinyinDisplayText) ?? ""
            trace = nil
        } else {
            let output = try await runtime.generate(prompt: prompt, options: options, onPartialRawText: nil)
            // What the ghost would show of it: the same cut and window a live suggestion gets.
            var text = output.text.trimmingCharacters(in: .newlines)
            if isFillInTheMiddle {
                text = FillInTheMiddlePrompt.trimmedBeforeSuffix(text, trailingText: record.inputs.textAfterCaret)
            }
            shown = SuggestionWindow.visibleText(
                in: text, from: 0, tokens: SuggestionToken.spans(for: text, from: output.tokens),
                length: SuggestionLength(tokenLimit: request.tokenLimit),
                isOpen: output.reachedTokenLimit
            )
            raw = output.text
            trace = output.trace
        }
        let replay = CompletionRecord.Replay(
            createdAt: Date(), model: runtime.currentModelFilename,
            tokenLimit: request.tokenLimit,
            maxTokens: request.maxTokens, editedPrompt: request.editedPrompt,
            fillInTheMiddle: isFillInTheMiddle,
            raw: raw, shown: shown,
            latencyMilliseconds: Int(Date().timeIntervalSince(started) * 1000), trace: trace
        )
        store.update(recordID) { $0.replays.append(replay) }
    }

    /// The prompt a replay runs: an edited prompt as written; otherwise the record's prompt rendered
    /// again from its source, in the fill-in-the-middle format only when the record used it and
    /// the model has infill tokens. A record from before prompt sources were kept replays its
    /// prompt as is, which a model without infill tokens cannot read when it is an infill prompt.
    static func prompt(
        for record: CompletionRecord, editedPrompt: String?, fillInTheMiddleAvailable: Bool
    ) throws -> String {
        if let editedPrompt { return editedPrompt }
        if let source = record.promptSource {
            return source.prompt(fillInTheMiddle: source.fillInTheMiddle && fillInTheMiddleAvailable)
        }
        guard fillInTheMiddleAvailable || !FillInTheMiddlePrompt.isFillInTheMiddle(record.prompt) else {
            throw LlamaRuntimeError.unavailable(
                "This model has no fill-in-the-middle tokens, and this record is too old to rebuild its prompt."
            )
        }
        return record.prompt
    }

    /// The loaded runtime for `model`: the live one for the model in use, else a runtime of its
    /// own with that model loaded. A new one each time: its release finishes in the background, and
    /// a runtime reused while that runs could load into a model being freed.
    private func preparedRuntime(for model: String?) async throws -> LlamaRuntimeManager {
        guard let model, model != runtimeManager.currentModelFilename else {
            try await runtimeManager.prepare()
            return runtimeManager
        }
        let runtime = LlamaRuntimeManager()
        try await runtime.selectModel(filename: model)
        return runtime
    }
}
