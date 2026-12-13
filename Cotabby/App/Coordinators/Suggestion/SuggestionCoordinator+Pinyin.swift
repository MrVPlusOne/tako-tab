import AppKit
import Foundation
import Logging

/// Transient IME state and the transaction that verifies an original caret before accepting
/// text. The ordinary suggestion coordinator owns the state for the lifetime of a composition.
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

    func holdsPinyinForScreenCapture(_ snapshot: FocusSnapshot) -> Bool {
        guard pinyinState.offer != nil, snapshot.context == nil, let frozen = pinyinState.frozenContext else { return false }
        let host = snapshot.bundleIdentifier ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        guard host == frozen.bundleIdentifier || host == "com.apple.screencaptureui" else { return false }
        return pinyinScreenCaptureIsActive()
    }

    /// The area picker takes a mouse-down without relocating the writer's caret. A real click
    /// that moves focus or changes the host's spelling still retires the pinyin session.
    func reconcilePinyinFocus(_ snapshot: FocusSnapshot) {
        if let frozen = pinyinState.frozenContext, !isPinyinField(snapshot.context, frozen: frozen) {
            endPinyinComposition(reason: "focus changed")
        }
        if pinyinState.verifyPointerLocation, let frozen = pinyinState.frozenContext {
            let evidence = pinyinCompositionEvidence(frozen: frozen, in: snapshot)
            if evidence == .unrelated || (evidence == .heldByInputMethod && pinyinCandidateWindowVisible() != true) {
                endPinyinComposition(reason: "Pointer moved away from the composition")
            }
            pinyinState.verifyPointerLocation = false
        }
    }

    /// Notes’ detached note window takes its title from the first line, including an active
    /// preedit. A title-derived focus sequence can change there on every key. Its native AX text
    /// view remains stable; a click still ends the composition before the next field can use it.
    func isPinyinField(_ raw: FocusedInputSnapshot?, frozen: FocusedInputContext) -> Bool {
        guard let raw, !raw.isSecure, raw.selection.length == 0 else { return false }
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
        if raw.hasHostMarkedText { return raw.compositionEndsAtCaret ? .marked : .unrelated }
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
        guard raw.isWebContentField || frozen.isWebContentField else { return .ready(.native(evidence)) }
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
              SuggestionContinuationPlan.sameFocusedField(raw, context: frozen),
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
        let ready: Bool
        switch target {
        case let .native(evidence):
            var reads = 0
            let restored = await waitForPinyinField(frozen: frozen, generation: generation) { raw in
                reads += 1
                return raw.precedingText == frozen.precedingText && raw.selection == frozen.selection
                    && (evidence != .heldByInputMethod || reads >= 3)
            }
            ready = restored != nil && suggestionInserter.pasteOnly(chunk, into: frozen.processIdentifier) {
                self.focusModel.refreshNow()
                return self.pinyinState.generation == generation
                    && self.pinyinCompositionEvidence(frozen: frozen, in: self.focusModel.snapshot) == .heldByInputMethod
            }
        case let .web(scheme):
            ready = await replaceCommittedCandidate(chunk, frozen: frozen, scheme: scheme, generation: generation)
        }
        guard generation == pinyinState.generation else { return }
        guard ready else { return finishPinyinAccept(result: "unconfirmed") }

        let expected = frozen.precedingText + chunk
        let inserted = await waitForPinyinField(frozen: frozen, generation: generation) { raw in
            if case .web = target, self.pinyinCandidateWindowVisible() != false { return false }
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

    private func withdrawPinyinOffer(reason: String = "Composition changed") {
        pinyinState.pending = nil
        if !pinyinState.isAccepting { closePinyinRecord(reason: reason) }
        guard pinyinState.offer != nil else { return }
        pinyinState.offer = nil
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
