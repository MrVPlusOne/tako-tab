import Foundation

/// File overview:
/// Owns the mutable interaction state that sits between Accessibility snapshots and a live
/// suggestion session. This includes the buffered focused-input context, the active suggestion
/// session, and how far the host's published text trails that session.
///
/// `SuggestionCoordinator` decides when a session starts, advances, or ends; this type owns how,
/// so a session and its publication lag always change together.
@MainActor
final class SuggestionInteractionState {
    private let contextBuffer: ContextBuffer

    /// The session and how far the host's published text trails it, held as one value: a lag is
    /// only meaningful against the session it was measured for, so it cannot outlive that session.
    private struct TrackedSession {
        var session: ActiveSuggestionSession
        var lag: HostPublicationLag
    }

    private var tracked: TrackedSession?

    /// True while the user is typing fast and "Only show the next word while typing fast" is on:
    /// every session installed offers only its next word (`ActiveSuggestionSession.showsNextWordOnly`)
    /// until the coordinator reveals the rest after a pause, or a Tab does.
    private(set) var holdsFollowingWords = false

    var activeSession: ActiveSuggestionSession? {
        tracked?.session
    }

    var publicationLag: HostPublicationLag {
        tracked?.lag ?? .settled
    }

    init(contextBuffer: ContextBuffer? = nil) {
        // Default argument evaluation happens before entering the actor-isolated initializer body,
        // so we build the default buffer here instead of in the signature.
        self.contextBuffer = contextBuffer ?? ContextBuffer()
    }

    var currentContext: FocusedInputContext? {
        contextBuffer.currentContext
    }

    /// True while accepted or directly typed suggestion text has advanced the ghost and
    /// Accessibility has not published it yet.
    var isAwaitingPostInsertionSync: Bool {
        publicationLag != .settled
    }

    func materializeContext(from snapshot: FocusedInputSnapshot) -> FocusedInputContext {
        contextBuffer.materialize(from: snapshot)
    }

    func clearSuggestion() {
        tracked = nil
    }

    /// Stops excusing a publish as the host still catching up with an insert or typed letters: the
    /// publish that shows what Return did (a new line, a sent and emptied field) is the field's own
    /// text, and one that no longer reads the session must drop it rather than pass for a late
    /// insert, which it would for as long as the field kept that text.
    func settlePublicationLag() {
        tracked?.lag = .settled
    }

    func resetAll() {
        contextBuffer.clear()
        clearSuggestion()
    }

    /// Builds a session from its parts and installs it (see `install`).
    @discardableResult
    func startSession(
        fullText: String,
        initialVisibleCharacterCount: Int? = nil,
        length: SuggestionLength? = nil,
        tokens: [SuggestionToken]? = nil,
        isOpen: Bool = false,
        liveContext: FocusedInputContext,
        latency: TimeInterval,
        kind: SuggestionKind = .continuation
    ) -> ActiveSuggestionSession {
        install(ActiveSuggestionSession(
            baseContext: liveContext,
            fullText: fullText,
            initialVisibleCharacterCount: initialVisibleCharacterCount,
            length: length,
            tokens: tokens,
            isOpen: isOpen,
            latency: latency,
            kind: kind
        ))
    }

    /// Makes `session` the active session. This is the one place the rule "a suggestion never shows
    /// less than it showed" lives: when `session` continues the suggestion on screen (see
    /// `continuesShownText`), it shows at least everything shown so far, wherever its caret is. That
    /// covers every way a suggestion grows or is answered again: the next partial or the final result,
    /// a refill, a stream's final result after the user typed into it, and a lookahead answer rebased
    /// to a moved caret. A piece that looked whole can become the start of a longer one once more text
    /// arrives ("tomorrow." before ". I'll", "<http" before "://…"), and without this the ghost
    /// dropped its end. The publication lag carries over when the anchor and typed position are
    /// unchanged; it was measured for exactly that session.
    /// While `holdsFollowingWords`, the session offers only its next word, on top of what was shown.
    @discardableResult
    func install(_ session: ActiveSuggestionSession) -> ActiveSuggestionSession {
        let session = session.showingNextWordOnly(holdsFollowingWords)
        guard let previous = tracked?.session, let shownEnd = shownEnd(of: previous, continuedBy: session) else {
            tracked = TrackedSession(session: session, lag: .settled)
            return session
        }
        let installed = session.showing(atLeast: shownEnd)
        let keepsLag = previous.baseContext == session.baseContext
            && previous.consumedCharacterCount == session.consumedCharacterCount
        tracked = TrackedSession(session: installed, lag: keepsLag ? publicationLag : .settled)
        return installed
    }

    /// The user typed: until `revealFollowingWords`, suggestions offer only their next word. The one
    /// on screen keeps what it shows and stops growing past it.
    func holdFollowingWords() {
        holdsFollowingWords = true
        guard let tracked, !tracked.session.showsNextWordOnly else { return }
        let session = tracked.session
        self.tracked?.session = session.showing(atLeast: session.shownEnd).showingNextWordOnly(true)
    }

    /// The user paused or accepted a word: the suggestion offers its whole window again. Returns the
    /// active session when that shows more than it did.
    @discardableResult
    func revealFollowingWords() -> ActiveSuggestionSession? {
        holdsFollowingWords = false
        guard let held = tracked?.session, held.showsNextWordOnly else { return nil }
        let revealed = held.showingNextWordOnly(false)
        tracked?.session = revealed
        return revealed.remainingText == held.remainingText ? nil : revealed
    }

    /// True when `session` keeps every word on screen: nothing is shown in its writing session, or
    /// it continues what is. A streamed partial that does not is late or rewritten and is skipped.
    func continuesShownText(_ session: ActiveSuggestionSession) -> Bool {
        guard let previous = tracked?.session, !previous.kind.isCorrection,
              session.baseContext.sessionIdentity.continues(previous.baseContext.sessionIdentity) else { return true }
        return shownEnd(of: previous, continuedBy: session) != nil
    }

    /// Replaces the active session, while it is still the suggestion `requested` names (same anchor and
    /// buffer, wherever the user has typed or accepted to since), with what `update` makes of it.
    /// Refills, prepared following words and a stream's final result grow a suggestion this way.
    @discardableResult
    func update(
        _ requested: ActiveSuggestionSession, _ update: (ActiveSuggestionSession) -> ActiveSuggestionSession?
    ) -> ActiveSuggestionSession? {
        guard let activeSession, activeSession.baseContext == requested.baseContext,
              activeSession.fullText == requested.fullText, let updated = update(activeSession) else { return nil }
        return install(updated)
    }

    /// Appends `text` to the buffer of the suggestion `requested` names (see `update`). `isOpen` and
    /// `tail` describe what may follow the appended text (kept when nil).
    @discardableResult
    func append(
        _ text: String, tokens: [SuggestionToken]? = nil, isOpen: Bool? = nil, tail: SuggestionTail? = nil,
        to requested: ActiveSuggestionSession
    ) -> ActiveSuggestionSession? {
        update(requested) {
            $0.extendingPrediction(to: $0.fullText + text, addedTokens: tokens, isOpen: isOpen, tail: tail)
        }
    }

    /// The end of what `previous` shows, counted in `session`'s text, when `session` continues it: the
    /// same writing session, neither a correction, the caret of `session` within or at the end of the
    /// shown text, and the text after that caret starting with the rest of it. Nil otherwise.
    private func shownEnd(of previous: ActiveSuggestionSession, continuedBy session: ActiveSuggestionSession) -> Int? {
        guard !previous.kind.isCorrection, !session.kind.isCorrection,
              session.baseContext.sessionIdentity.continues(previous.baseContext.sessionIdentity) else { return nil }
        let shown = previous.baseContext.precedingText + previous.fullText.prefix(previous.shownEnd)
        let anchor = session.baseContext.precedingText
        guard shown.hasPrefix(anchor), (anchor + session.fullText).hasPrefix(shown) else { return nil }
        return shown.count - anchor.count
    }

    /// A conversation switch invalidates work even when both composers contain identical text.
    /// The session key tolerates AX wrapper churn while retaining the tracker's navigation signal.
    func hasFocusedElementChanged(comparedTo focusedContext: FocusedInputSnapshot) -> Bool {
        guard let currentContext = currentContext ?? activeSession?.baseContext else {
            return false
        }

        return !focusedContext.sessionIdentity.continues(currentContext.sessionIdentity)
    }

    /// Reconciles the currently active session against the latest AX snapshot and stores the
    /// updated session and publication lag when reconciliation succeeds.
    func reconcileActiveSession(
        with snapshot: FocusedInputSnapshot
    ) -> SuggestionStoredSessionReconciliation? {
        guard let activeSession else {
            return nil
        }

        let liveContext = contextBuffer.materialize(from: snapshot)
        switch SuggestionSessionReconciler.reconcile(session: activeSession, with: liveContext, lag: publicationLag) {
        case let .valid(reconciledSession, advancement, nextLag):
            tracked = TrackedSession(session: reconciledSession, lag: nextLag)
            return .valid(
                liveContext: liveContext,
                session: reconciledSession,
                advancement: advancement
            )

        case let .invalid(reason):
            return .invalid(reason)
        }
    }

    /// Validates whether the current stored session can be accepted from the latest live AX state.
    /// The returned value gives the coordinator the exact chunk to insert and the context it should
    /// use for diagnostics and overlay updates.
    ///
    /// `granularity` selects between word-by-word and phrase-by-phrase acceptance. Whole-
    /// suggestion acceptance is the dedicated full-accept key's responsibility and is routed
    /// through `prepareFullAcceptance`, so the granularity enum has no case for it here.
    ///
    /// `heldPresentationText` is the overlay controller's not-yet-painted presentation, if any
    /// (see `SuggestionSessionReconciler.overlayAllowsAcceptance`). Defaulted so callers that have
    /// no deferred presenter keep the strict "visible text must equal the tail" rule.
    func prepareAcceptance(
        from snapshot: FocusedInputSnapshot,
        overlayState: OverlayState,
        heldPresentationText: String? = nil,
        granularity: AcceptanceGranularity
    ) -> SuggestionAcceptancePreparation {
        prepare(
            from: snapshot,
            overlayState: overlayState,
            heldPresentationText: heldPresentationText,
            emptyChunkReason: "Key passed through because no remaining suggestion chunk was available."
        ) { session in
            switch granularity {
            case .word:
                return SuggestionUnits.next(in: session.remainingText)
            case .phrase:
                return SuggestionUnits.nextPhrase(in: session.remainingText)
            }
        }
    }

    func prepareFullAcceptance(
        from snapshot: FocusedInputSnapshot,
        overlayState: OverlayState,
        heldPresentationText: String? = nil
    ) -> SuggestionAcceptancePreparation {
        prepare(
            from: snapshot,
            overlayState: overlayState,
            heldPresentationText: heldPresentationText,
            emptyChunkReason: "Key passed through because no remaining suggestion text was available.",
            chunk: \.remainingText
        )
    }

    /// Validates the session once, then lets the caller choose how much of its visible tail this
    /// key takes. Both acceptance keys share the validation so neither can commit text the other
    /// would have refused.
    private func prepare(
        from snapshot: FocusedInputSnapshot,
        overlayState: OverlayState,
        heldPresentationText: String?,
        emptyChunkReason: String,
        chunk: (ActiveSuggestionSession) -> String
    ) -> SuggestionAcceptancePreparation {
        switch validateSessionForAcceptance(
            from: snapshot, overlayState: overlayState, heldPresentationText: heldPresentationText
        ) {
        case let .rejected(reason):
            return .invalid(reason)
        case let .accepted(liveContext, session):
            let acceptedChunk = chunk(session)
            guard !acceptedChunk.isEmpty else {
                return .invalid(emptyChunkReason)
            }
            return .ready(liveContext: liveContext, session: session, acceptedChunk: acceptedChunk)
        }
    }

    /// Outcome of the validation shared by word-by-word and full acceptance.
    private enum SessionValidation {
        case accepted(liveContext: FocusedInputContext, session: ActiveSuggestionSession)
        case rejected(String)
    }

    private func validateSessionForAcceptance(
        from snapshot: FocusedInputSnapshot,
        overlayState: OverlayState,
        heldPresentationText: String?
    ) -> SessionValidation {
        guard let activeSession else {
            return .rejected("Key passed through because no valid suggestion was ready.")
        }

        guard snapshot.selection.length == 0 else {
            return .rejected("Key passed through because text is currently selected.")
        }

        guard SuggestionSessionReconciler.overlayAllowsAcceptance(
            of: activeSession.remainingText,
            overlayState: overlayState,
            heldPresentationText: heldPresentationText
        ) else {
            return .rejected(
                "Key passed through because no visible ghost text matched the ready suggestion."
            )
        }

        let liveContext = contextBuffer.materialize(from: snapshot)
        let sessionForAcceptance: ActiveSuggestionSession

        if overlayState.isVisible {
            switch SuggestionSessionReconciler.reconcile(session: activeSession, with: liveContext, lag: publicationLag) {
            case .invalid(let reason):
                return .rejected(reason)

            case let .valid(reconciledSession, _, nextLag):
                tracked = TrackedSession(session: reconciledSession, lag: nextLag)
                sessionForAcceptance = reconciledSession
            }
        } else {
            guard liveContext.sessionIdentity.continues(activeSession.baseContext.sessionIdentity) else {
                return .rejected("Key passed through because the focused field changed.")
            }

            sessionForAcceptance = activeSession
        }

        guard !sessionForAcceptance.isExhausted else {
            return .rejected(
                "Key passed through because no remaining suggestion text was available."
            )
        }

        // AX may reveal a just-typed word before its key event has advanced the ghost. Reconciliation
        // can then cross a presentation boundary and expose a new buffered word. That text was not
        // in the ghost the user accepted, so this key must not silently commit it. A normal advance
        // within the same visible offer remains acceptable because its tail is still that offer's
        // exact suffix.
        let reconciledAdvance = sessionForAcceptance.consumedCharacterCount - activeSession.consumedCharacterCount
        let previouslyOfferedTail = String(activeSession.remainingText.dropFirst(max(reconciledAdvance, 0)))
        guard sessionForAcceptance.remainingText == previouslyOfferedTail else {
            return .rejected(
                "Key passed through because the next buffered word has not been shown yet."
            )
        }

        return .accepted(liveContext: liveContext, session: sessionForAcceptance)
    }

    /// Advances the active session after a successful insertion and opens the publication window
    /// for it.
    /// `keepingExhausted` keeps a session the accept used up, for a suggestion whose rest is still
    /// being decoded (`SuggestionCoordinator.waitForExtension`).
    func commitAcceptedChunk(
        _ acceptedChunk: String,
        session: ActiveSuggestionSession,
        keepingExhausted: Bool = false
    ) -> SuggestionAcceptedChunkProgress {
        // Taking a word with Tab shows the rest of the suggestion, however fast the user was typing.
        holdsFollowingWords = false
        let advancedSession = session.advancing(by: acceptedChunk.count).showingNextWordOnly(false)

        if advancedSession.isExhausted, !keepingExhausted {
            tracked = nil
            return .exhausted
        }

        // The new synthetic insert now owns publication of the entire consumed prefix, including
        // any matching characters typed immediately before this accept.
        tracked = TrackedSession(
            session: advancedSession,
            lag: .awaitingSyntheticInsert(consumedCount: advancedSession.consumedCharacterCount)
        )
        return .advanced(session: advancedSession)
    }

    /// Advances the stored session when the user typed the next expected characters directly.
    ///
    /// The advance comes from the key event, which lands before the host publishes the character
    /// through Accessibility. The next focus poll can therefore still show the field WITHOUT the
    /// character the session already counts as consumed, and the reconciler would read that as
    /// the user undoing part of the suggestion (measured in the Claude composer, 2026-09-10: the
    /// ghost vanished right after "the" was typed through and came back on the next keystroke).
    /// The publication lag covers this the way it covers a Tab insert: the reconciler tolerates a
    /// shorter live text until it catches up, then settles.
    func advanceIfTypedCharactersMatch(
        _ typedCharacters: String,
        expectedSession: ActiveSuggestionSession
    ) -> ActiveSuggestionSession? {
        guard let activeSession,
              activeSession == expectedSession,
              let advancedSession = SuggestionSessionReconciler.advanceIfTypedCharactersMatch(
                  typedCharacters,
                  session: activeSession
              )
        else {
            return nil
        }

        tracked = TrackedSession(
            session: advancedSession,
            lag: publicationLag.afterTypedAdvance(from: activeSession, to: advancedSession)
        )
        return advancedSession
    }
}

/// Wraps reconciliation results with the live buffered context the coordinator needs for UI updates.
enum SuggestionStoredSessionReconciliation {
    case valid(
        liveContext: FocusedInputContext,
        session: ActiveSuggestionSession,
        advancement: SuggestionSessionAdvancement?
    )
    case invalid(String)
}

/// Encodes whether the current stored session can be accepted from the latest AX snapshot.
enum SuggestionAcceptancePreparation {
    case ready(
        liveContext: FocusedInputContext,
        session: ActiveSuggestionSession,
        acceptedChunk: String
    )
    case invalid(String)
}

/// Describes how the stored session changed after the accepted text was successfully inserted.
enum SuggestionAcceptedChunkProgress {
    case advanced(session: ActiveSuggestionSession)
    case exhausted
}
