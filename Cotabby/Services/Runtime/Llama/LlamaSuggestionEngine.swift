import Foundation
import Logging

/// File overview:
/// Wraps the raw llama runtime with prompt/result normalization that is specific to inline
/// completion. This is where raw generated text becomes a short suggestion Cotabby can safely show.
///
/// Keeps prompt normalization separate from the raw llama runtime.
/// That separation matters because prompt strategy changes far more often than model lifecycle code.
@MainActor
final class LlamaSuggestionEngine {
    private let runtimeManager: LlamaRuntimeGenerating
    /// The focus-time warmup in flight, if any. A real generation cancels it on entry so it never
    /// queues behind a warmup for a prompt the user has already typed past.
    private var inflightPrewarmTask: Task<Void, Never>?
    /// The prompt the in-flight prewarm is reading in.
    private var inflightPrewarmPrompt: String?

    init(runtimeManager: LlamaRuntimeGenerating) {
        self.runtimeManager = runtimeManager
    }

    /// Shipped confidence floor (mean per-token log-probability). -infinity disables the gate AND
    /// the per-token logprob computation behind it; any other value turns both on.
    ///
    /// Shipped OFF. A floor of -1.5 won an offline eval sweep (composite quality 0.734 to 0.744,
    /// wrong-shows down 27%, no must-show case lost), but that golden set badly under-represented
    /// real free-form typing: in production logs the same -1.5 floor withheld ~56% of completions,
    /// most of them perfectly usable (passed and suppressed completions sat on either side of the
    /// threshold with no quality difference). Under streaming the gate also paints a partial and
    /// then clears it, which reads as suggestions flickering away. Until the floor is recalibrated
    /// against a representative real-usage distribution, it stays opt-in via
    /// `cotabbyConfidenceFloorOverride`; the eval harness sets that key to measure with the gate on.
    static let defaultConfidenceFloor: Double = -.infinity
    /// `defaults write` escape hatches for dogfooding and field diagnosis without a rebuild.
    static let confidenceFloorOverrideKey = "cotabbyConfidenceFloorOverride"
    static let argmaxStopDisabledKey = "cotabbyArgmaxStopDisabled"

    /// Shipped certainty cutoff (see `SuggestionWindow`): the ghost ends before the word that would
    /// make what it shows, counted from the caret, less than this likely; the first word always
    /// shows. As a decode stop on the phrase benchmark (Qwen3.5 4B, 140 English sentences with
    /// screen text) the same floor cut ghosts from 5.5 to 1.7 words and raised the share that is
    /// right in full from 9% to 42%. With the cutoff off the ghost shows the whole token limit.
    static let defaultSequenceProbabilityFloor = 0.2
    static let sequenceProbabilityFloorOverrideKey = "cotabbySequenceProbabilityFloor"
    /// The menu's "Certainty cutoff" switch; the floor keeps its value while the cutoff is off.
    static let certaintyCutoffEnabledKey = "cotabbyCertaintyCutoffEnabled"

    /// The completion log (menu: "Record completions", on by default) needs each generation's
    /// token trace; the per-token probabilities it reads cost two vocabulary passes per token.
    static let recordsCompletionsKey = "cotabbyRecordCompletions"

    static func resolvedRecordsCompletions(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: recordsCompletionsKey) as? Bool ?? true
    }

    /// Whether the certainty cutoff is on: off unless switched on (Jiayi, Dec 4: the ghost shows
    /// the whole token limit by default). Before the switch existed a saved floor above zero meant
    /// on, so an install that set one and never used the switch keeps it.
    static func resolvedCertaintyCutoffEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        if let enabled = defaults.object(forKey: certaintyCutoffEnabledKey) as? Bool { return enabled }
        guard defaults.object(forKey: sequenceProbabilityFloorOverrideKey) != nil else { return false }
        return defaults.double(forKey: sequenceProbabilityFloorOverrideKey) > 0
    }

    /// The floor in force: zero while the cutoff is off, else the saved floor (the default when none
    /// above zero is saved).
    static func resolvedSequenceProbabilityFloor(_ defaults: UserDefaults = .standard) -> Double {
        guard resolvedCertaintyCutoffEnabled(defaults) else { return 0 }
        // A probability: a stray percentage (20 for 0.2) would otherwise hide every word but one.
        let floor = defaults.double(forKey: sequenceProbabilityFloorOverrideKey)
        return floor.isFinite && floor > 0 ? min(floor, 0.95) : defaultSequenceProbabilityFloor
    }

    static func resolvedConfidenceFloor(_ defaults: UserDefaults = .standard) -> Double {
        guard defaults.object(forKey: confidenceFloorOverrideKey) != nil else {
            return defaultConfidenceFloor
        }
        return defaults.double(forKey: confidenceFloorOverrideKey)
    }

    /// Mirrors `resolvedConfidenceFloor`: injectable defaults so the disable toggle is testable
    /// against an isolated suite instead of process-global state.
    static func resolvedStopAtArgmaxEOG(_ defaults: UserDefaults = .standard) -> Bool {
        !defaults.bool(forKey: argmaxStopDisabledKey)
    }

    /// Prefills the prompt KV for the field the user just focused, so the first real suggestion
    /// there only decodes the typed delta instead of the whole cold prompt.
    ///
    /// The llama KV cache does not stay hot across fields: a focus change resets the cached
    /// generation context and destroys the native sequence, so without this the first request in
    /// every field pays a full prefill. Best-effort by design: failures are swallowed, because a
    /// missed warmup costs nothing the cold path would not have paid.
    func prewarm(for request: SuggestionRequest) async {
        cancelInflightPrewarm()
        let options = Self.makeGenerationOptions(for: request)
        let task = Task { [runtimeManager] in
            do {
                try await runtimeManager.prefill(prompt: request.prompt, options: options)
            } catch {
                CotabbyLogger.suggestion.debug(
                    "Llama prewarm skipped: \(error.localizedDescription)",
                    metadata: [
                        "request_id": .string(request.requestID),
                        "engine": .string(SuggestionEngineKind.llamaOpenSource.logLabel)
                    ]
                )
            }
        }
        inflightPrewarmTask = task
        inflightPrewarmPrompt = request.prompt
        await task.value
        // A newer prewarm may have replaced the handle while this one was suspended.
        if inflightPrewarmTask == task {
            inflightPrewarmTask = nil
            inflightPrewarmPrompt = nil
        }
    }

    private func cancelInflightPrewarm() {
        inflightPrewarmTask?.cancel()
        inflightPrewarmTask = nil
        inflightPrewarmPrompt = nil
    }

    /// Lets a request wait for a prewarm that is reading in its own prompt (all but the last few
    /// typed characters), rather than cancelling it and reading the whole prompt in again. The
    /// prewarm at a typing pause is usually still running when the user resumes typing.
    nonisolated static func shouldAwaitPrewarm(prewarmPrompt: String, requestPrompt: String) -> Bool {
        let shared = prewarmPrompt.dropLast(min(64, prewarmPrompt.count / 4))
        return !shared.isEmpty && requestPrompt.hasPrefix(shared)
    }

    /// Executes one generation request and packages the raw and normalized result for the coordinator.
    func generateSuggestion(for request: SuggestionRequest) async throws -> SuggestionResult {
        try await generateSuggestion(for: request, onPartial: nil)
    }

    /// Streaming variant: cumulative raw partials from the decode thread are normalized and
    /// forwarded to `onPartial` on the main actor, so the coordinator can paint ghost text while
    /// the decode is still running. Empty normalizations are withheld (there is nothing useful to
    /// paint), and the returned result remains the authoritative final completion.
    func generateSuggestion(
        for request: SuggestionRequest,
        onPartial: (@MainActor (SuggestionResult) -> Void)?
    ) async throws -> SuggestionResult {
        let baseMetadata: Logger.Metadata = [
            "request_id": .string(request.requestID),
            "engine": .string(SuggestionEngineKind.llamaOpenSource.logLabel)
        ]
        do {
            // A still-running warmup for another prompt must not make this request wait behind it
            // on the runtime's autocomplete lock; cancelling it aborts its native decode mid-chunk.
            // One reading in this request's own prompt is finished instead and then reused.
            if let task = inflightPrewarmTask, let prompt = inflightPrewarmPrompt,
               Self.shouldAwaitPrewarm(prewarmPrompt: prompt, requestPrompt: request.prompt) {
                await task.value
            } else {
                cancelInflightPrewarm()
            }

            let startTime = Date()
            CotabbyLogger.suggestion.debug(
                "Llama generating",
                metadata: baseMetadata.merging([
                    "prompt_bytes": .stringConvertible(request.prompt.count),
                    "max_tokens": .stringConvertible(request.maxPredictionTokens)
                ]) { _, new in new }
            )
            let options = Self.makeGenerationOptions(for: request)
            let timer = DecodeTimer()
            // Nil for a single-shot request, so the decode loop schedules no per-token main-actor
            // work that nobody would receive (its tokens go untimed).
            let onPartialRawText: (@Sendable (String) -> Void)?
            if let onPartial {
                onPartialRawText = { raw in
                    timer.note(raw)
                    // Decode-thread callback; normalization and delivery hop to the main actor.
                    // Hops are independent tasks, so a shorter cumulative can land after a longer
                    // one — the coordinator's monotonic render policy makes that harmless.
                    Task { @MainActor in
                        let normalized = SuggestionTextNormalizer.normalizeDetailed(raw, for: request).text
                        guard !normalized.isEmpty else {
                            return
                        }
                        onPartial(SuggestionResult(
                            generation: request.generation,
                            rawText: raw,
                            text: normalized,
                            latency: Date().timeIntervalSince(startTime),
                            spacingIsExact: true
                        ))
                    }
                }
            } else {
                onPartialRawText = nil
            }
            let output = try await runtimeManager.generate(
                prompt: request.prompt,
                options: options,
                onPartialRawText: onPartialRawText
            )
            try Task.checkCancellation()

            let rawSuggestion = output.text
            // A confidence-suppressed completion never reaches the normalizer (the runtime already
            // withheld the text); attribute the real reason instead of "the model produced nothing".
            // Streamed partials are pre-gate by nature: a completion the floor later withholds can
            // briefly paint and then clear, which is the same contract as any other final-result
            // suppression under streaming.
            let normalization = output.suppressedByLowConfidence
                ? SuggestionNormalizationResult(text: "", suppression: .lowConfidence)
                : SuggestionTextNormalizer.normalizeDetailed(rawSuggestion, for: request)
            let normalizedSuggestion = normalization.text
            let latency = Date().timeIntervalSince(startTime)
            let rawChars = rawSuggestion.count
            let normalizedChars = normalizedSuggestion.count
            let latencyMs = Int(latency * 1000)
            // `suppression_reason` distinguishes an empty ghost text caused by the model producing
            // nothing from one a filter dropped — the join key for judging decode quality on device.
            let suppressionReason = normalization.suppression?.rawValue ?? "none"
            let averageLogprobDescription = output.averageLogprob.map { String(format: "%.3f", $0) } ?? "off"
            CotabbyLogger.suggestion.debug(
                "Llama generated",
                metadata: baseMetadata.merging([
                    "raw_chars": .stringConvertible(rawChars),
                    "normalized_chars": .stringConvertible(normalizedChars),
                    "suppression_reason": .string(suppressionReason),
                    "avg_logprob": .string(averageLogprobDescription),
                    "latency_ms": .stringConvertible(latencyMs)
                ]) { _, new in new }
            )
            CotabbyLogger.llmIO.debug(
                "llama generation",
                metadata: baseMetadata.merging([
                    "prompt": .string(request.prompt),
                    "completion_raw": .string(rawSuggestion),
                    "completion_normalized": .string(normalizedSuggestion),
                    "prompt_bytes": .stringConvertible(request.prompt.utf8.count),
                    "raw_chars": .stringConvertible(rawChars),
                    "normalized_chars": .stringConvertible(normalizedChars),
                    "suppression_reason": .string(suppressionReason),
                    "avg_logprob": .string(averageLogprobDescription),
                    "latency_ms": .stringConvertible(latencyMs),
                    "max_tokens": .stringConvertible(request.maxPredictionTokens)
                ]) { _, new in new }
            )
            var result = SuggestionResult(
                generation: request.generation,
                rawText: rawSuggestion,
                text: normalizedSuggestion,
                latency: latency,
                suppressionReason: normalization.suppression?.rawValue,
                // A base model's completion follows the prompt text exactly: its leading space (or
                // the lack of one) is the model's own word boundary.
                spacingIsExact: true
            )
            result.trace = timer.stamping(output.trace)
            result.tokens = output.tokens
            result.reachedTokenLimit = Self.continues(output, raw: rawSuggestion, normalized: normalizedSuggestion)
            result.continuation = result.reachedTokenLimit ? output.continuation.map {
                SuggestionContinuation(generation: $0, request: request, normalizedText: normalizedSuggestion)
            } : nil
            result.firstWordLatency = timer.firstWordLatency
            return result
        } catch is CancellationError {
            CotabbyLogger.suggestion.debug("Llama generation cancelled", metadata: baseMetadata)
            throw SuggestionClientError.cancelled
        } catch LlamaRuntimeError.cancelled {
            // A cancelled generation is NOT a runtime failure, so it must not reset the KV cache.
            // `LlamaRuntimeManager.generate` surfaces an outer-Task cancellation as
            // `LlamaRuntimeError.cancelled` (its `catch is CancellationError` rethrows it so callers
            // share one error vocabulary). Without this branch that case falls through to the generic
            // `LlamaRuntimeError` handler below and wipes the native KV sequence on every cancel.
            //
            // During fast typing nearly every keystroke supersedes the previous in-flight generation,
            // so that path fired ~twice a second — each time synchronously destroying the prompt KV on
            // the main actor (contending with the keystroke-delivery run loop) and forcing the next
            // keystroke to re-decode the whole prompt from scratch. The cooperative cancel inside
            // `LlamaRuntimeCore.generate` closes the cancelled operation's abort target and retains
            // its validated prompt descriptor. The next request restores that prefix before reuse,
            // or rebuilds on a cache miss. Keep the sequence available for that decision rather
            // than discarding every cancelled request's reusable context here.
            CotabbyLogger.suggestion.debug("Llama generation cancelled (runtime task)", metadata: baseMetadata)
            throw SuggestionClientError.cancelled
        } catch let error as LlamaRuntimeError {
            CotabbyLogger.suggestion.error(
                "Llama runtime error, resetting cache: \(error.localizedDescription)",
                metadata: baseMetadata
            )
            await resetCachedGenerationContext()
            throw SuggestionClientError.unavailable(error.localizedDescription)
        } catch let error as SuggestionClientError {
            CotabbyLogger.suggestion.error(
                "Suggestion client error, resetting cache: \(error.localizedDescription)",
                metadata: baseMetadata
            )
            await resetCachedGenerationContext()
            throw error
        } catch {
            CotabbyLogger.suggestion.error(
                "Unexpected generation error, resetting cache: \(error.localizedDescription)",
                metadata: baseMetadata
            )
            await resetCachedGenerationContext()
            throw SuggestionClientError.generationFailed(error.localizedDescription)
        }
    }

    /// Drops the native llama KV cache. The reset is synchronous on the main actor, so it is
    /// ordered before the next generation request that crosses this engine boundary.
    func resetCachedGenerationContext() async {
        // The editing context moved on, so a warmup for the previous field's prompt is stale.
        cancelInflightPrewarm()
        runtimeManager.resetPromptCache()
    }

    /// Decodes up to `maxTokens` more tokens after `continuation`, from the model's own last token
    /// with the suggestion's frozen prompt. The cumulative output is normalized as a whole, so
    /// spacing and cuts at its end come out as for one long generation; the refill is what that
    /// adds to the text already shown. Nil when the runtime cannot continue or the normalized text
    /// no longer starts with what was there (a cut or a suppression of the whole).
    func continueSuggestion(_ continuation: SuggestionContinuation, maxTokens: Int) async -> SuggestionResult? {
        let request = continuation.request
        let started = Date()
        let options = Self.makeGenerationOptions(for: request, maxPredictionTokens: maxTokens)
        guard let output = try? await runtimeManager.continueGeneration(continuation.generation, options: options) else {
            return nil
        }
        let normalized = SuggestionTextNormalizer.normalizeDetailed(output.text, for: request).text
        guard normalized.hasPrefix(continuation.normalizedText) else { return nil }
        var result = SuggestionResult(
            generation: request.generation, rawText: output.text,
            text: String(normalized.dropFirst(continuation.normalizedText.count)),
            latency: Date().timeIntervalSince(started), spacingIsExact: true
        )
        result.tokens = output.tokens
        result.reachedTokenLimit = Self.continues(output, raw: output.text, normalized: normalized)
        result.continuation = result.reachedTokenLimit ? output.continuation.map {
            SuggestionContinuation(generation: $0, request: request, normalizedText: normalized)
        } : nil
        result.resumedInPlace = output.resumedInPlace
        result.trace = output.trace
        return result
    }

    /// More may follow only when decoding ran to its budget and the shown text runs to where it
    /// stopped: a cut at a line break or a template marker ends the suggestion there.
    private static func continues(_ output: LlamaGenerationOutput, raw: String, normalized: String) -> Bool {
        output.reachedTokenLimit && raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .hasSuffix(normalized.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// One shared mapping from a request to engine options so prewarm prefills decode under the
    /// exact sampling fingerprint the following generation will validate its KV reuse against.
    private static func makeGenerationOptions(
        for request: SuggestionRequest, maxPredictionTokens: Int? = nil
    ) -> LlamaGenerationOptions {
        LlamaGenerationOptions(
            maxPredictionTokens: maxPredictionTokens ?? request.maxPredictionTokens,
            temperature: request.temperature,
            topK: request.topK,
            topP: request.topP,
            minP: request.minP,
            repetitionPenalty: request.repetitionPenalty,
            seed: request.randomSeed,
            singleLine: !request.isMultiLineEnabled,
            forceWordContinuation: MidWordContinuationPolicy.shouldForceContinuation(
                precedingText: request.context.precedingText,
                trailingText: request.context.trailingText
            ),
            confidenceFloor: resolvedConfidenceFloor(),
            sequenceProbabilityFloor: resolvedSequenceProbabilityFloor(),
            recordsTrace: resolvedRecordsCompletions(),
            stopAtArgmaxEOG: resolvedStopAtArgmaxEOG()
        )
    }
}

extension LlamaSuggestionEngine: SuggestionGenerating {}

/// When each piece of a streamed generation was decoded, noted from the decode thread: the first
/// complete word's time (the wait before the ghost has something to take) and each token's, for the
/// completion log. Times count from the request's start, so prompt reading is included.
nonisolated private final class DecodeTimer: @unchecked Sendable {
    private let lock = NSLock()
    private let start = Date()
    private var firstWord: TimeInterval?
    /// The cumulative raw text's length after each token, and when it got there.
    private var marks: [(length: Int, elapsed: TimeInterval)] = []

    func note(_ raw: String) {
        let elapsed = Date().timeIntervalSince(start)
        lock.lock()
        defer { lock.unlock() }
        marks.append((raw.count, elapsed))
        if firstWord == nil, SuggestionWords.hasCompleteFirstWord(raw) { firstWord = elapsed }
    }

    var firstWordLatency: TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return firstWord
    }

    /// `trace` with each token stamped with when the text through it had been decoded. The trace's
    /// tokens add up to the same raw text the partials grow, so a token's time is that of the first
    /// partial that reaches its end.
    func stamping(_ trace: GenerationTrace?) -> GenerationTrace? {
        guard var trace else { return nil }
        lock.lock()
        defer { lock.unlock() }
        var length = 0
        var mark = marks.startIndex
        for index in trace.tokens.indices {
            length += trace.tokens[index].text.count
            while mark < marks.endIndex, marks[mark].length < length { mark += 1 }
            guard mark < marks.endIndex else { break }
            trace.tokens[index].milliseconds = Int((marks[mark].elapsed * 1000).rounded())
        }
        return trace
    }
}
