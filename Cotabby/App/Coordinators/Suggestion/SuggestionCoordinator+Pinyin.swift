import AppKit
import Foundation
import Logging

/// File overview:
/// Pinyin suggestions: while the writer composes pinyin (or Sogou Shuangpin) keys in a Chinese input
/// method, a suggestion that is consistent with those keys, in Chinese or, when the model prefers
/// it, as the English word the letters start. Tab takes it in place of the input method's letters.
///
/// It runs beside the ordinary suggestion session rather than inside it. During a composition the
/// ordinary pipeline is on hold (`SuggestionCoordinator+HostMarkedText`, `InputMethodComposition`)
/// and shows nothing; this path keeps its own small state (`PinyinSuggestionState`), its own card
/// above the caret (`PinyinOfferPresenting`) and its own accept, so the session state machine and
/// its model-checked invariants are untouched. Once the input method's composition is gone, the
/// ordinary pipeline resumes from the field as the host publishes it.
///
/// Flow:
/// 1. Keys are followed from Cotabby's key tap (`PinyinComposition`), only while a pinyin input
///    source is selected and the setting is on. The field as it was at the composition's first key
///    is the prompt for the whole composition, so the model reads it once.
/// 2. From two keys on, each key starts a search (`LlamaRuntimeCore.pinyinSuggestion`); a newer key
///    cancels the older search. An offer that still fits the new keys stays on screen meanwhile.
/// 3. An offer is shown only with evidence that the keys are held by the input method, not typed
///    into the field: explicit marking, keys held off-field, or the IME’s spelling at the original caret.
/// 4. On Tab a native input method can clear its keys with Escape. Web editors can also handle
///    Escape as a page shortcut. There Space commits the IME candidate before any replacement.
///    Both routes confirm the host's actual edit before publishing the rest of the suggestion.
nonisolated struct PinyinSuggestionState {
    var composition = PinyinComposition()
    /// The field when the composition's first key was pressed.
    var frozenContext: FocusedInputContext?
    /// The request built from `frozenContext`, reused for every key of the composition.
    var request: SuggestionRequest?
    /// A menu-less host keeps its original IME candidates. Probe at most once per composition
    /// while typing, off the synchronous key callback, and validate a shown offer again on Tab.
    var hostSupportsPaste: Bool?
    /// Navigation hands this composition to the native candidate list until it commits or ends.
    var isNavigatingCandidates = false
    /// The model and the host publish independently. This result cannot own Tab until the
    /// same composition's spelling, candidate window and editable range have all been verified.
    struct Pending {
        let offer: PinyinOffer
        let chunk: String
        let scheme: PinyinScheme
        let recordID: String?
    }
    var pending: Pending?
    var offer: PinyinOffer?
    var logRecordID: String?
    /// Following a pointer press, let the next field publication say whether it moved the caret.
    var verifyPointerLocation = false
    /// The capture can replace the focused AX element temporarily and advance the focus epoch.
    /// Keep the original text anchor; only a verified return can bind a new epoch to this offer.
    var sawScreenCapture = false
    var returnedEditor: FocusedInputSnapshot?
    var restoredBareCaret = false
    var waitForEditor: Task<Void, Never>?
    var isAccepting = false
    /// The one nonempty selection owned by a pending web replacement, at the frozen insertion point.
    var selectingCandidate: String?
    /// The search for the latest keys; a newer key cancels it.
    var search: Task<Void, Never>?
    /// Bumped by every key and accept, so a search or accept that is overtaken stops.
    var generation: UInt64 = 0
}

/// A pinyin suggestion on screen.
nonisolated struct PinyinOffer: Equatable {
    let keys: String
    let output: PinyinSuggestionOutput
    let caretRect: CGRect
}

extension SuggestionCoordinator {
    /// Handles a key for pinyin suggestions. True when the key is consumed (Tab taking an offer); nil
    /// otherwise, and the key continues through the ordinary handling.
    func handlePinyinKey(_ event: CapturedInputEvent) -> Bool? {
        guard settingsSnapshot.selectedEngine == .llamaOpenSource,
              let scheme = settingsSnapshot.pinyinSuggestions.scheme, pinyinInputSourceProvider() else {
            endPinyinComposition(reason: "setting off or input source is not pinyin")
            return nil
        }
        resumePinyinTypingIfNeeded(event.kind)
        if pinyinState.isAccepting {
            // A key the user pressed while the accept waits for the field: the accept must not write.
            endPinyinComposition(reason: "key during accept")
        }
        if event.kind == .acceptance && pinyinState.composition.isComposing {
            return acceptPinyinOffer(scheme: scheme)
        }
        if event.kind == .navigation, pinyinState.composition.isComposing {
            pinyinState.isNavigatingCandidates = true
            pinyinState.generation &+= 1
            pinyinState.search?.cancel()
            withdrawPinyinOffer()
            return nil
        }
        let wasComposing = pinyinState.composition.isComposing
        switch pinyinState.composition.apply(
            kind: event.kind, keyCode: event.keyCode, characters: event.characters, scheme: scheme
        ) {
        case .none:
            return nil
        case .keys:
            guard !pinyinState.isNavigatingCandidates else { return nil }
            if !wasComposing { beginPinyinComposition(scheme: scheme) }
            refreshPinyinOffer(scheme: scheme)
        case .ended(let ending):
            endPinyinComposition(reason: "composition ended: \(ending)")
        }
        return nil
    }

    /// Freezes the field and its request for the composition that this key starts.
    private func beginPinyinComposition(scheme: PinyinScheme) {
        guard let raw = focusModel.snapshot.context else { return }
        // This is the first key the tap observed, before the IME handles it. An already
        // open candidate at a spelling-like suffix can belong to a composition in progress.
        // Without its original anchor, leave that composition to the input method.
        if raw.compositionEndsAtCaret { return }
        if let last = raw.precedingText.last, scheme.composes(last) || last == "'" || last == "’",
           pinyinCandidateWindowVisible() == true { return }
        let context = interactionState.materializeContext(from: raw)
        pinyinState.frozenContext = context
        let request = buildRequest(for: context, visualContextSummary: screenExcerpt(for: context)).request
        pinyinState.request = request
        // Searches start at the second key; read the prompt while the writer types it.
        Task { [suggestionEngine] in await suggestionEngine.prewarm(for: request) }
    }

    /// Starts a search for the current keys, keeping an offer that still fits them until it lands.
    func refreshPinyinOffer(scheme: PinyinScheme) {
        pinyinState.generation &+= 1
        let generation = pinyinState.generation
        let keys = pinyinState.composition.keys
        pinyinState.pending = nil
        updateVisiblePinyinOffer(for: keys, scheme: scheme)
        pinyinState.search?.cancel()
        guard keys.count >= Self.minimumPinyinKeys, let request = pinyinState.request,
              let frozen = pinyinState.frozenContext else { return }
        pinyinState.search = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.pinyinState.generation == generation else { return }
            if self.pinyinState.hostSupportsPaste == nil {
                let supported = self.suggestionInserter.supportsCompositionPaste(in: frozen.processIdentifier)
                self.pinyinState.hostSupportsPaste = supported
                if !supported { CotabbyLogger.suggestion.info("Pinyin: using input method candidates; host has no Paste command") }
            }
            guard self.pinyinState.hostSupportsPaste == true else { return }
            let started = Date()
            let output: PinyinSuggestionOutput?
            do {
                output = try await self.suggestionEngine.pinyinSuggestion(for: request, keys: keys, scheme: scheme)
            } catch {
                CotabbyLogger.suggestion.debug("Pinyin search ended: \(error.localizedDescription)")
                return
            }
            guard !Task.isCancelled, generation == self.pinyinState.generation, !self.pinyinState.isAccepting else { return }
            await self.receivePinyinResult(output, keys: keys, scheme: scheme, latencyMs: Int(Date().timeIntervalSince(started) * 1000))
        }
    }

    private func receivePinyinResult(_ output: PinyinSuggestionOutput?, keys: String, scheme: PinyinScheme, latencyMs: Int) async {
        guard let frozen = pinyinState.frozenContext, let request = pinyinState.request else { return }
        let generation = pinyinState.generation
        @MainActor func log(_ output: PinyinSuggestionOutput?, unit: String?, hidden: String?) -> String? {
            let result = SuggestionResult(generation: request.generation, rawText: output?.text ?? "",
                                          text: output.map(Self.pinyinDisplayText) ?? "", latency: Double(latencyMs) / 1000)
            let search = CompletionRecord.Pinyin(keys: keys, scheme: scheme, reading: output?.reading,
                                                 matched: output?.matched, nextTab: unit)
            return completionLog?.recordPinyin(request, result: result, search: search, hiddenReason: hidden)
        }
        guard let output, !Self.pinyinDisplayText(output).isEmpty else {
            CotabbyLogger.suggestion.info(
                "Pinyin: no consistent suggestion: key_count=\(keys.count) latency_ms=\(latencyMs)"
            )
            withdrawPinyinOffer(reason: "No consistent reading for the updated keys")
            _ = log(output, unit: nil, hidden: "No consistent reading")
            return
        }
        let offer = PinyinOffer(keys: keys, output: output, caretRect: frozen.caretRect)
        guard let chunk = Self.pinyinAcceptancePrefix(offer, keys: keys, scheme: scheme), pinyinOfferPresenter != nil else {
            withdrawPinyinOffer(reason: "No acceptable unit")
            _ = log(output, unit: nil, hidden: "No acceptable unit")
            return
        }
        let snapshot = focusModel.snapshot
        let evidence = pinyinCompositionEvidence(frozen: frozen, in: snapshot)
        let decision = pinyinTarget(frozen: frozen, evidence: evidence, raw: snapshot.context, scheme: scheme)
        let web = frozen.isWebContentField || snapshot.context?.isWebContentField == true
        let reason = decision.failureReason
        CotabbyLogger.suggestion.info(
            """
            Pinyin suggestion: key_count=\(keys.count) reading=\(output.reading.rawValue) latency_ms=\(latencyMs) \
            decoded_tokens=\(output.decodedTokens) evidence=\(evidence.rawValue) surface=\(web ? "web" : "native") \
            target=\(reason == nil) unit_chars=\(chunk.count) decision=\(reason ?? "ready")
            """
        )
        guard let reason else {
            showPinyinOffer(offer, chunk: chunk, recordID: log(output, unit: chunk, hidden: nil))
            return
        }
        withdrawPinyinOffer(reason: reason)
        let record = log(output, unit: nil, hidden: reason)
        guard web else { return }
        pinyinState.pending = .init(offer: offer, chunk: chunk, scheme: scheme, recordID: record)
        await observePendingPinyinDialog(generation: generation)
    }

    /// The candidate window can open without changing any editor AX attribute. Sample its
    /// arrival alongside the editor, then let later field publications retry the saved result.
    private func observePendingPinyinDialog(generation: UInt64) async {
        let deadline = Date().addingTimeInterval(Self.pinyinAcceptConfirmationTimeout)
        repeat {
            guard !Task.isCancelled, pinyinState.generation == generation, pinyinState.pending != nil else { return }
            focusModel.refreshIfStale(maxAgeMilliseconds: 60)
            guard pinyinState.generation == generation else { return }
            revealPendingPinyinOffer(in: focusModel.snapshot)
            if pinyinState.pending == nil { return }
            try? await Task.sleep(nanoseconds: 80_000_000)
        } while Date() < deadline
        guard pinyinState.generation == generation, let frozen = pinyinState.frozenContext else { return }
        let snapshot = focusModel.snapshot
        guard let reason = revealPendingPinyinOffer(in: snapshot) else { return }
        let raw = snapshot.context
        CotabbyLogger.suggestion.info(
            """
            Pinyin awaiting host: decision=\(reason) prefix_utf16=\(raw?.precedingText.utf16.count ?? -1) \
            frozen_utf16=\(frozen.precedingText.utf16.count) selection=\(raw?.selection.location ?? -1),\(raw?.selection.length ?? -1) \
            marked=\(raw?.hasHostMarkedText == true) dialog=\(String(describing: pinyinCandidateWindowVisible()))
            """
        )
    }

    /// Returns the outstanding host condition so the last observation can explain a withheld card.
    @discardableResult
    private func revealPendingPinyinOffer(in snapshot: FocusSnapshot) -> String? {
        guard let pending = pinyinState.pending, let frozen = pinyinState.frozenContext else { return nil }
        let evidence = pinyinCompositionEvidence(frozen: frozen, in: snapshot)
        let decision = pinyinTarget(frozen: frozen, evidence: evidence, raw: snapshot.context, scheme: pending.scheme)
        if let reason = decision.failureReason { return reason }
        pinyinState.pending = nil
        if let id = pending.recordID {
            completionLog?.showPinyinRecord(id, text: Self.pinyinDisplayText(pending.offer.output), nextTab: pending.chunk)
        }
        CotabbyLogger.suggestion.info("Pinyin offer verified after host publication: evidence=\(evidence.rawValue)")
        showPinyinOffer(pending.offer, chunk: pending.chunk, recordID: pending.recordID)
        return nil
    }

    private func showPinyinOffer(_ offer: PinyinOffer, chunk: String, recordID: String?) {
        closePinyinRecord(reason: "Replaced by a newer pinyin suggestion")
        pinyinState.logRecordID = recordID
        pinyinState.offer = offer
        pinyinOfferPresenter?.show(Self.pinyinDisplayText(offer.output), accepting: chunk, above: offer.caretRect)
        updateAcceptInterception()
    }

    /// Typing can extend the accepted prefix of an already visible card before the next search finishes.
    private func updateVisiblePinyinOffer(for keys: String, scheme: PinyinScheme) {
        guard let offer = pinyinState.offer else { return }
        guard let chunk = Self.pinyinAcceptancePrefix(offer, keys: keys, scheme: scheme) else {
            withdrawPinyinOffer()
            return
        }
        pinyinOfferPresenter?.show(Self.pinyinDisplayText(offer.output), accepting: chunk, above: offer.caretRect)
    }

    /// How the field shows the keys, which decides whether an offer may be made and accepted.
    enum PinyinCompositionEvidence: String {
        /// The host marks text as uncommitted (the composition).
        case marked
        /// The field's text is as it was at the first key: the input method holds the keys itself.
        case heldByInputMethod
        /// The host exposes the input method’s formatted or candidate-backed spelling as ordinary text.
        case echoedPreedit
        /// A different field, an edit outside the composition, or literal English pass-through.
        case unrelated
    }

    /// The area picker takes a mouse-down without relocating the writer's caret. A real click
    /// that moves focus or changes the host's spelling still retires the pinyin session.
    func reconcilePinyinFocus(_ snapshot: FocusSnapshot) {
        if let frozen = pinyinState.frozenContext, !isPinyinField(snapshot.context, frozen: frozen) {
            endPinyinComposition(reason: "focus changed")
        }
        if let frozen = pinyinState.frozenContext, let raw = snapshot.context, raw.isWebContentField,
           pinyinState.composition.echo(in: raw.precedingText, after: frozen.precedingText, candidateVisible: true) == .misaligned {
            endPinyinComposition(reason: "Tracked keys begin inside the editor's spelling")
        }
        if pinyinState.verifyPointerLocation, let frozen = pinyinState.frozenContext {
            let evidence = pinyinCompositionEvidence(frozen: frozen, in: snapshot)
            if evidence == .unrelated || (evidence == .heldByInputMethod && pinyinCandidateWindowVisible() != true) {
                endPinyinComposition(reason: "Pointer moved away from the composition")
            }
            pinyinState.verifyPointerLocation = false
        }
        revealPendingPinyinOffer(in: snapshot)
    }

    /// Notes’ detached note window takes its title from the first line, including an active
    /// preedit. A title-derived focus sequence can change there on every key. Its native AX text
    /// view remains stable; a click still ends the composition before the next field can use it.
    func isPinyinField(_ raw: FocusedInputSnapshot?, frozen: FocusedInputContext) -> Bool {
        guard let raw, !raw.isSecure, raw.selection.length == 0 else { return false }
        if let returned = pinyinState.returnedEditor, SuggestionContinuationPlan.sameFocusedField(raw, returned) { return true }
        if SuggestionContinuationPlan.sameFocusedField(raw, context: frozen) { return true }
        guard raw.bundleIdentifier == "com.apple.Notes", raw.bundleIdentifier == frozen.bundleIdentifier,
              raw.processIdentifier == frozen.processIdentifier, raw.elementIdentifier == frozen.elementIdentifier,
              raw.role == frozen.role, let title = raw.windowTitle else { return false }
        let originalText = frozen.precedingText + frozen.trailingText
        let liveText = raw.precedingText + raw.trailingText
        if originalText == liveText && title == frozen.windowTitle { return true }
        return (originalText.isEmpty || frozen.windowTitle == originalText.components(separatedBy: .newlines).first)
            && title == liveText.components(separatedBy: .newlines).first
    }

    func pinyinCompositionEvidence(frozen: FocusedInputContext, in snapshot: FocusSnapshot) -> PinyinCompositionEvidence {
        guard pinyinInputSourceProvider(), currentDisabledReason(focusSnapshot: snapshot) == nil,
              let raw = snapshot.context, isPinyinField(raw, frozen: frozen),
              raw.trailingText == frozen.trailingText else { return .unrelated }
        if raw.hasHostMarkedText {
            return raw.compositionEndsAtCaret && raw.hostMarkedTextRange?.location == frozen.selection.location ? .marked : .unrelated
        }
        if raw.precedingText == frozen.precedingText && raw.selection == frozen.selection { return .heldByInputMethod }
        return pinyinState.composition.matchesEcho(
            in: raw.precedingText, after: frozen.precedingText, candidateVisible: pinyinCandidateWindowVisible() == true
        ) ? .echoedPreedit : .unrelated
    }

    /// Replacing the spelling while WeChat still holds it can leave a second, invisible input
    /// buffer in Chrome. A web acceptance needs a candidate dialog that we can see close after
    /// Space, and an editor capable of replacing the candidate if it differs from the card.
    private enum PinyinTarget {
        case native(PinyinCompositionEvidence)
        case web(PinyinScheme)
        /// Screenshot cancelled the IME and exposed exactly the original insertion point.
        case restoredCaret
    }

    private enum PinyinTargetDecision {
        case ready(PinyinTarget)
        case unavailable(String)

        var failureReason: String? {
            if case let .unavailable(reason) = self { return reason }
            return nil
        }
    }

    private func pinyinTarget(
        frozen: FocusedInputContext, evidence: PinyinCompositionEvidence, raw: FocusedInputSnapshot?, scheme: PinyinScheme
    ) -> PinyinTargetDecision {
        guard let raw else { return .unavailable("No focused editor") }
        guard evidence != .unrelated else {
            if !isPinyinField(raw, frozen: frozen) { return .unavailable("Field or selection changed") }
            if raw.trailingText != frozen.trailingText { return .unavailable("Text after the caret changed") }
            if raw.hasHostMarkedText { return .unavailable("Marked range does not end at the caret") }
            return .unavailable("Editor did not confirm the spelling at the original caret")
        }
        if evidence == .heldByInputMethod, pinyinState.restoredBareCaret, pinyinCandidateWindowVisible() == false {
            return .ready(.restoredCaret)
        }
        guard raw.isWebContentField || frozen.isWebContentField else { return .ready(.native(evidence)) }
        return webPinyinTarget(frozen: frozen, raw: raw, scheme: scheme)
    }

    private func webPinyinTarget(frozen: FocusedInputContext, raw: FocusedInputSnapshot, scheme: PinyinScheme) -> PinyinTargetDecision {
        guard let spelling = pinyinState.composition.visibleSpelling(
            in: raw.precedingText, after: frozen.precedingText, candidateVisible: true
        ) else { return .unavailable("Web editor has not published the spelling") }
        guard let visible = pinyinCandidateWindowVisible() else { return .unavailable("Input method candidate window is unreadable") }
        guard visible else { return .unavailable("Input method candidate window is closed") }
        guard suggestionInserter.preparePinyinSelection(spelling, in: raw) != nil else {
            return .unavailable("Web editor does not expose a selectable spelling")
        }
        return .ready(.web(scheme))
    }

    /// The ordinary pipeline blocks selected text. During the web transaction only the exact
    /// original anchor, suffix, field, and requested selection length may cross that gate. The
    /// AX range then independently checks the selected characters just before Paste.
    func isExpectedPinyinSelection(_ snapshot: FocusSnapshot) -> Bool {
        guard let spelling = pinyinState.selectingCandidate, let frozen = pinyinState.frozenContext,
              let raw = snapshot.context, !raw.isSecure, !raw.hasHostMarkedText, raw.isWebContentField,
              raw.selection.location == frozen.selection.location, raw.selection.length == spelling.utf16.count,
              raw.precedingText == frozen.precedingText, raw.trailingText == frozen.trailingText,
              (pinyinState.returnedEditor.map { SuggestionContinuationPlan.sameFocusedField(raw, $0) }
                  ?? SuggestionContinuationPlan.sameFocusedField(raw, context: frozen)),
              snapshot.capability == .supported || snapshot.capability == .blocked(FocusCapability.selectedTextReason)
        else { return false }
        let selected = FocusSnapshot(applicationName: snapshot.applicationName, bundleIdentifier: snapshot.bundleIdentifier,
                                     capability: .supported, context: raw)
        return currentDisabledReason(focusSnapshot: selected) == nil
    }

    private func acceptPinyinOffer(scheme: PinyinScheme) -> Bool {
        guard let offer = pinyinState.offer else {
            endPinyinComposition(reason: "Tab belongs to the host")
            return false
        }
        guard let chunk = Self.pinyinAcceptancePrefix(offer, keys: pinyinState.composition.keys, scheme: scheme) else {
            endPinyinComposition(reason: "offer no longer covers the keys")
            return false
        }
        guard let frozen = pinyinState.frozenContext else { return false }
        // A click, focus switch or IME commit may have happened while the search was finishing.
        focusModel.refreshNow()
        let snapshot = focusModel.snapshot
        let before = pinyinCompositionEvidence(frozen: frozen, in: snapshot)
        guard pinyinState.offer == offer,
              case let .ready(target) = pinyinTarget(frozen: frozen, evidence: before, raw: snapshot.context, scheme: scheme),
              suggestionInserter.supportsCompositionPaste(in: frozen.processIdentifier) else {
            endPinyinComposition(reason: "offer no longer applies")
            return false
        }
        pinyinState.isAccepting = true
        pinyinState.search?.cancel()
        pinyinState.generation &+= 1
        let generation = pinyinState.generation
        withdrawPinyinOffer()
        let prepared: Bool
        switch target {
        case .native: prepared = suggestionInserter.cancelInputMethodComposition()
        case .web: prepared = suggestionInserter.commitInputMethodCandidate()
        case .restoredCaret: prepared = true
        }
        guard prepared else {
            finishPinyinAccept(result: "prepare-failed")
            return false
        }
        Task { @MainActor [weak self] in
            await self?.commitPinyinOffer(offer, chunk: chunk, frozen: frozen, target: target, generation: generation)
        }
        return true
    }

    /// A native host rolls back to its original caret. A web host must first publish its own
    /// committed candidate and close its input-method dialog. Only then can we edit ordinary text.
    private func commitPinyinOffer(
        _ offer: PinyinOffer, chunk: String, frozen: FocusedInputContext, target: PinyinTarget, generation: UInt64
    ) async {
        let ready = await applyPinyinChunk(chunk, target: target, frozen: frozen, generation: generation)
        guard generation == pinyinState.generation else { return }
        guard ready else { return finishPinyinAccept(result: "unconfirmed") }

        let expected = frozen.precedingText + chunk
        let inserted = await waitForPinyinField(frozen: frozen, generation: generation) { raw in
            switch target {
            case .web, .restoredCaret: guard self.pinyinCandidateWindowVisible() == false else { return false }
            case .native: break
            }
            guard raw.selection.length == 0, !raw.hasHostMarkedText else { return false }
            if raw.precedingText == expected { return raw.selection.location == frozen.selection.location + chunk.utf16.count }
            return raw.precedingTextMayBeTruncated && expected.hasSuffix(raw.precedingText)
        }
        guard generation == pinyinState.generation else { return }
        guard let inserted else { return finishPinyinAccept(result: "paste-unconfirmed") }

        let tail = String(Self.pinyinDisplayText(offer.output).dropFirst(chunk.count))
        closePinyinRecord(reason: "Inserted", accepted: chunk)
        finishPinyinAccept(result: "inserted", count: chunk.count, requestPrediction: tail.isEmpty)
        guard !tail.isEmpty else { return }
        cancelPredictionWork()
        let context = interactionState.materializeContext(from: inserted)
        _ = interactionState.revealFollowingWords()
        let session = interactionState.startSession(fullText: tail, liveContext: context, latency: 0)
        latestGenerationNumber = context.generation
        state = .ready
        presentFreshSession(session, liveContext: context)
    }

    private func applyPinyinChunk(_ chunk: String, target: PinyinTarget, frozen: FocusedInputContext, generation: UInt64) async -> Bool {
        switch target {
        case let .native(evidence):
            var reads = 0
            let restored = await waitForPinyinField(frozen: frozen, generation: generation) { raw in
                reads += 1
                return raw.precedingText == frozen.precedingText && raw.selection == frozen.selection
                    && (evidence != .heldByInputMethod || reads >= 3)
            }
            return restored != nil && suggestionInserter.pasteOnly(chunk, into: frozen.processIdentifier) {
                self.focusModel.refreshNow()
                return self.pinyinState.generation == generation
                    && self.pinyinCompositionEvidence(frozen: frozen, in: self.focusModel.snapshot) == .heldByInputMethod
            }
        case .restoredCaret:
            return suggestionInserter.pasteOnly(chunk, into: frozen.processIdentifier) {
                self.focusModel.refreshNow()
                return self.pinyinState.generation == generation && self.isRestoredPinyinCaret(self.focusModel.snapshot, frozen: frozen)
            }
        case let .web(scheme):
            return await replaceCommittedCandidate(chunk, frozen: frozen, scheme: scheme, generation: generation)
        }
    }

    private func replaceCommittedCandidate(
        _ chunk: String, frozen: FocusedInputContext, scheme: PinyinScheme, generation: UInt64
    ) async -> Bool {
        let matcher = PinyinKeyMatcher(keys: pinyinState.composition.keys, scheme: scheme)
        var candidate: String?
        guard let committed = await waitForPinyinField(frozen: frozen, generation: generation, matching: { raw in
            guard self.pinyinCandidateWindowVisible() == false, raw.selection.length == 0 else { return false }
            candidate = matcher.committedCandidate(in: raw.precedingText, after: frozen.precedingText)
            return candidate != nil
        }), let candidate, generation == pinyinState.generation else { return false }
        CotabbyLogger.suggestion.info("Pinyin web candidate committed: candidate_chars=\(candidate.count) marked=false dialog=false")
        if candidate == chunk { return true }

        // Usually the IME already inserted the right word. Append only the pending punctuation
        // or remaining words, leaving the host's own committed text untouched.
        if chunk.hasPrefix(candidate) {
            return suggestionInserter.pasteOnly(String(chunk.dropFirst(candidate.count)), into: frozen.processIdentifier) {
                self.focusModel.refreshNow()
                let snapshot = self.focusModel.snapshot
                return self.pinyinState.generation == generation && self.pinyinInputSourceProvider()
                    && self.pinyinCandidateWindowVisible() == false
                    && self.currentDisabledReason(focusSnapshot: snapshot) == nil && self.isPinyinField(snapshot.context, frozen: frozen)
                    && snapshot.context?.contentSignature == committed.contentSignature && snapshot.context?.hasHostMarkedText == false
            }
        }

        guard let selection = suggestionInserter.preparePinyinSelection(candidate, in: committed) else { return false }
        pinyinState.selectingCandidate = candidate
        guard selection.select(), await waitForPinyinField(frozen: frozen, generation: generation, matching: { raw in
            raw.selection.length > 0 && !raw.hasHostMarkedText && self.pinyinCandidateWindowVisible() == false && selection.isSelected()
        }) != nil, generation == pinyinState.generation else { return false }
        return suggestionInserter.pasteOnly(chunk, into: frozen.processIdentifier) {
            self.focusModel.refreshNow()
            return self.pinyinState.generation == generation && self.pinyinInputSourceProvider()
                && self.pinyinCandidateWindowVisible() == false && self.isExpectedPinyinSelection(self.focusModel.snapshot)
                && selection.isSelected()
        }
    }

    /// Both Escape and Paste are asynchronous host commands. Each confirmation checks the same
    /// field, the text after the caret, the input source and any intervening physical key.
    private func waitForPinyinField(
        frozen: FocusedInputContext, generation: UInt64, matching: (FocusedInputSnapshot) -> Bool
    ) async -> FocusedInputSnapshot? {
        let deadline = Date().addingTimeInterval(Self.pinyinAcceptConfirmationTimeout)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 25_000_000)
            guard generation == pinyinState.generation else { return nil }
            focusModel.refreshNow()
            let snapshot = focusModel.snapshot
            guard generation == pinyinState.generation, pinyinInputSourceProvider() else { return nil }
            if isExpectedPinyinSelection(snapshot), let raw = snapshot.context {
                if matching(raw) { return raw }
                continue
            }
            guard currentDisabledReason(focusSnapshot: snapshot) == nil,
                  let raw = snapshot.context, isPinyinField(raw, frozen: frozen),
                  raw.trailingText == frozen.trailingText else { return nil }
            if !raw.hasHostMarkedText, matching(raw) { return raw }
        }
        return nil
    }

    private func finishPinyinAccept(result: String, count: Int = 0, requestPrediction: Bool = true) {
        CotabbyLogger.suggestion.info("Pinyin accept: result=\(result) inserted_chars=\(count)")
        endPinyinComposition(reason: result)
        inputMethodComposition = InputMethodComposition()
        textInTransit.forget()
        if count > 0 { isHoldingForHostMarkedText = false }
        if requestPrediction { schedulePredictionAfterHostPublishDelay() }
    }

    func endPinyinComposition(reason: String) {
        guard pinyinState.composition.isComposing || pinyinState.frozenContext != nil || pinyinState.isAccepting else { return }
        if pinyinState.offer != nil {
            CotabbyLogger.suggestion.debug("Pinyin offer withdrawn: \(reason)")
        }
        pinyinState.search?.cancel()
        pinyinState.waitForEditor?.cancel()
        closePinyinRecord(reason: reason)
        withdrawPinyinOffer()
        // Never recycle a generation while an older search or Escape confirmation can still wake.
        pinyinState = PinyinSuggestionState(generation: pinyinState.generation &+ 1)
    }

    private func closePinyinRecord(reason: String, accepted: String? = nil) {
        if let id = pinyinState.logRecordID, let context = pinyinState.frozenContext {
            completionLog?.endPinyinRecord(id, context: context, accepted: accepted, reason: reason)
        }
        pinyinState.logRecordID = nil
    }

    func withdrawPinyinOffer(reason: String = "Composition changed") {
        pinyinState.pending = nil
        if !pinyinState.isAccepting { closePinyinRecord(reason: reason) }
        guard pinyinState.offer != nil else { return }
        pinyinState.offer = nil
        pinyinOfferPresenter?.hide()
        updateAcceptInterception()
    }

    /// What the card shows: the suggestion's first line, without a leading space.
    nonisolated static func pinyinDisplayText(_ output: PinyinSuggestionOutput) -> String {
        let firstLine = output.text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return firstLine.trimmingCharacters(in: .whitespaces)
    }

    /// Whether an offer made for earlier keys still fits `keys` (the writer typed on and the shown
    /// text still explains every key), so it can stay on screen while the new search runs.
    nonisolated static func pinyinAcceptancePrefix(_ offer: PinyinOffer, keys: String, scheme: PinyinScheme) -> String? {
        guard keys.hasPrefix(offer.keys) else { return nil }
        let text = pinyinDisplayText(offer.output)
        let count: Int
        switch offer.output.reading {
        case .chinese:
            guard let length = PinyinKeyMatcher(keys: keys, scheme: scheme).explainedPrefixLength(of: text) else { return nil }
            count = length
        case .english:
            guard text.lowercased().hasPrefix(keys.lowercased()) else { return nil }
            count = keys.count
        }
        return SuggestionUnits.prefix(in: text, covering: count)
    }

    /// Suggestions start at the second key: one key matches too much to be worth a search.
    nonisolated static let minimumPinyinKeys = 2
    /// How long an accept waits for the field to confirm the composition is gone.
    nonisolated static let pinyinAcceptConfirmationTimeout: TimeInterval = 0.6
}
