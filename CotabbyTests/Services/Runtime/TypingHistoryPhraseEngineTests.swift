import XCTest
@testable import Cotabby

@MainActor
final class TypingHistoryPhraseEngineTests: XCTestCase {

    private final class FixedHistory: SuggestionHistoryProviding {
        var phrase: String?
        var engines: [SuggestionEngineKind] = []

        func historyExamples(for context: FocusedInputContext, engine: SuggestionEngineKind) -> [String] { [] }
        func phraseContinuation(for request: SuggestionRequest, engine: SuggestionEngineKind) -> String? {
            engines.append(engine)
            return phrase
        }
    }

    private final class CountingEngine: SuggestionGenerating {
        private(set) var calls = 0
        func generateSuggestion(for request: SuggestionRequest) async throws -> SuggestionResult {
            calls += 1
            return SuggestionResult(generation: request.generation, rawText: " model", text: " model", latency: 0.1)
        }
        func resetCachedGenerationContext() async {}
        func continueSuggestion(_ continuation: SuggestionContinuation, maxTokens: Int) async -> SuggestionResult? {
            SuggestionResult(generation: continuation.request.generation, rawText: " more", text: " more", latency: 0.1)
        }
        func pinyinSuggestion(for request: SuggestionRequest, keys: String, scheme: PinyinScheme) async throws
            -> PinyinSuggestionOutput? {
            PinyinSuggestionOutput(reading: .chinese, matched: "试试", text: "试试看", logprob: -1, decodedTokens: 3)
        }
    }

    private func makeEngine(phrase: String?, engine: SuggestionEngineKind = .llamaOpenSource)
        -> (TypingHistoryPhraseEngine, CountingEngine, FixedHistory) {
        let base = TestLifetime.retain(CountingEngine())
        let history = TestLifetime.retain(FixedHistory())
        history.phrase = phrase
        let wrapper = TestLifetime.retain(
            TypingHistoryPhraseEngine(wrapping: base, history: history, engineKind: { engine })
        )
        return (wrapper, base, history)
    }

    func test_confidentPhraseAnswersWithoutCallingTheModel() async throws {
        let (engine, base, _) = makeEngine(phrase: " Senad")

        let result = try await engine.generateSuggestion(for: CotabbyTestFixtures.suggestionRequest())

        XCTAssertEqual(result.text, " Senad")
        XCTAssertTrue(result.spacingIsExact)
        XCTAssertEqual(base.calls, 0)
    }

    /// Refills of a model suggestion reach the model engine. Round 12 shipped with the wrapper
    /// answering nil, which dropped every refill.
    func test_refillsReachTheWrappedEngine() async {
        let (engine, _, _) = makeEngine(phrase: nil)
        let continuation = SuggestionContinuation(
            generation: GenerationContinuation(id: UUID(), promptTokens: [], outputTokens: [], outputBytes: []),
            request: CotabbyTestFixtures.suggestionRequest(), normalizedText: " model"
        )
        let result = await engine.continueSuggestion(continuation, maxTokens: 6)
        XCTAssertEqual(result?.text, " more")
    }

    /// Pinyin suggestions reach the model engine. The first build answered nil from the protocol's
    /// default here, so no card ever appeared in the app.
    func test_pinyinSuggestionsReachTheWrappedEngine() async throws {
        let (engine, _, _) = makeEngine(phrase: nil)
        let output = try await engine.pinyinSuggestion(
            for: CotabbyTestFixtures.suggestionRequest(), keys: "uiui", scheme: .sogouShuangpin
        )
        XCTAssertEqual(output?.text, "试试看")
    }

    func test_noPhraseFallsThroughToTheModel() async throws {
        let (engine, base, _) = makeEngine(phrase: nil)

        let result = try await engine.generateSuggestion(for: CotabbyTestFixtures.suggestionRequest())

        XCTAssertEqual(result.text, " model")
        XCTAssertEqual(base.calls, 1)
    }

    /// A history phrase skips the normalizer, so it takes the insertion safety gate here instead: a
    /// phrase whose ghost would not match what Tab types is treated like no phrase at all.
    func test_phraseTheSafetyGateRefusesFallsThroughToTheModel() async throws {
        let (engine, base, _) = makeEngine(phrase: " see the\u{202E} report")

        let result = try await engine.generateSuggestion(for: CotabbyTestFixtures.suggestionRequest())

        XCTAssertEqual(result.text, " model")
        XCTAssertEqual(base.calls, 1)
    }

    func test_liveEngineKindIsPassedToHistory() async throws {
        let (engine, _, history) = makeEngine(phrase: nil, engine: .openAICompatible)

        _ = try await engine.generateSuggestion(for: CotabbyTestFixtures.suggestionRequest())

        XCTAssertEqual(history.engines, [.openAICompatible])
    }
}
