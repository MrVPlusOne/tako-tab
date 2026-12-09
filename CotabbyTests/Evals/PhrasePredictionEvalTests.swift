import CryptoKit
import XCTest
@testable import Cotabby

/// Opt-in accuracy replay. One runner owns a bounded pool of independent local engines, resets
/// their prompt caches at phrase boundaries, and advances only through reference text. Waiting for final
/// output at each checkpoint isolates prediction quality from typing speed and cancellation;
/// LlamaTypingSessionEvalTests remains the separate timing/interruption benchmark.
///
/// Use `python3 scripts/phrase_eval.py run`. That tool injects settings into the xctestrun file
/// because xcodebuild does not reliably forward shell environment variables to the test host.
@MainActor
final class PhrasePredictionEvalTests: XCTestCase {
    func testReplayCorpus() async throws {
        #if RUN_LLAMA_EVAL
        let environment = ProcessInfo.processInfo.environment
        // RUN_LLAMA_EVAL alone must not accidentally add thousands of generations to the older
        // opt-in suites. A second runtime switch is set only by the phrase-eval CLI.
        try XCTSkipUnless(environment["COTABBY_PHRASE_EVAL"] == "1", "Use scripts/phrase_eval.py run")
        let options = try Options(environment)
        // Developer dogfood overrides live in the app's UserDefaults domain. Pin the shipped
        // values in this test process's higher-priority, in-memory argument domain so a personal
        // preference cannot change the experiment. Restore the old domain when this test exits;
        // no set(_:forKey:) call writes to the user's persistent app preferences.
        let defaults = UserDefaults.standard
        let previousArgumentDomain = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var replayArgumentDomain = previousArgumentDomain
        replayArgumentDomain[LlamaSuggestionEngine.confidenceFloorOverrideKey] = NSNumber(value: LlamaSuggestionEngine.defaultConfidenceFloor)
        replayArgumentDomain[LlamaSuggestionEngine.argmaxStopDisabledKey] = false
        defaults.setVolatileDomain(replayArgumentDomain, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(previousArgumentDomain, forName: UserDefaults.argumentDomain) }
        let corpusURL = try options.corpusURL ?? XCTUnwrap(Bundle(for: Self.self).url(forResource: "phrase-prediction-1337", withExtension: "json"))
        let data = try Data(contentsOf: corpusURL)
        let corpus = try JSONDecoder().decode(PhrasePredictionCorpus.self, from: data)
        try corpus.validate(canonical: options.corpusURL == nil)
        let selected = try options.select(corpus.phrases)
        let shards = try PhrasePredictionReplayPlan.shards(phraseCount: selected.count, workers: options.workers)
        // The model step runs natively, or model-free: recording the requests for another machine
        // to decode, or answering them with its recorded outputs (RecordedReplayRuntime.swift).
        let export = try options.exportDirectory.map {
            try ReplayRequestExport(directory: $0, runtime: LlamaEvalRuntime.runtimeConfiguration(
                contextWindowTokens: options.contextWindowTokens))
        }
        defer { export?.close() }
        let recorded = try options.recordedOutputs.map { try RecordedReplayOutputs(directory: $0) }
        let managers = export == nil && recorded == nil
            ? try shards.map { _ in try LlamaEvalRuntime.makeManager(contextWindowTokens: options.contextWindowTokens) } : []
        // Keep every context alive until the task group has drained, including on cancellation.
        // Each manager owns a separate native core, sampler and KV cache: sharing a manager would
        // serialize all workers on that core's autocomplete lock.
        defer { managers.forEach { $0.shutdownSync(timeoutSeconds: 5) } }
        let runtimes: [LlamaRuntimeGenerating] = shards.indices.map { index -> LlamaRuntimeGenerating in
            if let export { return export.recorder() }
            if let recorded { return recorded.runtime() }
            return managers[index]
        }
        // Missing models and failed loads are errors for an explicitly requested benchmark, not
        // a successful-looking skip. Do not download or select a different model automatically.
        // Initialize the native backends sequentially before concurrent generation starts.
        for manager in managers {
            try Task.checkCancellation()
            try await manager.prepare()
        }
        let configuration = options.configuration
        // `COTABBY_PHRASE_TOKEN_DUMP`: write every prompt's final tokens there (`LlamaRuntimeCore.tokenDump`).
        LlamaRuntimeCore.tokenDump = ProcessInfo.processInfo.environment["COTABBY_PHRASE_TOKEN_DUMP"]
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        defer { LlamaRuntimeCore.tokenDump = nil }
        // `COTABBY_PHRASE_NO_HEALING=1`: read prompts without token healing (`LlamaRuntimeCore.disablesTokenHealing`).
        LlamaRuntimeCore.disablesTokenHealing = ProcessInfo.processInfo.environment["COTABBY_PHRASE_NO_HEALING"] == "1"
        defer { LlamaRuntimeCore.disablesTokenHealing = false }
        let settings = CotabbyTestFixtures.settingsSnapshot(
            selectedEngine: .llamaOpenSource, suggestionTokenLimit: options.tokenLimit,
            isSurfaceContextEnabled: options.promptVariant != "content-only",
            userName: options.profile == "personalized" && options.promptVariant != "content-only" ? "Alex" : "",
            responseLanguages: options.profile == "personalized" && options.promptVariant != "content-only" ? ["English"] : [],
            isMultiLineEnabled: false, suppressCompletionsOnTypo: true
        )
        var configurationRecord = Dictionary(uniqueKeysWithValues: Mirror(reflecting: configuration).children.compactMap {
            child -> (String, String)? in
            child.label.map { ($0, String(describing: child.value)) }
        })
        configurationRecord["promptVariant"] = options.promptVariant
        configurationRecord["contextScale"] = String(options.contextScale)
        configurationRecord["contextWindowTokens"] = options.contextWindowTokens.map(String.init) ?? "default"
        configurationRecord["profile"] = options.profile
        configurationRecord["tokenLimit"] = String(options.tokenLimit)
        configurationRecord["settings"] = "single-line; surface metadata and prior draft fixed; synthetic OCR varies; no clipboard/custom rules; profile=\(options.profile); prompt=\(options.promptVariant)"
        configurationRecord["wordPolicy"] = "committed typo gate; unified first-word display; no local fallback in model-only accuracy replay"
        configurationRecord["os"] = ProcessInfo.processInfo.operatingSystemVersionString
        configurationRecord["processors"] = String(ProcessInfo.processInfo.processorCount)
        configurationRecord["confidenceFloor"] = String(LlamaSuggestionEngine.resolvedConfidenceFloor())
        configurationRecord["stopAtArgmaxEOG"] = String(LlamaSuggestionEngine.resolvedStopAtArgmaxEOG())
        configurationRecord["enginePreferenceSource"] = "test-process argument domain; product defaults"
        configurationRecord["selectionSplit"] = options.split
        configurationRecord["selectionSplitSeed"] = String(options.splitSeed)
        configurationRecord["selectionScreenPerCategory"] = String(options.screenPerCategory)
        configurationRecord["typingHistory"] = options.history.map {
            "\($0.entryCount) entries, each phrase sees those before it; examples \($0.use.examples), "
                + "phrases \($0.use.phrases)"
                + ($0.use.examples.hasPrefix("recent") ? ", latest \($0.use.recentLimit) within \(Int($0.use.recentMinutes)) min"
                    + ($0.use.recentSameApp ? " in the same app" : "") : "")
        } ?? "none"
        let modelPath: String
        if export != nil {
            modelPath = "none (request export to \(options.exportDirectory?.path ?? ""))"
            configurationRecord["modelSHA256"] = "none"
            configurationRecord["runtime"] = "request export: scores are not meaningful"
        } else if let recorded {
            modelPath = recorded.model
            configurationRecord["modelSHA256"] = recorded.modelSHA256
            configurationRecord["runtime"] = "recorded outputs: \(recorded.count) from \(options.recordedOutputs?.path ?? "")"
        } else {
            let modelURL = try XCTUnwrap(managers.first?.loadedModelFileURL)
            guard managers.allSatisfy({ $0.loadedModelFileURL == modelURL }) else {
                throw Options.invalid("All workers must evaluate the same model")
            }
            modelPath = modelURL.path
            configurationRecord["modelSHA256"] = try Self.fileSHA256(modelURL)
            configurationRecord["runtime"] = "native"
        }
        let metadata = PhrasePredictionReport.Metadata(
            corpusSHA256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
            corpusVersion: corpus.version, model: modelPath, seed: try XCTUnwrap(configuration.randomSeed),
            mode: options.mode, configuration: configurationRecord, runLabel: options.label,
            contextMode: options.contextMode, workerCount: runtimes.count
        )
        try FileManager.default.createDirectory(at: options.output, withIntermediateDirectories: true)
        let journal = try ReplayJournal(output: options.output)
        defer { journal.close() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Persist identity before inference, so interrupted journals can still be interpreted.
        try encoder.encode(metadata).write(to: options.output.appendingPathComponent("metadata.json"), options: .atomic)
        print("REPLAY workers=\(managers.count); independent native contexts; latency includes worker contention")
        // MainActor isolates the journal and AppKit spell checker. Each awaited generation runs
        // on its manager's detached native task, allowing all three cores to compute concurrently.
        // A throwing task group cancels its siblings and waits for their cleanup before returning.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (workerIndex, indices) in shards.enumerated() {
                let runtime = runtimes[workerIndex]
                group.addTask { @MainActor in
                    let engine = LlamaSuggestionEngine(runtimeManager: runtime)
                    let spellChecker = CurrentWordSpellChecker()
                    for index in indices {
                        try Task.checkCancellation()
                        let phrase = selected[index]
                        let scenario = try XCTUnwrap(phrase.scenario)
                        let history = try options.history?.provider(for: phrase.id, bundleIdentifier: scenario.bundleIdentifier)
                        for condition in PhrasePredictionReplayPlan.conditions(at: index, mode: options.contextMode) {
                            await engine.resetCachedGenerationContext()
                            var observations: [PhrasePredictionObservation] = []
                            for checkpoint in PhrasePredictionScorer.checkpoints(for: phrase, mode: options.mode) {
                                try Task.checkCancellation()
                                observations.append(try await self.observe(
                                    checkpoint, scenario: scenario, condition: condition, engine: engine, spellChecker: spellChecker,
                                    settings: settings, configuration: configuration, promptVariant: options.promptVariant,
                                    history: history, contextScale: options.contextScale
                                ))
                            }
                            let result = PhrasePredictionReport.PhraseResult(phrase: phrase, observations: observations, condition: condition)
                            try journal.append(result)
                            print("PHRASE \(index + 1)/\(selected.count) \(phrase.id) [\(condition.rawValue)] worker=\(workerIndex + 1): \(result.nextWord.correct)/\(result.nextWord.checkpoints)")
                        }
                    }
                }
            }
            for try await _ in group { }
        }
        let results = try PhrasePredictionReplayPlan.orderedResults(
            journal.results, phrases: selected, mode: options.mode, context: options.contextMode
        )
        let report = PhrasePredictionReport(metadata: metadata, phrases: results)
        // These developer escape hatches are read by the engine on every generation. Record and
        // verify their effective values without writing to the user's persisted preferences.
        guard configurationRecord["confidenceFloor"] == String(LlamaSuggestionEngine.resolvedConfidenceFloor()),
              configurationRecord["stopAtArgmaxEOG"] == String(LlamaSuggestionEngine.resolvedStopAtArgmaxEOG()) else {
            throw Options.invalid("Generation preferences changed during replay; rerun with stable settings")
        }
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: options.output.appendingPathComponent("report.json"), options: .atomic)
        try (report.rendered() + "\n").write(to: options.output.appendingPathComponent("summary.txt"), atomically: true, encoding: .utf8)
        print(report.measurementScope)
        print(report.rendered())
        if let export, let directory = options.exportDirectory {
            print("EXPORT \(export.requestCount) requests to \(directory.path)")
        }
        XCTAssertEqual(report.errorCount, 0, "Inference errors are recorded as misses; inspect report.json")
        if options.contextMode == .paired { XCTAssertNotNil(report.contextLift, "Paired results must have matching checkpoints") }
        #else
        throw XCTSkip("Local phrase benchmark: use python3 scripts/phrase_eval.py run")
        #endif
    }

    #if RUN_LLAMA_EVAL
    /// Exercise the CLI/native contract without loading a model. The expected IDs are also
    /// asserted by the Python tests, catching a hash recipe or filter-order mismatch early.
    func testBenchmarkOptionsPreserveSplitAndSamplingIdentity() throws {
        var environment = ["COTABBY_PHRASE_OUTPUT": "/tmp/cotabby-options-test"]
        let defaults = try Options(environment)
        XCTAssertEqual(defaults.configuration, LlamaEvalRuntime.configuration)
        XCTAssertEqual(defaults.tokenLimit, LlamaEvalRuntime.configuration.defaultSuggestionTokenLimit)
        environment["COTABBY_PHRASE_TOKEN_LIMIT"] = "10"
        environment["COTABBY_PHRASE_PROFILE"] = "personalized"
        environment["COTABBY_PHRASE_PROMPT_VARIANT"] = "compact-surface"
        XCTAssertEqual(try Options(environment).tokenLimit, 10)
        var badLength = environment
        badLength["COTABBY_PHRASE_TOKEN_LIMIT"] = "100"
        XCTAssertThrowsError(try Options(badLength))
        environment.merge([
            "COTABBY_PHRASE_SPLIT": "screen", "COTABBY_PHRASE_CATEGORY": "science",
            "COTABBY_PHRASE_PER_CATEGORY": "3", "COTABBY_PHRASE_TEMPERATURE": "0",
            "COTABBY_PHRASE_REPETITION_PENALTY": "1.025", "COTABBY_PHRASE_TOP_K": "0",
            "COTABBY_PHRASE_TOP_P": "1", "COTABBY_PHRASE_MIN_P": "0", "COTABBY_PHRASE_SEED": "12648430"
        ]) { _, new in new }
        let options = try Options(environment)
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "phrase-prediction-1337", withExtension: "json"))
        let corpus = try JSONDecoder().decode(PhrasePredictionCorpus.self, from: Data(contentsOf: url))
        let selected = try options.select(corpus.phrases)
        XCTAssertEqual(selected.map(\.id), ["science-008", "science-127", "science-164"])
        environment["COTABBY_PHRASE_SPLIT"] = "heldout"
        XCTAssertEqual(try Options(environment).select(corpus.phrases).map(\.id), ["science-101", "science-135", "science-163"])
        let phrase = try XCTUnwrap(selected.first)
        let checkpoint = try XCTUnwrap(PhrasePredictionScorer.checkpoints(for: phrase, mode: .word).first)
        let request = PhrasePredictionScreenContext.request(
            checkpoint: checkpoint, scenario: try XCTUnwrap(phrase.scenario), condition: .none,
            settings: CotabbyTestFixtures.settingsSnapshot(selectedEngine: .llamaOpenSource),
            configuration: options.configuration
        )
        XCTAssertEqual(request.temperature, 0)
        XCTAssertEqual(request.repetitionPenalty, 1.025)
        XCTAssertEqual(request.topK, 0)
        XCTAssertEqual(request.topP, 1)
        XCTAssertEqual(request.minP, 0)
        XCTAssertEqual(request.randomSeed, 12648430)
        for (key, value) in [("SEED", "0"), ("SEED", "4294967295"), ("TOP_K", "-1"),
                             ("TOP_K", "2147483648"), ("TEMPERATURE", "nan"), ("REPETITION_PENALTY", "0")] {
            var invalid = environment
            invalid["COTABBY_PHRASE_\(key)"] = value
            XCTAssertThrowsError(try Options(invalid), "Should reject \(key)=\(value)")
        }
    }

    /// The test owns one journal for the entire replay. Actor isolation makes each append atomic
    /// with respect to other workers; the Python progress reader sees only complete JSONL lines.
    /// Results stay in completion order here and are validated/reordered before final scoring.
    @MainActor
    private final class ReplayJournal {
        private let handle: FileHandle
        private let encoder = JSONEncoder()
        private(set) var results: [PhrasePredictionReport.PhraseResult] = []

        init(output: URL) throws {
            let url = output.appendingPathComponent("phrases.jsonl")
            guard !FileManager.default.fileExists(atPath: url.path) else {
                throw Options.invalid("Output already contains phrase results; choose a new output directory")
            }
            FileManager.default.createFile(atPath: url.path, contents: nil)
            handle = try FileHandle(forWritingTo: url)
            encoder.outputFormatting = [.sortedKeys]
        }

        func append(_ result: PhrasePredictionReport.PhraseResult) throws {
            try handle.write(contentsOf: encoder.encode(result) + Data([0x0A]))
            try handle.synchronize()
            results.append(result)
        }

        func close() { try? handle.close() }
    }

    private func observe(
        _ checkpoint: PhrasePredictionScorer.Checkpoint, scenario: PhrasePredictionCorpus.ScreenScenario,
        condition: PhrasePredictionScorer.ContextCondition, engine: LlamaSuggestionEngine,
        spellChecker: CurrentWordSpellChecker, settings: SuggestionSettingsSnapshot,
        configuration: SuggestionConfiguration, promptVariant: String,
        history: ReplayHistory.Provider? = nil,
        contextScale: Double = 1
    ) async throws -> PhrasePredictionObservation {
        guard SuggestionRequestFactory.shouldGenerateSuggestion(for: checkpoint.prefix, trailingText: scenario.documentSuffix ?? "") else {
            return .init(checkpoint: checkpoint, raw: "", shown: nil, suppression: "pre-generation-gate", latencyMilliseconds: 0, error: nil)
        }
        guard !TypoGate.suppresses(precedingText: checkpoint.prefix,
            suppressCompletionsOnTypo: settings.suppressCompletionsOnTypo, isTypo: { spellChecker.isTypo($0) }) else {
            return .init(checkpoint: checkpoint, raw: "", shown: nil, suppression: "committed-typo-gate",
                         latencyMilliseconds: 0, error: nil)
        }
        let request = PhrasePredictionScreenContext.request(
            checkpoint: checkpoint, scenario: scenario, condition: condition,
            settings: settings, configuration: configuration, promptVariant: promptVariant, history: history,
            contextScale: contextScale
        )
        // A phrase history is confident about answers instantly in the app (`TypingHistoryPhraseEngine`).
        if let phrase = history?.phraseContinuation(for: request, engine: settings.selectedEngine),
           InsertionSafetyGate.isSafeToInsert(phrase) {
            return .init(checkpoint: checkpoint, raw: phrase, shown: phrase, suppression: nil, latencyMilliseconds: 0,
                         error: nil, screenExcerpt: request.visualContextSummary, prompt: "[typing-history phrase]")
        }
        let start = ContinuousClock.now
        func elapsed() -> Double {
            let components = start.duration(to: .now).components
            return Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
        }
        do {
            let result = try await engine.generateSuggestion(for: request)
            try Task.checkCancellation()
            let references = Set(WordCompletionFallback.referenceWords(precedingText: checkpoint.prefix,
                trailingText: request.context.trailingText, glossary: settings.extendedContext,
                screenText: request.visualContextSummary ?? "").map { $0.lowercased() })
            let decision = CompletionSeamGuard.presentation(precedingText: checkpoint.prefix, completion: result.text, isFinal: true,
                spellingAssessment: { word in
                    if references.contains(word.lowercased()) || !spellChecker.isTypo(word) { return .known }
                    return spellChecker.bestCorrection(for: word) == nil ? .uncorrectableTypo : .correctableTypo
                })
            let shown: String?
            let suppression: String?
            switch decision {
            case let .show(text, wordOnly):
                // What the ghost shows of it, as a live suggestion would (`SuggestionWindow`).
                let length = SuggestionLength(tokenLimit: settings.suggestionTokenLimit)
                shown = wordOnly || text != result.text ? text : SuggestionWindow.visibleText(
                    in: text, from: 0, tokens: SuggestionToken.spans(for: text, from: result.tokens),
                    length: length, isOpen: result.reachedTokenLimit
                )
                suppression = nil
            case .wait: shown = nil; suppression = "normalizer"
            case .suppress: shown = nil; suppression = "seam-guard"
            }
            return .init(checkpoint: checkpoint, raw: result.rawText, shown: shown, suppression: suppression,
                         latencyMilliseconds: elapsed(), error: nil, screenExcerpt: request.visualContextSummary, prompt: request.prompt)
        } catch is CancellationError {
            throw CancellationError()
        } catch SuggestionClientError.cancelled {
            throw CancellationError()
        } catch {
            return .init(checkpoint: checkpoint, raw: "", shown: nil, suppression: nil,
                         latencyMilliseconds: elapsed(), error: error.localizedDescription,
                         screenExcerpt: request.visualContextSummary, prompt: request.prompt)
        }
    }

    /// Hash in bounded chunks; loading a multi-GB GGUF into Data would distort memory pressure
    /// immediately before the benchmark. This fingerprint distinguishes same-name model files.
    private static func fileSHA256(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let chunk = try file.read(upToCount: 1_048_576), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Test-host configuration is a short-lived value, separate from the app's saved settings.
    /// Invalid filters fail loudly instead of silently reporting an empty or different suite.
    @MainActor
    private struct Options {
        let corpusURL: URL?
        let promptVariant: String
        let tokenLimit: Int
        let profile: String
        let mode: PhrasePredictionScorer.Mode
        let contextMode: PhrasePredictionScorer.ContextMode
        let category: String?
        let phraseID: String?
        let limit: Int?
        let perCategory: Int?
        let split: String
        let splitSeed: UInt32
        let screenPerCategory: Int
        let configuration: SuggestionConfiguration
        /// `COTABBY_PHRASE_CONTEXT_SCALE`: multiplies every prompt length limit (screen text, the
        /// character budget and the token budget) to measure what a longer prompt buys. 1 is the
        /// product. Above 1 the runtime's KV capacity grows to fit (`contextWindowTokens`).
        let contextScale: Double
        let contextWindowTokens: Int32?
        let workers: Int
        /// `COTABBY_PHRASE_EXPORT_REQUESTS`: record the requests there instead of running a model.
        let exportDirectory: URL?
        /// `COTABBY_PHRASE_RECORDED_OUTPUTS`: answer the requests with a GPU run's outputs.
        let recordedOutputs: URL?
        let output: URL
        let label: String
        let history: ReplayHistory?

        init(_ environment: [String: String]) throws {
            if let path = environment["COTABBY_PHRASE_CORPUS"] {
                guard path.hasPrefix("/") else { throw Self.invalid("Corpus path must be absolute") }
                corpusURL = URL(fileURLWithPath: path)
            } else { corpusURL = nil }
            promptVariant = environment["COTABBY_PHRASE_PROMPT_VARIANT"] ?? "production"
            profile = environment["COTABBY_PHRASE_PROFILE"] ?? "plain"
            guard ["production", "content-only", "compact-surface", "compact-language", "fill-in-the-middle"].contains(promptVariant),
                  ["plain", "personalized"].contains(profile) else {
                throw Self.invalid("Unknown prompt variant or profile")
            }
            guard let mode = PhrasePredictionScorer.Mode(rawValue: environment["COTABBY_PHRASE_MODE"] ?? "word") else {
                throw Self.invalid("Mode must be word or character")
            }
            self.mode = mode
            guard let contextMode = PhrasePredictionScorer.ContextMode(rawValue: environment["COTABBY_PHRASE_CONTEXT"] ?? "paired") else {
                throw Self.invalid("Context must be none, screen, or paired")
            }
            self.contextMode = contextMode
            guard let workers = Int(environment["COTABBY_PHRASE_WORKERS"] ?? "3"), (1...3).contains(workers) else {
                throw Self.invalid("Workers must be 1, 2, or 3")
            }
            self.workers = workers
            split = environment["COTABBY_PHRASE_SPLIT"] ?? "all"
            guard ["all", "screen", "heldout"].contains(split) else {
                throw Self.invalid("Split must be all, screen, or heldout")
            }
            guard let splitSeed = UInt32(environment["COTABBY_PHRASE_SPLIT_SEED"] ?? "1337") else {
                throw Self.invalid("Split seed must be an unsigned 32-bit integer")
            }
            self.splitSeed = splitSeed
            guard let screenCount = Int(environment["COTABBY_PHRASE_SCREEN_PER_CATEGORY"] ?? "20"),
                  (1..<191).contains(screenCount) else {
                throw Self.invalid("Screen per-category count must be between 1 and 190")
            }
            screenPerCategory = screenCount
            guard let scale = Double(environment["COTABBY_PHRASE_CONTEXT_SCALE"] ?? "1"), (1...8).contains(scale) else {
                throw Self.invalid("Context scale must be between 1 and 8")
            }
            contextScale = scale
            // Room for the scaled prompt plus the output ceiling and margin, in 1,024-token steps.
            contextWindowTokens = scale == 1 ? nil
                : Int32((Double(SuggestionConfiguration.derivedLlamaPromptTokenBudget) * scale / 1024).rounded(.up) * 1024)
            configuration = try Self.samplingConfiguration(environment, contextWindowTokens: contextWindowTokens)
            guard let tokenLimit = Int(environment["COTABBY_PHRASE_TOKEN_LIMIT"] ?? String(configuration.defaultSuggestionTokenLimit)),
                  SuggestionLength.tokenLimits.contains(tokenLimit) else {
                throw Self.invalid("Token limit must be between 1 and 32")
            }
            self.tokenLimit = tokenLimit
            category = environment["COTABBY_PHRASE_CATEGORY"]
            phraseID = environment["COTABBY_PHRASE_ID"]
            if let raw = environment["COTABBY_PHRASE_LIMIT"] {
                guard let value = Int(raw), value > 0 else { throw Self.invalid("Limit must be a positive integer") }
                limit = value
            } else { limit = nil }
            if let raw = environment["COTABBY_PHRASE_PER_CATEGORY"] {
                guard let value = Int(raw), value > 0 else { throw Self.invalid("Per-category count must be positive") }
                perCategory = value
            } else { perCategory = nil }
            guard let path = environment["COTABBY_PHRASE_OUTPUT"], path.hasPrefix("/") else {
                throw Self.invalid("An absolute output directory is required")
            }
            output = URL(fileURLWithPath: path, isDirectory: true)
            label = environment["COTABBY_PHRASE_LABEL"] ?? "unlabeled"
            let exportPath = environment["COTABBY_PHRASE_EXPORT_REQUESTS"]
            let recordedPath = environment["COTABBY_PHRASE_RECORDED_OUTPUTS"]
            guard [exportPath, recordedPath].compactMap({ $0 }).allSatisfy({ $0.hasPrefix("/") }),
                  exportPath == nil || recordedPath == nil else {
                throw Self.invalid("Export and recorded-output directories must be absolute, and only one may be set")
            }
            exportDirectory = exportPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
            recordedOutputs = recordedPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
            if let path = environment["COTABBY_PHRASE_HISTORY"] {
                guard path.hasPrefix("/") else { throw Self.invalid("History path must be absolute") }
                history = try ReplayHistory(url: URL(fileURLWithPath: path))
            } else { history = nil }
        }

        func select(_ phrases: [PhrasePredictionCorpus.Phrase]) throws -> [PhrasePredictionCorpus.Phrase] {
            // SHA-256 over an explicitly encoded seed/ID pair has the same ordering in Python
            // and Swift. Swift's Hasher intentionally changes across processes and cannot define
            // an experimental split. Membership is fixed before filters, so heldout stays disjoint.
            let candidates: [PhrasePredictionCorpus.Phrase]
            if split == "all" {
                candidates = phrases
            } else {
                var ranked: [(phrase: PhrasePredictionCorpus.Phrase, digest: String)] = []
                for phrase in phrases {
                    let key = String(splitSeed) + ":" + phrase.id
                    let bytes = Data(key.utf8)
                    let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                    ranked.append((phrase: phrase, digest: digest))
                }
                ranked.sort { lhs, rhs in
                    if lhs.digest == rhs.digest { return lhs.phrase.id < rhs.phrase.id }
                    return lhs.digest < rhs.digest
                }
                var ranks: [String: Int] = [:]
                candidates = ranked.compactMap { item in
                    ranks[item.phrase.category, default: 0] += 1
                    let inScreen = ranks[item.phrase.category, default: 0] <= screenPerCategory
                    return inScreen == (split == "screen") ? item.phrase : nil
                }
            }
            var counts: [String: Int] = [:]
            let filtered = candidates.filter {
                guard (category == nil || $0.category == category) && (phraseID == nil || $0.id == phraseID) else { return false }
                counts[$0.category, default: 0] += 1
                return perCategory == nil || counts[$0.category, default: 0] <= (perCategory ?? 0)
            }
            guard !filtered.isEmpty else { throw Self.invalid("No phrases matched the selection") }
            // Replay remains in corpus order even when hash order selected a capped partition.
            // This preserves worker sharding and alternating context order across paired runs.
            let ids = Set(filtered.map(\.id))
            let ordered = phrases.filter { ids.contains($0.id) }
            return Array(ordered.prefix(limit ?? ordered.count))
        }

        /// Each replay owns one immutable configuration snapshot, copied from the shared eval
        /// defaults and modified only by explicit test-host variables. Passing this value through
        /// request construction reaches the native sampler without changing the app's settings.
        private static func samplingConfiguration(
            _ environment: [String: String], contextWindowTokens: Int32?
        ) throws -> SuggestionConfiguration {
            func number(_ name: String, default value: Double, range: ClosedRange<Double>) throws -> Double {
                guard let raw = environment["COTABBY_PHRASE_\(name)"] else { return value }
                guard let parsed = Double(raw), parsed.isFinite, range.contains(parsed) else {
                    throw invalid("Invalid sampling \(name): \(raw)")
                }
                return parsed
            }
            let defaults = LlamaEvalRuntime.configuration
            let temperature = try number("TEMPERATURE", default: defaults.temperature, range: 0...100)
            let penalty = try number("REPETITION_PENALTY", default: defaults.repetitionPenalty, range: 0...100)
            guard penalty > 0 else { throw invalid("Repetition penalty must be positive") }
            let topP = try number("TOP_P", default: defaults.topP, range: 0...1)
            let minP = try number("MIN_P", default: defaults.minP, range: 0...1)
            guard let topK = Int(environment["COTABBY_PHRASE_TOP_K"] ?? String(defaults.topK)),
                  (0...Int(Int32.max)).contains(topK) else { throw invalid("Top-k must be a nonnegative Int32") }
            guard let seed = UInt32(environment["COTABBY_PHRASE_SEED"] ?? String(LlamaEvalRuntime.seed)),
                  seed > 0, seed < UInt32.max else { throw invalid("Seed must be a fixed integer between 1 and 4294967294") }
            return SuggestionConfiguration(
                maxPredictionTokens: defaults.maxPredictionTokens, debounceMilliseconds: defaults.debounceMilliseconds,
                temperature: temperature, topK: topK, topP: topP, minP: minP,
                repetitionPenalty: penalty, randomSeed: seed,
                maxPrefixWords: defaults.maxPrefixWords, maxPrefixCharacters: defaults.maxPrefixCharacters,
                maxSuffixCharacters: defaults.maxSuffixCharacters,
                llamaPromptTokenBudget: contextWindowTokens.map {
                    Int($0) - SuggestionConfiguration.llamaPromptOutputCeilingTokens - SuggestionConfiguration.llamaPromptSafetyMarginTokens
                } ?? defaults.llamaPromptTokenBudget,
                defaultUserName: defaults.defaultUserName, defaultSuggestionTokenLimit: defaults.defaultSuggestionTokenLimit,
                focusPollIntervalMilliseconds: defaults.focusPollIntervalMilliseconds
            )
        }

        static func invalid(_ message: String) -> Error { PhrasePredictionCorpus.ValidationError.invalid(message) }
    }
    #endif
}

/// Optional typing history for the replay (`phrase_eval.py run --history`). The app's history is
/// encrypted on the user's Mac; the replay instead takes a JSON file of past writing, each entry
/// with its time, and gives every phrase only what was written before it (`cutoffs`), so a
/// phrase never sees its own later text. Snapshots of one message (the completion log keeps one
/// per request) collapse to the latest before the cutoff, as the app keeps one record per field.
///
/// `excluded` lists, per phrase, entries that are another version of the phrase's own text (a
/// corpus typed from the field's start would otherwise be shown its own ending as an example: the
/// app's same-document check only sees the text typed so far). `use` picks the history condition
/// for ablations; without it the replay uses history as the app does.
@MainActor
final class ReplayHistory {
    private struct Entry: Decodable {
        let text: String
        let bundleIdentifier: String
        let createdAt: Date
    }

    /// How the replay uses the history.
    struct Use: Decodable {
        /// `index`: the app's ranked examples (`TypingHistoryIndex`). `recent`: the writer's latest
        /// messages before the phrase, newest last, whatever they say. `recent+index`: the best
        /// ranked example, then the latest message. `none`: no examples.
        var examples: String = "index"
        /// Whether phrase shortcuts (`TypingHistoryPhrasePredictor`) may answer.
        var phrases: Bool = true
        /// `recent` only: how far back a message may be, and whether it must be in the same app.
        var recentMinutes: Double = 120
        var recentSameApp: Bool = true
        var recentLimit: Int = 2

        init() {}

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            examples = try container.decodeIfPresent(String.self, forKey: .examples) ?? examples
            phrases = try container.decodeIfPresent(Bool.self, forKey: .phrases) ?? phrases
            recentMinutes = try container.decodeIfPresent(Double.self, forKey: .recentMinutes) ?? recentMinutes
            recentSameApp = try container.decodeIfPresent(Bool.self, forKey: .recentSameApp) ?? recentSameApp
            recentLimit = try container.decodeIfPresent(Int.self, forKey: .recentLimit) ?? recentLimit
            guard ["index", "recent", "recent+index", "none"].contains(examples) else {
                throw PhrasePredictionCorpus.ValidationError.invalid("History examples must be index, recent, recent+index, or none")
            }
        }

        private enum CodingKeys: String, CodingKey {
            case examples, phrases, recentMinutes, recentSameApp, recentLimit
        }
    }

    private struct File: Decodable {
        let entries: [Entry]
        let cutoffs: [String: Date]
        let excluded: [String: [Int]]?
        let use: Use?
    }

    private let file: File
    var entryCount: Int { file.entries.count }
    var use: Use { file.use ?? Use() }

    init(url: URL) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        file = try decoder.decode(File.self, from: Data(contentsOf: url))
    }

    /// The history as the app would have held it when the phrase's completion was recorded.
    func provider(for phraseID: String, bundleIdentifier: String) throws -> Provider {
        guard let cutoff = file.cutoffs[phraseID] else {
            throw PhrasePredictionCorpus.ValidationError.invalid("History has no cutoff for \(phraseID)")
        }
        let excluded = Set(file.excluded?[phraseID] ?? [])
        var kept: [Entry] = []
        let visible = file.entries.indices.filter { file.entries[$0].createdAt < cutoff && !excluded.contains($0) }
        let longestFirst = visible.map { file.entries[$0] }.sorted { (lhs: Entry, rhs: Entry) -> Bool in
            lhs.text.count == rhs.text.count ? lhs.createdAt < rhs.createdAt : lhs.text.count > rhs.text.count
        }
        for entry in longestFirst {
            let opening = entry.text.prefix(40)
            if kept.contains(where: { $0.bundleIdentifier == entry.bundleIdentifier && $0.text.hasPrefix(opening) }) { continue }
            kept.append(entry)
        }
        let records = kept.map {
            TypingHistoryRecord(id: UUID(), bundleIdentifier: $0.bundleIdentifier, domain: nil,
                                createdAt: $0.createdAt, updatedAt: $0.createdAt, text: $0.text, source: .recorded)
        }
        let use = self.use
        var recent: [TypingHistoryIndex.Candidate] = []
        if use.examples.hasPrefix("recent") {
            // Oldest first, so the latest message sits right before the caret text.
            recent = kept
                .filter { cutoff.timeIntervalSince($0.createdAt) <= use.recentMinutes * 60 }
                .filter { !use.recentSameApp || $0.bundleIdentifier == bundleIdentifier }
                .sorted { $0.createdAt > $1.createdAt }
                .prefix(use.recentLimit * 3)
                .reversed()
                .map { TypingHistoryIndex.Candidate(documentText: $0.text, passage: Self.ending(of: $0.text)) }
        }
        return Provider(
            index: TypingHistoryIndex(records: records), phrases: TypingHistoryPhrasePredictor(records: records),
            use: use, recent: recent
        )
    }

    /// A message's last sentences, up to the length the app gives one example.
    private static func ending(of text: String, maxCharacters: Int = 320) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxCharacters else { return trimmed }
        let tail = trimmed.suffix(maxCharacters)
        // Start at a sentence when one starts inside the tail, else at a word.
        if let end = tail.firstIndex(where: \.isSentenceTerminator), tail.index(after: end) < tail.endIndex,
           tail.distance(from: tail.startIndex, to: end) < maxCharacters / 2 {
            return String(tail[tail.index(after: end)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let space = tail.firstIndex(where: \.isWhitespace) else { return String(tail) }
        return String(tail[space...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Answers as `TypingHistoryStore` does, without its caches and stickiness across requests.
    final class Provider: SuggestionHistoryProviding {
        private let index: TypingHistoryIndex
        private let phrases: TypingHistoryPhrasePredictor
        private let use: Use
        private let recent: [TypingHistoryIndex.Candidate]

        init(index: TypingHistoryIndex, phrases: TypingHistoryPhrasePredictor, use: Use, recent: [TypingHistoryIndex.Candidate]) {
            self.index = index
            self.phrases = phrases
            self.use = use
            self.recent = recent
        }

        func historyExamples(for context: FocusedInputContext, engine: SuggestionEngineKind) -> [String] {
            switch use.examples {
            case "recent":
                return latest(use.recentLimit, context: context)
            case "recent+index":
                let latest = latest(1, context: context)
                let ranked = rankedExamples(for: context).filter { !latest.contains($0) }
                return Array(ranked.prefix(1)) + latest
            case "none":
                return []
            default:
                return rankedExamples(for: context)
            }
        }

        /// Fixed for the whole field: the latest `count` messages that are not another version of
        /// the field's own text.
        private func latest(_ count: Int, context: FocusedInputContext) -> [String] {
            let usable = recent.filter {
                !TypingHistoryIndex.examples(from: [$0], currentFieldText: context.precedingText).isEmpty
            }
            return usable.suffix(count).map(\.passage)
        }

        private func rankedExamples(for context: FocusedInputContext) -> [String] {
            let stableText = TypingHistoryQuery.stableText(from: context.precedingText)
            let query = TypingHistoryQuery(
                text: [stableText, context.windowTitle ?? ""].joined(separator: " "),
                bundleIdentifier: context.bundleIdentifier, domain: nil, currentFieldText: context.precedingText
            )
            return TypingHistoryIndex.examples(from: index.candidates(for: query), currentFieldText: context.precedingText)
        }

        func phraseContinuation(for request: SuggestionRequest, engine: SuggestionEngineKind) -> String? {
            guard use.phrases else { return nil }
            return phrases.continuation(
                after: request.context.precedingText,
                limits: TypingHistoryPhrasePredictor.Limits(
                    maxWords: request.suggestionTokenLimit.map { max(1, $0 * 3 / 4) } ?? 8, allowsNewlines: false
                )
            )
        }
    }
}
