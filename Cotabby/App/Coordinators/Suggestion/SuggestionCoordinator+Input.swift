import CoreGraphics
import Foundation
import Logging

/// File overview:
/// Focus, permission, and keyboard-event entry points for `SuggestionCoordinator`.
/// This file answers: "what should happen when the environment changes or the user types?"
extension SuggestionCoordinator {
    /// Virtual key code of Tab (`kVK_Tab`).
    static let tabKeyCode: CGKeyCode = 48

    // MARK: - Environment and Input Handling

    func handlePermissionChange() {
        CotabbyLogger.suggestion.debug("Permission state changed, reconciling")
        reconcileWithCurrentEnvironment()

        // Screen Recording is optional, so revoking it no longer trips `disabledReason` and the
        // `disablePredictions` teardown that used to cancel the session. Cancel it here instead so a
        // cached excerpt can't keep feeding screenshot-derived text into prompts after the user turns
        // the permission off. Granting it falls through to the schedule path below, which restarts
        // capture via `handleSupportedSnapshot`.
        if !permissionManager.screenRecordingGranted {
            visualContextCoordinator.cancel()
        }

        if currentDisabledReason(focusSnapshot: focusModel.snapshot) == nil {
            handleSupportedSnapshot(focusModel.snapshot)
        }
    }

    /// Re-evaluates the pipeline immediately instead of waiting for another input or focus event.
    func handleLowPowerModeChange() {
        CotabbyLogger.suggestion.debug("Low Power Mode state changed, reconciling")
        reconcileWithCurrentEnvironment()

        if currentDisabledReason(focusSnapshot: focusModel.snapshot) == nil {
            handleSupportedSnapshot(focusModel.snapshot)
        }
    }

    func handleFocusSnapshotChange(_ snapshot: FocusSnapshot) {
        if holdsPinyinForScreenCapture(snapshot) { return }
        // Another app in front places the caret, even back in the field the user typed in before.
        if let bundleIdentifier = snapshot.bundleIdentifier, bundleIdentifier != lastFocusedBundleIdentifier {
            if lastFocusedBundleIdentifier != nil { caretTypingGate.caretPlaced() }
            lastFocusedBundleIdentifier = bundleIdentifier
        }
        let awaitedReturn = textInTransit.awaitsReturn
        textInTransit.observe(livePrecedingText: snapshot.context?.precedingText)
        // The publish that shows what Return did is the field's own text, not a host still catching
        // up with an insert or typed letters: a field that no longer reads the session drops it.
        if awaitedReturn, !textInTransit.awaitsReturn { interactionState.settlePublicationLag() }
        switch capabilityFlickerGate.evaluate(snapshot) {
        case .apply:
            break
        case let .suppress(pendingBlockedReadCount: count):
            // Single-poll AX flicker on the same element (see FocusCapabilityFlickerGate). Drop the
            // event so the overlay does not bounce; log it so the suppression is observable.
            let suppressedDetail = snapshot.capability.summary
            CotabbyLogger.suggestion.trace(
                // swiftlint:disable:next line_length
                "Focus snapshot flicker suppressed: app=\(snapshot.applicationName) capability=\(snapshot.capability.shortLabel) detail=\(suppressedDetail) pendingBlockedReads=\(count)"
            )
            return
        }

        if isExpectedPinyinSelection(snapshot) { return }
        reconcilePinyinFocus(snapshot)
        let changedDetail = snapshot.capability.summary
        CotabbyLogger.suggestion.trace(
            "Focus snapshot changed: app=\(snapshot.applicationName) capability=\(snapshot.capability.shortLabel) detail=\(changedDetail)"
        )
        // Start capturing visual context for a newly focused input even when predictions are
        // temporarily disabled by transient field states (e.g., "text is selected"). The visual
        // service rejects secure fields. Skip capture when the subsystem is hard-disabled (globally off,
        // per-app disabled, terminal apps, or missing permissions) to avoid wasted compute.
        if let context = snapshot.context {
            startVisualContextIfAllowed(for: context, focusSnapshot: snapshot)
        }

        if let disabledReason = currentDisabledReason(focusSnapshot: snapshot) {
            disablePredictions(reason: disabledReason, preservingVisualContext: true)
        } else {
            handleSupportedSnapshot(snapshot)
        }
    }

    func handleSupportedSnapshot(_ snapshot: FocusSnapshot) {
        guard let focusedContext = snapshot.context else {
            disablePredictions(reason: "No focused text input.")
            return
        }

        // Escape and Paste each produce their own intermediate AX updates. The pinyin transaction
        // checks them directly; starting ordinary prediction here would compete with its saved tail.
        // The host is showing its own inline prediction or composing text: keep any live session,
        // but neither reconcile against, generate from, nor paint over the host-owned span.
        if pinyinState.isAccepting || updateHostMarkedTextHold(for: snapshot) {
            return
        }

        // After accepting a word ending there may be no visible session, but its following words
        // can still be generating. Retire that work on focus changes too; active-tail reconciliation
        // cannot protect this interval because the source offer has already been consumed.
        if let prepared = preparedContinuation,
           !SuggestionContinuationPlan.sameFocusedField(focusedContext, prepared.plan.sourceSnapshot) {
            cancelPreparedContinuation()
        }

        // Start capturing visual context for newly focused input. Gated like the focus-change path
        // (and skipped in fast mode) so this entry point never kicks off screenshot/OCR work that the
        // earlier `shouldCaptureVisualContext` check already declined.
        startVisualContextIfAllowed(for: focusedContext, focusSnapshot: snapshot)

        state.reenable()

        if interactionState.hasFocusedElementChanged(comparedTo: focusedContext) {
            textInTransit.forget()
            // Resume lookahead only when the writing itself continues (an identity fact such as a
            // title changed around the same text). Another field or conversation is passive focus.
            let shouldRestartTypingPrediction = typingPrediction.map { candidate in
                focusedContext.trailingText == candidate.context.trailingText
                    && [candidate.context.precedingText, candidate.context.precedingText + candidate.typedText]
                        .contains(focusedContext.precedingText)
            } ?? false
            // Another field places the caret, unless the writing itself continues there.
            if !shouldRestartTypingPrediction { caretTypingGate.caretPlaced() }
            cancelPredictionWork()
            resetCachedGenerationContext()
            dropFieldScopedCaches()
            retireSuggestion(reason: "Overlay hidden because the focused field changed.", clearDiagnostics: true)
            // Adopt the new field now. The comparison above reads the context the last generation
            // materialized, so without this every snapshot in the new process kept reading as a
            // field change and the cancel above killed each pending generation before it could
            // run (measured live: switching from Chrome to Obsidian left Cotabby silent until the
            // next app switch).
            _ = interactionState.materializeContext(from: focusedContext)
            // The user is now on a new editable surface and is likely to type soon. Prime the
            // selected engine in the background so weight loading and instruction tokenization
            // happen before the first real `respond` instead of inside its critical path. The
            // external endpoint also uses this hook to cold-load default local Ollama separately
            // from the aggressively cancellable autocomplete request.
            prewarmEngineForCurrentField(rawContext: focusedContext)
            // Preserve the existing typing-lookahead restart behavior without treating passive
            // focus as new typing (which could trigger automatic typo replacement in the host).
            // Other new fields wait for a key typed there (`CaretTypingGate`), after all old work is gone.
            if shouldRestartTypingPrediction {
                schedulePrediction()
            }
            return
        }

        // Lookahead has stricter field identity than an already visible tail: an unrelated AX
        // edit or focus change must retire the request even before its first result arrives.
        if let candidate = typingPrediction, !candidate.accepts(focusedContext) {
            restartTypingPrediction(reason: "Focus or surrounding text invalidated the typing prediction.")
            return
        }

        // A result that waited for this publish (`SuggestionPlacement.Fit.pending`) can land now.
        replayParkedResultIfPublished()

        if interactionState.activeSession != nil {
            // A text the field only passes through on its way to what the recorded keys leave (a
            // space typed and deleted, a letter deleted and typed again) is not the user's edit:
            // reconciling against it dropped a suggestion made for the text the field goes on to
            // read. The keys themselves already moved the session; the end of the way reconciles.
            if textInTransit.isInTransit(livePrecedingText: focusedContext.precedingText) {
                showHiddenSessionAtItsCaret()
                return
            }
            reconcileActiveSession(with: snapshot)
            return
        }

        if overlayState.isVisible {
            hideOverlay(reason: "Overlay hidden because no ready suggestion remains.")
        }
    }

    /// A ghost hidden while the field passed through text on its way (by an input method's
    /// composition) comes back at the session's own caret: left hidden, an armed Tab window
    /// accepted words nobody could see.
    private func showHiddenSessionAtItsCaret() {
        guard let session = interactionState.activeSession, !overlayState.isVisible, !session.isExhausted else { return }
        presentOverlay(
            text: session.remainingText,
            after: String(session.fullText.prefix(session.consumedCharacterCount)),
            context: session.baseContext
        )
    }

    /// Fire-and-forget warmup that builds a minimal request shape for the current focus and asks
    /// the routed engine to prime itself. Generation 0 is intentional — prewarm requests must not
    /// burn real generation numbers, because those drive the stale-result drop logic.
    func prewarmEngineForCurrentField(rawContext: FocusedInputSnapshot) {
        let settings = settingsSnapshot
        let configuration = configuration
        let suggestionEngine = suggestionEngine
        Task { @MainActor [weak self] in
            // If the coordinator has been torn down (app shutdown), skip prewarm entirely.
            // Using `guard let self` instead of the optional chain prevents prewarm from
            // racing past a missed cache-reset barrier when self has gone away.
            guard let self else { return }
            // Honor the cache-reset barrier so prewarm always runs *after* the engine has dropped
            // the session that belongs to the previous editing context. Otherwise the reset can
            // null the freshly primed session out from under us.
            await self.awaitCachedGenerationContextResetIfNeeded()
            let prewarmContext = FocusedInputContext(snapshot: rawContext, generation: 0)
            // Build the prompt from the same context sources the first real request will read
            // (`SuggestionCoordinator.buildRequest`): any ready screen excerpt. The prefill is only worth its decode if the next request shares its bytes;
            // leaving these out made the first request diverge right after the surface line and
            // re-decode everything the prewarm had already paid for. The settings are the ones
            // captured when the field was focused, which is why this does not call that builder.
            let request = SuggestionRequestFactory.buildRequest(
                context: prewarmContext,
                settings: settings,
                configuration: configuration,
                visualContextSummary: self.screenExcerpt(for: prewarmContext),
                historyExamples: self.historyExamples(for: prewarmContext),
                usesFillInTheMiddle: self.usesFillInTheMiddle(settings)
            ).request
            await suggestionEngine.prewarm(for: request)
        }
    }

    /// Debug timing follows input routing but owns no suggestion state transitions.
    private func recordInputPresentationTiming(_ event: CapturedInputEvent) {
        if CotabbyDebugOptions.isEnabled {
            if event.shouldSchedulePrediction || event.kind == .acceptance || event.kind == .fullAcceptance,
               let context = focusModel.snapshot.context {
                suggestionPresentationTiming.begin(
                    identity: context.identity,
                    kind: event.kind.rawValue,
                    at: ProcessInfo.processInfo.systemUptime
                )
            } else if event.shouldClearSuggestion || event.kind == .acceptance || event.kind == .fullAcceptance {
                suggestionPresentationTiming.clear()
            }
        }
    }

    func handleInputEvent(_ event: CapturedInputEvent) -> Bool {
        // A screenshot picker may leave Chrome frontmost. Its own keys must pass through,
        // in particular Return to capture, Space to select a window and Escape to cancel.
        if screenshotOwnsPinyinKey() { return false }
        caretTypingGate.note(event.kind)
        recordInputPresentationTiming(event)
        // Any input answers the status mark: the user has moved on from what it said.
        statusIndicator?.hide()
        noteTypingForScreenText()
        if let disabledReason = currentDisabledReason(focusSnapshot: focusModel.snapshot) {
            disablePredictions(reason: disabledReason)
            return false
        }

        // Pinyin suggestions follow an input method's keys on their own path; only Tab taking an offer
        // stops here (`SuggestionCoordinator+Pinyin`).
        if let handled = handlePinyinKey(event) {
            return handled
        }
        inputMethodComposition.pinyinScheme = settingsSnapshot.pinyinSuggestions.scheme

        // Before the input method's keys are told apart: composing letters and the key that picks
        // a candidate are typing too. Held only after them, Chinese typed fast through an input
        // method showed every suggestion whole.
        if event.kind == .textMutation { holdFollowingWordsWhileTyping() }
        if let handled = handleInputMethodKey(event) {
            return handled
        }
        noteInput(event)

        // A Tab held during post-acceptance regeneration answers the text as it was when pressed.
        // Once the user edits, moves, or dismisses, it must not accept whatever appears next: with
        // no overlay to hide, the usual `.hidden` release never runs on these idle paths.
        if event.shouldClearSuggestion {
            releasePostExhaustionAcceptanceWindow()
        }

        if event.kind == .acceptance {
            let isPlainTab = event.keyCode == Self.tabKeyCode
                && ShortcutModifierMask(eventFlags: event.flags).isEmpty
            return acceptForWordAcceptKeyPress(isAutorepeat: event.isAutorepeat, isPlainTab: isPlainTab)
        }

        // Anything between two Accept Word presses (typing, navigation, the full-accept key) means
        // they are not one double tap, even if both land inside the timing window. Modifier-only
        // presses never get here: the observer tap listens for key-downs, not `flagsChanged`.
        doubleTapAcceptanceState.reset()

        if event.kind == .fullAcceptance {
            return acceptEntireSuggestion()
        }

        if let activeSession = interactionState.activeSession {
            return handleInputEvent(event, with: activeSession)
        }

        if event.kind == .textMutation, event.shouldSchedulePrediction,
           retainTypingPrediction(typing: event.characters) {
            return false
        }

        schedulePredictionForInputWithoutSession(event)
        return false
    }

    /// Handles a key that belongs to an input method's composition (see `InputMethodComposition`),
    /// known from the keys while a composing input source is selected, or from the host's marked text
    /// where it reports it. Nil for any other key, which the caller handles as usual.
    private func handleInputMethodKey(_ event: CapturedInputEvent) -> Bool? {
        var role = inputMethodComposition.role(
            of: event.kind, keyCode: event.keyCode, characters: event.characters,
            composingSourceActive: composingInputSourceProvider()
        )
        if role == .ordinary, isHoldingForHostMarkedText {
            if event.kind == .dismissal { role = .cancels }
            if event.kind == .returnKey { role = .commitsLetters }
        }
        switch role {
        case .commitsLetters, .picksCandidate, .cancels:
            return handleCompositionEnd(role)
        case .composes where !continuesSuggestion(event):
            // Composing letters show in the field (marked or not): a key typed after the commit
            // follows them, not the text from before the composition.
            if event.kind != .navigation { noteTextInTransit(for: event) }
            return handleComposingKey()
        case .composes, .ordinary:
            return nil
        }
    }

    /// The key that ends an input method's composition: Return commits the letters as typed (English
    /// written through a Chinese input method, the candidate list closing), Space or a digit picks a
    /// candidate, Escape drops the letters. None of them is text or a dismissal, so the suggestion is
    /// not taken back, remembered as turned down, or advanced by a space; what the host publishes
    /// decides what follows (the session reconciles against it, or a new suggestion is asked for).
    /// Read as a dismissal, Return dropped the suggestion and held its words back, so nothing came
    /// after the English word (Dec 5).
    private func handleCompositionEnd(_ role: InputMethodComposition.KeyRole) -> Bool {
        // Return committing English typed through the input method is part of the typing too.
        holdFollowingWordsWhileTyping()
        // Return commits letters the field already shows, so what it will read stays known. A
        // candidate replaces them, and a cancel removes them, with text no key tells.
        if role != .commitsLetters { noteInTransit(.unknown) }
        // Cancelled, the letters never reach the field, so a suggestion they typed into no longer
        // matches it: it goes quietly, and the request after the publish asks again.
        if role == .cancels, interactionState.activeSession != nil {
            cancelPredictionWork()
            retireSuggestion(reason: "Overlay hidden because the input method's composition was cancelled.")
        }
        // A Tab held before this key answered text the composition has since replaced.
        releasePostExhaustionAcceptanceWindow()
        schedulePredictionAfterHostPublishDelay()
        return false
    }

    /// True while a Return's effect on the text has not published. Return does not dismiss a
    /// suggestion (only Escape does), so until the field shows what Return did the ghost stays where
    /// it was; a Tab meanwhile is meant for the new line or the emptied field, not for that ghost
    /// (`acceptSuggestion` hands it to the host).
    var isReturnInTransit: Bool {
        textInTransit.awaitsReturn(livePrecedingText: focusModel.snapshot.context?.precedingText)
    }

    /// A click anywhere may place the caret: no request starts until the user types again. A
    /// suggestion already on screen stays while the caret it was made for is where it was; if the
    /// click moved it, the next focus read drops the suggestion and asks for nothing.
    func notePointerDown() {
        if pinyinState.offer != nil, !pinyinScreenshotWindows().selection.isEmpty {
            rememberScreenCapture()
            return
        }
        if pinyinState.isAccepting || pinyinState.offer == nil {
            endPinyinComposition(reason: "pointer down")
        } else {
            // A region screenshot starts with the same mouse-down as a click into the field.
            // Keep the card until the editor reports an actual caret or composition change.
            pinyinState.verifyPointerLocation = true
        }
        caretTypingGate.caretPlaced()
    }

    /// What every key leaves behind before it is handled: the text it puts in transit, the typing
    /// rhythm, and a dismissed suggestion's words.
    private func noteInput(_ event: CapturedInputEvent) {
        noteTextInTransit(for: event)
        if Self.isTypingKeystroke(event) { qualityMetricsStore.recordKeystroke(in: usageApp) }
        guard let raw = focusModel.snapshot.context else { return }
        if event.kind == .textMutation {
            let context = interactionState.materializeContext(from: raw)
            typingCadence.record(identityKey: context.focusedInputIdentityKey, characters: event.characters,
                                 at: ProcessInfo.processInfo.systemUptime)
        }
        if event.kind == .dismissal, let session = interactionState.activeSession {
            let context = interactionState.materializeContext(from: raw)
            dismissalMemory.record(identityKey: context.suggestionSessionIdentityKey,
                                   precedingText: context.precedingText, trailingText: context.trailingText,
                                   completion: session.remainingText, at: ProcessInfo.processInfo.systemUptime)
        }
    }

    /// The app the focused field belongs to, for the per-app usage counts.
    private var usageApp: UsageApp? {
        focusModel.snapshot.context.map { UsageApp(bundleIdentifier: $0.bundleIdentifier, name: $0.applicationName) }
    }

    /// Whether `event` is a key typing the text takes, for the keystrokes-saved counters: a
    /// character, Backspace or Delete (all text mutations), or Return. Shortcuts, navigation,
    /// Escape and accept keys are not (an accept that inserts text counts itself). A held key is
    /// one press: the repeats it sends (holding Backspace to clear a line) are not counted.
    nonisolated static func isTypingKeystroke(_ event: CapturedInputEvent) -> Bool {
        (event.kind == .textMutation || event.kind == .returnKey) && !event.isAutorepeat
    }

    /// Records what `event` will do to the field once the host publishes it (`TextInTransit`): a typed
    /// character adds itself, a plain Backspace with nothing selected deletes one. Any other edit, a
    /// move, or Return (which may add a line, send, or commit an input method's letters) has a result
    /// the key does not tell, which is waited for rather than assumed away: forgetting what was in
    /// transit let an older publish pass for the newer text. Escape and other dismissals edit nothing;
    /// accepts record their own inserts.
    private func noteTextInTransit(for event: CapturedInputEvent) {
        switch event.kind {
        case .textMutation where !event.characters.isEmpty
            && event.characters.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }):
            noteInTransit(.insert(event.characters))
        case .textMutation where event.keyCode == InputMethodComposition.backspaceKeyCode
            && ShortcutModifierMask(eventFlags: event.flags).subtracting(.shift).isEmpty
            && focusModel.snapshot.context?.selection.length == 0:
            noteInTransit(.deleteOne)
        case .returnKey:
            noteInTransit(.returnKey)
        case .dismissal, .acceptance, .fullAcceptance, .other:
            break
        default:
            noteInTransit(.unknown)
        }
    }

    /// Records `edit` in `TextInTransit`. What is in transit is waited for no longer than the host is
    /// given to publish a key after the last one: a Return in a field that ignores it publishes
    /// nothing, and a host that skips texts on the way (only the last of several quick keys shows)
    /// never shows the ones the record waits for; a result parked meanwhile would wait for the next key.
    func noteInTransit(_ edit: TextInTransit.Edit) {
        textInTransit.note(edit, publishedPrecedingText: focusModel.snapshot.context?.precedingText)
        textInTransitDeadline &+= 1
        let deadline = textInTransitDeadline
        let ceiling = HostPublishPollSchedule.waitCeilingMilliseconds
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ceiling)) { [weak self] in
            guard let self, self.textInTransitDeadline == deadline,
                  self.textInTransit.isInTransit(livePrecedingText: self.focusModel.snapshot.context?.precedingText) else { return }
            self.giveUpOnTextInTransit()
            self.replayParkedResultIfPublished()
        }
    }

    /// Stops waiting for what is in transit once the host had its ceiling to publish it. A Return
    /// among it that never showed (it changed nothing the field reports, or the host is that slow)
    /// leaves the field as it reads now as Return's answer, so the session is judged against it
    /// with no lag excused: a session whose insert was still unpublished when Return emptied the
    /// field otherwise read the empty field as that insert's lag, and its ghost stayed until the
    /// field next changed.
    func giveUpOnTextInTransit() {
        let awaitedReturn = textInTransit.awaitsReturn
        textInTransit.forget()
        guard awaitedReturn else { return }
        interactionState.settlePublicationLag()
        if interactionState.activeSession != nil {
            reconcileActiveSession(with: focusModel.snapshot)
        }
    }

    /// How long the user must stop typing before a suggestion shows more than its next word. Real
    /// keystrokes (Dec 5, 647 suggestions replaced by typing in the completion log, key to key
    /// estimated as first-word latency plus time on screen) peak at 150-200 ms and thin out past
    /// 350 ms: twice the usual interval, so keys within a burst keep the hold and a real pause ends it.
    static let typingPauseBeforeFollowingWords = 350

    /// With "Only show the next word while typing fast" on, a typed key holds every suggestion to its
    /// next word (`SuggestionInteractionState.holdFollowingWords`) until the user stops typing for
    /// `typingPauseBeforeFollowingWords`, or a Tab takes a word. Generation is unchanged: only what
    /// the ghost offers is held back, so a suggestion answered again after every key does not stream
    /// its following words in over and over (Dec 5).
    private func holdFollowingWordsWhileTyping() {
        followingWordsRevealGeneration &+= 1
        guard settingsSnapshot.showsNextWordOnlyWhileTyping else {
            if interactionState.holdsFollowingWords { revealFollowingWords() }
            return
        }
        // The ghost on screen is cut to its next word now, whatever the key goes on to do: a key the
        // session survives without redrawing it (an input method's Return or candidate) left the
        // whole ghost drawn over a one-word session, and the next Tab went to the host.
        if let held = interactionState.holdFollowingWords(), overlayState.isVisible, !isHoldingForHostMarkedText {
            presentOverlay(
                text: held.remainingText,
                after: String(held.fullText.prefix(held.consumedCharacterCount)),
                context: held.baseContext
            )
        }
        let generation = followingWordsRevealGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Self.typingPauseBeforeFollowingWords)) { [weak self] in
            guard let self, self.followingWordsRevealGeneration == generation else { return }
            self.revealFollowingWords()
        }
    }

    /// The user paused: the suggestion on screen shows its whole window again, drawn where its caret
    /// is the way a refill's grown suggestion is.
    func revealFollowingWords() {
        guard interactionState.revealFollowingWords() != nil else { return }
        reconcileActiveSession(with: focusModel.snapshot)
    }

    /// Whether `event` types the next letters of the suggestion on screen (English typed into it
    /// through an input method), which then follows it as typing does.
    private func continuesSuggestion(_ event: CapturedInputEvent) -> Bool {
        guard event.kind == .textMutation, !event.characters.isEmpty,
              let session = interactionState.activeSession else { return false }
        return session.predictedRemainingText.hasPrefix(event.characters)
    }

    /// A key that composes (a letter of the spelling, Backspace or an arrow in the candidate list)
    /// without following the suggestion. The letters are not text yet, so nothing is asked for them:
    /// a request for the field plus the spelling ("…rollout x") answers what the user is not writing,
    /// and its ghost would sit over the candidate list. The suggestion that does not match goes, and
    /// the key that ends the composition asks again (`handleCompositionEnd`).
    private func handleComposingKey() -> Bool {
        if interactionState.activeSession != nil {
            invalidateActiveSuggestion(reason: "Overlay hidden while an input method composes.")
        } else {
            cancelPredictionWork()
            if hasSuggestionArtifactsToClear {
                clearSuggestion(clearDiagnostics: true)
                hideOverlay(reason: "Overlay hidden while an input method composes.")
            }
            state = .idle
        }
        return false
    }

    /// With no session left to reconcile, retire obsolete work and wait for the host's text
    /// publication before predicting. This preserves the event-tap versus AX timing boundary.
    private func schedulePredictionForInputWithoutSession(_ event: CapturedInputEvent) {
        if event.kind == .returnKey {
            // A request in flight was built for the text before Return, which may have added a line
            // or sent it; its answer must not show there. Return is typing, so the field's next
            // text asks again, like after any key: a new line gets a suggestion, and an emptied
            // (sent) field gets what an empty field gets. A Return that changed nothing (a single-line
            // field, a key the screenshot toolbar took) asks for nothing.
            cancelPredictionWork()
            settleDeferredScreenContextChange()
            state = .idle
            schedulePredictionAfterHostPublishDelay(requiresTextChange: true)
            return
        }

        if event.shouldClearSuggestion {
            // Always kill pending work: a stale host-publish chain or debounce from the previous
            // keystroke must not fire a prediction this event meant to cancel.
            cancelPredictionWork()
            // Nor may a deferred screen-context change: this input decides whether to predict.
            settleDeferredScreenContextChange()
            if hasSuggestionArtifactsToClear {
                clearSuggestion(clearDiagnostics: true)
                hideOverlay(reason: SuggestionSessionReconciler.overlayHideReason(for: event))
            }
            if !event.shouldSchedulePrediction {
                state = .idle
            }
        }

        if event.shouldSchedulePrediction {
            // Same Chromium AX-publish race as the with-session paths below: the CGEvent tap runs
            // *before* the host app processes the keystroke, so a synchronous `refreshNow()` here
            // reads pre-keystroke text and feeds it into generation. The result is a suggestion
            // that looks like the typed character was ignored — see
            // `schedulePredictionAfterHostPublishDelay` for the full rationale. A plain typed
            // character can still start generating now, against the text the host is about to
            // publish; the poll then validates that bet instead of gating the request.
            speculateOnTypedCharacter(event)
            schedulePredictionAfterHostPublishDelay()
        }
    }

    /// Starts the keystroke-time speculative generation for a plain typed character. The base is
    /// the last captured snapshot, extended by the letters a visible suggestion was typed through
    /// (`session`), which the snapshot may not include yet. When it still misses an unpublished key,
    /// the speculated text simply misses and the publish poll falls back to the ordinary request.
    private func speculateOnTypedCharacter(_ event: CapturedInputEvent) {
        guard event.kind == .textMutation, let typed = Self.speculatedCharacters(for: event),
              let raw = focusModel.snapshot.context else { return }
        dispatchSpeculativeTypingGeneration(rawContext: raw, typed: typed)
    }

    /// The character the host will most likely insert for `event`, or nil when it cannot be told
    /// from the event alone. A key event's Unicode string does not always carry Shift (synthetic
    /// events report "s" for a shifted S), so a letter follows Shift XOR Caps Lock; uppercasing an
    /// already-capital letter changes nothing. A shifted symbol depends on the keyboard layout
    /// ("/" becomes "?" on US layouts), so it is left to the ordinary publish-gated request.
    static func speculatedCharacters(for event: CapturedInputEvent) -> String? {
        guard event.characters.count == 1, let character = event.characters.first else { return nil }
        let shift = event.flags.contains(.maskShift)
        guard character.isLetter else { return shift ? nil : event.characters }
        return shift != event.flags.contains(.maskAlphaShift) ? event.characters.uppercased() : event.characters
    }

    /// Schedules a fresh prediction once the host app has actually published the new
    /// contenteditable text to AX. The previous fix waited a fixed 150ms — see PR #376 — but the
    /// logs in #381 showed Chromium's publish lag can exceed that ceiling on a busy page, so the
    /// rescheduled generation still read pre-keystroke text and produced a suggestion that looked
    /// like Cotabby swallowed the character.
    ///
    /// We now snapshot the AX state at keystroke time (focused element identity, preceding text,
    /// selection) and poll `focusModel` until the snapshot actually moves on. The poll is capped
    /// at `HostPublishPollSchedule.waitCeilingMilliseconds` so a silent host can't hang the
    /// pipeline. Ordinary input can fall back to the latest snapshot; following-word callers
    /// require changed text and abandon the refresh on timeout so stale AX cannot predict from the
    /// text before the edit.
    /// `schedulePrediction()` internally `replaceDebouncedWork`s, so back-to-back keystrokes
    /// still collapse cleanly. Starting a poll retires the previous one, which adds the missing
    /// outer coalescing layer: only the newest keystroke's polling chain may keep reading AX.
    func schedulePredictionAfterHostPublishDelay(requiresTextChange: Bool = false) {
        cancelHostPublishPoll()
        let pollGeneration = hostPublishPollGeneration
        let baseline = HostPublishBaseline(
            snapshot: focusModel.snapshot.context, requiresTextChange: requiresTextChange
        )
        // Anchor for folding the publish wait into the debounce: `schedulePrediction` subtracts
        // the wall time already spent waiting for AX from the configured debounce, so the debounce
        // window starts at the keystroke instead of stacking on top of the publish delay. Measured
        // from real uptime rather than the scheduled poll intervals because each poll's AX capture
        // adds milliseconds the schedule does not account for.
        let keystrokeUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds

        // The event tap fires before the host processes the key, so an immediate `refreshNow()`
        // almost always reads the pre-keystroke value while still paying the full AX cost. Start at
        // the first retry instead; this keeps fast native fields responsive and removes one
        // guaranteed-stale read from every keypress.
        let firstInterval = HostPublishPollSchedule.firstIntervalMilliseconds
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(firstInterval)) { [weak self] in
            self?.pollForHostPublish(
                baseline: baseline,
                keystrokeUptimeNanoseconds: keystrokeUptimeNanoseconds,
                pollGeneration: pollGeneration,
                elapsedMs: firstInterval
            )
        }
    }

    /// Records why a publish did not match the speculated text, without logging either text: the
    /// lengths, selections, and the first differing UTF-16 offset are enough to tell a lagging base
    /// snapshot from a host transformation (smart punctuation, auto-pairing, a shifted key).
    private func logSpeculationMiss(expected: FocusedInputContext, published: FocusedInputSnapshot) {
        let lhs = Array(expected.precedingText.utf16), rhs = Array(published.precedingText.utf16)
        let shared = zip(lhs, rhs).prefix { $0 == $1 }.count
        CotabbyLogger.suggestion.debug(
            "Speculation missed the published text",
            metadata: [
                "stage": .string("speculation-missed"),
                "same_session": .stringConvertible(expected.sessionIdentity == published.sessionIdentity),
                "expected_utf16": .stringConvertible(lhs.count),
                "published_utf16": .stringConvertible(rhs.count),
                "first_difference": .stringConvertible(shared),
                "expected_selection": .stringConvertible(expected.selection.location),
                "published_selection": .stringConvertible(published.selection.location),
                "trailing_matches": .stringConvertible(expected.trailingText == published.trailingText)
            ]
        )
    }

    /// Drives the snapshot-changed gate. Reads the live focus snapshot, fires `schedulePrediction`
    /// as soon as the host has moved past the baseline, and otherwise calls itself again on the
    /// `HostPublishPollSchedule` cadence until the ceiling is hit. `keystrokeUptimeNanoseconds` is
    /// the anchor for folding the wait into the debounce.
    private func pollForHostPublish(
        baseline: HostPublishBaseline,
        keystrokeUptimeNanoseconds: UInt64,
        pollGeneration: UInt64,
        elapsedMs: Int
    ) {
        guard pollGeneration == hostPublishPollGeneration else {
            return
        }

        focusModel.refreshNow()
        guard pollGeneration == hostPublishPollGeneration else {
            return
        }

        let currentContext = focusModel.snapshot.context
        textInTransit.observe(livePrecedingText: currentContext?.precedingText)

        if usePreparedContinuationIfPossible() { return }
        if keepTypingPredictionAfterHostPublish() { return }

        // Real user input cancels a prepared continuation before it starts another polling chain,
        // so a plan still awaiting its target here is the replacement's own publication. Keys still
        // in transit keep it waiting too: an earlier key's publish is not this key's.
        switch baseline.nextStep(
            after: currentContext,
            awaitingPreparedTarget: preparedContinuation?.awaitsTarget(in: currentContext) ?? false,
            keysInTransit: textInTransit.isInTransit(livePrecedingText: currentContext?.precedingText),
            elapsedMilliseconds: elapsedMs
        ) {
        case .published:
            schedulePredictionForHostPublish(currentContext, keystrokeUptimeNanoseconds: keystrokeUptimeNanoseconds)

        case .generateAtCeiling:
            // The host is not going to show what was still recorded in transit (a swallowed key, an
            // edit that changed nothing): a request for the field as it is must not wait for it.
            giveUpOnTextInTransit()
            schedulePrediction(
                consumedDelayMilliseconds: Self.elapsedMilliseconds(since: keystrokeUptimeNanoseconds)
            )

        case .abandonAtCeiling:
            // Release any queued Tab now instead of accepting a second copy of what was accepted.
            releasePostExhaustionAcceptanceWindow()
            cancelPreparedContinuation()

        case let .pollAgain(interval):
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(interval)) { [weak self] in
                self?.pollForHostPublish(
                    baseline: baseline,
                    keystrokeUptimeNanoseconds: keystrokeUptimeNanoseconds,
                    pollGeneration: pollGeneration,
                    elapsedMs: elapsedMs + interval
                )
            }
        }
    }

    /// The publish arrived. When it matches the snapshot a speculative generation was built
    /// against, that generation is already in flight (or applied) for exactly this content:
    /// scheduling another would only retire it and pay the full round-trip the speculation existed
    /// to skip. Stand down and let it land; `apply` validates via the same signature. Any
    /// divergence falls through to the normal reschedule, whose newer work id retires the
    /// speculation automatically.
    private func schedulePredictionForHostPublish(
        _ published: FocusedInputSnapshot?,
        keystrokeUptimeNanoseconds: UInt64
    ) {
        if let published, inFlightRequestCovers(published) {
            logStage(
                "speculation-validated",
                workID: currentWorkID,
                generation: latestGenerationNumber,
                message: "Host published exactly the text the request in flight was built for; keeping it."
            )
            // The generation may already have finished against the unpublished text and been
            // parked by `apply`; now that the text matches, it is current.
            replayParkedResultIfPublished()
            return
        }
        if let expected = settledRequests[currentWorkID]?.context, let published {
            logSpeculationMiss(expected: expected, published: published)
        }
        schedulePrediction(
            consumedDelayMilliseconds: Self.elapsedMilliseconds(since: keystrokeUptimeNanoseconds)
        )
    }

    /// Whether the request in flight was built for exactly the text `published` shows (a speculative
    /// request that paid off, `SuggestionPlacement`), so asking again would only cancel it.
    func inFlightRequestCovers(_ published: FocusedInputSnapshot) -> Bool {
        guard let request = settledRequests[currentWorkID] else { return false }
        let live = FocusedInputContext(snapshot: published, generation: 0)
        return SuggestionPlacement.fit(
            "", anchor: request.context, live: live,
            inTransit: textInTransit.target(livePrecedingText: published.precedingText)
        ) == .fits(typed: 0)
    }

    /// Applies a result parked for the host's publish once the field shows everything in transit.
    func replayParkedResultIfPublished() {
        guard let parked = parkedResult, workController.isCurrent(parked.workID),
              let raw = focusModel.snapshot.context,
              !textInTransit.isInTransit(livePrecedingText: raw.precedingText) else { return }
        parkedResult = nil
        Task { [weak self] in await self?.apply(result: parked.result, workID: parked.workID) }
    }

    /// Retires the newest host-publish poll chain, so its next wake returns before reading AX.
    /// Every path that cancels or replaces the prediction the poll would schedule calls this.
    func cancelHostPublishPoll() {
        hostPublishPollGeneration &+= 1
    }

    private static func elapsedMilliseconds(since uptimeNanoseconds: UInt64) -> Int {
        Int((DispatchTime.now().uptimeNanoseconds &- uptimeNanoseconds) / 1_000_000)
    }

    func handleSuppressedSyntheticInput() {
        logStage(
            "suppressed-synthetic-input",
            workID: currentWorkID,
            generation: latestGenerationNumber,
            message: "Ignored Cotabby's own synthetic key event."
        )
    }

    /// While a suggestion tail is active, normal typing is interpreted relative to that tail first.
    /// This is the same idea as reconciling optimistic UI with the eventual live editor state:
    /// keep the existing session only when the user's new input is still consistent with it.
    func handleInputEvent(_ event: CapturedInputEvent, with session: ActiveSuggestionSession) -> Bool {
        switch event.kind {
        case .textMutation:
            // After a Return the field has not shown yet, the letter follows a new line or a sent
            // message, not the ghost: it never types through it.
            if !isReturnInTransit, advanceActiveSessionIfTypedCharactersMatch(event.characters, session: session) {
                return false
            }

            CotabbyLogger.suggestion.debug(
                "Typed text did not match the suggestion",
                metadata: [
                    "stage": .string("typed-mismatch"),
                    "typed": .string(event.characters),
                    "expected": .string(String(session.remainingText.prefix(24))),
                    "consumed": .stringConvertible(session.consumedCharacterCount)
                ]
            )
            invalidateActiveSuggestion(
                reason: SuggestionSessionReconciler.overlayHideReason(for: event),
                clearDiagnostics: false
            )
            if event.shouldSchedulePrediction {
                speculateOnTypedCharacter(event)
                schedulePredictionAfterHostPublishDelay()
            }
            return false

        case .shortcutMutation:
            invalidateActiveSuggestion(
                reason: "Overlay hidden because a shortcut changed the text and invalidated the current suggestion.",
                clearDiagnostics: false
            )
            if event.shouldSchedulePrediction {
                schedulePredictionAfterHostPublishDelay()
            }
            return false

        case .navigation, .dismissal:
            invalidateActiveSuggestion(
                reason: SuggestionSessionReconciler.overlayHideReason(for: event),
                clearDiagnostics: false
            )
            return false

        case .returnKey:
            // Only Escape dismisses: the ghost stays until the field shows what Return did. An
            // earlier key's wait for its publish would end at its ceiling while Return's result is
            // unknown and ask for a new suggestion over the one on screen (a Return the screenshot
            // toolbar took changed it mid-capture); the publish of Return's result reconciles the
            // session instead, and asks again if it no longer fits.
            cancelHostPublishPoll()
            return false

        case .other, .acceptance, .fullAcceptance:
            return false
        }
    }
}
