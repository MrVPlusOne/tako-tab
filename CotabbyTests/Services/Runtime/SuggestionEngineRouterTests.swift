import Foundation
import XCTest
@testable import Cotabby

/// Locks the engine routing contract: which backend serves a request for each selected engine,
/// and when a finished result lands in the performance ring buffer. A routing regression silently sends every request
/// to the wrong backend, so each path asserts which engine was actually asked.
@MainActor
final class SuggestionEngineRouterRoutingTests: XCTestCase {

    private struct Rig {
        let router: SuggestionEngineRouter
        let settings: SuggestionSettingsModel
        let llama: ScriptedEngine
        let endpoint: ScriptedEngine
        let metrics: PerformanceMetricsStore
        let quality: SuggestionQualityMetricsStore
    }

    @MainActor
    private final class ScriptedEngine: SuggestionGenerating {
        var script: (SuggestionRequest) async throws -> SuggestionResult
        private(set) var requests: [SuggestionRequest] = []
        private(set) var prewarmCount = 0
        private(set) var resetCount = 0

        init(latency: TimeInterval = 0.02) {
            script = { request in
                SuggestionResult(generation: request.generation, rawText: " ok", text: " ok", latency: latency)
            }
        }

        func generateSuggestion(for request: SuggestionRequest) async throws -> SuggestionResult {
            requests.append(request)
            return try await script(request)
        }

        func resetCachedGenerationContext() async {
            resetCount += 1
        }

        func prewarm(for request: SuggestionRequest) async {
            prewarmCount += 1
        }
        func continueSuggestion(_ continuation: SuggestionContinuation, maxTokens: Int) async -> SuggestionResult? { nil }
        func pinyinSuggestion(for request: SuggestionRequest, keys: String, scheme: PinyinScheme) async throws
            -> PinyinSuggestionOutput? { nil }
    }


    private func makeRig(
        engine: SuggestionEngineKind,
        debugRecording: Bool = true,
        llamaModelName: String? = "test-model.gguf"
    ) -> Rig {
        let defaults = IsolatedUserDefaults.make()
        let settings = SuggestionSettingsModel(configuration: .standard, userDefaults: defaults)
        settings.set(\.engine.selectedEngine, engine)
        settings.set(\.general.isDebugRecordingEnabled, debugRecording)
        let metrics = PerformanceMetricsStore(userDefaults: defaults)
        let llama = ScriptedEngine()
        let endpoint = ScriptedEngine()
        let quality = SuggestionQualityMetricsStore(userDefaults: defaults)
        let router = SuggestionEngineRouter(
            suggestionSettings: settings,
            llamaEngine: llama,
            performanceMetricsStore: metrics,
            qualityMetricsStore: quality,
            llamaModelNameProvider: { llamaModelName },
            openAICompatibleEngine: endpoint,
            endpointModelNameProvider: { "endpoint-model" }
        )
        TestLifetime.retain(router)
        TestLifetime.retain(settings)
        TestLifetime.retain(metrics)
        TestLifetime.retain(quality)
        return Rig(
            router: router,
            settings: settings,
            llama: llama,
            endpoint: endpoint,
            metrics: metrics,
            quality: quality
        )
    }

    func test_endpointNeverReceivesARequestCarryingTypingHistory() async throws {
        let rig = makeRig(engine: .openAICompatible)

        let result = try await rig.router.generateSuggestion(
            for: CotabbyTestFixtures.suggestionRequest(historyExamples: ["My earlier sentence."])
        )

        XCTAssertTrue(rig.endpoint.requests.isEmpty)
        XCTAssertEqual(result.text, "")
        XCTAssertEqual(result.suppressionReason, "historyWithheldFromEndpoint")
    }

    func test_llamaSelection_routesToLlamaEngineAndRecordsTheModelName() async throws {
        let rig = makeRig(engine: .llamaOpenSource)

        _ = try await rig.router.generateSuggestion(for: CotabbyTestFixtures.suggestionRequest())

        XCTAssertEqual(rig.llama.requests.count, 1)
        XCTAssertEqual(rig.metrics.entries.first?.modelName, "test-model.gguf")
    }

    func test_llamaSelection_missingModelNameFallsBackToGenericLabel() async throws {
        let rig = makeRig(engine: .llamaOpenSource, llamaModelName: nil)

        _ = try await rig.router.generateSuggestion(for: CotabbyTestFixtures.suggestionRequest())

        XCTAssertEqual(rig.metrics.entries.first?.modelName, "Llama")
    }

    func test_endpointSelection_routesToEndpointAndRecordsModelName() async throws {
        let rig = makeRig(engine: .openAICompatible)

        _ = try await rig.router.generateSuggestion(for: CotabbyTestFixtures.suggestionRequest())

        XCTAssertEqual(rig.endpoint.requests.count, 1)
        XCTAssertTrue(rig.llama.requests.isEmpty)
        XCTAssertEqual(rig.metrics.entries.first?.modelName, "endpoint-model")
    }

    func test_debugRecordingOff_recordsNoLatencies() async throws {
        let rig = makeRig(engine: .llamaOpenSource, debugRecording: false)

        _ = try await rig.router.generateSuggestion(for: CotabbyTestFixtures.suggestionRequest())

        XCTAssertTrue(rig.metrics.entries.isEmpty, "The default user must never pay the metrics write cost")
    }

    func test_qualityCounters_recordEveryFinishedGenerationEvenWithDebugRecordingOff() async throws {
        let rig = makeRig(engine: .llamaOpenSource, debugRecording: false)
        rig.llama.script = { request in
            SuggestionResult(
                generation: request.generation,
                rawText: " Hello",
                text: "",
                latency: 0.01,
                suppressionReason: "echo"
            )
        }

        _ = try await rig.router.generateSuggestion(for: CotabbyTestFixtures.suggestionRequest())
        rig.llama.script = { request in
            SuggestionResult(generation: request.generation, rawText: " ok", text: " ok", latency: 0.01)
        }
        _ = try await rig.router.generateSuggestion(for: CotabbyTestFixtures.suggestionRequest())

        XCTAssertEqual(rig.quality.counters.generated, 2)
        XCTAssertEqual(rig.quality.counters.suppressedByReason, ["echo": 1])
        XCTAssertTrue(rig.metrics.entries.isEmpty)
    }

    func test_missingEndpointEngineAndModelName_useUnavailableEngineAndGenericLabel() async throws {
        let rig = makeRig(engine: .openAICompatible)
        let defaults = IsolatedUserDefaults.make()
        let metrics = PerformanceMetricsStore(userDefaults: defaults)
        let bareRouter = SuggestionEngineRouter(
            suggestionSettings: rig.settings,
            llamaEngine: rig.llama,
            performanceMetricsStore: metrics,
            qualityMetricsStore: SuggestionQualityMetricsStore(userDefaults: defaults),
            llamaModelNameProvider: { nil }
        )
        TestLifetime.retain(bareRouter)
        TestLifetime.retain(metrics)

        do {
            _ = try await bareRouter.generateSuggestion(for: CotabbyTestFixtures.suggestionRequest())
            XCTFail("Expected the placeholder endpoint engine to be unavailable")
        } catch let SuggestionClientError.unavailable(message) {
            XCTAssertEqual(message, "Configure a local OpenAI-compatible endpoint in Settings.")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let labelRouter = SuggestionEngineRouter(
            suggestionSettings: rig.settings,
            llamaEngine: rig.llama,
            performanceMetricsStore: metrics,
            qualityMetricsStore: SuggestionQualityMetricsStore(userDefaults: defaults),
            llamaModelNameProvider: { nil },
            openAICompatibleEngine: rig.endpoint
        )
        TestLifetime.retain(labelRouter)
        _ = try await labelRouter.generateSuggestion(for: CotabbyTestFixtures.suggestionRequest())
        XCTAssertEqual(metrics.entries.first?.modelName, "Local Endpoint")
    }

    func test_prewarm_reachesOnlyTheSelectedEngine() async {
        let llamaRig = makeRig(engine: .llamaOpenSource)
        await llamaRig.router.prewarm(for: CotabbyTestFixtures.suggestionRequest())
        XCTAssertEqual(llamaRig.llama.prewarmCount, 1)
        XCTAssertEqual(llamaRig.endpoint.prewarmCount, 0)

        let endpointRig = makeRig(engine: .openAICompatible)
        await endpointRig.router.prewarm(for: CotabbyTestFixtures.suggestionRequest())
        XCTAssertEqual(endpointRig.endpoint.prewarmCount, 1)
        XCTAssertEqual(endpointRig.llama.prewarmCount, 0)
    }

    func test_resetCachedGenerationContext_fansOutToAllEngines() async {
        let rig = makeRig(engine: .openAICompatible)

        await rig.router.resetCachedGenerationContext()

        XCTAssertEqual(rig.llama.resetCount, 1, "Switching engines must not leave stale state behind")
        XCTAssertEqual(rig.endpoint.resetCount, 1)
    }
}
