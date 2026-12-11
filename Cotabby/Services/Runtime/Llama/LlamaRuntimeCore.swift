import Foundation
import Logging
import CotabbyInference

/// File overview:
/// Owns the C++ inference engine and manages the autocomplete KV cache lifecycle. This is the
/// lowest-level runtime boundary in the app: it loads the GGUF model, owns Cotabby's single
/// autocomplete sequence, tokenizes prompts, samples continuations, and frees native resources on
/// shutdown.
///
/// The engine serializes its one mutable llama context internally. This class is `@unchecked
/// Sendable` rather than an `actor` so native work can execute away from MainActor.
/// `autocompleteLock` serializes autocomplete-specific KV-cache state, while a separate
/// `lifecycleCondition` prevents `shutdown()` from unloading the model during generation.

/// Immutable runtime metadata captured after a model has been successfully prepared.
struct PreparedLlamaRuntime: Sendable {
    let resolvedRuntime: ResolvedLlamaRuntime
    let contextWindowTokens: Int
    let batchSize: Int
    let threadCount: Int
    let gpuLayerCount: Int
    /// The model's fill-in-the-middle tokens, nil when it has none (`FillInTheMiddleTokens`).
    var fillInTheMiddle: FillInTheMiddleTokens?
}

nonisolated final class LlamaRuntimeCore: @unchecked Sendable {
    private var engine = CotabbyInferenceEngine()
    private var preparedRuntime: PreparedLlamaRuntime?

    private let autocompleteLock = NSLock()
    /// The one native sequence kept between requests, with the description of what it holds.
    /// Nil whenever no native sequence exists, so a description can never outlive its sequence.
    /// Guarded by `autocompleteLock`.
    private var cachedSequence: CachedSequence?
    /// Prompt tokens the most recent generate/prefill kept from native KV instead of decoding
    /// (0 after a fresh build). Integration tests read it to prove reuse actually happened;
    /// equal outputs alone cannot distinguish a reused cache from a silent rebuild.
    private(set) var lastReusedPromptTokens = 0
    /// Why the last request read its whole prompt instead of reusing the cache (completion log).
    private(set) var lastRebuildReason: String?
    /// Why the cached prompt was dropped, for the next request's rebuild reason.
    private var droppedCacheReason: String?
    /// The generation whose native state the sequence still holds, so `continueGeneration` can
    /// keep sampling from it. Any other request that touches the sequence clears it. Guarded by
    /// `autocompleteLock`.
    private var resumable: (id: UUID, sequenceID: Int32)?

    /// The sequence the in-flight autocomplete operation is decoding into, published for
    /// `abortInFlightGeneration` to target from the canceller's thread. Guarded by its own lock
    /// because the abort fires while `autocompleteLock` is held by the very work being aborted.
    private let abortTargetLock = NSLock()
    private var abortTarget: AbortTarget?

    /// A restoration miss describes one checkpoint/prefix, not a model family's permanent
    /// capability. Log the first miss prominently and keep trying later compatible prompts.
    private var loggedTrimRejectionForCurrentModel = false

    /// Coordinates model lifecycle with in-flight work. `withActiveOperation` counts each generate
    /// or prefill in and out; `shutdown()` sets the shutting-down flag and blocks until the count
    /// drains before unloading.
    private let lifecycleCondition = NSCondition()
    private var activeOperationCount = 0
    private var isShuttingDown = false

    // MARK: - Model lifecycle

    /// Loads the requested model once and records the characteristics prompt budgeting and the
    /// load log lines need.
    func prepare(
        resolvedRuntime: ResolvedLlamaRuntime,
        configuration: LlamaRuntimeConfiguration
    ) throws -> PreparedLlamaRuntime {
        if let preparedRuntime,
           preparedRuntime.resolvedRuntime.modelFileURL == resolvedRuntime.modelFileURL {
            return preparedRuntime
        }

        if preparedRuntime != nil {
            shutdown()
        }

        CotabbyLogger.runtime.info(
            "Loading model",
            metadata: [
                "model_path": .string(resolvedRuntime.modelFileURL.path),
                "context_window_tokens": .stringConvertible(configuration.contextWindowTokens),
                "batch_size": .stringConvertible(configuration.batchSize),
                "gpu_layers": .stringConvertible(configuration.gpuLayerCount)
            ]
        )
        let status = engine.loadModel(
            resolvedRuntime.modelFileURL.path,
            configuration.gpuLayerCount,
            configuration.contextWindowTokens,
            configuration.batchSize
        )

        guard status == .ok else {
            CotabbyLogger.runtime.error(
                "Model load failed",
                metadata: [
                    "model": .string(resolvedRuntime.modelDisplayName),
                    "model_path": .string(resolvedRuntime.modelFileURL.path)
                ]
            )
            throw LlamaRuntimeError.unavailable(
                "Unable to load \(resolvedRuntime.modelDisplayName) with CotabbyInferenceEngine."
            )
        }

        let result = PreparedLlamaRuntime(
            resolvedRuntime: resolvedRuntime,
            contextWindowTokens: Int(engine.getContextWindowTokens()),
            batchSize: Int(engine.getBatchSize()),
            threadCount: Int(engine.getThreadCount()),
            gpuLayerCount: Int(engine.getGPULayerCount()),
            fillInTheMiddle: FillInTheMiddleTokens.find(inModelAt: resolvedRuntime.modelFileURL)
        )
        self.preparedRuntime = result
        loggedTrimRejectionForCurrentModel = false
        CotabbyLogger.runtime.info(
            "Model loaded",
            metadata: [
                "model": .string(resolvedRuntime.modelDisplayName),
                "context_window_tokens": .stringConvertible(result.contextWindowTokens),
                "batch_size": .stringConvertible(result.batchSize),
                "threads": .stringConvertible(result.threadCount),
                "gpu_layers": .stringConvertible(result.gpuLayerCount),
                "fill_in_the_middle": .stringConvertible(result.fillInTheMiddle != nil),
                "backend": .string("CotabbyInferenceEngine (llama.cpp in-process)")
            ]
        )
        return result
    }

    // MARK: - Autocomplete generation

    /// Prepares the prompt context, reusing cached KV state when safe, then samples a short completion.
    /// Holds `autocompleteLock` for the full call to prevent concurrent KV cache mutation.
    /// `onPartialRawText` receives the cumulative raw completion and the tokens decoded so far after
    /// each sampled token, on the calling (detached) thread, so the UI can render ghost text before
    /// the decode finishes.
    func generate(
        prompt: String,
        options: LlamaGenerationOptions,
        operationID: UUID = UUID(),
        onPartialRawText: ((String, [GenerationTrace.Token]) -> Void)? = nil
    ) throws -> LlamaGenerationOutput {
        try withActiveOperation {
            // Tokenization reads native vocabulary; lifecycle ownership must begin before that
            // read so shutdown cannot free the model while this request waits for the cache lock.
            let preparation = try preparedPrompt(prompt: prompt, options: options, kind: "generate")
            // Registered before `obtainAutocompleteSequence` because that call publishes the abort
            // target ahead of its prompt decode; every exit (including a cancelled prefill
            // throwing) must clear it so a late abort can never flag a recycled sequence slot.
            defer { clearAbortTarget() }

            // Generated tokens stay in native memory after this call until the next request
            // reveals the exact shared prefix to restore. Eagerly restoring this whole prompt
            // would replay its tail now and a second time during reuse. The exit defer closes this
            // operation's abort target; successful restoration in obtain rearms native
            // cancellation before publishing the next operation's target.
            let sequenceID = try obtainAutocompleteSequence(
                preparation: preparation,
                options: options,
                operationID: operationID
            )
            var output = runEngineSampledDecode(
                sequenceID: sequenceID,
                options: options,
                healingPrefix: preparation.healingPrefix,
                promptTokens: preparation.promptTokens,
                onPartialRawText: onPartialRawText
            )
            output.trace?.promptTokens = preparation.promptTokens.count
            output.trace?.reusedPromptTokens = lastReusedPromptTokens
            output.trace?.rebuildReason = lastRebuildReason
            return output
        }
    }

    /// Decodes up to `options.maxPredictionTokens` more tokens after `continuation`, returning the
    /// whole output so far (earlier text included). When the sequence still holds the state that
    /// generation left, sampling simply resumes; otherwise the prompt and output tokens are read
    /// again, reusing whatever prefix the cache shares, and sampling resumes after them. Nil when
    /// that read cannot fit the context window.
    func continueGeneration(
        _ continuation: GenerationContinuation,
        options: LlamaGenerationOptions,
        operationID: UUID = UUID()
    ) throws -> LlamaGenerationOutput? {
        try withActiveOperation {
            defer { clearAbortTarget() }
            let sequenceID: Int32
            let resumedInPlace: Bool
            if let resumable, resumable.id == continuation.id, cachedSequence?.id == resumable.sequenceID {
                sequenceID = resumable.sequenceID
                self.resumable = nil
                resumedInPlace = true
                setAbortTarget(sequenceID, operationID: operationID)
            } else {
                guard let preparedRuntime else { throw LlamaRuntimeError.unavailable("The llama model is not loaded.") }
                let tokens = continuation.promptTokens + continuation.outputTokens
                guard tokens.count + options.maxPredictionTokens <= preparedRuntime.contextWindowTokens else { return nil }
                var resumeOptions = options
                resumeOptions.forceWordContinuation = false
                let preparation = PreparedPrompt(
                    promptBytes: tokens.flatMap { Array(engine.tokenPiece($0)) },
                    promptTokens: tokens, healingPrefix: [], fingerprint: SamplingFingerprint(options: resumeOptions)
                )
                sequenceID = try obtainAutocompleteSequence(preparation: preparation, options: resumeOptions, operationID: operationID)
                resumedInPlace = false
            }
            var output = runEngineSampledDecode(
                sequenceID: sequenceID, options: options, healingPrefix: [], promptTokens: continuation.promptTokens,
                continuing: continuation
            )
            output.resumedInPlace = resumedInPlace
            return output
        }
    }

    /// Decodes `prompt` into the autocomplete KV cache without sampling, so the next `generate`
    /// whose prompt extends this one only pays for the typed delta. This is the llama half of
    /// prewarm-on-focus: a focus change destroys the previous field's sequence, and without a
    /// prefill the first suggestion in every field pays the full cold prompt decode.
    func prefill(
        prompt: String,
        options: LlamaGenerationOptions,
        operationID: UUID = UUID()
    ) throws {
        try withActiveOperation {
            let preparation = try preparedPrompt(prompt: prompt, options: options, kind: "prefill")
            // Same exit guarantee as `generate`: see the comment there.
            defer { clearAbortTarget() }

            // A superseding generation cancels the warmup task before contending on the lock.
            // The engine-level abort only reaches a decode that already published its target, so
            // close the window where the cancel landed while this prefill was still tokenizing
            // or queued.
            guard !Task.isCancelled else {
                throw CancellationError()
            }

            let sequenceID = try obtainAutocompleteSequence(
                preparation: preparation,
                options: options,
                operationID: operationID
            )

            // The seed is sampled but not decoded; prefill already has prompt-only KV. Trimming
            // clears pending sampling and cancellation without requiring recurrent rollback.
            clearAbortTarget()
            if !engine.trimKV(sequenceID, Int32(preparation.promptTokens.count)) {
                discardAutocompleteSequence()
                droppedCacheReason = "a background read-in could not keep its prompt"
                logTrimRejectionIfNeeded(reusableTokenCount: preparation.promptTokens.count)
            }
        }
    }

    /// A suggestion consistent with the keys the writer has typed into a Chinese input method
    /// (`PinyinReadingSearch`): the likelier of the Chinese and English readings of `keys` after
    /// `prompt`, continued for up to `options.maxPredictionTokens` tokens. Nil when no reading is
    /// consistent with the keys.
    ///
    /// `healsPromptEnd` false reads the prompt as tokenized: after Chinese, the healed word token (有一)
    /// is rarely among the candidates once dropped, so regenerating it would lose the right path, and
    /// Chinese word boundaries rarely cut a token (the offline prototype measured it so).
    ///
    /// The prompt is read into the autocomplete cache as for `generate` (reusing the shared prefix;
    /// while the writer composes, the prompt stays the same, so only the first key pays for it).
    /// Token paths are then walked with `decodePath` after the prompt and `trimKV` back to it, and
    /// each step scores legal vocabulary transitions against the full distribution rather than a sampled
    /// token. The cache is left holding exactly the prompt, as `prefill` leaves it.
    func pinyinSuggestion(
        prompt: String,
        keys: String,
        scheme: PinyinScheme,
        healsPromptEnd: Bool = true,
        options: LlamaGenerationOptions,
        operationID: UUID = UUID()
    ) throws -> PinyinSuggestionOutput? {
        try withActiveOperation {
            var promptOptions = options
            // `preparedPrompt` leaves the prompt unhealed for a word-continuation request; the mask
            // itself is switched off again below, since the reading constraint decides the output.
            promptOptions.forceWordContinuation = !healsPromptEnd
            // A newer key cancels this search; it may have waited for the lock behind another one.
            guard !Task.isCancelled else { throw CancellationError() }
            let preparation = try preparedPrompt(prompt: prompt, options: promptOptions, kind: "pinyin")
            defer { clearAbortTarget() }
            let sequenceID = try obtainAutocompleteSequence(
                preparation: preparation, options: promptOptions, operationID: operationID
            )
            let promptLength = preparation.promptTokens.count
            // The healing prefix is enforced by the reading constraint here, not by the sampler.
            setCompletionPrefix([], sequenceID: sequenceID)
            engine.setForceWordContinuation(sequenceID, false)

            var decodedPath: [Int32] = []
            var decodes = 0
            let limits = PinyinReadingSearch.Limits()
            let masks = PinyinReadingSearch.Masks()
            // Cancellation and an unsuccessful branch both leave the cache in a known state.
            defer {
                if !engine.trimKV(sequenceID, Int32(promptLength)) {
                    discardAutocompleteSequence()
                    droppedCacheReason = "a pinyin search could not keep its prompt"
                }
            }
            /// Brings the sequence to the prompt plus `keep` tokens of the decoded path and returns how
            /// many it kept, fewer when the model cannot rewind that far: recurrent and hybrid models
            /// (Qwen3.5) rewind only to near their prompt checkpoint, which `decodePath` leaves in
            /// place, and a prompt too short to have one is read again. `keep` -1 asks for the
            /// prompt's own logits again.
            func rewind(keeping keep: Int) -> Int? {
                if keep >= 0, engine.trimKV(sequenceID, Int32(promptLength + keep)) { return keep }
                if keep > 0, engine.trimKV(sequenceID, Int32(promptLength)) { return 0 }
                if engine.trimKV(sequenceID, Int32(promptLength - 1)) {
                    var last = [preparation.promptTokens[promptLength - 1]]
                    guard engine.decodePath(sequenceID, &last, 1, Int32(promptLength - 1)) == .ok else { return nil }
                    decodes += 1
                    return 0
                }
                guard engine.trimKV(sequenceID, 0) else { return nil }
                var promptTokens = preparation.promptTokens
                guard engine.decodePrompt(sequenceID, &promptTokens, Int32(promptLength), 0) == .ok else { return nil }
                decodes += promptLength
                return 0
            }
            func selectPath(_ path: [Int32]) throws {
                try Task.checkCancellation()
                guard path != decodedPath else { return }
                let shared = Self.commonPrefixCount(decodedPath, path)
                // A rewind alone does not restore logits. Replay at least the last token when
                // moving back to an ancestor, or the end of the prompt when returning to root.
                guard let keep = rewind(keeping: shared == path.count ? shared - 1 : shared) else {
                    throw LlamaRuntimeError.generationFailed("pinyin search could not rewind")
                }
                var rest = Array(path[keep...])
                if !rest.isEmpty {
                    guard engine.decodePath(sequenceID, &rest, Int32(rest.count), Int32(promptLength + keep)) == .ok else {
                        throw LlamaRuntimeError.generationFailed("pinyin search decode failed")
                    }
                    decodes += rest.count
                }
                decodedPath = path
            }

            let best = try PinyinReadingSearch.best(keys: keys, scheme: scheme, literal: preparation.healingPrefix,
                                                     limits: limits) { path, constraint in
                try Task.checkCancellation()
                let mask = masks.mask(for: constraint, lookup: self.pinyinVocabularyMatches)
                guard !mask.tokenIDs.isEmpty else { return [] }
                try selectPath(path)
                return mask.tokenIDs.withUnsafeBufferPointer { ids in
                    mask.ends.withUnsafeBufferPointer { groups in
                        let scores = self.engine.scoreTokenGroups(sequenceID, ids.baseAddress, Int32(ids.count), groups.baseAddress,
                                                                  Int32(groups.count), Int32(limits.beamWidth),
                                                                  limits.floor(for: constraint.reading))
                        return scores.map { candidate in
                            .init(token: candidate.token, bytes: Array(self.engine.tokenPiece(candidate.token)), logprob: candidate.logprob)
                        }
                    }
                }
            }
            var continuation: [Int32] = []
            if let best {
                // Only the unconstrained tail asks for the ordinary highest-probability token.
                for _ in 0..<options.maxPredictionTokens {
                    try selectPath(best.tokens + continuation)
                    guard let next = engine.topCandidates(sequenceID, 1).first else { break }
                    let piece = engine.tokenPiece(next.token)
                    guard !piece.isEmpty, !piece.contains(0x0A) else { break }
                    continuation.append(next.token)
                }
            }
            CotabbyLogger.runtime.info(
                "Pinyin search: reading=\(best?.reading.rawValue ?? "none") prompt_tokens=\(promptLength) decoded_tokens=\(decodes)"
            )
            guard let best else { return nil }
            var bytes = (best.tokens + continuation).flatMap { Array(engine.tokenPiece($0)) }
            // The continuation can stop inside a character the next token would have finished.
            var decoded = String(bytes: bytes, encoding: .utf8)
            while decoded == nil, !bytes.isEmpty {
                bytes.removeLast()
                decoded = String(bytes: bytes, encoding: .utf8)
            }
            var text = decoded ?? ""
            // The output starts by regenerating the healed prompt end, which the field already has.
            if let healed = String(bytes: preparation.healingPrefix, encoding: .utf8), text.hasPrefix(healed) {
                text.removeFirst(healed.count)
            }
            return PinyinSuggestionOutput(
                reading: best.reading, matched: best.matched, text: text, logprob: best.logprob, decodedTokens: decodes
            )
        }
    }

    /// One batched lookup in the per-model decoded-byte index. A candidate may cover multiple
    /// characters, so the constraint checks its complete piece before scoring any token IDs.
    private func pinyinVocabularyMatches(_ prefixes: [[UInt8]]) -> PinyinReadingSearch.Pieces {
        var bytes: [UInt8] = [], ends: [Int32] = []
        for prefix in prefixes where !prefix.isEmpty {
            bytes.append(contentsOf: prefix)
            ends.append(Int32(bytes.count))
        }
        let matches = bytes.withUnsafeBufferPointer { text in
            ends.withUnsafeBufferPointer { lengths in
                engine.vocabularyMatches(text.baseAddress, Int32(text.count), lengths.baseAddress, Int32(lengths.count))
            }
        }
        return .init(ids: Array(matches.tokens), ends: Array(matches.ends), bytes: Array(matches.bytes))
    }

    /// Runs `body` as the one autocomplete operation in flight. Registering with the lifecycle
    /// gate first keeps `shutdown()` from unloading the model underneath it, and holding
    /// `autocompleteLock` for the whole body keeps the cached sequence from being mutated by a
    /// concurrent request.
    private func withActiveOperation<Value>(_ body: () throws -> Value) throws -> Value {
        lifecycleCondition.lock()
        guard !isShuttingDown else {
            lifecycleCondition.unlock()
            throw LlamaRuntimeError.unavailable("The runtime is shutting down.")
        }
        activeOperationCount += 1
        lifecycleCondition.unlock()

        defer {
            lifecycleCondition.lock()
            activeOperationCount -= 1
            lifecycleCondition.broadcast()
            lifecycleCondition.unlock()
        }

        autocompleteLock.lock()
        defer { autocompleteLock.unlock() }
        try Task.checkCancellation()
        return try body()
    }

    /// Stops an operation between prompt batches or sampled tokens. The currently submitted
    /// native decode finishes; the next batch observes this flag instead of processing the rest
    /// of a stale prompt. Safe from any thread: the engine flag
    /// is atomic and its sequence lookup is mutex-guarded; a no-op when nothing is in flight.
    func abortInFlightGeneration(operationID: UUID) {
        abortTargetLock.lock()
        defer { abortTargetLock.unlock() }
        guard let abortTarget, abortTarget.operationID == operationID else {
            return
        }
        engine.cancelSequence(abortTarget.sequenceID)
    }

    private func setAbortTarget(_ sequenceID: Int32, operationID: UUID) {
        abortTargetLock.lock()
        abortTarget = AbortTarget(sequenceID: sequenceID, operationID: operationID)
        // A cancellation can arrive during tokenization, before there is a native target. Close
        // that gap when publishing the target so stale work cannot enter an entire prompt decode.
        if Task.isCancelled { engine.cancelSequence(sequenceID) }
        abortTargetLock.unlock()
    }

    private func clearAbortTarget() {
        abortTargetLock.lock()
        abortTarget = nil
        abortTargetLock.unlock()
    }

    /// Shared tokenize/truncate/log front half of `generate` and `prefill`.
    private func preparedPrompt(
        prompt: String,
        options: LlamaGenerationOptions,
        kind: String
    ) throws -> PreparedPrompt {
        guard let preparedRuntime else {
            throw LlamaRuntimeError.unavailable("The llama model is not loaded.")
        }

        let promptBytes = Array(prompt.utf8)
        let infill = FillInTheMiddlePrompt.isFillInTheMiddle(prompt)
            ? fillInTheMiddlePlan(prompt, tokens: preparedRuntime.fillInTheMiddle, options: options)
            : nil
        let allPromptTokens = infill?.promptTokens ?? tokenize(prompt)
        guard !allPromptTokens.isEmpty else {
            CotabbyLogger.runtime.error(
                "Tokenization returned no prompt tokens",
                metadata: ["prompt_bytes": .stringConvertible(promptBytes.count)]
            )
            throw LlamaRuntimeError.generationFailed("Tokenization returned no prompt tokens.")
        }
        CotabbyLogger.runtime.debug(
            "Decode start",
            metadata: [
                "kind": .string(kind),
                "prompt_tokens": .stringConvertible(allPromptTokens.count),
                "max_tokens": .stringConvertible(options.maxPredictionTokens)
            ]
        )

        // Reconsider the entire bounded word fragment, not just its last vocabulary token.
        // The pure plan protects byte identity; native sampling enforces the resulting prefix.
        // A caret inside a word keeps the unhealed prompt so the whitespace mask stays in force.
        // A fill-in-the-middle prompt is healed at its caret instead (`fillInTheMiddlePlan`).
        let healing = infill ?? (options.forceWordContinuation || Self.disablesTokenHealing
            ? TokenHealingPlan.unhealed(tokens: allPromptTokens)
            : TokenHealingPlan(
                prompt: prompt, tokens: allPromptTokens, singleLine: options.singleLine,
                piece: { Array(engine.tokenPiece($0)) }
            ))
        let tokens = healing.promptTokens
        let healingPrefix = healing.replayBytes
        dumpTokensIfRequested(tokens, replay: healingPrefix)
        // A byte-fallback vocabulary can replay at most one token per prefix byte. Reserve a
        // separate bounded allowance so healing cannot consume the user's output-token budget.
        // A front-truncated prompt shifts every token position, so its token prefix no longer
        // matches the cached one and reuse simply finds nothing in common; no flag is needed.
        let maxPromptTokens = max(1, preparedRuntime.contextWindowTokens
            - options.maxPredictionTokens - healingPrefix.count)
        // Should the prompt still overflow, drop its oldest tokens in steps of 256 rather than exactly
        // the overflow, so the kept start holds still while the user types and the cache stays usable.
        let overflow = max(0, tokens.count - maxPromptTokens)
        let dropped = min(tokens.count - 1, (overflow + 255) / 256 * 256)
        return PreparedPrompt(
            promptBytes: promptBytes,
            promptTokens: Array(tokens.dropFirst(overflow > 0 ? dropped : 0)),
            healingPrefix: healingPrefix,
            fingerprint: SamplingFingerprint(options: options)
        )
    }

    private struct PreparedPrompt {
        let promptBytes: [UInt8]
        let promptTokens: [Int32]
        let healingPrefix: [UInt8]
        let fingerprint: SamplingFingerprint
    }

    /// Describes the prompt tokens the sequence holds, not the current end of native KV. Sampling
    /// may leave a generated tail after this prefix; `obtainAutocompleteSequence` must restore the
    /// validated shared prefix before decoding any new request, including a cancelled sequence.
    private struct CachedSequence {
        let id: Int32
        /// The prompt the sequence was read for. After a cancelled read, `promptTokens` holds only
        /// the part of it that was decoded.
        var promptBytes: [UInt8]
        var promptTokens: [Int32]
        var fingerprint: SamplingFingerprint
    }

    /// The sequence an in-flight operation is decoding into, paired with that operation's
    /// identity so an abort meant for an earlier operation cannot flag its successor.
    private struct AbortTarget {
        let sequenceID: Int32
        let operationID: UUID
    }

    // MARK: - Decoders

    /// The shipping decoder: delegates token selection to the engine's built-in sampler
    /// (`sampleNext`), which applies temperature / top-k / top-p / min-p and commits each token.
    /// The next request restores or discards retained cache after cancellation. `onPartialRawText` receives
    /// cumulative raw completion after each sampled token, on the calling thread.
    private func runEngineSampledDecode(
        sequenceID: Int32,
        options: LlamaGenerationOptions,
        healingPrefix: [UInt8],
        promptTokens: [Int32],
        continuing continuation: GenerationContinuation? = nil,
        onPartialRawText: ((String, [GenerationTrace.Token]) -> Void)? = nil
    ) -> LlamaGenerationOutput {
        var buffer = TokenHealingBuffer(replayedPrefix: healingPrefix, continuing: continuation?.outputBytes ?? [])
        var generatedText = buffer.text
        var tokensGenerated = 0
        var sumLogprob = 0.0
        var stopReason = "budget_exhausted"
        var replayTokens = 0
        var trace = DecodeTrace(enabled: options.recordsTrace, options: options)
        var tokens: [GenerationTrace.Token] = []
        // Every token sampled into the sequence (healing replay included), for a continuation.
        var sampledTokens = continuation?.outputTokens ?? []

        for _ in 0 ..< options.maxPredictionTokens + healingPrefix.count {
            // Cooperative cancellation: when the wrapping Task is cancelled (caller hit a new
            // keystroke, focus changed, Compose started), bail before the next sampleNext call so
            // we release `autocompleteLock` instead of running the full prediction budget and
            // making the next autocomplete wait behind us.
            if Task.isCancelled {
                stopReason = "cancelled"
                break
            }

            let result = engine.sampleNext(sequenceID)
            if let reason = Self.endingReason(of: result, options: options) {
                stopReason = reason
                break
            }

            sampledTokens.append(result.token)
            let replayWasComplete = buffer.replayComplete
            let partial = buffer.append(tokenBytes: Self.extractPieceBytes(result))
            if buffer.hasReplayMismatch {
                generatedText = ""
                stopReason = "healing_prefix_mismatch"
                break
            }
            if !replayWasComplete && !buffer.hasVisibleBytes {
                replayTokens += 1
                continue
            }
            let piece = String(buffer.text.dropFirst(generatedText.count))
            trace.accept(piece, logprob: result.logprob)
            tokens.append(.init(text: piece, probability: exp(Double(result.logprob))))
            generatedText = buffer.text
            tokensGenerated += 1
            sumLogprob += Double(result.logprob)
            if options.endsAtLineBreak, let line = Self.textBeforeLineEnd(generatedText) {
                generatedText = line
                onPartialRawText?(line, tokens)
                stopReason = "line_end"
                break
            }
            // Cumulative text, not the delta: consumers render whole partials, and cumulative
            // semantics make late or reordered deliveries harmless downstream.
            if let partial { onPartialRawText?(partial, tokens) }

            // Stop as soon as the text contains a chat-template stop marker: the normalizer
            // truncates at the first marker, so the rest of the budget would be discarded work.
            if DecodeStopPolicy.containsScaffoldingStopMarker(generatedText) {
                stopReason = "scaffolding_marker"
                break
            }
            if tokensGenerated >= options.maxPredictionTokens { break }
        }

        CotabbyLogger.runtime.debug(
            "Decode end",
            metadata: [
                "kind": .string("generate"),
                "tokens_generated": .stringConvertible(tokensGenerated),
                "replay_tokens": .stringConvertible(replayTokens),
                "chars_generated": .stringConvertible(generatedText.count),
                "stop_reason": .string(stopReason)
            ]
        )

        var output = Self.generationOutput(text: generatedText, sumLogprob: sumLogprob, tokensGenerated: tokensGenerated, options: options)
        output.trace = trace.finished(stopReason: stopReason)
        output.tokens = tokens
        output.reachedTokenLimit = stopReason == "budget_exhausted"
        // Only a decode that ran to its budget can go on; the sequence then holds its state until
        // another request uses it.
        if output.reachedTokenLimit, !output.suppressedByLowConfidence {
            let continuation = GenerationContinuation(
                id: UUID(), promptTokens: promptTokens, outputTokens: sampledTokens, outputBytes: buffer.bytes
            )
            output.continuation = continuation
            resumable = (continuation.id, sequenceID)
        }
        return output
    }

    /// Why a sampled token ends generation before it is used, or nil to keep it.
    /// The text before the first line break that follows some text, or nil when there is none: an
    /// infill gap ends there. A line break before any text (Qwen3.5 opens most infills with one) is
    /// not an end; the normalizer drops it.
    static func textBeforeLineEnd(_ text: String) -> String? {
        guard let start = text.firstIndex(where: { !$0.isWhitespace }),
              let lineEnd = text[start...].firstIndex(where: \.isNewline) else { return nil }
        return String(text[..<lineEnd])
    }

    private static func endingReason(of result: SampleResult, options: LlamaGenerationOptions) -> String? {
        if result.was_cancelled {
            return "engine_cancelled"
        }
        if result.is_eos {
            return "eos"
        }
        // The raw distribution's most-likely token is end-of-generation: the model wants to
        // stop here even though the stochastic sampler drew something else. Finalize with the
        // text accumulated so far and discard the sampled-but-unwanted token; this is the
        // anti-rambling stop the sentence classifier cannot express (lists, fragments, code).
        if options.stopAtArgmaxEOG, result.argmax_is_eog {
            return "argmax_eog"
        }
        return nil
    }

    /// Confidence affects the returned value after decode; it must not change retained KV state.
    private static func generationOutput(
        text generatedText: String,
        sumLogprob: Double,
        tokensGenerated: Int,
        options: LlamaGenerationOptions
    ) -> LlamaGenerationOutput {
        // The average is only meaningful when the engine actually computed per-token logprobs,
        // which is keyed on the floor being enabled (see setComputeLogprob at sequence setup).
        let averageLogprob: Double? = options.computesLogprob && tokensGenerated > 0
            ? sumLogprob / Double(tokensGenerated)
            : nil
        let suppressed = averageLogprob.map {
            Self.shouldSuppress(averageLogprob: $0, tokensGenerated: tokensGenerated, floor: options.confidenceFloor)
        } ?? false
        return LlamaGenerationOutput(
            text: suppressed ? "" : generatedText,
            averageLogprob: averageLogprob,
            suppressedByLowConfidence: suppressed
        )
    }

    /// Low-confidence gate for the sampled decoder: drop completions the model itself was unsure
    /// about. Disabled by default (confidenceFloor == -infinity). Suppressed output leaves the
    /// same retained native tail as visible output; the next request must restore its own prefix.
    private static func shouldSuppress(
        averageLogprob: Double,
        tokensGenerated: Int,
        floor: Double
    ) -> Bool {
        let suppress = ConfidenceSuppressionPolicy.shouldSuppress(
            averageLogprob: averageLogprob,
            floor: floor
        )
        if suppress {
            CotabbyLogger.runtime.debug(
                "Suppressed low-confidence completion",
                metadata: [
                    "tokens_generated": .stringConvertible(tokensGenerated),
                    "avg_logprob": .stringConvertible(averageLogprob)
                ]
            )
        }
        return suppress
    }

    // MARK: - Cache and lifecycle

    /// Drops the reusable autocomplete sequence while keeping the loaded model alive.
    func resetPromptCache() {
        autocompleteLock.lock()
        defer { autocompleteLock.unlock() }

        discardAutocompleteSequence()
        droppedCacheReason = "cache reset (another field, a setting or the model changed)"
    }

    /// Called with autocompleteLock held. The logged form of `destroyCachedSequence`, for the
    /// paths where the cache is dropped on purpose rather than replaced by the next prompt.
    private func discardAutocompleteSequence() {
        if let cachedSequence {
            CotabbyLogger.runtime.debug(
                "Prompt cache reset",
                metadata: ["sequence_id": .stringConvertible(cachedSequence.id)]
            )
        }
        destroyCachedSequence()
    }

    /// Called with autocompleteLock held. Frees the native sequence and forgets its prompt
    /// description in one step, so a failed restoration can never masquerade as a reusable prefix
    /// on the next run.
    private func destroyCachedSequence() {
        if let cachedSequence {
            engine.destroySequence(cachedSequence.id)
        }
        cachedSequence = nil
        resumable = nil
    }

    /// Waits for every in-flight generate or prefill to finish, then frees all
    /// sequences and the loaded model. Blocking is intentional: callers should dispatch this off
    /// the main thread via `Task.detached` when UI responsiveness matters.
    ///
    /// `timeoutSeconds` caps the wait for in-flight work to drain. On timeout we still proceed
    /// with `engine.unloadModel()` so the caller (typically `applicationWillTerminate`) does not
    /// hang the main thread on a runaway generation. A nil timeout waits indefinitely.
    func shutdown(timeoutSeconds: TimeInterval? = nil) {
        CotabbyLogger.runtime.info(
            "Runtime shutdown requested",
            metadata: [
                "timeout_seconds": .string(timeoutSeconds.map { String(format: "%.1f", $0) } ?? "unbounded")
            ]
        )
        lifecycleCondition.lock()
        isShuttingDown = true

        if let timeoutSeconds {
            let deadline = Date(timeIntervalSinceNow: timeoutSeconds)
            while activeOperationCount > 0 {
                if !lifecycleCondition.wait(until: deadline) { break }
            }
        } else {
            while activeOperationCount > 0 {
                lifecycleCondition.wait()
            }
        }
        lifecycleCondition.unlock()

        resetPromptCache()
        engine.unloadModel()
        preparedRuntime = nil
        CotabbyLogger.runtime.info("Runtime shutdown complete")

        lifecycleCondition.lock()
        isShuttingDown = false
        lifecycleCondition.unlock()
    }

    // MARK: - Private: autocomplete sequence management

    /// Returns a sequence ID with KV state representing the new prompt. The existing sequence may
    /// retain generated tokens or a cancellation flag; restoration is mandatory before reuse,
    /// even when both prompt descriptions are identical. A missed checkpoint rebuilds cold.
    /// Must be called while holding `autocompleteLock`.
    ///
    /// Reuse is decided here from the token prefix alone. KV contents are a pure function of the
    /// token sequence and its positions, so a shared token prefix is always safe to keep no matter
    /// which field, frame, or request produced it. Callers therefore pass no reuse hint: any
    /// caller-side notion of "same field" would only discard prefixes that are still valid, such
    /// as after a cancelled request or when the field's frame grows while the user types.
    private func obtainAutocompleteSequence(
        preparation: PreparedPrompt,
        options: LlamaGenerationOptions,
        operationID: UUID
    ) throws -> Int32 {
        let promptTokens = preparation.promptTokens
        resumable = nil
        lastRebuildReason = rebuildReason(for: preparation)
        if adoptSamplingIfNeeded(preparation.fingerprint, options: options),
           let cached = cachedSequence,
           Self.commonPrefixCount(cached.promptBytes, preparation.promptBytes) > 0 {
            let diagnostics = engine.getCacheDiagnostics(cached.id)
            let reusableTokenCount = Self.reusableTokenCount(
                commonTokenPrefix: Self.commonPrefixCount(cached.promptTokens, promptTokens),
                newPromptTokenCount: promptTokens.count,
                checkpoint: diagnostics.uses_partial_checkpoint ? Int(diagnostics.checkpoint_position) : nil
            )

            if reusableTokenCount > 0 {
                if engine.trimKV(cached.id, Int32(reusableTokenCount)) {
                    logCacheRestoration(sequenceID: cached.id)
                    let status = decodeReusedSuffix(
                        sequenceID: cached.id,
                        preparation: preparation,
                        reusableTokenCount: reusableTokenCount,
                        options: options,
                        operationID: operationID
                    )
                    if status == .cancelled {
                        // The caller's request was superseded between prompt batches. Do NOT
                        // rebuild fresh here: that would decode the full stale prompt right after
                        // its cancellation. Keep what was decoded for the next request.
                        keepPartialSequence(cached.id, preparation: preparation)
                        throw CancellationError()
                    }
                    if status != .ok {
                        // Reuse failed mid-decode; fall back to a fresh build.
                        destroyCachedSequence()
                        lastRebuildReason = "reading the reused prompt failed"
                        return try buildFreshSequence(preparation: preparation, options: options, operationID: operationID)
                    }
                    // Recorded only now that the entire prompt decoded successfully.
                    cachedSequence = CachedSequence(
                        id: cached.id,
                        promptBytes: preparation.promptBytes,
                        promptTokens: promptTokens,
                        fingerprint: preparation.fingerprint
                    )
                    lastReusedPromptTokens = reusableTokenCount
                    lastRebuildReason = nil
                    CotabbyLogger.runtime.debug(
                        "KV prefix reused",
                        metadata: [
                            "reused_tokens": .stringConvertible(reusableTokenCount),
                            "decoded_delta_tokens": .stringConvertible(promptTokens.count - reusableTokenCount)
                        ]
                    )
                    return cached.id
                }

                lastRebuildReason = "checkpoint missed: the prompt changed at token \(reusableTokenCount), "
                    + "before the saved point at token \(diagnostics.checkpoint_position)"
                logTrimRejectionIfNeeded(reusableTokenCount: reusableTokenCount)
            }
        }

        destroyCachedSequence()
        return try buildFreshSequence(preparation: preparation, options: options, operationID: operationID)
    }

    /// Why `preparation` cannot reuse the cache, before trying (a checkpoint miss is found later).
    private func rebuildReason(for preparation: PreparedPrompt) -> String {
        defer { droppedCacheReason = nil }
        guard let cached = cachedSequence else {
            return droppedCacheReason ?? "nothing cached yet"
        }
        if cached.fingerprint != preparation.fingerprint {
            return "sampling settings changed"
        }
        let common = Self.commonPrefixCount(cached.promptTokens, preparation.promptTokens)
        return common == 0 ? "the prompt changed at its start" : "the prompt changed at token \(common)"
    }

    /// Decodes the part of the new prompt that follows the restored prefix into the reused
    /// sequence. `reusableTokenCount` is always below the prompt's token count, so there is at
    /// least one token to decode and a seed token is sampled at its end.
    private func decodeReusedSuffix(
        sequenceID: Int32,
        preparation: PreparedPrompt,
        reusableTokenCount: Int,
        options: LlamaGenerationOptions,
        operationID: UUID
    ) -> EngineStatus {
        // The seed for the reuse path is sampled at the end of this decodePrompt; apply the
        // word-continuation constraint to it like the fresh path does.
        engine.setForceWordContinuation(
            sequenceID,
            preparation.healingPrefix.isEmpty && options.forceWordContinuation
        )
        setCompletionPrefix(preparation.healingPrefix, sequenceID: sequenceID)
        // Per-token log-probabilities cost two O(vocab) passes each in the engine; only compute
        // them when the confidence gate would actually read them. Re-assert per request: the
        // floor is not part of the sampling fingerprint, so a reused sequence must not carry a
        // stale flag.
        engine.setComputeLogprob(sequenceID, options.computesLogprob)
        setAbortTarget(sequenceID, operationID: operationID)
        var remaining = Array(preparation.promptTokens[reusableTokenCount...])
        return engine.decodePrompt(
            sequenceID,
            &remaining,
            Int32(remaining.count),
            Int32(reusableTokenCount)
        )
    }

    /// Brings the live sequence's sampler in line with this request without touching its KV.
    /// A sampling change (temperature, top-k, single-line mask) only affects how the next tokens
    /// are drawn, never the cached prompt, so the native sampler chain is rebuilt in place instead
    /// of destroying the reusable prefix. Returns false when there is no sequence to adopt or the
    /// swap fails; the caller then rebuilds the sequence from scratch. Must be called while
    /// holding `autocompleteLock`.
    private func adoptSamplingIfNeeded(_ fingerprint: SamplingFingerprint, options: LlamaGenerationOptions) -> Bool {
        guard let cached = cachedSequence else { return false }
        guard cached.fingerprint != fingerprint else { return true }
        guard engine.updateSampling(cached.id, Self.samplingConfig(from: options)) else {
            return false
        }
        cachedSequence?.fingerprint = fingerprint
        return true
    }

    /// Must be called with no cached sequence, while holding `autocompleteLock`. The new sequence
    /// becomes the cached one only after its whole prompt decoded.
    private func buildFreshSequence(
        preparation: PreparedPrompt,
        options: LlamaGenerationOptions,
        operationID: UUID
    ) throws -> Int32 {
        let healingPrefix = preparation.healingPrefix
        lastReusedPromptTokens = 0
        let config = Self.samplingConfig(from: options)
        let seqID = engine.createSequence(config)
        guard seqID >= 0 else {
            throw LlamaRuntimeError.generationFailed("Unable to create inference sequence.")
        }

        // The engine samples the first (seed) token at the end of decodePrompt, so set the
        // word-continuation constraint here, before decoding.
        engine.setForceWordContinuation(seqID, healingPrefix.isEmpty && options.forceWordContinuation)
        setCompletionPrefix(healingPrefix, sequenceID: seqID)
        // Skip the engine's per-token log-probability work (two O(vocab) passes per token)
        // whenever confidence suppression is disabled — the shipping default — since the value
        // would be summed and then discarded.
        engine.setComputeLogprob(seqID, options.computesLogprob)

        setAbortTarget(seqID, operationID: operationID)
        var tokens = preparation.promptTokens
        let status = engine.decodePrompt(seqID, &tokens, Int32(tokens.count), 0)
        guard status == .ok else {
            if status == .cancelled {
                // Superseded between prompt batches; skip the remaining stale prompt so a new
                // request can acquire the lock, but keep what was decoded. Quiet cancellation.
                keepPartialSequence(seqID, preparation: preparation)
                throw CancellationError()
            }
            engine.destroySequence(seqID)
            throw LlamaRuntimeError.generationFailed("Prompt decoding failed.")
        }

        cachedSequence = CachedSequence(
            id: seqID,
            promptBytes: preparation.promptBytes,
            promptTokens: preparation.promptTokens,
            fingerprint: preparation.fingerprint
        )
        return seqID
    }

    /// Keeps a sequence whose prompt read was cancelled. The engine checks for cancellation between
    /// batches, so the sequence holds exactly the prompt's first `decoded_token_count` tokens, and
    /// the next request that shares them continues from there. Typing cancels most long reads;
    /// throwing them away made each request in a burst read the whole prompt from the start again
    /// ("nothing cached yet": 18 of 100 completions, median 693 ms).
    private func keepPartialSequence(_ sequenceID: Int32, preparation: PreparedPrompt) {
        let decoded = Int(engine.getCacheDiagnostics(sequenceID).decoded_token_count)
        guard decoded > 0, decoded <= preparation.promptTokens.count else {
            engine.destroySequence(sequenceID)
            cachedSequence = nil
            return
        }
        cachedSequence = CachedSequence(
            id: sequenceID,
            promptBytes: preparation.promptBytes,
            promptTokens: Array(preparation.promptTokens.prefix(decoded)),
            fingerprint: preparation.fingerprint
        )
    }

    /// Records a cold fallback without permanently disabling prefill. A checkpoint is bounded:
    /// editing before it can miss even when ordinary typing reuses the same model successfully.
    private func logTrimRejectionIfNeeded(reusableTokenCount: Int) {
        if !loggedTrimRejectionForCurrentModel {
            loggedTrimRejectionForCurrentModel = true
            CotabbyLogger.runtime.info(
                "Prompt cache restoration missed; rebuilding this request",
                metadata: [
                    "model": .string(preparedRuntime?.resolvedRuntime.modelDisplayName ?? "unknown"),
                    "rejected_reusable_tokens": .stringConvertible(reusableTokenCount)
                ]
            )
            return
        }

        CotabbyLogger.runtime.debug(
            "KV prefix trim rejected; rebuilding sequence",
            metadata: ["rejected_reusable_tokens": .stringConvertible(reusableTokenCount)]
        )
    }

    private func logCacheRestoration(sequenceID: Int32) {
        let cache = engine.getCacheDiagnostics(sequenceID)
        CotabbyLogger.runtime.debug(
            "Prompt cache restored",
            metadata: [
                "reused_tokens": .stringConvertible(cache.decoded_token_count),
                "checkpoint_bytes": .stringConvertible(cache.checkpoint_bytes),
                "checkpoint_position": .stringConvertible(cache.checkpoint_position),
                "restore_replayed_tokens": .stringConvertible(cache.last_restore_replayed_tokens),
                "partial_state_checkpoint": .stringConvertible(cache.uses_partial_checkpoint)
            ]
        )
    }

    // MARK: - Private: helpers

    private func tokenize(_ text: String) -> [Int32] {
        let utf8Count = text.utf8.count
        guard utf8Count > 0 else { return [] }
        let vec = engine.tokenize(text, Int32(utf8Count))
        return Array(vec)
    }

    /// Eval seam (the phrase replay's `--token-dump`; nil in the app): when set, every prompt's final
    /// token list, after healing, is appended to this file as one JSON line with each token's text
    /// (infill tokens by name) and the bytes healing forces as the output's start, so a prompt
    /// format can be checked against exactly what the model reads.
    nonisolated(unsafe) static var tokenDump: URL?

    /// Eval seam (the phrase replay's `--no-healing`; false in the app): read every prompt as
    /// tokenized, without healing its end or the text before an infill caret, so the model must
    /// continue a half-typed word from inside its last token. A model trained on fill-in-the-middle
    /// spans cut at character positions should cope; one trained on token-aligned spans should not.
    nonisolated(unsafe) static var disablesTokenHealing = false

    private func dumpTokensIfRequested(_ tokens: [Int32], replay: [UInt8]) {
        guard let url = Self.tokenDump else { return }
        let infill = preparedRuntime?.fillInTheMiddle
        let names: [Int32: String] = infill.map {
            [$0.prefix: FillInTheMiddlePrompt.Mark.prefix.displayName, $0.suffix: FillInTheMiddlePrompt.Mark.suffix.displayName,
             $0.middle: FillInTheMiddlePrompt.Mark.middle.displayName]
        } ?? [:]
        let pieces = tokens.map { names[$0] ?? String(bytes: engine.tokenPiece($0), encoding: .utf8) ?? "\u{FFFD}" }
        let line: [String: Any] = ["tokens": tokens.map(Int.init), "pieces": pieces,
                                   "replay": String(bytes: replay, encoding: .utf8) ?? "\u{FFFD}"]
        guard var data = try? JSONSerialization.data(withJSONObject: line) else { return }
        data.append(0x0A)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }

    /// Tokens and healing for a `FillInTheMiddlePrompt`. The engine never parses special tokens out
    /// of text, so the text between marks is tokenized as text and each infill mark becomes the
    /// loaded model's own token. The caret mark is not a token: the text before it ends the way the
    /// shipped prompt does, so it is healed the same way (its last token, or the word it ends in, is
    /// dropped and forced as the output's first bytes), and the rest of the prompt follows unchanged.
    /// A caret inside a word keeps the whitespace mask instead, as the shipped prompt does. A model
    /// without infill tokens (the setting turned on, then another model loaded) reads the text alone.
    private func fillInTheMiddlePlan(
        _ prompt: String, tokens infill: FillInTheMiddleTokens?, options: LlamaGenerationOptions
    ) -> TokenHealingPlan {
        guard let infill else {
            CotabbyLogger.runtime.error("Fill-in-the-middle prompt for a model without infill tokens; reading it as text")
            return TokenHealingPlan.unhealed(tokens: tokenize(FillInTheMiddlePrompt.sanitized(prompt)))
        }
        var before: [Int32] = []
        var after: [Int32] = []
        var beforeText = ""
        var pastCaret = false
        for piece in FillInTheMiddlePrompt.pieces(of: prompt) {
            let pieceTokens: [Int32]
            switch piece {
            case .text(let text):
                pieceTokens = tokenize(text)
                if !pastCaret { beforeText += text }
            case .mark(.prefix): pieceTokens = [infill.prefix]
            case .mark(.suffix): pieceTokens = [infill.suffix]
            case .mark(.middle): pieceTokens = [infill.middle]
            case .mark(.caret):
                pastCaret = true
                continue
            }
            if pastCaret { after += pieceTokens } else { before += pieceTokens }
        }
        let plan = options.forceWordContinuation || Self.disablesTokenHealing
            ? TokenHealingPlan.unhealed(tokens: before)
            : TokenHealingPlan(prompt: beforeText, tokens: before, singleLine: options.singleLine,
                               piece: { Array(self.engine.tokenPiece($0)) })
        return TokenHealingPlan(promptTokens: plan.promptTokens + after, replayBytes: plan.replayBytes)
    }

    private func setCompletionPrefix(_ bytes: [UInt8], sequenceID: Int32) {
        bytes.withUnsafeBufferPointer { buffer in
            engine.setCompletionPrefix(sequenceID, buffer.baseAddress, Int32(buffer.count))
        }
    }

    private static func extractPieceBytes(_ result: SampleResult) -> [UInt8] {
        guard let piece = result.piece, result.piece_length > 0 else { return [] }
        let buffer = UnsafeBufferPointer(
            start: UnsafeRawPointer(piece).assumingMemoryBound(to: UInt8.self),
            count: Int(result.piece_length)
        )
        return Array(buffer)
    }

    /// Fixed default sampler seed so suggestions are reproducible for the same context. The engine
    /// treats seed 0 as "reseed randomly per sequence", which made identical contexts produce
    /// different ghost text run to run; a stable nonzero seed removes that variance. Requests can
    /// still override via `LlamaGenerationOptions.seed` (used by tests and microbenches).
    static let defaultSamplerSeed: UInt32 = 0x00C0_FFEE

    private static func samplingConfig(from options: LlamaGenerationOptions) -> SamplingConfig {
        // Assign the fields after default construction so the app remains source-compatible while
        // CotabbyInference removes native configuration fields that Swift never consumed. C++
        // aggregate memberwise initializers otherwise require every imported field at the call site.
        var config = SamplingConfig()
        config.temperature = Float(options.temperature)
        config.top_k = Int32(options.topK)
        config.top_p = Float(options.topP)
        config.min_p = Float(options.minP)
        config.repetition_penalty = Float(options.repetitionPenalty)
        config.seed = options.seed ?? Self.defaultSamplerSeed
        config.single_line = options.singleLine
        return config
    }

    /// How many cached tokens a request keeps. At least one token is always read, so the read
    /// ends with fresh logits. On models restored from a checkpoint (`checkpoint` non-nil), the
    /// last `tailRereadTokens` are read again when the checkpoint allows it: the engine saves its
    /// resume point where a read starts (or eight tokens before its end), so reading only the
    /// newly typed token put the resume point on the prompt's last token. Typing inside a word
    /// re-splits that token, which missed the checkpoint and read the whole prompt again (7 of
    /// 100 completions). Reading a few tokens costs about the same as reading one.
    static func reusableTokenCount(commonTokenPrefix: Int, newPromptTokenCount: Int, checkpoint: Int?) -> Int {
        guard newPromptTokenCount > 1 else { return 0 }
        let kept = min(commonTokenPrefix, newPromptTokenCount - 1)
        guard let checkpoint else { return kept }
        let tailKept = min(kept, newPromptTokenCount - tailRereadTokens)
        // The engine restores a checkpoint plus at most eight replayed tokens.
        guard tailKept >= checkpoint, tailKept - checkpoint <= checkpointReplayTokens else { return kept }
        return tailKept
    }

    /// Prompt tokens read again on every request, so the resume point sits this far from the end.
    static let tailRereadTokens = 4
    /// `CHECKPOINT_TAIL_TOKENS` in CotabbyInference: how far past its checkpoint a sequence can be
    /// restored.
    static let checkpointReplayTokens = 8

    private static func commonPrefixCount<Element: Equatable>(_ lhs: [Element], _ rhs: [Element]) -> Int {
        var index = 0
        let limit = min(lhs.count, rhs.count)
        while index < limit, lhs[index] == rhs[index] {
            index += 1
        }
        return index
    }

    /// The settings baked into the native sampler chain. A change swaps the chain in place
    /// (`adoptSamplingIfNeeded`); it never invalidates the KV prefix. The output-token budget is
    /// deliberately absent: the Swift decode loop enforces it, so performance tuning that moves the
    /// budget between requests must not look like a different sampler.
    private struct SamplingFingerprint: Equatable {
        let temperature: Double
        let topK: Int
        let topP: Double
        let minP: Double
        let repetitionPenalty: Double
        let seed: UInt32?
        let singleLine: Bool

        init(options: LlamaGenerationOptions) {
            temperature = options.temperature
            topK = options.topK
            topP = options.topP
            minP = options.minP
            repetitionPenalty = options.repetitionPenalty
            seed = options.seed
            singleLine = options.singleLine
        }
    }
}
