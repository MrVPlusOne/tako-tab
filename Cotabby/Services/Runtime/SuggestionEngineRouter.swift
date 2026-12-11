import Foundation
import Logging

/// File overview:
/// Routes generation requests to the currently selected autocomplete engine.
/// This keeps engine selection in the composition/runtime layer instead of forcing
/// `SuggestionCoordinator` to know about concrete backend types.
@MainActor
final class SuggestionEngineRouter {
    private let suggestionSettings: SuggestionSettingsModel
    private let llamaEngine: any SuggestionGenerating
    private let openAICompatibleEngine: any SuggestionGenerating
    private let performanceMetricsStore: PerformanceMetricsStore
    private let qualityMetricsStore: SuggestionQualityMetricsStore
    /// Closure that returns the currently selected llama model filename (e.g. `gemma-4-E2B.i1-Q6_K.gguf`).
    /// A closure instead of a direct `LlamaRuntimeManager` reference keeps the router from depending
    /// on the concrete runtime type — useful for tests that want to fake the model label.
    private let llamaModelNameProvider: @MainActor () -> String?
    private let endpointModelNameProvider: @MainActor () -> String?

    init(
        suggestionSettings: SuggestionSettingsModel,
        llamaEngine: any SuggestionGenerating,
        performanceMetricsStore: PerformanceMetricsStore,
        qualityMetricsStore: SuggestionQualityMetricsStore,
        llamaModelNameProvider: @escaping @MainActor () -> String?,
        openAICompatibleEngine: (any SuggestionGenerating)? = nil,
        endpointModelNameProvider: @escaping @MainActor () -> String? = { nil }
    ) {
        self.suggestionSettings = suggestionSettings
        self.llamaEngine = llamaEngine
        self.openAICompatibleEngine = openAICompatibleEngine ?? UnavailableSuggestionEngine(
            message: "Configure a local OpenAI-compatible endpoint in Settings."
        )
        self.performanceMetricsStore = performanceMetricsStore
        self.qualityMetricsStore = qualityMetricsStore
        self.llamaModelNameProvider = llamaModelNameProvider
        self.endpointModelNameProvider = endpointModelNameProvider
    }

    func generateSuggestion(for request: SuggestionRequest) async throws -> SuggestionResult {
        try await generateSuggestion(for: request, onPartial: nil)
    }

    func generateSuggestion(
        for request: SuggestionRequest,
        onPartial: (@MainActor (SuggestionResult) -> Void)?
    ) async throws -> SuggestionResult {
        let metadata: Logger.Metadata = [
            "request_id": .string(request.requestID),
            "engine": .string(suggestionSettings.selectedEngine.logLabel)
        ]
        switch suggestionSettings.selectedEngine {
        case .llamaOpenSource:
            CotabbyLogger.suggestion.debug("Routing to open-source llama engine", metadata: metadata)
            return try await generateWithLlama(for: request, onPartial: onPartial)
        case .openAICompatible:
            // The request was built from a settings snapshot; power-source switching can move the
            // live engine to the endpoint in between. Typing history must never leave this Mac, so
            // a request that carries it is dropped rather than sent.
            guard request.historyExamples.isEmpty else {
                CotabbyLogger.suggestion.info("Withheld a request carrying typing history from the endpoint", metadata: metadata)
                return SuggestionResult(
                    generation: request.generation, rawText: "", text: "", latency: 0,
                    suppressionReason: "historyWithheldFromEndpoint"
                )
            }
            CotabbyLogger.suggestion.debug("Routing to OpenAI-compatible endpoint", metadata: metadata)
            let result = try await openAICompatibleEngine.generateSuggestion(for: request, onPartial: onPartial)
            return finish(result, modelName: endpointModelNameProvider() ?? "Local Endpoint")
        }
    }

    /// The Open Source engine's path, labelling its metrics with the loaded model.
    private func generateWithLlama(
        for request: SuggestionRequest,
        onPartial: (@MainActor (SuggestionResult) -> Void)?
    ) async throws -> SuggestionResult {
        let result = try await llamaEngine.generateSuggestion(for: request, onPartial: onPartial)
        return finish(result, modelName: llamaModelNameProvider() ?? "Llama")
    }

    /// Every result an engine actually produced leaves through here, which is what keeps the
    /// performance and quality counters complete regardless of engine.
    private func finish(_ result: SuggestionResult, modelName: String) -> SuggestionResult {
        recordPerformanceMetric(modelName: modelName, latency: result.latency)
        recordQualityOutcome(result)
        return result
    }

    /// Counts every finished generation plus the engine-attributed suppression reason when the
    /// pipeline emptied the text. The router is the single point that sees every finished result
    /// regardless of engine, which keeps these counters complete by construction.
    /// Display-time outcomes (shown, seam-guard suppressions, acceptance) are recorded by the
    /// coordinator, the only layer that knows them.
    private func recordQualityOutcome(_ result: SuggestionResult) {
        qualityMetricsStore.recordGenerated()
        if let reason = result.suppressionReason {
            qualityMetricsStore.recordSuppressed(reason: reason)
        }
    }

    /// Persists one (timestamp, model, latency) triple into the rolling ring buffer when the
    /// debug recording is on. The router is the right home for this seam because it is
    /// the single point that sees a finished `SuggestionResult` and knows which engine produced
    /// it — every backend would otherwise need to take a dependency on the metrics store.
    private func recordPerformanceMetric(modelName: String, latency: TimeInterval) {
        guard suggestionSettings.isDebugRecordingEnabled else { return }
        let latencyMs = Int((latency * 1000).rounded())
        performanceMetricsStore.record(modelName: modelName, latencyMs: latencyMs)
    }

    /// Clears backend-local continuation state when the coordinator knows the editing context is
    /// no longer continuous. The router fans this out so switching engines cannot leave stale
    /// state behind.
    func resetCachedGenerationContext() async {
        await llamaEngine.resetCachedGenerationContext()
        await openAICompatibleEngine.resetCachedGenerationContext()
    }

    /// Only the llama engine produces continuations, whichever engine is selected now.
    /// Local model only: the endpoint returns text, not the next-token distribution a constrained
    /// search needs.
    func pinyinSuggestion(for request: SuggestionRequest, keys: String, scheme: PinyinScheme) async throws
        -> PinyinSuggestionOutput? {
        guard suggestionSettings.selectedEngine == .llamaOpenSource else { return nil }
        return try await llamaEngine.pinyinSuggestion(for: request, keys: keys, scheme: scheme)
    }

    func continueSuggestion(_ continuation: SuggestionContinuation, maxTokens: Int) async -> SuggestionResult? {
        await llamaEngine.continueSuggestion(continuation, maxTokens: maxTokens)
    }

    /// Forwards the warmup hook only to the currently selected engine. The inactive backend has
    /// no benefit from warming caches the user is not about to hit.
    func prewarm(for request: SuggestionRequest) async {
        switch suggestionSettings.selectedEngine {
        case .llamaOpenSource:
            await llamaEngine.prewarm(for: request)
        case .openAICompatible:
            await openAICompatibleEngine.prewarm(for: request)
        }
    }
}

extension SuggestionEngineRouter: SuggestionGenerating {}

extension SuggestionEngineKind {
    /// The `engine` value stamped on log lines. Log filters and the documented `jq` recipes match
    /// on these strings, so they are a contract independent of the persisted `rawValue`.
    var logLabel: String {
        switch self {
        case .llamaOpenSource:
            return "llama"
        case .openAICompatible:
            return "openai_compatible"
        }
    }
}

/// A tiny runtime boundary used when an engine is a product option but not available in the
/// current process (an endpoint the user has not configured). Keeping this as a
/// `SuggestionGenerating` implementation lets app composition pass the same router dependencies.
@MainActor
final class UnavailableSuggestionEngine: SuggestionGenerating {
    let message: String

    init(message: String) {
        self.message = message
    }

    func generateSuggestion(for request: SuggestionRequest) async throws -> SuggestionResult {
        CotabbyLogger.suggestion.warning("Engine unavailable: \(self.message)")
        throw SuggestionClientError.unavailable(message)
    }

    func resetCachedGenerationContext() async {}
}

extension UnavailableSuggestionEngine {
    /// Nothing to continue.
    func continueSuggestion(_ continuation: SuggestionContinuation, maxTokens: Int) async -> SuggestionResult? {
        nil
    }

    func pinyinSuggestion(for request: SuggestionRequest, keys: String, scheme: PinyinScheme) async throws
        -> PinyinSuggestionOutput? {
        nil
    }
}
