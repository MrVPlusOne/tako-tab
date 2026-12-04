import Foundation
import XCTest
@testable import Cotabby

/// Tests for the llama engine's streaming contract: cumulative raw partials from the runtime are
/// normalized and forwarded to `onPartial` on the main actor, while the returned result stays the
/// authoritative final completion.
@MainActor
final class LlamaSuggestionEngineStreamingTests: XCTestCase {

    func test_streamingGeneration_forwardsNormalizedCumulativePartials() async throws {
        let runtime = FakeLlamaRuntime()
        // The empty first partial normalizes to nothing and must be withheld, not forwarded.
        runtime.partialRawTexts = ["", " wor", " world ag"]
        runtime.generateResult = .success(.text(" world again"))
        let engine = LlamaSuggestionEngine(runtimeManager: runtime)

        var partials: [SuggestionResult] = []
        let result = try await engine.generateSuggestion(for: makeRequest(prompt: "Hello")) { partial in
            partials.append(partial)
        }

        // Partials hop to the main actor as tasks; drain before asserting.
        try await drainUntil { partials.count >= 2 }

        XCTAssertEqual(result.rawText, " world again")
        XCTAssertEqual(partials.map(\.rawText), [" wor", " world ag"])
        XCTAssertEqual(partials.map(\.generation), [1, 1], "Partials must carry the request generation for stale guards.")
    }

    /// A streamed generation's trace stamps each token with when the text through it arrived, and
    /// its first complete word's time; tokens past the last partial stay untimed.
    func test_streamingGeneration_timesEachTracedToken() async throws {
        let runtime = FakeLlamaRuntime()
        runtime.partialRawTexts = [" wor", " world", " world ag"]
        var output = LlamaGenerationOutput.text(" world again")
        output.trace = GenerationTrace(tokens: [
            .init(text: " wor", probability: 0.5), .init(text: "ld", probability: 0.9),
            .init(text: " ag", probability: 0.4), .init(text: "ain", probability: 0.8)
        ])
        runtime.generateResult = .success(output)
        let engine = LlamaSuggestionEngine(runtimeManager: runtime)

        let result = try await engine.generateSuggestion(for: makeRequest(prompt: "Hello")) { _ in }

        let times = try XCTUnwrap(result.trace).tokens.map(\.milliseconds)
        XCTAssertEqual(times.prefix(3).filter { $0 != nil }.count, 3)
        XCTAssertNil(times[3], "no partial reached the last token")
        XCTAssertEqual(times.compactMap { $0 }, times.compactMap { $0 }.sorted())
        XCTAssertNotNil(result.firstWordLatency)
    }

    func test_plainGeneration_neverInvokesPartialHook() async throws {
        let runtime = FakeLlamaRuntime()
        runtime.partialRawTexts = [" wor"]
        runtime.generateResult = .success(.text(" world"))
        let engine = LlamaSuggestionEngine(runtimeManager: runtime)

        _ = try await engine.generateSuggestion(for: makeRequest(prompt: "Hello"))

        XCTAssertEqual(runtime.partialHookCallCount, 0, "The single-shot entry point must not ask the runtime for partials.")
    }

    // MARK: - Helpers

    /// Pumps the main actor until `condition` holds or a bounded number of yields elapse, so the
    /// forwarded-partial tasks get a chance to run without arbitrary sleeps.
    private func drainUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    private func makeRequest(prompt: String) -> SuggestionRequest {
        CotabbyTestFixtures.suggestionRequest(prefixText: prompt, prompt: prompt)
    }
}
