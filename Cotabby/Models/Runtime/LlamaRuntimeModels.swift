import Foundation

/// File overview:
/// Shared value types for runtime bootstrap, model selection, generation options, and runtime errors.
/// These types keep runtime state serializable, testable, and separate from the service layer.
///
/// Human-readable lifecycle states surfaced to the UI during runtime bootstrap.
enum RuntimeBootstrapState: Equatable, Sendable {
    case idle
    case loading(String)
    case ready(String)
    case failed(String)

    var summary: String {
        switch self {
        case .idle:
            return "Idle"
        case .loading(let detail),
            .ready(let detail),
            .failed(let detail):
            return detail
        }
    }

    /// Convenience accessor for callers that only care about the failed case (e.g. the Settings
    /// sidebar's attention evaluator). Returns `nil` for healthy states so the call site stays a
    /// single `if let` rather than a multi-case switch.
    var failureDetail: String? {
        if case .failed(let detail) = self {
            return detail
        }
        return nil
    }
}

/// One discovered GGUF model option that can be displayed in the menu and loaded at runtime.
/// Known built-in filenames are mapped to product-facing aliases, while unknown custom uploads
/// intentionally fall back to their raw filename so user-provided models stay selectable.
struct RuntimeModelOption: Equatable, Hashable, Sendable, Identifiable {
    let filename: String
    let url: URL

    var id: String { filename }
    var displayName: String { RuntimeModelCatalog.displayName(for: filename) }
}

/// Downloadable model metadata used by onboarding and the Settings model catalog.
/// The source URL is the transfer identity, while `filename` is the flat on-disk destination.
/// Keeping those identities separate prevents repositories that publish the same leaf filename
/// from sharing pause, cancellation, or resume state.
struct DownloadableRuntimeModel: Equatable, Hashable, Sendable, Identifiable {
    let filename: String
    let displayName: String
    let downloadURL: URL
    let approximateSizeInGigabytes: Double
    /// Memory Tako Tab uses while this model suggests, in GB, measured
    /// (`RuntimeModelCatalog.downloadableModels`); nil for a model that was not.
    let approximateMemoryInGigabytes: Double?
    /// One short line on when to pick this model, shown under its name in the catalog; nil for
    /// models that need no advice.
    let role: String?
    /// Exact byte count of the served file. Optional so future catalog entries
    /// can land while metadata is still being filled in. When non-nil, the
    /// download manager runs `ModelFileValidator.validateSize` against it
    /// before promoting the staged file into the install location.
    let expectedSizeBytes: Int64?
    /// Lowercase SHA-256 hex string for the served file. Same nullability
    /// rationale as `expectedSizeBytes`. HuggingFace exposes this as the
    /// `x-linked-etag` response header on its CDN URLs.
    let sha256: String?

    var id: String { downloadURL.absoluteString }
    var approximateSizeLabel: String { String(format: "~%.1f GB", approximateSizeInGigabytes) }
    /// "about 3.8 GB of memory", or nil when the model's memory was not measured.
    var memoryLabel: String? { approximateMemoryInGigabytes.map { String(format: "about %.1f GB of memory", $0) } }
    /// Whether the model is trained for fill-in-the-middle, so it can take that prompt.
    var isFillInTheMiddleTrained: Bool { RuntimeModelCatalog.isFillInTheMiddleTrained(filename) }

    init(
        filename: String,
        displayName: String,
        downloadURL: URL,
        approximateSizeInGigabytes: Double,
        approximateMemoryInGigabytes: Double? = nil,
        role: String? = nil,
        expectedSizeBytes: Int64? = nil,
        sha256: String? = nil
    ) {
        self.filename = filename
        self.displayName = displayName
        self.downloadURL = downloadURL
        self.approximateSizeInGigabytes = approximateSizeInGigabytes
        self.approximateMemoryInGigabytes = approximateMemoryInGigabytes
        self.role = role
        self.expectedSizeBytes = expectedSizeBytes
        self.sha256 = sha256
    }
}

/// Maps installed model filenames to presentation names. Rebranding these labels never changes
/// download URLs, model files, or the filenames persisted by the settings model.
enum RuntimeModelCatalog {
    static func displayName(for filename: String) -> String {
        switch filename {
        case "Qwen3.5-0.8B-Base.i1-Q6_K.gguf":
            return "Qwen3.5 0.8B"
        case "Qwen3.5-2B-Base.i1-Q6_K.gguf":
            return "Qwen3.5 2B"
        case "Qwen3.5-4B-Base.i1-Q5_K_M.gguf":
            return "Qwen3.5 4B"
        // Not in the download catalog: a larger option for Macs with memory to spare, added by
        // placing the file in the models folder.
        case "Qwen3.5-9B-Base.i1-Q4_K_M.gguf":
            return "Qwen3.5 9B"
        case "gemma-4-E4B.i1-Q4_K_M.gguf":
            return "Gemma 4 E4B"
        case "granite-4.0-micro-base-Q6_K.gguf":
            return "Granite 4 Micro"
        case "Qwen2.5-Coder-3B.i1-Q6_K.gguf":
            return "Qwen2.5 Coder 3B"
        case "Qwen2.5-Coder-1.5B.i1-Q6_K.gguf":
            return "Qwen2.5 Coder 1.5B"
        default:
            return filename
        }
    }

    /// Models trained for fill-in-the-middle, the only ones offered the fill-in-the-middle prompt
    /// (on by default, switchable per model). Having infill tokens is not enough: Qwen3.5 has them
    /// without the training, and in that prompt it scored 5.8 points of keystrokes saved below its
    /// normal prompt; without token healing it finished a half-typed word 1.4% of the time (50%
    /// with). A trained model needs no healing: Qwen2.5-Coder 3B finished 54% without it, about as
    /// well as Granite, and its makers document the tokens for their Coder models (Dec 8, 2026).
    /// Unknown files count as untrained.
    static let fillInTheMiddleTrainedModels: Set<String> = [
        "granite-4.0-micro-base-Q6_K.gguf",
        "Qwen2.5-Coder-3B.i1-Q6_K.gguf",
        "Qwen2.5-Coder-1.5B.i1-Q6_K.gguf"
    ]

    static func isFillInTheMiddleTrained(_ filename: String) -> Bool {
        fillInTheMiddleTrainedModels.contains(filename)
    }

    /// Builds a HuggingFace direct-download URL from a repo and file path.
    private static func hfURL(_ repo: String, _ file: String) -> URL {
        // Force-unwrap is safe: inputs are compile-time literals forming a valid URL.
        URL(string: "https://huggingface.co/\(repo)/resolve/main/\(file)?download=true")!
    }

    /// Canonical downloadable base GGUF models for Cotabby 2's base-model continuation path.
    /// Granite 4.0 Micro Base is the getting-started default since Dec 9, 2026: after a day of real
    /// use with the fill-in-the-middle prompt its suggestions were the best so far. Before that,
    /// Qwen3.5 / Gemma base checkpoints from mradermacher's i1 GGUF repos: Qwen3.5 2B was the
    /// getting-started default (Dec 5): a 1.6 GB download that runs on any Apple silicon Mac,
    /// with Gemma 4 E4B offered as the best-quality choice for Macs with 16 GB of memory or more. On
    /// 172 real failed completions from the completion log (137 English, 35 Chinese, with their
    /// screen text) the two were within noise on next-word accuracy; their first words came about
    /// as fast (26 against 28 ms at the median on an M4 Max, warm cache), and Qwen3.5 2B rereads a
    /// changed prompt faster. Qwen3.5 2B runs at 6 bits, which measured better than 4 bits for that model. `expectedSizeBytes` and
    /// `sha256` stay nil pending CDN-header capture; the download manager skips size/hash
    /// validation when they are nil. Old instruct GGUFs are intentionally no longer listed.
    ///
    /// Two base models trained for fill-in-the-middle follow (Dec 8): Granite 4.0 Micro Base and
    /// Qwen2.5-Coder 3B base. On replayed real typing with the normal prompt
    /// they saved slightly more keystrokes than Qwen3.5 2B in English and fewer in Chinese, and
    /// took longer to the first suggestion in a field (about 760 and 560 ms against 350 at the
    /// median), with 1.1 to 1.7 GB more memory in use.
    ///
    /// Qwen2.5-Coder 1.5B base is the cheaper choice (onboarding's Quick, Dec 9): with the
    /// fill-in-the-middle prompt it saved 29.3% of keystrokes on replayed real English typing,
    /// against 28.3% for Qwen3.5 0.8B and 31.9% for Granite 4 Micro, with its first suggestion in a
    /// field after 260 ms at the median (Granite 690) and half of Granite's memory. Qwen2.5-Coder
    /// 0.5B saved 26.5%. Granite's own 1B and 350M base models produce garbage on the Metal backend
    /// of the pinned llama.cpp, so they are not offered.
    ///
    /// `approximateMemoryInGigabytes` is what Tako Tab uses with the model loaded, measured on an
    /// Apple silicon Mac on Dec 9, 2026 (`ModelMemoryMeasurementTests`): the model file, which
    /// llama.cpp maps and keeps resident while it suggests, plus what the model adds to the app's
    /// own memory (context cache, compute buffers), plus about 0.4 GB for the app itself. Activity
    /// Monitor's figure for the app leaves the mapped file out, so it shows far less: with Granite
    /// it read about 1 GB while the model file held another 2.7 GB.
    static let downloadableModels: [DownloadableRuntimeModel] = [
        DownloadableRuntimeModel(
            filename: "Qwen3.5-0.8B-Base.i1-Q6_K.gguf",
            displayName: displayName(for: "Qwen3.5-0.8B-Base.i1-Q6_K.gguf"),
            downloadURL: hfURL("mradermacher/Qwen3.5-0.8B-Base-i1-GGUF", "Qwen3.5-0.8B-Base.i1-Q6_K.gguf"),
            approximateSizeInGigabytes: 0.8,
            approximateMemoryInGigabytes: 1.2
        ),
        DownloadableRuntimeModel(
            filename: "Qwen3.5-2B-Base.i1-Q6_K.gguf",
            displayName: displayName(for: "Qwen3.5-2B-Base.i1-Q6_K.gguf"),
            downloadURL: hfURL("mradermacher/Qwen3.5-2B-Base-i1-GGUF", "Qwen3.5-2B-Base.i1-Q6_K.gguf"),
            approximateSizeInGigabytes: 1.6,
            approximateMemoryInGigabytes: 2.1,
            role: "Smaller and faster to the first suggestion"
        ),
        DownloadableRuntimeModel(
            filename: "Qwen3.5-4B-Base.i1-Q5_K_M.gguf",
            displayName: displayName(for: "Qwen3.5-4B-Base.i1-Q5_K_M.gguf"),
            downloadURL: hfURL("mradermacher/Qwen3.5-4B-Base-i1-GGUF", "Qwen3.5-4B-Base.i1-Q5_K_M.gguf"),
            approximateSizeInGigabytes: 3.1,
            approximateMemoryInGigabytes: 3.8
        ),
        DownloadableRuntimeModel(
            filename: "gemma-4-E4B.i1-Q4_K_M.gguf",
            displayName: displayName(for: "gemma-4-E4B.i1-Q4_K_M.gguf"),
            downloadURL: hfURL("mradermacher/gemma-4-E4B-i1-GGUF", "gemma-4-E4B.i1-Q4_K_M.gguf"),
            approximateSizeInGigabytes: 5.0,
            approximateMemoryInGigabytes: 6.1,
            role: "Larger, for Macs with 16 GB of memory or more"
        ),
        DownloadableRuntimeModel(
            filename: "granite-4.0-micro-base-Q6_K.gguf",
            displayName: displayName(for: "granite-4.0-micro-base-Q6_K.gguf"),
            downloadURL: hfURL("ibm-granite/granite-4.0-micro-base-GGUF", "granite-4.0-micro-base-Q6_K.gguf"),
            approximateSizeInGigabytes: 2.8,
            approximateMemoryInGigabytes: 3.8,
            role: "Default: the best suggestions so far, weaker in Chinese",
            expectedSizeBytes: 2_795_611_264,
            sha256: "2914b8b4a51bbc96b4ff6435aa8fc26f6b37863ec1b6f5c38366293aec775fa5"
        ),
        DownloadableRuntimeModel(
            filename: "Qwen2.5-Coder-3B.i1-Q6_K.gguf",
            displayName: displayName(for: "Qwen2.5-Coder-3B.i1-Q6_K.gguf"),
            downloadURL: hfURL("mradermacher/Qwen2.5-Coder-3B-i1-GGUF", "Qwen2.5-Coder-3B.i1-Q6_K.gguf"),
            approximateSizeInGigabytes: 2.5,
            approximateMemoryInGigabytes: 3.2,
            role: "Faster than Granite, weaker in Chinese",
            expectedSizeBytes: 2_538_159_616,
            sha256: "2e24c77ee06b3b5e0cd4e5b7e8c92adf977dfe8edb9e15fd1469ce4af877b3d9"
        ),
        DownloadableRuntimeModel(
            filename: "Qwen2.5-Coder-1.5B.i1-Q6_K.gguf",
            displayName: displayName(for: "Qwen2.5-Coder-1.5B.i1-Q6_K.gguf"),
            downloadURL: hfURL("mradermacher/Qwen2.5-Coder-1.5B-i1-GGUF", "Qwen2.5-Coder-1.5B.i1-Q6_K.gguf"),
            approximateSizeInGigabytes: 1.3,
            approximateMemoryInGigabytes: 1.9,
            role: "Cheaper and faster than Granite, for Macs with 8 GB of memory",
            expectedSizeBytes: 1_272_740_512,
            sha256: "29f847cfb407ed673df2a4d0a9da100ee65a78a58081872072ee4fbcdae7ae04"
        )
    ]
}

/// Startup configuration that controls which GGUF model to load and how large the runtime should be.
struct LlamaRuntimeConfiguration: Equatable, Sendable {
    let runtimeDirectoryPath: String?
    let preferredModelNames: [String]
    let contextWindowTokens: Int32
    let batchSize: Int32
    let gpuLayerCount: Int32

    /// Order matters here: the locator picks the first GGUF that exists.
    /// This list defines priority for known models; user-added GGUF files are still discoverable.
    static let `default` = LlamaRuntimeConfiguration(
        runtimeDirectoryPath: nil,
        preferredModelNames: [
            "granite-4.0-micro-base-Q6_K.gguf",
            "Qwen3.5-2B-Base.i1-Q6_K.gguf",
            "gemma-4-E4B.i1-Q4_K_M.gguf",
            "Qwen3.5-4B-Base.i1-Q5_K_M.gguf",
            "Qwen3.5-0.8B-Base.i1-Q6_K.gguf",
            "Qwen2.5-Coder-3B.i1-Q6_K.gguf",
            "Qwen2.5-Coder-1.5B.i1-Q6_K.gguf"
        ],
        contextWindowTokens: 4096,
        batchSize: 512,
        gpuLayerCount: -1
    )
}

/// Sampling and length controls for one llama generation request.
///
/// These values travel together from the suggestion layer to the runtime. Modeling them as one
/// value object keeps runtime APIs small and makes cache invalidation easier to reason about:
/// changing any option means the request belongs to a different sampling configuration.
struct LlamaGenerationOptions: Equatable, Sendable {
    let maxPredictionTokens: Int
    let temperature: Double
    let topK: Int
    let topP: Double
    let minP: Double
    let repetitionPenalty: Double
    var seed: UInt32?

    /// Masks line-break tokens so single-line fields never receive a multi-line completion.
    var singleLine: Bool = false
    /// Constrains the first generated token to continue the current word (mid-word carets only).
    var forceWordContinuation: Bool = false
    /// Fill-in-the-middle (`FillInTheMiddlePrompt`): line breaks are not masked, and decoding ends
    /// at the first one after some text. An infill model ends a gap that runs to the end of a line
    /// with a line break (the suffix starts on the next line); masked, it was forced to write on
    /// past the gap.
    var endsAtLineBreak: Bool = false

    /// Average per-token log-probability below which a completion is suppressed as low-confidence.
    /// Defaults to -infinity, which disables suppression entirely.
    var confidenceFloor: Double = -.infinity
    /// Records a `GenerationTrace` for the completion log; needs per-token probabilities.
    var recordsTrace: Bool = false
    /// Whether the engine should compute per-token log-probabilities at all. They cost two
    /// O(vocab) passes per token and only the confidence gate and the trace read them; without them
    /// every token reads as certain.
    nonisolated var computesLogprob: Bool {
        confidenceFloor > -.infinity || recordsTrace
    }

    /// Stop decoding the moment the raw distribution's most-likely next token is end-of-generation,
    /// even when the stochastic sampler drew something else. The model's top choice being "stop"
    /// is the strongest anti-rambling signal available per token, and the engine computes it while
    /// the logits row is hot, so honoring it costs nothing here.
    var stopAtArgmaxEOG: Bool = true
}

/// What `LlamaRuntimeCore.pinyinSuggestion` found for the keys a Chinese input method is collecting.
nonisolated struct PinyinSuggestionOutput: Equatable, Sendable {
    /// Which reading of the keys won: Chinese characters, or the letters as the start of an English word.
    let reading: PinyinReadingConstraint.Reading
    /// The text that explains the keys (the converted characters, or the English letters).
    let matched: String
    /// The whole suggestion: `matched` (after an optional leading space) and the continuation after it.
    let text: String
    /// The winning reading's log-probability, summed over its tokens.
    let logprob: Float
    /// Tokens decoded for the search and continuation, for cost logging.
    let decodedTokens: Int
}

/// One generation's text plus the confidence signals the caller needs for suppression accounting.
/// Returned instead of a bare string so a confidence-suppressed completion is attributed to the
/// real reason rather than reading as "the model produced nothing".
struct LlamaGenerationOutput: Equatable, Sendable {
    let text: String
    /// Mean per-token log-probability of the generated tokens; nil when confidence gating was off
    /// (the engine skips the per-token logprob work entirely) or nothing was generated.
    let averageLogprob: Double?
    /// True when the completion was withheld because `averageLogprob` fell below the floor.
    let suppressedByLowConfidence: Bool
    /// Token-level record for the completion log; nil unless `recordsTrace` was set.
    var trace: GenerationTrace?
    /// Every generated token with its probability (1 when probabilities were not computed), so the
    /// ghost can count tokens (see `SuggestionWindow`).
    var tokens: [GenerationTrace.Token] = []
    /// True when decoding ran to the token budget: more text may follow, and the last word may be
    /// cut off.
    var reachedTokenLimit = false
    /// Present when decoding ran to the budget: what `LlamaRuntimeCore.continueGeneration` needs
    /// to keep decoding from the model's own last token.
    var continuation: GenerationContinuation?
    /// For a continuation: true when it resumed the held native state, false when it read its
    /// tokens again.
    var resumedInPlace = false
}

/// Where a generation stopped, at the token level: its prompt tokens and every token it sampled.
/// A continuation resumes from the native state the generation left when nothing has used the
/// engine since, and otherwise reads these same tokens again (never retokenized text), so it
/// always continues exactly what was written.
nonisolated struct GenerationContinuation: Equatable, Sendable {
    let id: UUID
    let promptTokens: [Int32]
    let outputTokens: [Int32]
    /// The output's bytes, which can end inside a scalar the next token completes.
    let outputBytes: [UInt8]
}

/// The concrete runtime assets selected during bootstrap after checking available model files.
struct ResolvedLlamaRuntime: Equatable, Sendable {
    let modelFileURL: URL
    let modelDisplayName: String
}

/// Runtime failures surfaced before or during in-process generation.
enum LlamaRuntimeError: LocalizedError {
    case unavailable(String)
    case cancelled
    case generationFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let message), .generationFailed(let message):
            return message
        case .cancelled:
            return "Runtime work was cancelled."
        }
    }
}
