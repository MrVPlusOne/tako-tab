import Foundation

/// Generation limits and user-selected behavior shared by request construction and every backend.
/// These values are immutable snapshots so asynchronous work cannot observe settings changing mid-request.

/// How long a suggestion may be. The ghost shows the whole words that fit within `tokenLimit` model
/// tokens from the caret, always at least one word: tokens rather than words, so a degenerate very
/// long word cannot fill the field. With a `certaintyFloor` above zero it also ends before the word
/// that would take the joint probability of what is shown, counted from the caret, below the floor
/// (`SuggestionWindow`). One generation decodes further than it shows, and accepted words reveal
/// the next ones without changing them (`ActiveSuggestionSession`).
struct SuggestionLength: Equatable, Hashable, Sendable {
    let tokenLimit: Int
    /// Zero turns the certainty cutoff off.
    let certaintyFloor: Double

    static let tokenLimits = 1...32
    /// The retired word-count presets as token limits, so a saved preset carries over
    /// (`SuggestionSettingsStore`). "3-7" predates the 2-4 and 4-7 split.
    static let presetTokenLimits = ["1": 3, "2-4": 6, "3-7": 10, "4-7": 10, "7-12": 16, "12-20": 26]

    init(tokenLimit: Int, certaintyFloor: Double = 0) {
        self.tokenLimit = min(max(tokenLimit, Self.tokenLimits.lowerBound), Self.tokenLimits.upperBound)
        self.certaintyFloor = certaintyFloor.isFinite ? min(max(certaintyFloor, 0), 0.95) : 0
    }

    /// Tokens decoded past what may be shown: enough to finish a word the limit cuts off and to have
    /// about one more word ready when a Tab slides the window. Most suggestions get no Tab at all
    /// (71% in the round-10 log), so more is decoded only once accepts show the user is taking
    /// words (`SuggestionCoordinator.refillIfRunningLow`), from the real caret so the prompt cache
    /// stays on typed text.
    static let lookaheadTokens = 3

    /// Tokens one generation decodes.
    var decodeTokens: Int { tokenLimit + Self.lookaheadTokens }

    /// The length cue for instruction-following backends, in words (about four tokens per three).
    var promptInstruction: String {
        let words = max(1, tokenLimit * 3 / 4)
        return words == 1 ? "Return only the next word." : "Return only the next \(words) words or fewer."
    }

    var compactLabel: String { "\(tokenLimit) tok" }
}

/// Persisted indicator mode values. Only `hidden` and `fieldEdgeIcon` are active;
/// the enum exists so UserDefaults round-trips through a stable raw value.
enum ActivationIndicatorMode: String, Equatable, Hashable, Sendable {
    case hidden
    case fieldEdgeIcon
}

/// Runtime knobs for the inline-completion pipeline.
/// Keeping these in one struct makes it easier to reason about product defaults versus
/// experimental tuning without scattering magic numbers through the coordinator.
struct SuggestionConfiguration: Equatable, Sendable {
    let maxPredictionTokens: Int
    let debounceMilliseconds: Int
    let temperature: Double
    let topK: Int
    let topP: Double
    let minP: Double
    let repetitionPenalty: Double
    /// Optional explicit seed for deterministic llama sampling.
    /// Production leaves this nil so LlamaRuntimeCore supplies its stable default seed.
    /// Tests and microbenches can override it to compare sampler state across cache paths.
    let randomSeed: UInt32?
    let maxPrefixWords: Int
    let maxPrefixCharacters: Int
    /// Foundation Models has a noticeably larger shared context than the local llama path, so the
    /// FM-selected request gets a separate (larger) prefix budget. Setting this above the llama
    /// caps avoids crowding instructions while keeping the local-continuation focus.
    let maxPrefixWordsFoundationModel: Int
    let maxPrefixCharactersFoundationModel: Int
    let maxSuffixCharacters: Int
    /// Estimated-token ceiling for the llama prompt (preface + prefix). Derived from the runtime's
    /// per-sequence context window minus the output budget and a safety margin, so the renderer
    /// truncates against what the model can actually hold instead of a flat character guess that
    /// misjudges code, CJK, and punctuation-heavy text.
    let llamaPromptTokenBudget: Int
    /// Shipped first-launch default for the user's saved profile.
    /// `SuggestionSettingsModel` persists the user's real preference; configuration only provides
    /// the app's starting value for a fresh install.
    let defaultUserName: String?
    let defaultSuggestionTokenLimit: Int

    let focusPollIntervalMilliseconds: Int

    /// Output reserve built into the configured llama prompt budget. It covers the decode of a
    /// 24-token suggestion with room to spare; a request that asks for more has the excess taken
    /// out of its own prompt (`SuggestionRequestFactory.promptTokenBudget`).
    static let llamaPromptOutputCeilingTokens = 50
    /// Margin for BOS plus token-estimator error; the estimator skews conservative, so real
    /// prompts land under the derived budget.
    static let llamaPromptSafetyMarginTokens = 64
    /// The per-sequence KV capacity minus the output ceiling and safety margin. Computed from
    /// `LlamaRuntimeConfiguration.default` so the two constants cannot drift apart silently.
    static var derivedLlamaPromptTokenBudget: Int {
        Int(LlamaRuntimeConfiguration.default.contextWindowTokens)
            - llamaPromptOutputCeilingTokens
            - llamaPromptSafetyMarginTokens
    }

    /// The configuration shipped by the app today.
    /// These are product defaults, not temporary debug overrides.
    static let standard = SuggestionConfiguration(
        // Floor for the per-request token budget (see SuggestionRequestFactory.activeMaxPredictionTokens),
        // below the smallest length's decode so the length governs.
        maxPredictionTokens: 5,
        // Aggressive debounce: 20ms keeps time-to-first-suggestion low while still collapsing
        // bursts (superseded generations are cancelled; the host-publish poll absorbs AX lag).
        debounceMilliseconds: 20,
        // Low temperature keeps inline completions stable and less likely to drift.
        temperature: 0.1,
        topK: 20,
        topP: 0.7,
        minP: 0.08,
        repetitionPenalty: 1.025,
        randomSeed: nil,
        // The llama prefix window is bounded by the token budget below (what the model's context
        // can hold after the preface), not by a word cap: a 150-word cap left most of a long
        // document out of the prompt, and the model's sense of the topic with it. The caps here
        // only stop pathological fields (a megabyte of log text) from being windowed each poll.
        // Latency honesty: dense and sliding-window models (Gemma, via the native `swa_full`
        // cache) prefill the window once per field, and every keystroke after that decodes only
        // the delta. Hybrid/recurrent catalog models restore from a near-caret checkpoint and
        // re-prefill when an edit lands before it, so there the wider window costs prefill only
        // in long-document sessions, which is exactly where it buys quality.
        maxPrefixWords: 2400,
        maxPrefixCharacters: 14000,
        // Apple's on-device model has a 4096-token shared context. Even with instructions plus
        // visual context, there is room to send ~3x the llama window before crowding
        // the prompt, and the extra surrounding sentences materially help mid-thought completions.
        maxPrefixWordsFoundationModel: 150,
        maxPrefixCharactersFoundationModel: 2500,
        maxSuffixCharacters: 192,
        // Derived from the runtime constant so a context-window change can never silently
        // desynchronize the prompt budget from the KV capacity the model actually has.
        llamaPromptTokenBudget: SuggestionConfiguration.derivedLlamaPromptTokenBudget,
        // Seed the profile settings with lightweight defaults on first launch. No name until the
        // user sets one: the prompt signs with it after a valediction (`SignOffCue`), and the
        // endpoint backend can carry that prompt off the Mac, so a real name is an explicit opt-in
        // and a placeholder would sign every user's mail with someone else's name.
        defaultUserName: nil,
        // Short by default: at ~15-20 ms per generated token on a 2-4B model, a long suggestion
        // spends most of each request decoding words the user rarely keeps. Eight tokens is three
        // to six English words (Jiayi's choice, Dec 4, over six); accepted words reveal the ones
        // decoded behind them, and the first word shows as soon as it is decoded.
        defaultSuggestionTokenLimit: 8,
        focusPollIntervalMilliseconds: 50
    )
}
