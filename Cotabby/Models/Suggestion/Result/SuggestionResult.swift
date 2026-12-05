import Foundation

/// Backend-independent generation output returned to the suggestion coordinator.

/// The engine's normalized response, including raw model text for debugging.
struct SuggestionResult: Equatable, Sendable {
    let generation: UInt64
    let rawText: String
    let text: String
    let latency: TimeInterval
    /// Raw value of the `CompletionSuppressionReason` that emptied `text`, when one applies.
    /// Carried as a string so the coordinator's quality accounting never needs the normalizer
    /// type, and so engine-specific reasons can ride along without enum churn. The explicit
    /// initializer default keeps existing call sites compiling unchanged.
    let suppressionReason: String?
    /// True when `text` is exact text following the request's preceding text, leading space
    /// included. A base completion model writes its own word boundary, so a completion that starts
    /// without a space continues the word before the caret ("1" + "50K" is 150K). Instruct and chat
    /// engines drop leading spaces, so their results leave this false and `GhostSpaceBoundary`
    /// decides from the characters on either side instead.
    let spacingIsExact: Bool
    /// Token-level record of the generation for the completion log (llama engine only, and only
    /// while recording is on).
    var trace: GenerationTrace?
    /// The generated tokens with their probabilities (llama engine only), for the ghost's token
    /// count (see `SuggestionWindow`). Other engines leave it empty and their
    /// text is counted by estimate.
    var tokens: [GenerationTrace.Token] = []
    /// True when decoding ran to its token budget, so the text may stop mid-word and more could
    /// follow (`ActiveSuggestionSession.isOpen`).
    var reachedTokenLimit = false
    /// How to keep decoding this suggestion from the model's own last token (llama engine, when
    /// `reachedTokenLimit`).
    var continuation: SuggestionContinuation?
    /// For a refill: true when it resumed the model's held state, false when it read the
    /// suggestion's tokens again because the engine had been used since.
    var resumedInPlace = false
    /// When the first complete word was decoded (llama engine, streamed requests).
    var firstWordLatency: TimeInterval?
    /// True for a phrase from the user's typing history (`TypingHistoryPhraseEngine`). It ends
    /// where that history did, so the model's words after it are prepared to keep the ghost going.
    var isHistoryPhrase = false

    // This immutable Sendable value is also constructed by pure candidate-reconciliation rules.
    // Construction needs no UI actor; engine delivery and presentation remain main-actor owned.
    nonisolated init(
        generation: UInt64,
        rawText: String,
        text: String,
        latency: TimeInterval,
        suppressionReason: String? = nil,
        spacingIsExact: Bool = false
    ) {
        self.generation = generation
        self.rawText = rawText
        self.text = text
        self.latency = latency
        self.suppressionReason = suppressionReason
        self.spacingIsExact = spacingIsExact
    }
}

/// A suggestion's place in its decode, for refills: the token-level state (`GenerationContinuation`),
/// the request whose prompt stays frozen for the suggestion's life, and the engine's normalized
/// text of everything decoded so far, against which a refill's added text is measured.
nonisolated struct SuggestionContinuation: Equatable, Sendable {
    let generation: GenerationContinuation
    let request: SuggestionRequest
    let normalizedText: String
}
