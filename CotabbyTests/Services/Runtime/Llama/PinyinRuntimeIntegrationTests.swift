import Foundation
import XCTest
@testable import Cotabby

/// Opt-in real-model checks for pinyin suggestions (`LlamaRuntimeCore.pinyinSuggestion`), skipped
/// unless `COTABBY_TEST_MODEL_PATH` names a GGUF.
///
/// The search must return text whose characters explain the typed keys, pick English when the keys
/// spell the start of the obvious English word, and leave the prompt cache as `prefill` would, so the
/// ordinary suggestion after a composition is the same as one from a fresh cache. Run them with a
/// hybrid model (Qwen3.5) as well as a transformer: its cache rewinds only through a checkpoint near
/// the prompt's end, and the short prompts here have none, so they also cover reading it again.
///
/// `testReplayMatchesThePrototype` additionally replays cases exported from the offline prototype
/// (`COTABBY_PINYIN_CASES`, JSON lines with `prompt`, `keys`, `scheme`, `word`, `kind`) and writes the
/// share of suggestions that start with the word actually typed, with decode counts and latency, to
/// `COTABBY_PINYIN_REPORT`, so the in-app search can be compared with the prototype's numbers.
final class PinyinRuntimeIntegrationTests: XCTestCase {
    func testChineseKeysGiveConsistentCharacters() throws {
        let core = try makeCore()
        defer { core.shutdown() }
        let prompt = "我们今天讨论一下"
        let output = try XCTUnwrap(core.pinyinSuggestion(prompt: prompt, keys: "vswf", scheme: .sogouShuangpin, options: options))
        XCTAssertEqual(output.reading, .chinese)
        XCTAssertNotNil(PinyinKeyMatcher(keys: "vswf", scheme: .sogouShuangpin).explainedPrefixLength(of: output.matched),
                        "\(output.matched) must explain vswf")
        XCTAssertTrue(output.text.hasPrefix(output.matched))
    }

    func testEnglishLettersReadAsEnglish() throws {
        let core = try makeCore()
        defer { core.shutdown() }
        let output = try XCTUnwrap(core.pinyinSuggestion(
            prompt: "Thanks for the quick review. I pushed an", keys: "upd", scheme: .fullPinyin, options: options
        ))
        XCTAssertEqual(output.reading, .english)
        XCTAssertTrue(output.text.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("upd"), output.text)
    }

    /// The cache is left holding the prompt: the next ordinary suggestion equals a fresh one.
    func testSearchLeavesThePromptCacheReusable() throws {
        let core = try makeCore()
        defer { core.shutdown() }
        let prompt = "Hi Alex, thanks for sending the project update. I will review the schedule and send you my"
        _ = try core.pinyinSuggestion(prompt: prompt, keys: "fe", scheme: .fullPinyin, options: options)
        let afterSearch = try core.generate(prompt: prompt, options: options)
        core.resetPromptCache()
        let fresh = try core.generate(prompt: prompt, options: options)
        XCTAssertEqual(afterSearch.text, fresh.text)
    }

    func testReplayMatchesThePrototype() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let casesPath = environment["COTABBY_PINYIN_CASES"], let reportPath = environment["COTABBY_PINYIN_REPORT"] else {
            throw XCTSkip("Set COTABBY_PINYIN_CASES and COTABBY_PINYIN_REPORT to replay prototype cases")
        }
        let core = try makeCore(contextWindowTokens: 4096)
        defer { core.shutdown() }
        struct Case: Decodable {
            let prompt: String
            let keys: String
            let scheme: String
            let word: String
            let kind: String
            let maxTokens: Int?
        }
        let lines = try String(contentsOfFile: casesPath, encoding: .utf8).split(separator: "\n")
        var rows: [String] = []
        var right = 0, chinese = 0, english = 0, none = 0, decodes = 0
        var latencies: [Double] = []
        // The same keys again with the prompt already read: the cost of each later key in a composition.
        var warmLatencies: [Double] = []
        for line in lines {
            let item = try JSONDecoder().decode(Case.self, from: Data(line.utf8))
            let scheme: PinyinScheme = item.scheme == "full" ? .fullPinyin : .sogouShuangpin
            let started = Date()
            let heals = LlamaSuggestionEngine.pinyinHealsPromptEnd(precedingText: item.prompt)
            let output = try core.pinyinSuggestion(
                prompt: item.prompt, keys: item.keys, scheme: scheme, healsPromptEnd: heals, options: options
            )
            latencies.append(Date().timeIntervalSince(started))
            let warmStarted = Date()
            _ = try core.pinyinSuggestion(
                prompt: item.prompt, keys: item.keys, scheme: scheme, healsPromptEnd: heals, options: options
            )
            warmLatencies.append(Date().timeIntervalSince(warmStarted))
            let shown = output.map { item.kind == "en" ? $0.text.trimmingCharacters(in: .whitespaces) : $0.text } ?? ""
            let isRight = item.kind == "en" ? shown.lowercased().hasPrefix(item.word.lowercased()) : shown.hasPrefix(item.word)
            right += isRight ? 1 : 0
            switch output?.reading {
            case .chinese: chinese += 1
            case .english: english += 1
            case nil: none += 1
            }
            decodes += output?.decodedTokens ?? 0
            // The opt-in report is local to the person running the replay. Include the actual
            // conversion so a ranked-but-unusual reading can be diagnosed independently of accuracy.
            let matched = output?.matched ?? ""
            rows.append("\(item.kind)\t\(item.keys)\t\(output?.reading.rawValue ?? "none")\t\(isRight)\t\(matched)\t\(shown)")
        }
        func quantile(_ values: [Double], _ fraction: Double) -> Int {
            let sorted = values.sorted()
            return sorted.isEmpty ? 0 : Int(sorted[min(sorted.count - 1, Int(Double(sorted.count) * fraction))] * 1000)
        }
        let summary = "cases \(lines.count) right \(right) chinese \(chinese) english \(english) none \(none) "
            + "decoded_tokens \(decodes) latency_median_ms \(quantile(latencies, 0.5)) latency_p90_ms \(quantile(latencies, 0.9)) "
            + "warm_median_ms \(quantile(warmLatencies, 0.5)) warm_p90_ms \(quantile(warmLatencies, 0.9))"
        try ([summary] + rows).joined(separator: "\n").write(toFile: reportPath, atomically: true, encoding: .utf8)
    }

    /// Times completed requests for each successive key after the first-key prompt prefill.
    /// Input and output files are opt-in and local; no captured editor context belongs here.
    func testReportPerKeystrokeLatency() throws {
        let env = ProcessInfo.processInfo.environment
        guard let cases = env["COTABBY_PINYIN_TIMING_CASE"], let report = env["COTABBY_PINYIN_TIMING_REPORT"] else {
            throw XCTSkip("Set a local timing case and output path.")
        }
        struct Case: Decodable {
            let prompt: String
            let keys: String
            let scheme: String
            let maxTokens: Int?
        }
        let item = try JSONDecoder().decode(Case.self, from: Data(contentsOf: URL(fileURLWithPath: cases)))
        let scheme: PinyinScheme = item.scheme == "sogou" ? .sogouShuangpin : .fullPinyin
        let core = try makeCore(contextWindowTokens: 4096)
        defer { core.shutdown() }
        let options = replayOptions(maxTokens: item.maxTokens ?? 8)
        var times: [String: [Int]] = [:], words: [String: String] = [:]
        for _ in 0..<5 {
            var keys = ""
            let prefillStart = ProcessInfo.processInfo.systemUptime
            try core.prefill(prompt: item.prompt, options: options)
            if let first = item.keys.first {
                times[String(first), default: []].append(Int(((ProcessInfo.processInfo.systemUptime - prefillStart) * 1000).rounded()))
                words[String(first)] = "(prefill only)"
            }
            for letter in item.keys {
                keys.append(letter)
                guard keys.count >= SuggestionCoordinator.minimumPinyinKeys else { continue }
                let started = ProcessInfo.processInfo.systemUptime
                let result = try core.pinyinSuggestion(prompt: item.prompt, keys: keys, scheme: scheme,
                                                      healsPromptEnd: LlamaSuggestionEngine.pinyinHealsPromptEnd(precedingText: item.prompt),
                                                      options: options)
                times[keys, default: []].append(Int(((ProcessInfo.processInfo.systemUptime - started) * 1000).rounded()))
                words[keys] = result?.matched ?? ""
            }
        }
        let lines = times.keys.sorted { $0.count < $1.count }.map { key -> String in
            let values = times[key]!.sorted()
            return "\(key)\t\(words[key] ?? "")\tmedian_ms=\(values[values.count / 2])\truns_ms=\(values)"
        }
        try lines.joined(separator: "\n").write(toFile: report, atomically: true, encoding: .utf8)
    }

    private var options: LlamaGenerationOptions { replayOptions(maxTokens: 8) }

    private func replayOptions(maxTokens: Int) -> LlamaGenerationOptions {
        LlamaGenerationOptions(
            maxPredictionTokens: maxTokens, temperature: 0.1, topK: 20, topP: 0.7, minP: 0.08,
            repetitionPenalty: 1.025, seed: 42, stopAtArgmaxEOG: false
        )
    }

    private func makeCore(contextWindowTokens: Int32 = 1024) throws -> LlamaRuntimeCore {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["COTABBY_TEST_MODEL_PATH"] ?? environment["COTABBY_EVAL_MODEL_PATH"],
              path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("Set COTABBY_TEST_MODEL_PATH to an absolute GGUF path for native integration tests")
        }
        let modelURL = URL(fileURLWithPath: path)
        let core = LlamaRuntimeCore()
        _ = try core.prepare(
            resolvedRuntime: ResolvedLlamaRuntime(modelFileURL: modelURL, modelDisplayName: modelURL.lastPathComponent),
            configuration: LlamaRuntimeConfiguration(
                runtimeDirectoryPath: nil, preferredModelNames: [], contextWindowTokens: contextWindowTokens,
                batchSize: 256, gpuLayerCount: -1
            )
        )
        return core
    }
}
