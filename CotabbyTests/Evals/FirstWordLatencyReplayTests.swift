import Foundation
import XCTest
@testable import Cotabby

/// Opt-in replay of stored completion prompts that times, for each, when the first word of the
/// suggestion is complete and when the whole decode ends. The ghost shows the first word at the
/// first time when partials stream and at the second when they do not, so the two compare the
/// suggestion's first appearance with and without first-word streaming on the user's own prompts.
///
/// Each prompt runs twice and the second run is timed: typing keeps the prompt cache warm, so a
/// cold first read would mostly measure prompt reading. Run with
/// `TEST_RUNNER_COTABBY_FIRST_WORD_RECORDS=<CompletionLog/recent> TEST_RUNNER_COTABBY_FIRST_WORD_MODEL=<gguf>`
/// `TEST_RUNNER_COTABBY_FIRST_WORD_OUT=<out.json>` (optional `..._TOKENS`, default 12, the decode of
/// the default 6-token length) and `-only-testing:CotabbyTests/FirstWordLatencyReplayTests`.
@MainActor
final class FirstWordLatencyReplayTests: XCTestCase {
    /// Written from the decode thread, read after the generation returns.
    private final class FirstWordClock: @unchecked Sendable {
        private let lock = NSLock()
        private let start = ContinuousClock.now
        private var firstWord: Duration?

        func note(_ raw: String) {
            lock.lock()
            defer { lock.unlock() }
            if firstWord == nil, SuggestionUnits.hasCompleteFirstUnit(raw) { firstWord = start.duration(to: .now) }
        }

        var milliseconds: (firstWord: Double?, now: Double) {
            lock.lock()
            defer { lock.unlock() }
            return (firstWord.map(Self.milliseconds), Self.milliseconds(start.duration(to: .now)))
        }

        private static func milliseconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        }
    }

    func testReplayStoredPrompts() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let recordsPath = environment["COTABBY_FIRST_WORD_RECORDS"], let modelPath = environment["COTABBY_FIRST_WORD_MODEL"],
              let outputPath = environment["COTABBY_FIRST_WORD_OUT"] else {
            throw XCTSkip("Set TEST_RUNNER_COTABBY_FIRST_WORD_RECORDS, _MODEL and _OUT")
        }
        let tokens = Int(environment["COTABBY_FIRST_WORD_TOKENS"] ?? "") ?? 12
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let records = try FileManager.default.contentsOfDirectory(atPath: recordsPath)
            .filter { $0.hasSuffix(".json") }
            .compactMap { try? decoder.decode(CompletionRecord.self, from: Data(contentsOf: URL(fileURLWithPath: recordsPath + "/" + $0))) }
            .sorted { $0.createdAt < $1.createdAt }
        XCTAssertFalse(records.isEmpty)

        let model = URL(fileURLWithPath: modelPath)
        let defaults = LlamaRuntimeConfiguration.default
        let manager = LlamaRuntimeManager(
            configuration: LlamaRuntimeConfiguration(
                runtimeDirectoryPath: model.deletingLastPathComponent().path, preferredModelNames: [model.lastPathComponent],
                contextWindowTokens: defaults.contextWindowTokens, batchSize: defaults.batchSize, gpuLayerCount: defaults.gpuLayerCount
            ),
            runtimeLocator: BundledRuntimeLocator()
        )
        try await manager.prepare()
        defer { manager.shutdownSync(timeoutSeconds: 5) }

        var rows: [[String: Any]] = []
        for record in records {
            var options = LlamaGenerationOptions(
                maxPredictionTokens: tokens, temperature: record.settings.temperature, topK: record.settings.topK,
                topP: record.settings.topP, minP: record.settings.minP, repetitionPenalty: record.settings.repetitionPenalty, seed: 42
            )
            options.singleLine = true
            _ = try await manager.generate(prompt: record.prompt, options: options, onPartialRawText: nil)
            let clock = FirstWordClock()
            let output = try await manager.generate(prompt: record.prompt, options: options) { raw, _ in clock.note(raw) }
            let (firstWord, total) = clock.milliseconds
            rows.append(["id": record.id, "text": output.text, "firstWordMs": firstWord ?? NSNull(), "totalMs": total,
                         "liveMs": record.output.latencyMilliseconds, "length": record.inputs.lengthPreset ?? ""])
        }
        let data = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: outputPath))
    }
}
