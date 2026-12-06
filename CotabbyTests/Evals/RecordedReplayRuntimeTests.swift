import XCTest
@testable import Cotabby

/// The model-free halves of the GPU replay: an export records each distinct request once with its
/// cache group, and recorded outputs come back as the runtime output the native core would build.
@MainActor
final class RecordedReplayRuntimeTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("recorded-replay-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func options(forceWord: Bool = false) -> LlamaGenerationOptions {
        LlamaGenerationOptions(maxPredictionTokens: 11, temperature: 0.1, topK: 20, topP: 0.7, minP: 0.08,
                               repetitionPenalty: 1.025, seed: 42, singleLine: true, forceWordContinuation: forceWord)
    }

    func testExportRecordsEachDistinctRequestOnceWithItsCacheGroup() async throws {
        let exportDirectory = directory.appendingPathComponent("export")
        let export = try ReplayRequestExport(directory: exportDirectory, runtime: .default)
        let recorder = export.recorder()
        recorder.resetPromptCache()
        let first = try await recorder.generate(prompt: "Thanks for the upd", options: options(), onPartialRawText: nil)
        XCTAssertEqual(first.text, "")
        _ = try await recorder.generate(prompt: "Thanks for the update", options: options(), onPartialRawText: nil)
        recorder.resetPromptCache()
        // The same request again, in a later group: decoded once.
        _ = try await recorder.generate(prompt: "Thanks for the upd", options: options(), onPartialRawText: nil)
        _ = try await recorder.generate(prompt: "Thanks for the upd", options: options(forceWord: true), onPartialRawText: nil)
        export.close()

        let lines = try String(contentsOf: exportDirectory.appendingPathComponent("requests.jsonl"), encoding: .utf8)
            .split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines.map { $0?["group"] as? Int }, [1, 1, 2])
        XCTAssertEqual(lines.first??["trailingWordBytes"] as? Int, 4)
        XCTAssertEqual((lines.last??["options"] as? [String: Any])?["forceWordContinuation"] as? Bool, true)
        let runtime = try JSONSerialization.jsonObject(
            with: Data(contentsOf: exportDirectory.appendingPathComponent("runtime.json"))) as? [String: Any]
        XCTAssertEqual(runtime?["contextWindowTokens"] as? Int, Int(LlamaRuntimeConfiguration.default.contextWindowTokens))
        XCTAssertEqual(runtime?["stopMarkers"] as? [String], ControlTokenMarkers.stopMarkers)
        XCTAssertThrowsError(try ReplayRequestExport(directory: exportDirectory, runtime: .default))
    }

    func testRecordedOutputsAnswerAsTheNativeCoreWould() async throws {
        let key = try ReplayRequest(prompt: "Thanks for the upd", options: options()).key()
        let failing = try ReplayRequest(prompt: "Thanks", options: options()).key()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"model": "/models/m.gguf", "modelSHA256": "abc"}"#.utf8).write(to: directory.appendingPathComponent("run.json"))
        // "e\u{301}" combines into one Character with the "e" before it, so that token's piece is
        // empty, as `String.dropFirst` names it in the core's decode loop.
        let lines = [
            #"{"key": "\#(key)", "text": "ate. Cafe\#u{301}", "steps": ["ate", "ate.", "ate. Cafe", "ate. Cafe\#u{301}"], "#
                + #""probabilities": [1, 1, 1, 1], "reachedTokenLimit": true}"#,
            #"{"key": "\#(failing)", "error": "Prompt decoding failed."}"#
        ]
        try Data(lines.joined(separator: "\n").utf8).write(to: directory.appendingPathComponent("outputs.jsonl"))
        let recorded = try RecordedReplayOutputs(directory: directory)
        XCTAssertEqual(recorded.model, "/models/m.gguf")
        let runtime = recorded.runtime()

        let output = try await runtime.generate(prompt: "Thanks for the upd", options: options(), onPartialRawText: nil)
        XCTAssertEqual(output.text, "ate. Cafe\u{301}")
        XCTAssertEqual(output.tokens.map(\.text), ["ate", ".", " Cafe", ""])
        XCTAssertTrue(output.reachedTokenLimit)
        XCTAssertNil(output.averageLogprob)

        do {
            _ = try await runtime.generate(prompt: "Thanks", options: options(), onPartialRawText: nil)
            XCTFail("A recorded error must be thrown")
        } catch LlamaRuntimeError.generationFailed(let message) {
            XCTAssertEqual(message, "Prompt decoding failed.")
        }
        // Different options are a different request: never answered with another's output.
        do {
            _ = try await runtime.generate(prompt: "Thanks for the upd", options: options(forceWord: true), onPartialRawText: nil)
            XCTFail("A request without a recorded output must fail")
        } catch LlamaRuntimeError.generationFailed(let message) {
            XCTAssertTrue(message.hasPrefix("No recorded output"))
        }
    }
}
