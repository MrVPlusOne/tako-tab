import Foundation

/// File overview:
/// What one llama generation did, token by token, for the completion log
/// (`CompletionLogRecorder`): each generated piece with its probability under the model's raw
/// distribution, the token the certainty stop turned away, why decoding stopped, and how much of
/// the prompt came from the cache. Recorded only when the completion log is on.
nonisolated struct GenerationTrace: Codable, Equatable, Sendable {
    nonisolated struct Token: Codable, Equatable, Sendable {
        let text: String
        let probability: Double
        /// When the text through this token had been decoded, counted from the request's start;
        /// nil where it was not timed (refills, older records).
        var milliseconds: Int?
    }

    var tokens: [Token] = []
    /// The token the retired decode-time certainty stop declined, in older records.
    var rejected: Token?
    var stopReason = ""
    var promptTokens = 0
    var reusedPromptTokens = 0
    /// Why the prompt was read in full instead of reused from the cache, when it was.
    var rebuildReason: String?
    /// The certainty cutoff in force when the suggestion was shown (see `SuggestionWindow`).
    var certaintyFloor = 0.0
}

/// Accumulates a `GenerationTrace` inside the decode loop. A disabled trace ignores every call, so
/// the loop records unconditionally without branching on the setting.
nonisolated struct DecodeTrace {
    private var trace: GenerationTrace?

    init(enabled: Bool, options: LlamaGenerationOptions) {
        guard enabled else { return }
        trace = GenerationTrace(certaintyFloor: options.sequenceProbabilityFloor)
    }

    mutating func accept(_ text: String, logprob: Float) {
        trace?.tokens.append(.init(text: text, probability: exp(Double(logprob))))
    }

    func finished(stopReason: String) -> GenerationTrace? {
        guard var trace else { return nil }
        trace.stopReason = stopReason
        return trace
    }
}
