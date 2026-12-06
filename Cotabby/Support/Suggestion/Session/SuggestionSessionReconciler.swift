import Foundation

/// File overview:
/// Owns the pure interaction rules for an active suggestion session: how live editor state is
/// reconciled against a buffered suggestion tail, and how an accepted unit is typed into the field.
/// What a unit is belongs to `SuggestionUnits`.
///
/// Architectural role:
/// `SuggestionInteractionState` owns the mutable session state. This file owns the deterministic rules for
/// transforming that state when new editor input arrives.

/// How far the live field moved through the suggestion since the last reconciliation. Whether
/// that exhausted it is read from the reconciled session, and the wording for logs is the
/// coordinator's.
struct SuggestionSessionAdvancement: Equatable, Sendable {
    let advancedBy: Int
}

enum SuggestionSessionReconciliation: Equatable, Sendable {
    /// `nextLag` carries the updated publication lag back to its owner. The reconciler derives
    /// it; `SuggestionInteractionState` stores it.
    case valid(
        session: ActiveSuggestionSession,
        advancement: SuggestionSessionAdvancement?,
        nextLag: HostPublicationLag
    )
    case invalid(String)
}

/// Pure interaction policy for partial acceptance and live editor reconciliation.
enum SuggestionSessionReconciler {
    /// Advances the buffered session only when the user's direct typed characters exactly match
    /// the next expected suggestion tail.
    static func advanceIfTypedCharactersMatch(
        _ typedCharacters: String,
        session: ActiveSuggestionSession
    ) -> ActiveSuggestionSession? {
        // A correction replaces an existing word; matching its first letters is not acceptance
        // of an append-only tail. Only continuations can advance optimistically from key events.
        guard !session.kind.isCorrection, typedCharacters.isDirectTextMutation else {
            return nil
        }

        // User-authored input is allowed to cross the visible offer's boundary. Unlike Tab, typing
        // those characters does not accept anything unseen; it confirms more of the prediction and
        // should keep the following words ready instead of throwing away the session.
        guard session.predictedRemainingText.hasPrefix(typedCharacters) else {
            return nil
        }

        return session.advancing(by: typedCharacters.count)
    }

    /// Reconciles the active suggestion session with live AX editor state, tolerating the text
    /// the host is still known to owe (`lag`) and reporting what it owes afterwards.
    static func reconcile(
        session: ActiveSuggestionSession,
        with liveContext: FocusedInputContext,
        lag: HostPublicationLag
    ) -> SuggestionSessionReconciliation {
        switch reconcileText(session: session, with: liveContext, lag: lag) {
        case let .valid(reconciledSession, advancement, nextLag):
            return .valid(
                session: reconciledSession,
                advancement: advancement,
                nextLag: nextLag.retiringPublishedTypedInput(in: liveContext, session: reconciledSession)
            )
        case let .invalid(reason):
            return .invalid(reason)
        }
    }

    private static func reconcileText(
        session: ActiveSuggestionSession,
        with liveContext: FocusedInputContext,
        lag: HostPublicationLag
    ) -> SuggestionSessionReconciliation {
        // The synthetic-insert window only covers the insert it was armed for: once the session
        // has moved past that consumed count, a stale snapshot is no longer explained by it.
        let isAwaitingInsertedTextSync = lag == .awaitingSyntheticInsert(consumedCount: session.consumedCharacterCount)

        // Text may be identical in two conversations. Validate the writing session before even
        // the post-insertion AX-lag tolerance, which must never authorize a different target.
        // `continues`, not `==`: a surface fact the live poll failed to read is not a new target
        // (see `FocusedInputSessionIdentity.continues`).
        guard liveContext.sessionIdentity.continues(session.baseContext.sessionIdentity) else {
            return .invalid("Overlay hidden because the focused field changed.")
        }

        guard liveContext.selection.length == 0 else {
            return .invalid("Overlay hidden because text is selected.")
        }

        let text = ComparedText(session: session, liveContext: liveContext)

        if let trailingTextReconciliation = reconcileTrailingText(
            text: text,
            session: session,
            lag: lag,
            isAwaitingInsertedTextSync: isAwaitingInsertedTextSync
        ) {
            return trailingTextReconciliation
        }

        if let prefixReconciliation = reconcilePrefixAnchor(
            text: text,
            session: session,
            lag: lag,
            isAwaitingInsertedTextSync: isAwaitingInsertedTextSync
        ) {
            return prefixReconciliation
        }

        var nextLag = lag
        let consumedSuffix = String(
            Self.spaceNormalized(text.livePreceding).dropFirst(text.basePreceding.count)
        )
        if let consumedTextReconciliation = reconcileConsumedSuggestionText(
            session: session,
            consumedSuffix: consumedSuffix,
            lag: lag,
            isAwaitingInsertedTextSync: isAwaitingInsertedTextSync
        ) {
            return consumedTextReconciliation
        }

        // AX caught up with the synthetic insert.
        if case .awaitingSyntheticInsert = lag, consumedSuffix.count >= session.consumedCharacterCount {
            nextLag = .settled
        }

        guard consumedSuffix.count >= session.consumedCharacterCount else {
            // The tap observes a matching character before the host handles it. A stale AX prefix
            // is therefore expected until that character publishes. Unlike synthetic insertion,
            // ordinary typing never excuses a changed prefix, suffix, selection, or focus event:
            // all those guards have already passed before this narrowly scoped tolerance applies.
            if case let .awaitingTypedInput(unpublished) = lag,
               unpublished.upperBound == session.consumedCharacterCount,
               unpublished.contains(consumedSuffix.count),
               liveContext.focusChangeSequence == session.baseContext.focusChangeSequence {
                return tolerateTransientPostInsertionLag(session: session, lag: lag)
            }
            // Same AX lag protection: if we just Tab-inserted, the preceding text hasn't updated yet.
            if isAwaitingInsertedTextSync {
                return tolerateTransientPostInsertionLag(session: session, lag: lag)
            }

            return .invalid("Overlay hidden because the active suggestion was partially undone.")
        }

        let reconciledSession = session.withConsumedCharacters(consumedSuffix.count)
        guard consumedSuffix.count != session.consumedCharacterCount else {
            return .valid(
                session: reconciledSession,
                advancement: nil,
                nextLag: nextLag
            )
        }

        return .valid(
            session: reconciledSession,
            advancement: SuggestionSessionAdvancement(
                advancedBy: consumedSuffix.count - session.consumedCharacterCount
            ),
            nextLag: nextLag
        )
    }

    /// The text the session is compared on: the field's text before and after the caret, at the
    /// suggestion's start and now. A terminal screen (`TerminalAppDetector.isTerminalScreenField`)
    /// is one field holding the whole screen, so it is compared on the caret's own line only: the
    /// rest of the screen redraws by itself (a status line's counters, a spinner, agent output),
    /// and comparing it dropped the suggestion on every redraw, a few hundred milliseconds after
    /// it appeared.
    struct ComparedText: Equatable {
        let basePreceding: String
        let livePreceding: String
        let baseTrailing: String
        let liveTrailing: String

        init(session: ActiveSuggestionSession, liveContext: FocusedInputContext) {
            let base = session.baseContext
            guard TerminalAppDetector.isTerminalScreenField(bundleIdentifier: liveContext.bundleIdentifier) else {
                basePreceding = base.precedingText
                livePreceding = liveContext.precedingText
                baseTrailing = base.trailingText
                liveTrailing = liveContext.trailingText
                return
            }
            basePreceding = Self.lineBeforeCaret(base.precedingText)
            livePreceding = Self.lineBeforeCaret(liveContext.precedingText)
            baseTrailing = Self.lineAfterCaret(base.trailingText)
            liveTrailing = Self.lineAfterCaret(liveContext.trailingText)
        }

        /// The caret line's text before the caret: everything after the last line break.
        static func lineBeforeCaret(_ precedingText: String) -> String {
            guard let lineBreak = precedingText.lastIndex(of: "\n") else { return precedingText }
            return String(precedingText[precedingText.index(after: lineBreak)...])
        }

        /// The caret line's text after the caret, up to the next line break, without the blank
        /// cells that pad it. A terminal row is a fixed width of cells, so the blanks after the
        /// caret shrink by one with every inserted character (measured: 183 -> 176 after a
        /// 7-character Tab accept on a 230-column prompt line) without any text after the caret
        /// changing. The blanks are trailing, or a gap before right-aligned text (a shell's right
        /// prompt), so trailing blanks go and any run of them reads as one space. A single space
        /// between words stays: `foo bar` becoming `foobar` is an edit after the caret.
        static func lineAfterCaret(_ trailingText: String) -> String {
            let line = trailingText.firstIndex(of: "\n").map { trailingText[..<$0] } ?? trailingText[...]
            var compared = ""
            var pendingBlank = false
            for character in line {
                if character.isWhitespace {
                    pendingBlank = true
                    continue
                }
                if pendingBlank { compared.append(" ") }
                pendingBlank = false
                compared.append(character)
            }
            return compared
        }
    }

    /// Keeps the session and the lag exactly as they were: the snapshot is older than the text
    /// the session already counts, so it proves nothing about either.
    /// True when the live text around the caret is the anchor's text with the consumed part of the
    /// suggestion in it, and only some of that consumed text sits after the caret.
    static func isCaretBehindConsumedText(_ text: ComparedText, session: ActiveSuggestionSession) -> Bool {
        let consumed = String(session.fullText.prefix(session.consumedCharacterCount))
        let behind = text.liveTrailing.count - text.baseTrailing.count
        guard behind > 0, behind <= consumed.count else { return false }
        return spaceNormalized(text.livePreceding + text.liveTrailing)
            == spaceNormalized(text.basePreceding + consumed + text.baseTrailing)
    }

    private static func tolerateTransientPostInsertionLag(
        session: ActiveSuggestionSession,
        lag: HostPublicationLag
    ) -> SuggestionSessionReconciliation {
        .valid(session: session, advancement: nil, nextLag: lag)
    }

    /// Text with every non-breaking space read as a plain space. Chromium's contenteditable stores
    /// a space typed at the end of a line as U+00A0 and turns it back into U+0020 once the next
    /// character arrives (measured live in Chrome: typing the space the ghost suggested read as
    /// "typed text diverged", and the next letter as "text no longer matches the anchor"). Both
    /// forms are the same keystroke to the user, so every comparison here treats them alike;
    /// the two are one UTF-16 unit each, so offsets are unchanged.
    static func spaceNormalized(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    private static func reconcileTrailingText(
        text: ComparedText,
        session: ActiveSuggestionSession,
        lag: HostPublicationLag,
        isAwaitingInsertedTextSync: Bool
    ) -> SuggestionSessionReconciliation? {
        guard spaceNormalized(text.liveTrailing) != spaceNormalized(text.baseTrailing) else {
            return nil
        }

        // Chromium editors can briefly publish a selection/caret update before their surrounding
        // text snapshot catches up. Right after Tab insertion that makes the trailing-text slice
        // look changed even though the active suggestion tail is still valid.
        if isAwaitingInsertedTextSync,
           spaceNormalized(text.livePreceding).hasPrefix(spaceNormalized(text.basePreceding)) {
            return tolerateTransientPostInsertionLag(session: session, lag: lag)
        }

        // Chromium can publish typed text before it moves its caret past it: in Takode's composer
        // (Dec 4), two keys typed 1 ms apart through the suggestion left the caret a letter back,
        // which read as changed text after the caret, dropped the suggestion, and left the field
        // empty because the user then paused. Text that is exactly the anchor plus what was typed
        // of the suggestion, split before its last letters, is that lag; the caret catches up.
        if isCaretBehindConsumedText(text, session: session) {
            return tolerateTransientPostInsertionLag(session: session, lag: lag)
        }

        let before = (text.baseTrailing as NSString).length
        let after = (text.liveTrailing as NSString).length
        return .invalid("Overlay hidden because text after the caret changed (\(before) -> \(after) chars).")
    }

    private static func reconcilePrefixAnchor(
        text: ComparedText,
        session: ActiveSuggestionSession,
        lag: HostPublicationLag,
        isAwaitingInsertedTextSync: Bool
    ) -> SuggestionSessionReconciliation? {
        guard !spaceNormalized(text.livePreceding).hasPrefix(spaceNormalized(text.basePreceding)) else {
            return nil
        }

        // The inverse Chromium race can also happen: the trailing text is already stable, but the
        // prefix before the caret still reflects the pre-insertion snapshot. In that case we wait
        // for AX to settle instead of eagerly killing the session.
        if isAwaitingInsertedTextSync {
            return tolerateTransientPostInsertionLag(session: session, lag: lag)
        }

        return .invalid("Overlay hidden because text before the caret no longer matches the suggestion anchor.")
    }

    private static func reconcileConsumedSuggestionText(
        session: ActiveSuggestionSession,
        consumedSuffix: String,
        lag: HostPublicationLag,
        isAwaitingInsertedTextSync: Bool
    ) -> SuggestionSessionReconciliation? {
        guard !spaceNormalized(session.fullText).hasPrefix(consumedSuffix) else {
            return nil
        }

        // If we just inserted via Tab, AX may still show stale text. Trust the sentinel for one
        // reconciliation cycle instead of invalidating the whole session.
        if isAwaitingInsertedTextSync {
            return tolerateTransientPostInsertionLag(session: session, lag: lag)
        }

        return .invalid("Overlay hidden because typed text diverged from the active suggestion.")
    }

    /// Returns the text to actually type for an acceptance chunk, reconciling the chunk's leading
    /// whitespace against the live text before the caret.
    ///
    /// One rule runs here: if the live preceding text already ends in horizontal whitespace, drop the
    /// chunk's leading whitespace run so we never stack a second space onto a boundary the field
    /// already provides. This is the accept-time counterpart to the generation-time space handling in
    /// `SuggestionTextNormalizer`, re-checked against live text because the request-time prefix
    /// snapshot can be stale by the time the user accepts — most often because they typed the
    /// separating space themselves after the ghost appeared, or because AX reported the prefix before
    /// that space landed.
    ///
    /// We deliberately do NOT synthesize a word boundary. The base-model prompt preserves the exact
    /// caret prefix, so generation continues from the boundary the user actually typed. When that
    /// prefix has no trailing whitespace, a leading model space means "new word", while its absence
    /// means "continue the current word". Honoring that makes "after" + "noon" land as
    /// "afternoon" instead of "after noon", while a genuine new word arrives with the model's own
    /// leading space already attached to the first acceptance chunk (`SuggestionUnits.next(in:)` keeps it).
    /// The cost of trusting the model is that when it omits a space it should have emitted, the words
    /// glue ("Hello" + "World" -> "HelloWorld") — but that glue is exactly what the ghost text showed,
    /// so accept stays WYSIWYG rather than inserting a separator the user never saw. A previous
    /// version synthesized that separator here and produced the inverse, more confusing bug: ghost
    /// text "afternoon" that committed as "after noon".
    ///
    /// Session accounting: the session advances by the full (untrimmed) acceptedChunk; the only
    /// whitespace we skip typing is the field's own, so the consumed-suffix reconciliation lines up.
    static func insertionChunk(forAcceptedChunk chunk: String, precedingText: String) -> String {
        guard let lastScalar = precedingText.unicodeScalars.last,
              CharacterSet.whitespaces.contains(lastScalar) else {
            // Field does not end in whitespace: type the chunk verbatim and let the model's own
            // leading space (or its absence) decide the boundary.
            return chunk
        }

        // The drop predicate mirrors the guard's horizontal-whitespace definition so a chunk that
        // legitimately starts with a newline (e.g. a full-accept spanning a line break) is not
        // silently dropped when the field happens to end in a space or tab.
        return String(chunk.drop(while: { $0.unicodeScalars.allSatisfy(CharacterSet.whitespaces.contains) }))
    }

    /// Appends a single trailing space to the text inserted by an accept that *exhausts* the
    /// suggestion, so the user can keep typing the next word without reaching for the space bar.
    ///
    /// The caller gates this on exhaustion: only the final chunk of a suggestion is eligible. A
    /// mid-suggestion word accept is already followed by the next chunk's own leading space, so a
    /// space here would double it. The space is also suppressed unless the inserted text ends on a
    /// finished word — a letter or digit that is not a space-less-script (CJK, Thai, ...) glyph.
    /// Trailing punctuation (`done.`, `(yes)`, `really?!`) and existing whitespace already mark a
    /// boundary, and space-less scripts never separate words with spaces, so for all of those the
    /// chunk is returned untouched. This is the opt-in counterpart to the WYSIWYG default that
    /// `insertionChunk` documents: the space is a deliberate convenience the user enabled, not a
    /// separator silently synthesized behind a suggestion they never saw.
    static func insertionChunkAppendingTrailingSpace(_ chunk: String) -> String {
        guard let last = chunk.last,
              last.isAcceptanceWordCharacter,
              !SuggestionUnits.isSpaceless(last) else {
            return chunk
        }
        return chunk + " "
    }

    /// Extends a word-ending accepted chunk to also take the suggestion's *own* following horizontal
    /// whitespace, so when "add space after accepting" is on the trailing space lands with this
    /// accept rather than arriving only on the next one. This is what makes the setting fire on every
    /// word of a multi-word suggestion, not just the final chunk that exhausts it.
    ///
    /// Only whitespace the model already placed after the word is consumed — never a synthesized
    /// character — so the session stays in lockstep with the live field: the extended chunk is still
    /// an exact prefix of the buffered suggestion, and the next chunk simply loses the leading space
    /// this one absorbed, so no double space is produced. The chunk is returned unchanged when it
    /// does not end on a finished word, ends on a space-less script, or the suggestion's next
    /// character is not horizontal whitespace (punctuation stays attached to the model's own layout;
    /// a newline must not be swallowed as a space; and the end-of-suggestion case is handled at
    /// exhaustion by `insertionChunkAppendingTrailingSpace` instead).
    ///
    /// `remainingText` is the session's full remaining tail, which begins with `chunk`; the
    /// whitespace examined is what follows it.
    static func acceptanceChunkConsumingTrailingSpace(_ chunk: String, remainingText: String) -> String {
        guard let last = chunk.last,
              last.isAcceptanceWordCharacter,
              !SuggestionUnits.isSpaceless(last) else {
            return chunk
        }
        let remainder = remainingText.dropFirst(chunk.count)
        let trailingSpace = remainder.prefix(while: { $0 == " " || $0 == "\t" })
        return trailingSpace.isEmpty ? chunk : chunk + trailingSpace
    }

    /// Counts word-like tokens so punctuation-only accepts do not inflate productivity metrics.
    static func acceptedWordCount(in text: String) -> Int {
        text
            .split(whereSeparator: { $0.isWhitespace })
            .filter { token in
                token.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) })
            }
            .count
    }

    /// True when a freshly generated suggestion only reproduces the chunk the user just fully
    /// accepted while the live field still shows the exact pre-acceptance text. That pairing is the
    /// signature of the Chromium AX-publish race: the synthetic insert has not surfaced in AX yet, so
    /// the model regenerated against stale text and proposed the same tail again. Dropping it breaks
    /// the final-word accept/regenerate/accept loop. Any change to the preceding text (the insert
    /// landed, or the user typed) flips this to false so a legitimately repeated continuation still
    /// shows.
    static func isStaleAcceptanceEcho(
        resultText: String,
        acceptedChunk: String,
        currentPrecedingText: String,
        acceptedPrecedingText: String
    ) -> Bool {
        let trimmedChunk = acceptedChunk.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedChunk.isEmpty else {
            return false
        }
        guard resultText.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedChunk else {
            return false
        }
        return currentPrecedingText == acceptedPrecedingText
    }

    static func overlayHideReason(for event: CapturedInputEvent) -> String {
        switch event.kind {
        case .textMutation, .shortcutMutation:
            return "Overlay hidden because typing invalidated the current suggestion."
        case .navigation:
            return "Overlay hidden because caret navigation invalidated the current suggestion."
        case .dismissal:
            return "Overlay hidden because a dismissal key was pressed."
        case .acceptance, .fullAcceptance, .returnKey, .other:
            return "Overlay hidden."
        }
    }

    /// The overlay may be hidden briefly while waiting for the host app to publish an updated
    /// caret position, so hidden does not automatically mean "reject Tab."
    ///
    /// `heldPresentationText` is the text the overlay controller was last asked to show but is
    /// still holding off screen (a pixel caret read in flight, or a caret that lags the host's
    /// published text; see `SuggestionOverlayControlling.heldPresentationText`). While a present is
    /// held, `overlayState` still describes the *previous* presentation, so after a Tab accept it
    /// names the tail as it was before that accept. A rapid follow-up Tab then compared the new
    /// tail with the old one, failed, and passed through: the session was torn down and the host
    /// received a real Tab, moving focus to the page's next control. The held text is the offer
    /// Cotabby itself is committed to painting for this exact session, so it authorizes acceptance
    /// just as a painted ghost does. Any other mismatch still rejects: a visible ghost that is
    /// neither the tail nor its pending replacement is stale UI, not something the user was offered.
    static func overlayAllowsAcceptance(
        of text: String,
        overlayState: OverlayState,
        heldPresentationText: String? = nil
    ) -> Bool {
        guard case let .visible(visibleText, _, _) = overlayState else {
            return true
        }

        return visibleText == text || heldPresentationText == text
    }
}

private extension String {
    /// Direct text input is the only mutation we can safely reconcile optimistically from the
    /// key event alone. Control characters such as backspace or return require regeneration.
    var isDirectTextMutation: Bool {
        guard !isEmpty else {
            return false
        }

        return unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }
}
