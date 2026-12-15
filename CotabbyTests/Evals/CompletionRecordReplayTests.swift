import Foundation
import XCTest
@testable import Cotabby

/// Opt-in replay of logged completions through today's prompt code, the way Recent Completions'
/// Replay runs one (`CompletionReplayer`): each record's prompt is rendered again from its prompt
/// source, so a prompt change can be checked on the user's own recorded fields before it ships,
/// including the moments a corpus of phrase starts never reaches, such as a finished message.
///
/// Run with `TEST_RUNNER_COTABBY_RECORD_REPLAY_RECORDS=<folder of record JSON>`
/// `TEST_RUNNER_COTABBY_RECORD_REPLAY_MODEL=<gguf> TEST_RUNNER_COTABBY_RECORD_REPLAY_OUT=<out.json>` and
/// `-only-testing:CotabbyTests/CompletionRecordReplayTests`. Each row holds the replay's raw output
/// beside the live one and the text the user kept, for comparing two builds' outputs.
@MainActor
final class CompletionRecordReplayTests: XCTestCase {
    func testReplayRecords() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let recordsPath = environment["COTABBY_RECORD_REPLAY_RECORDS"],
              let modelPath = environment["COTABBY_RECORD_REPLAY_MODEL"],
              let outputPath = environment["COTABBY_RECORD_REPLAY_OUT"] else {
            throw XCTSkip("Set TEST_RUNNER_COTABBY_RECORD_REPLAY_RECORDS, _MODEL and _OUT")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let files = try FileManager.default.contentsOfDirectory(atPath: recordsPath).filter { $0.hasSuffix(".json") }
        let records: [CompletionRecord] = files
            .compactMap { name -> CompletionRecord? in
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: recordsPath + "/" + name)) else { return nil }
                return try? decoder.decode(CompletionRecord.self, from: data)
            }
            .filter { $0.promptSource != nil && $0.pinyin == nil }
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
            let prompt = try CompletionReplayer.prompt(
                for: record, editedPrompt: nil, fillInTheMiddleAvailable: manager.supportsFillInTheMiddle
            )
            let isFillInTheMiddle = FillInTheMiddlePrompt.isFillInTheMiddle(prompt)
            let options = CompletionReplayer.options(
                for: record, maxTokens: record.settings.maxTokens, isFillInTheMiddle: isFillInTheMiddle
            )
            let output = try await manager.generate(prompt: prompt, options: options, onPartialRawText: nil)
            rows.append([
                "id": record.id, "fillInTheMiddle": isFillInTheMiddle, "typedText": record.inputs.typedText,
                "textAfterCaret": record.inputs.textAfterCaret, "typedNext": record.outcome.typedNext ?? NSNull(),
                "liveRaw": record.output.raw, "raw": output.text
            ])
        }
        let data = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: outputPath))
    }
}
