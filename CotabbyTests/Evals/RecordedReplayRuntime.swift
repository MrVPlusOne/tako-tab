import CryptoKit
import Foundation
@testable import Cotabby

/// Model-free runtimes for the phrase replay, which split it at the model boundary so the model
/// step can run on another machine (`scripts/gpu-replay`, llama.cpp on a Linux GPU node).
///
/// The replay (`PhrasePredictionEvalTests`) is unchanged around them: the same requests, gates,
/// `LlamaSuggestionEngine` normalization, seam guard, window and scoring. Only the native call
/// behind `LlamaRuntimeGenerating` is replaced:
///
/// 1. `ReplayRequestExport` records every generation request the replay makes (prompt text and
///    generation options, in replay order, numbered by the prompt-cache resets between phrases)
///    and answers each with nothing. Its scores are meaningless; its output is the request list.
/// 2. The GPU runner decodes those requests with the app's native engine, ported decode loop and
///    cache reuse included, and writes the raw output of each.
/// 3. `RecordedReplayOutputs` answers the replay with those outputs, so the report scores them
///    exactly as a live model run would. A request missing from the outputs is a hard error.
///
/// Requests are matched by a hash of everything the runtime reads, so an export made with other
/// settings, prompts or code cannot be scored against stale outputs by accident.
nonisolated struct ReplayRequest: Codable, Equatable, Sendable {
    /// The `LlamaGenerationOptions` the runtime reads, with the sampler seed resolved.
    struct Options: Codable, Equatable, Sendable {
        let maxPredictionTokens: Int
        let temperature: Double
        let topK: Int
        let topP: Double
        let minP: Double
        let repetitionPenalty: Double
        let seed: UInt32
        let singleLine: Bool
        let forceWordContinuation: Bool
        let stopAtArgmaxEOG: Bool
        let computesLogprob: Bool
    }

    let prompt: String
    /// `TokenHealingPlan.trailingWordByteCount(of:)`, which needs Unicode tables the runner lacks.
    let trailingWordBytes: Int?
    let options: Options

    init(prompt: String, options: LlamaGenerationOptions) throws {
        // The runner reproduces the shipping path, where the confidence floor is off (the replay
        // pins it so). Fail instead of silently scoring a run that would have applied it.
        guard options.confidenceFloor == -.infinity else {
            throw LlamaRuntimeError.generationFailed("The GPU replay does not apply a confidence floor")
        }
        self.prompt = prompt
        trailingWordBytes = TokenHealingPlan.trailingWordByteCount(of: prompt)
        self.options = Options(
            maxPredictionTokens: options.maxPredictionTokens, temperature: options.temperature,
            topK: options.topK, topP: options.topP, minP: options.minP,
            repetitionPenalty: options.repetitionPenalty,
            seed: options.seed ?? LlamaRuntimeCore.defaultSamplerSeed, singleLine: options.singleLine,
            forceWordContinuation: options.forceWordContinuation, stopAtArgmaxEOG: options.stopAtArgmaxEOG,
            computesLogprob: options.computesLogprob
        )
    }

    /// SHA-256 of the sorted-key encoding: one key per distinct request, the same in both runs.
    func key() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try encoder.encode(self)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Writes `runtime.json` (the runtime constants the runner needs) and `requests.jsonl` (one line
/// per distinct request) into a directory. Each replay worker gets its own `Recorder`; they share
/// one numbering of cache groups, so the runner can shard by group and still reuse the cache
/// exactly where the Mac's runtime could.
@MainActor
final class ReplayRequestExport {
    private nonisolated struct Line: Encodable {
        let key: String
        /// The cache group: requests between two prompt-cache resets, in order.
        let group: Int
        let prompt: String
        let trailingWordBytes: Int?
        let options: ReplayRequest.Options
    }

    private nonisolated struct RuntimeConstants: Encodable {
        let contextWindowTokens: Int
        let batchSize: Int
        let gpuLayerCount: Int
        let maximumHealedTokenBytes: Int
        let tailRereadTokens: Int
        let checkpointReplayTokens: Int
        let stopMarkers: [String]
    }

    private let handle: FileHandle
    private let encoder = JSONEncoder()
    private var keys: Set<String> = []
    private var groups = 0
    private(set) var requestCount = 0

    init(directory: URL, runtime: LlamaRuntimeConfiguration) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let requests = directory.appendingPathComponent("requests.jsonl")
        guard !FileManager.default.fileExists(atPath: requests.path) else {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: requests.path])
        }
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(RuntimeConstants(
            contextWindowTokens: Int(runtime.contextWindowTokens), batchSize: Int(runtime.batchSize),
            gpuLayerCount: Int(runtime.gpuLayerCount),
            maximumHealedTokenBytes: TokenHealingBuffer.maximumHealedTokenBytes,
            tailRereadTokens: LlamaRuntimeCore.tailRereadTokens,
            checkpointReplayTokens: LlamaRuntimeCore.checkpointReplayTokens,
            stopMarkers: ControlTokenMarkers.stopMarkers
        )).write(to: directory.appendingPathComponent("runtime.json"), options: .atomic)
        encoder.outputFormatting = [.sortedKeys]
        FileManager.default.createFile(atPath: requests.path, contents: nil)
        handle = try FileHandle(forWritingTo: requests)
    }

    func recorder() -> Recorder { Recorder(export: self) }

    func close() { try? handle.close() }

    fileprivate func nextGroup() -> Int {
        groups += 1
        return groups
    }

    fileprivate func record(_ request: ReplayRequest, group: Int) throws {
        let key = try request.key()
        // Identical requests decode identically (each starts from the seeded sampler); keep one.
        guard keys.insert(key).inserted else { return }
        let line = Line(key: key, group: group, prompt: request.prompt,
                        trailingWordBytes: request.trailingWordBytes, options: request.options)
        try handle.write(contentsOf: encoder.encode(line) + Data([0x0A]))
        requestCount += 1
    }

    @MainActor
    final class Recorder: LlamaRuntimeGenerating {
        private let export: ReplayRequestExport
        private var group = 0

        fileprivate init(export: ReplayRequestExport) {
            self.export = export
        }

        func generate(
            prompt: String, options: LlamaGenerationOptions,
            onPartialRawText: (@Sendable (String, [GenerationTrace.Token]) -> Void)?
        ) async throws -> LlamaGenerationOutput {
            try export.record(ReplayRequest(prompt: prompt, options: options), group: group)
            return LlamaGenerationOutput(text: "", averageLogprob: nil, suppressedByLowConfidence: false)
        }

        func resetPromptCache() {
            group = export.nextGroup()
        }

        func prefill(prompt: String, options: LlamaGenerationOptions) async throws {}
    }
}

/// The runner's outputs for an export (`outputs.jsonl`, and `run.json` naming the model), served
/// to the replay in place of the model.
@MainActor
final class RecordedReplayOutputs {
    private nonisolated struct Output: Decodable {
        let key: String
        /// The final raw completion (`LlamaGenerationOutput.text`).
        let text: String?
        /// The visible text after each generated token; the token pieces are its differences.
        let steps: [String]?
        let probabilities: [Double]?
        let reachedTokenLimit: Bool?
        /// The runtime error the native path would have thrown, verbatim.
        let error: String?
    }

    private nonisolated struct Run: Decodable {
        let model: String
        let modelSHA256: String
    }

    let model: String
    let modelSHA256: String
    private let outputs: [String: Output]

    init(directory: URL) throws {
        let run = try JSONDecoder().decode(Run.self, from: Data(contentsOf: directory.appendingPathComponent("run.json")))
        model = run.model
        modelSHA256 = run.modelSHA256
        let decoder = JSONDecoder()
        var outputs: [String: Output] = [:]
        let text = try String(contentsOf: directory.appendingPathComponent("outputs.jsonl"), encoding: .utf8)
        for line in text.split(separator: "\n") where !line.isEmpty {
            let output = try decoder.decode(Output.self, from: Data(line.utf8))
            outputs[output.key] = output
        }
        self.outputs = outputs
    }

    var count: Int { outputs.count }

    func runtime() -> Runtime { Runtime(outputs: self) }

    fileprivate func output(for request: ReplayRequest) throws -> LlamaGenerationOutput {
        let key = try request.key()
        guard let recorded = outputs[key] else {
            throw LlamaRuntimeError.generationFailed("No recorded output for request \(key); export and decode again")
        }
        if let error = recorded.error { throw LlamaRuntimeError.generationFailed(error) }
        let steps = recorded.steps ?? []
        let probabilities = recorded.probabilities ?? Array(repeating: 1, count: steps.count)
        guard probabilities.count == steps.count else {
            throw LlamaRuntimeError.generationFailed("Malformed recorded output \(key)")
        }
        // As `LlamaRuntimeCore.runEngineSampledDecode` names each token's piece: the characters its
        // step adds to the text before it (empty while a scalar is still incomplete).
        var tokens: [GenerationTrace.Token] = []
        var previous = ""
        for (step, probability) in zip(steps, probabilities) {
            tokens.append(.init(text: String(step.dropFirst(previous.count)), probability: probability))
            previous = step
        }
        let averageLogprob = request.options.computesLogprob && !tokens.isEmpty
            ? probabilities.map { log($0) }.reduce(0, +) / Double(tokens.count) : nil
        var output = LlamaGenerationOutput(text: recorded.text ?? "", averageLogprob: averageLogprob,
                                           suppressedByLowConfidence: false)
        output.tokens = tokens
        output.reachedTokenLimit = recorded.reachedTokenLimit ?? false
        return output
    }

    @MainActor
    final class Runtime: LlamaRuntimeGenerating {
        private let outputs: RecordedReplayOutputs

        fileprivate init(outputs: RecordedReplayOutputs) {
            self.outputs = outputs
        }

        func generate(
            prompt: String, options: LlamaGenerationOptions,
            onPartialRawText: (@Sendable (String, [GenerationTrace.Token]) -> Void)?
        ) async throws -> LlamaGenerationOutput {
            try outputs.output(for: ReplayRequest(prompt: prompt, options: options))
        }

        func resetPromptCache() {}

        func prefill(prompt: String, options: LlamaGenerationOptions) async throws {}
    }
}
