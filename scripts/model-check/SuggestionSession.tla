------------------------------ MODULE SuggestionSession ------------------------------
(***************************************************************************)
(* A model of Cotabby's inline-suggestion state machine, for TLC.          *)
(*                                                                         *)
(* One focused field with no text after the caret; the user types, deletes *)
(* and presses Tab; the host publishes its text to Accessibility later     *)
(* than the user sees it; the coordinator's asynchronous work (debounce,   *)
(* decode partials with streaming off, the final result, refills,          *)
(* speculation, Predict Ahead's typing candidate, the publish poll, the    *)
(* post-insert refresh, the anchor cache) runs one main-actor callback per *)
(* action. Operators are named after the Swift functions they model.       *)
(*                                                                         *)
(* Text is a sequence of one-character strings over a tiny alphabet:       *)
(*   "a", "b"  letters of a space-delimited script                         *)
(*   " "       a space                                                     *)
(*   "."       ASCII punctuation                                           *)
(*   "H"       a Han character that starts a word (segmentation stand-in)  *)
(*   "h"       a Han character that continues the word before it           *)
(*   ","       CJK clause comma (waits with the next word)               *)
(*                                                                         *)
(* README.md lists what is left out, the properties, and which Fix         *)
(* switches the shipped code already has.                                  *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    Vocab,        \* set of model tokens, each a sequence of characters
    TypeChars,    \* characters the user may type
    TokenLimit,   \* SuggestionLength.tokenLimit
    Lookahead,    \* SuggestionLength.lookaheadTokens (3 in the app)
    InitField,    \* the field's text when the model starts
    MaxAbs,       \* state constraint: longest field / suggestion text explored
    MaxTabs,      \* state constraint: Tab presses explored
    MaxTyped,     \* state constraint: keys typed or deleted explored
    \* What the run includes
    SlideNondet,  \* OverlayController.advanceInline may fail and fall back
    SeamNondet,   \* the seam guard's spelling verdicts are free choices
    SlowHost,     \* the host may publish after the poll's ceiling
    Speculation,  \* typed characters and final accepts start speculative generations
    AnchorCache,  \* recent suggestions are re-shown from SuggestionAnchorCache
    Backspaces,   \* the user may delete the last character
    PredictAhead, \* Predict Ahead While Typing keeps a request alive over matching keys
    \* Which design: the text-unit module (no first-word gate, no buffer trim), the one install
    \* rule that carries the shown floor at any caret, and the session-owned tail (every stream
    \* is its session's tail; a Tab into a stream keeps it and drops a typing candidate)
    UnitModule, InstallRule, SessionTail,
    \* One fix per counterexample found; README.md says which the code has (off = the bug)
    FixPollBaseline,   \* a poll waits until every typed key is published
    FixRefillOnShow,   \* a shown or restored open result refills when it shows nothing
    FixSessionCaret,   \* a reconciled ghost is drawn after the session's own text, not at a
                       \* snapshot caret that lacks unpublished text
    FixInsertSpace,    \* Tab decides the unit's leading space from the session's own text
    FixTypedLag,       \* typing that uses up a kept session still records unpublished text
    FixCompleteAwait,  \* a session that ends while the host owes text waits for the publish
    FixStreamFloor,    \* a stream's final result keeps the shown floor
    FixPartialTyped,   \* a partial of a stream typed into grows that session in place
    FixStreamClose,    \* a stream's final result that adds nothing still closes the session
    FixSpecBase,       \* speculation only from a snapshot that holds every earlier key
    FixRestoreBlank,   \* a cached remainder of only spaces is not restored
    FixTypedPoll,      \* typing or Tab into a kept stream retires an earlier key's poll
    FixPaidPoll,       \* a speculative result that paid off retires the publish poll
    FixRestoreKeep,    \* a session on screen that matches the caret is kept before the cache
    FixTabKeepsStream, \* (old design) a Tab into a candidate's stream keeps the stream
    FixDeliverAfterTab, \* a final answer held for the publish, whose candidate a Tab dropped,
                       \* extends the session instead of restarting
    FixRebasedExtend,  \* a stream's final result extends its session by absolute text
    Ime,               \* an input method is on: letters compose, Enter commits them as typed,
                       \* Space picks a Chinese candidate
    HostReportsMarked, \* the host reports the composition as marked text (AXTextInputMarkedRange)
    FixEnterCommit,    \* Return that ends a composition is a text commit, not a dismissal
    EnterFixNeedsHold, \* ... but only while a marked-text hold is on (the shipped fix)
    FixImeSpace,       \* Space that picks a candidate is not a typed space for the ghost
    FixReleaseAwait,   \* the end of a marked-text hold waits for keys still in transit
    FixHoldBlocksPresent, \* no path shows a ghost during a marked-text hold (refills included)
    ContentPlacement,  \* one rule decides where a result fits, by its text and the keys still in
                       \* transit (SuggestionPlacement, TextInTransit); replaces the speculative bet
    PlainReturns,      \* the user may press Return outside a composition: it sends the text or
                       \* does nothing, and does not dismiss the suggestion
    CaretPlacing,      \* the user may click at the caret without typing (CaretTypingGate): no
                       \* request starts until the next key
    NextWordOnly,      \* "Only show the next word while typing fast" (on by default): after a
                       \* typed key every suggestion shows at most its next unit until a pause or a Tab
    FixHeldFloor       \* ... the one on screen included: the hold cuts after the shown floor and
                       \* redraws the ghost (off: a ghost shown whole kept every word while held)

VARIABLES
    field,   \* the field's text before the caret as the user sees it
    ax,      \* the text the host has published to Accessibility
    pend,    \* the field's later versions the host has not published yet, oldest first
    ime,     \* the input method: [comp: uncommitted letters at the end of field, axm: the
             \* published snapshot shows marked text, pendm: the same for each pend version]
    c,       \* the coordinator's state (record, see Init)
    hist     \* observation history for properties: counts and the last violation

vars == <<field, ax, pend, ime, c, hist>>

Budget == TokenLimit + Lookahead                       \* SuggestionLength.decodeTokens
RefillMax == IF TokenLimit > Lookahead THEN TokenLimit ELSE Lookahead

-----------------------------------------------------------------------------
(* Characters and sequences *)

IsSpace(ch) == ch = " "
IsLatin(ch) == ch \in {"a", "b"}
IsHan(ch) == ch \in {"H", "h"}
IsLetter(ch) == IsLatin(ch) \/ IsHan(ch)            \* Character.isLetter
IsCJKPunct(ch) == ch = ","                           \* bindsToPrecedingSpacelessWord
IsClosing(ch) == FALSE                               \* no closing brackets in the alphabet

Pre(s, n) == IF n <= 0 THEN <<>> ELSE SubSeq(s, 1, IF n > Len(s) THEN Len(s) ELSE n)
Drop(s, n) == IF n >= Len(s) THEN <<>> ELSE SubSeq(s, n + 1, Len(s))
IsPrefix(p, s) == Len(p) <= Len(s) /\ SubSeq(s, 1, Len(p)) = p
AllSpace(s) == \A i \in 1..Len(s) : IsSpace(s[i])
Min(a, b) == IF a < b THEN a ELSE b
Max(a, b) == IF a > b THEN a ELSE b
Clamp(x, hi) == IF x < 0 THEN 0 ELSE IF x > hi THEN hi ELSE x

RECURSIVE Concat(_)
Concat(ts) == IF ts = <<>> THEN <<>> ELSE Head(ts) \o Concat(Tail(ts))

RECURSIVE SkipSpaces(_, _)
SkipSpaces(s, i) == IF i <= Len(s) /\ IsSpace(s[i]) THEN SkipSpaces(s, i + 1) ELSE i

RECURSIVE RunEnd(_, _)        \* exclusive end of the non-space run at i
RunEnd(s, i) == IF i <= Len(s) /\ ~IsSpace(s[i]) THEN RunEnd(s, i + 1) ELSE i

\* ICU word segmentation stand-in: two characters belong to one word.
SameWord(p, q) == (IsLatin(p) /\ IsLatin(q)) \/ (IsHan(p) /\ q = "h")

RECURSIVE WordEnd(_, _, _)    \* exclusive end of the word that starts at i, within lim
WordEnd(s, i, lim) == IF i + 1 < lim /\ SameWord(s[i], s[i + 1]) THEN WordEnd(s, i + 1, lim) ELSE i + 1

RECURSIVE CJKPunctEnd(_, _, _)
CJKPunctEnd(s, i, lim) == IF i < lim /\ IsCJKPunct(s[i]) THEN CJKPunctEnd(s, i + 1, lim) ELSE i

\* endOfTrailingPunctuation: the punctuation that ends a space-less word (no opening brackets in
\* the alphabet).
RECURSIVE TrailEnd(_, _, _)
TrailEnd(s, i, lim) == IF i < lim /\ ~IsLetter(s[i]) /\ ~IsCJKPunct(s[i]) THEN TrailEnd(s, i + 1, lim) ELSE i

\* A Latin term ends at the next Han character or deferred clause comma.
RECURSIVE LatinEnd(_, _, _)
LatinEnd(s, i, lim) == IF i < lim /\ ~IsHan(s[i]) /\ ~IsCJKPunct(s[i]) THEN LatinEnd(s, i + 1, lim) ELSE i

BodyEnd(s, ts, te) ==
    LET b == CJKPunctEnd(s, ts, te)
    IN IF b = te THEN te
       ELSE IF IsHan(s[b]) THEN TrailEnd(s, WordEnd(s, b, te), te) ELSE LatinEnd(s, b, te)

HasWordChar(s, from, to) == \E k \in from..(to - 1) : IsLetter(s[k])
-----------------------------------------------------------------------------
(* SuggestionUnits.next: the length of one Tab unit, a word with the punctuation and spaces *)
(* that end it (Dec 9; before, punctuation and spaces led the next unit).                  *)

\* wordBoundToLeadingPunctuation: a punctuation-only token binds to the next word.
BoundWord(s, ts, te) ==
    IF HasWordChar(s, ts, te) \/ IsHan(s[ts]) \/ IsCJKPunct(s[ts]) THEN 0
    ELSE LET n == SkipSpaces(s, te)
             we == RunEnd(s, n)
         IN IF n < we /\ HasWordChar(s, n, we) /\ ~IsHan(s[n]) THEN BodyEnd(s, n, we) ELSE 0

ChunkLen(s) ==
    IF Len(s) = 0 THEN 0
    ELSE LET ts == SkipSpaces(s, 1)
             te == RunEnd(s, ts)
             i1 == BodyEnd(s, ts, te)
             i2 == IF ts < i1 /\ BoundWord(s, ts, i1) # 0 THEN BoundWord(s, ts, i1) ELSE i1
             i3 == IF ts < i2 THEN SkipSpaces(s, i2) ELSE i2      \* the spaces that end it
         IN i3 - 1

Chunk(s) == Pre(s, ChunkLen(s))

-----------------------------------------------------------------------------
(* SuggestionWords (streaming's "first word complete") and StreamedGhostTextPolicy. *)

\* Start of each ICU word inside the non-space run [ts, te).
WordStarts(s, ts, te) == {k \in ts..(te - 1) : IsLetter(s[k]) /\ (k = ts \/ ~SameWord(s[k - 1], s[k]))}

\* SuggestionWords.ranges(in:).first, as an exclusive end, merged with the next range
\* when it holds no letter. 0 when the text has no word.
FirstRangeEnd(s) ==
    LET ts == SkipSpaces(s, 1)
        te == RunEnd(s, ts)
        hasSpaceless == \E k \in ts..(te - 1) : IsHan(s[k])
        starts == WordStarts(s, ts, te)
        secondStart == IF Cardinality(starts) >= 2
                       THEN CHOOSE k \in starts \ {ts} : \A j \in starts \ {ts} : k <= j
                       ELSE 0
        firstEnd == IF ts >= te THEN 0
                    ELSE IF hasSpaceless /\ secondStart # 0 THEN secondStart ELSE te
        firstHasLetter == firstEnd > 0 /\ HasWordChar(s, ts, firstEnd)
        nextTs == SkipSpaces(s, firstEnd)
    IN IF firstEnd = 0 THEN 0
       ELSE IF ~firstHasLetter /\ nextTs <= Len(s) THEN RunEnd(s, nextTs)  \* simplified merge
       ELSE firstEnd

HasCompleteFirstWord(s) ==
    LET e == FirstRangeEnd(s)
    IN e # 0 /\ (e <= Len(s) \/ ~IsLetter(s[e - 1]))

\* StreamedGhostTextPolicy.completedBufferedPrediction
CompletedBuffered(s, visibleCount) ==
    LET v == Clamp(visibleCount, Len(s))
    IN IF v < Len(s) /\ Len(s) > 0 /\ IsLetter(s[Len(s)])
       THEN LET k == CHOOSE k \in 0..Len(s) : (k = 0 \/ IsSpace(s[k]))
                                             /\ \A j \in (k + 1)..Len(s) : ~IsSpace(s[j])
            IN Pre(s, Max(v, k))
       ELSE s

-----------------------------------------------------------------------------
(* SuggestionWindow and ActiveSuggestionSession *)

RECURSIVE SumTo(_, _)
SumTo(sp, k) == IF k = 0 THEN 0 ELSE sp[k] + SumTo(sp, k - 1)

TokenCount(sp, start, end) ==
    Cardinality({k \in 1..Len(sp) : SumTo(sp, k) > start /\ SumTo(sp, k - 1) < end})

\* SuggestionToken.estimated, by length only: about four characters per token, one per Han
\* character. Used where the model's tokens are unknown (a cache restore).
RECURSIVE Estimated(_)
Estimated(t) ==
    IF t = <<>> THEN <<>>
    ELSE IF IsHan(t[1]) THEN <<1>> \o Estimated(Tail(t))
    ELSE LET run == CHOOSE r \in 1..Min(4, Len(t)) :
                      (\A j \in 1..r : ~IsHan(t[j])) /\ (r = Min(4, Len(t)) \/ IsHan(t[r + 1]))
         IN <<run>> \o Estimated(Drop(t, run))

RECURSIVE Covering(_, _)      \* SuggestionToken.covering: spans trimmed or extended to n chars
Covering(n, sp) ==
    IF n = 0 THEN <<>>
    ELSE IF sp = <<>> THEN [i \in 1..n |-> 1]
    ELSE LET h == Min(Head(sp), n) IN <<h>> \o Covering(n - h, Tail(sp))

\* A unit's tokens stop at its last visible character: the spaces that end it count with the
\* next word's token.
RECURSIVE VisibleLen(_)
VisibleLen(u) == IF u = <<>> THEN 0 ELSE IF IsSpace(u[Len(u)]) THEN VisibleLen(Pre(u, Len(u) - 1)) ELSE Len(u)

RECURSIVE WinLen(_, _, _, _, _)  \* SuggestionWindow.visibleText, as a length
WinLen(text, off, sh, sp, open) ==
    LET rest == Drop(text, off + sh)
        u == ChunkLen(rest)
    IN IF u = 0 \/ AllSpace(Pre(rest, u)) THEN sh
       ELSE LET end == off + sh + u
                whole == u < Len(rest) \/ ~IsLetter(rest[u])     \* SuggestionUnits.isComplete
            IN IF open /\ end >= Len(text) /\ ~whole THEN sh
               ELSE IF sh > 0 /\ TokenCount(sp, off, off + sh + VisibleLen(Pre(rest, u))) > TokenLimit THEN sh
               ELSE WinLen(text, off, sh + u, sp, open)

NoSession == [on |-> FALSE]

MkSession(base, full, initVis, sp, open, consumed, shown) ==
    [on |-> TRUE, nw |-> FALSE, base |-> base, full |-> full,
     initVis |-> IF initVis < 0 THEN -1 ELSE Clamp(initVis, Len(full)),
     sp |-> Covering(Len(full), sp), open |-> open,
     consumed |-> Clamp(consumed, Len(full)),
     shown |-> IF shown < 0 THEN -1 ELSE Clamp(shown, Len(full))]

\* ActiveSuggestionSession.remainingText
Rem(s) ==
    LET held == s.initVis >= 0 /\ s.consumed < s.initVis
        avail == IF held THEN Pre(s.full, s.initVis) ELSE s.full
        open == IF held THEN FALSE ELSE s.open
        w == WinLen(avail, s.consumed, 0, s.sp, open)
        win == SubSeq(avail, s.consumed + 1, s.consumed + w)
        wc == IF s.nw /\ ~FixHeldFloor THEN Pre(win, ChunkLen(win)) ELSE win   \* before the fix: cut, then floor
        r == IF s.shown >= 0 /\ s.shown > s.consumed + Len(wc)
             THEN SubSeq(s.full, s.consumed + 1, s.shown)
             ELSE wc
    IN IF s.nw /\ FixHeldFloor THEN Pre(r, ChunkLen(r)) ELSE r     \* showsNextWordOnly: cut after the floor

ShownEnd(s) == s.consumed + Len(Rem(s))
\* ActiveSuggestionSession.shownEnd: the floor for the next state, the one from before the hold's cut included.
FloorEnd(s) == Max(s.shown, ShownEnd(s))
Exhausted(s) == AllSpace(Rem(s))
PredictedRemaining(s) == Drop(s.full, s.consumed)
TokensAhead(s) == TokenCount(s.sp, s.consumed, Len(s.full))
IsCut(s) ==
    LET ve == ShownEnd(s)
        u == ChunkLen(Drop(s.full, ve))
    IN u > 0 /\ ~AllSpace(SubSeq(s.full, ve + 1, ve + u))
       /\ TokenCount(s.sp, s.consumed, ve + VisibleLen(SubSeq(s.full, ve + 1, ve + u))) > TokenLimit

WithConsumed(s, n) == [MkSession(s.base, s.full, s.initVis, s.sp, s.open, n, FloorEnd(s)) EXCEPT !.nw = s.nw]
Advancing(s, n) == WithConsumed(s, s.consumed + n)
ExtendingPrediction(s, ext, addSp, open) ==
    [MkSession(s.base, ext, s.initVis, s.sp \o addSp, open, s.consumed, FloorEnd(s)) EXCEPT !.nw = s.nw]

-----------------------------------------------------------------------------
(* Pure policies used by the coordinator *)

\* CaretWordContext.unfinishedWord: the letters of a Latin word ending at the caret.
UnfinishedWordLen(t) ==
    LET k == CHOOSE k \in 0..Len(t) : (k = 0 \/ IsSpace(t[k])) /\ \A j \in (k + 1)..Len(t) : ~IsSpace(t[j])
        word == Drop(t, k)
    IN IF word # <<>> /\ \A j \in 1..Len(word) : IsLatin(word[j]) THEN Len(word) ELSE 0

\* SuggestionRequestFactory.shouldGenerateSuggestion (suggestWithinWords on)
ShouldGenerate(t) == ~AllSpace(t)

\* GhostSpaceBoundary.liveAdjusted without the request text: a field ending in a space
\* takes the completion without its leading spaces.
LiveAdjusted(comp, pre) ==
    IF Len(pre) > 0 /\ IsSpace(pre[Len(pre)])
    THEN Drop(comp, SkipSpaces(comp, 1) - 1) ELSE comp

\* CompletionSeamGuard.presentation, reduced to what the session sees: the set of possible
\* decisions [kind: "show"/"wait"/"suppress", text, wordOnly]. Spelling verdicts are free
\* choices when SeamNondet.
LeadingLetters(s) == LET k == CHOOSE k \in 0..Len(s) : (\A j \in 1..k : IsLetter(s[j])) /\ (k = Len(s) \/ ~IsLetter(s[k + 1]))
                     IN Pre(s, k)
Show(t, w) == [kind |-> "show", text |-> t, wordOnly |-> w]
Wait == [kind |-> "wait", text |-> <<>>, wordOnly |-> FALSE]
Suppress == [kind |-> "suppress", text |-> <<>>, wordOnly |-> FALSE]
Presentations(pre, comp, final) ==
    LET pl == UnfinishedWordLen(pre) IN
    IF comp = <<>> THEN {Wait}
    ELSE IF pl > 0 /\ IsLetter(comp[1])
    THEN LET ending == LeadingLetters(comp)
             \* a partial that is one unfinished word waits, unless it is a known word (free choice)
             mayWait == ~final /\ Len(ending) = Len(comp)
             mayGo == ~mayWait \/ SeamNondet
         IN (IF mayWait THEN {Wait} ELSE {}) \cup
            (IF mayGo
             THEN (IF SeamNondet THEN {Show(comp, FALSE), Show(ending, TRUE)} ELSE {Show(comp, FALSE)})
             ELSE {})
    ELSE IF pl > 0 /\ IsSpace(comp[1])
            /\ LET w == LeadingLetters(Drop(comp, SkipSpaces(comp, 1) - 1))
               IN Len(w) > pl /\ Pre(w, pl) = Drop(pre, Len(pre) - pl)
    THEN {Suppress}
    ELSE IF ~final /\ ~HasCompleteFirstWord(comp)
    THEN {Wait}
    ELSE {Show(comp, FALSE)}

\* SuggestionCoordinator.bufferedCompletionText (the following words' own seam check passes)
Buffered(prediction, visible, final) ==
    LET b == IF IsPrefix(visible, prediction) /\ Len(prediction) > Len(visible) THEN prediction ELSE visible
    IN IF final \/ UnitModule THEN b ELSE CompletedBuffered(b, ChunkLen(visible))

-----------------------------------------------------------------------------
(* Coordinator state *)

NoDecode == [on |-> FALSE]
NoRefill == [on |-> FALSE]
NoPoll == [on |-> FALSE]
NoPartial == [on |-> FALSE]
NoTyp == [on |-> FALSE]
NoText == <<"#">>                 \* stands for nil where a text is optional
Hidden == [vis |-> FALSE, text |-> <<>>, anchor |-> <<>>]
Settled == [k |-> "settled", lo |-> 0, hi |-> 0]

Init ==
    /\ field = InitField
    /\ ax = InitField
    /\ pend = <<>>
    /\ ime = [comp |-> <<>>, axm |-> FALSE, pendm |-> <<>>]
    /\ c = [
         lastSig |-> InitField,   \* ContextBuffer: the last materialized text
         sess |-> NoSession,       \* SuggestionInteractionState.activeSession
         lag |-> Settled,          \* HostPublicationLag
         ov |-> Hidden,            \* overlay; anchor = the text the ghost is drawn after
         phase |-> "debouncing",   \* SuggestionPipelinePhase
         deb |-> TRUE,             \* debounced generation pending (current work)
         dec |-> NoDecode,         \* generation in flight (current work only)
         pq |-> NoPartial,         \* pending streamed partial (latest wins)
         drainSched |-> FALSE,     \* a drain callback is queued on the main queue
         fin |-> FALSE,            \* SuggestionStreamingState.isFinalized
         rendered |-> NoText,      \* SuggestionStreamingState.renderedText
         swid |-> "none",          \* streamedSessionWorkID: none / cur / stale
         rf |-> NoRefill,          \* refillTask (with the session it was asked for)
         rsrc |-> NoText,          \* refillSource.fullText
         poll |-> NoPoll,          \* host-publish poll chain (with its baseline text)
         pir |-> FALSE,            \* post-insertion refresh pending
         armed |-> FALSE,          \* post-exhaustion acceptance window open
         queued |-> FALSE,         \* ... with one queued accept
         flush |-> FALSE,          \* a queued accept is due now (consumeQueuedAccept)
         flr |-> <<>>,             \* the last ghost of this suggestion, as absolute text
         shrunk |-> <<>>,          \* <<before, after>>: the first ghost that did not extend the last
         dropped |-> <<>>,         \* the first session dropped while the field still followed it
         bet |-> [k |-> "idle"],   \* SpeculativeBet: idle / await(exp) / parked(exp, out)
         cache |-> <<>>,           \* SuggestionAnchorCache: the last two [pre, full, cont]
         typ |-> [on |-> FALSE],   \* TypingPredictionCandidate of the current request
         dl |-> [on |-> FALSE],    \* deliverTypingPredictionWhenReady's loop (current work)
         hold |-> FALSE,           \* isHoldingForHostMarkedText
         dm |-> <<>>,              \* SuggestionDismissalMemory: [pre, target] entries
         nothing |-> NoText,       \* the text whose last generation had nothing to show
         tit |-> [path |-> <<>>, queued |-> <<>>],  \* TextInTransit
         parked |-> [on |-> FALSE],  \* a result waiting for the host to publish its text
         replay |-> FALSE,         \* the publish poll replays a parked result
         nw |-> FALSE,             \* SuggestionInteractionState.holdsFollowingWords
         typed |-> TRUE            \* CaretTypingGate: a key since the caret was placed (the run
                                   \* starts right after the user typed InitField)
       ]
    /\ hist = [tabs |-> 0, typed |-> 0, viol |-> "none", hostTabs |-> 0, notes |-> {}, last |-> "none",
               places |-> 0]

-----------------------------------------------------------------------------
(* Coordinator procedures: operators from a coordinator record to a coordinator record.     *)
(* `Ax` is the text Accessibility reports during the callback (focusModel.snapshot).        *)

Abs(o) == o.anchor \o o.text

\* OverlayController.present: shows `text` after `anchor`. Records the ghost for NoShrink.
Present(k, text, anchor) ==
    IF FixHoldBlocksPresent /\ k.hold THEN k
    ELSE IF AllSpace(text) THEN (IF k.ov.vis THEN [k EXCEPT !.ov = Hidden, !.armed = FALSE, !.queued = FALSE] ELSE k)
    ELSE
    LET o == [vis |-> TRUE, text |-> text, anchor |-> anchor]
        \* While the words are held, the ghost may be cut short of what was shown; the floor
        \* stays, and the reveal must bring every word back.
        cut == FixHeldFloor /\ k.nw /\ k.flr # <<>> /\ IsPrefix(Abs(o), k.flr)
        shrinks == k.flr # <<>> /\ ~IsPrefix(k.flr, Abs(o)) /\ ~cut
    IN [k EXCEPT !.ov = o,
                 !.flr = IF cut THEN k.flr ELSE Abs(o),
                 !.shrunk = IF k.shrunk = <<>> /\ shrinks THEN <<k.flr, Abs(o)>> ELSE k.shrunk]

\* hideOverlay. A visible -> hidden change ends the post-exhaustion window (onStateChange).
Hide(k) ==
    IF k.ov.vis THEN [k EXCEPT !.ov = Hidden, !.armed = FALSE, !.queued = FALSE] ELSE k

\* ContextBuffer.materialize: a changed text is a new generation, which makes work built on
\* the old one stale (its generation no longer matches).
Materialize(k, t) ==
    IF t = k.lastSig THEN k
    ELSE [k EXCEPT !.lastSig = t,
                   !.dec = IF k.dec.on THEN [k.dec EXCEPT !.genOK = FALSE] ELSE k.dec,
                   !.pq = IF k.pq.on THEN [k.pq EXCEPT !.genOK = FALSE] ELSE k.pq]

\* cancelPredictionWork -> SuggestionWorkController.cancelAll: the work id moves on, so the
\* debounce, the generation and its partials are dead, and the poll chain is retired.
CancelWork(k) ==
    [k EXCEPT !.deb = FALSE, !.dec = NoDecode, !.pq = NoPartial, !.poll = NoPoll,
              !.swid = IF k.swid \in {"cur", "typ"} THEN "stale" ELSE k.swid,
              !.bet = [k |-> "idle"], !.replay = FALSE, !.typ = NoTyp, !.dl = [on |-> FALSE],
              !.parked = [on |-> FALSE],
              \* with no session left either, nothing on screen belongs to a suggestion any more:
              \* the next ghost starts a new one (NoShrink's floor resets)
              !.flr = IF k.sess.on THEN k.flr ELSE <<>>]

\* TextInTransit: the texts the field will pass through as the keys and inserts the event tap
\* saw publish (`path`, the first being what it read when they began), and the edits queued
\* behind one whose result no key tells (Return, a candidate), replayed once the field shows it.
\* An edit is [k: "ins", t: text], [k: "del"] (a Backspace with nothing selected), [k: "unk"], or
\* [k: "ret"] (Return: unknown too, and the suggestion on screen stays through it).
IsUnk(e) == e.k \in {"unk", "ret"}
NoTit == [path |-> <<>>, queued |-> <<>>]
\* Where `live` is on `path`: equal to an entry, or between it and the next. 0 when not on it.
TitPos(live, path) ==
    LET ok == {i \in 1..Len(path) : path[i] = live
                 \/ (i < Len(path) /\ IsPrefix(path[i], live) /\ IsPrefix(live, path[i + 1])
                     /\ Len(live) < Len(path[i + 1]))}
    IN IF ok = {} THEN 0 ELSE CHOOSE i \in ok : \A j \in ok : i <= j
ApplyEdit(e, t) == IF e.k = "ins" THEN t \o e.t ELSE IF e.k = "del" /\ t # <<>> THEN Pre(t, Len(t) - 1) ELSE NoText
RECURSIVE AppendedBy(_, _)
AppendedBy(es, acc) ==
    IF es = <<>> THEN acc
    ELSE AppendedBy(Tail(es), IF Head(es).k = "ins" THEN acc \o Head(es).t
                              ELSE IF acc # <<>> THEN Pre(acc, Len(acc) - 1) ELSE acc)
RECURSIVE ReplayEdits(_, _)
ReplayEdits(path, es) ==
    IF es = <<>> THEN path
    ELSE LET nxt == ApplyEdit(Head(es), path[Len(path)])
         IN IF nxt = NoText THEN <<>> ELSE ReplayEdits(Append(path, nxt), Tail(es))
\* TextInTransit.note
TitNoteEdit(t, e, pub) ==
    IF e.k = "ins" /\ e.t = <<>> THEN t
    ELSE IF t.queued # <<>> THEN [t EXCEPT !.queued = Append(@, e)]
    ELSE LET p == IF t.path = <<>> \/ TitPos(pub, t.path) = 0 THEN <<pub>> ELSE t.path
         IN IF IsUnk(e) THEN [path |-> p, queued |-> <<e>>]
            ELSE IF ApplyEdit(e, p[Len(p)]) = NoText THEN NoTit
            ELSE [path |-> Append(p, ApplyEdit(e, p[Len(p)])), queued |-> <<>>]
TitNote(t, text, pub) == TitNoteEdit(t, [k |-> "ins", t |-> text], pub)
TitDelete(t, pub) == TitNoteEdit(t, [k |-> "del", t |-> <<>>], pub)
TitUnknown(t, pub) == TitNoteEdit(t, [k |-> "unk", t |-> <<>>], pub)
TitReturn(t, pub) == TitNoteEdit(t, [k |-> "ret", t |-> <<>>], pub)
\* TextInTransit.observe: the host published `live`.
TitObserve(t, live) ==
    IF t.path = <<>> THEN t
    ELSE LET i == TitPos(live, t.path) IN
         IF i # 0 THEN [t EXCEPT !.path = <<live>> \o Drop(@, i)]
         ELSE IF t.queued = <<>> \/ ~IsUnk(Head(t.queued)) THEN NoTit
         ELSE LET rest == Tail(t.queued)
                  n == CHOOSE m \in 0..Len(rest) : (\A j \in 1..m : ~IsUnk(rest[j]))
                                                  /\ (m = Len(rest) \/ IsUnk(rest[m + 1]))
                  known == SubSeq(rest, 1, n)
                  shown == CHOOSE m \in 0..n :
                             LET ap == AppendedBy(SubSeq(known, 1, m), <<>>)
                             IN (Len(live) >= Len(ap) /\ Drop(live, Len(live) - Len(ap)) = ap)
                                /\ \A j \in (m + 1)..n :
                                     LET aj == AppendedBy(SubSeq(known, 1, j), <<>>)
                                     IN ~(Len(live) >= Len(aj) /\ Drop(live, Len(live) - Len(aj)) = aj)
                  np == ReplayEdits(<<live>>, SubSeq(known, shown + 1, n))
              IN IF np = <<>> THEN NoTit ELSE [path |-> np, queued |-> Drop(rest, n)]
\* TextInTransit.target: published (nothing left after what the field reads), reads(the text it
\* will read), or unknown (an edit whose result no key tells is still to show).
Target(t, live) ==
    LET t2 == TitObserve(t, live)
    IN IF t2.queued # <<>> THEN [k |-> "unknown", t |-> <<>>]
       ELSE IF Len(t2.path) <= 1 THEN [k |-> "published", t |-> <<>>]
       ELSE [k |-> "reads", t |-> t2.path[Len(t2.path)]]
InTransit(t, live) == Target(t, live).k # "published"

\* SuggestionPlacement.fit: where `text`, written after `anchor`, belongs. With nothing in
\* transit, at the live text; otherwise it waits (pending) if it will fit where the caret will be.
Place(text, anchor, at) ==
    IF IsPrefix(anchor, at) /\ IsPrefix(Drop(at, Len(anchor)), text)
    THEN [k |-> "fits", n |-> Len(at) - Len(anchor)] ELSE [k |-> "stale", n |-> 0]
Fit(text, anchor, live, tgt) ==
    CASE tgt.k = "published" -> Place(text, anchor, live)
      [] tgt.k = "reads" -> IF Place(text, anchor, tgt.t).k = "fits" THEN [k |-> "pending", n |-> 0]
                            ELSE [k |-> "stale", n |-> 0]
      [] OTHER -> [k |-> "pending", n |-> 0]

\* The text a speculative request is built for: what the field will read, or the snapshot plus
\* `extra` when nothing is in transit; NoText (no speculation) after an edit of unknown result.
SpecOpt(k, extra) ==
    LET tg == Target(k.tit, ax)
    IN IF ~ContentPlacement THEN ax \o extra
       ELSE IF tg.k = "reads" THEN tg.t
       ELSE IF tg.k = "published" THEN ax \o extra
       ELSE NoText

\* dispatchSpeculativeGeneration: generate now against the text the host is expected to
\* publish (`opt`); the bet lets the publish poll validate the result by content.
SpecDispatch(k, opt) ==
    IF ~Speculation \/ opt = NoText \/ ~ShouldGenerate(opt) THEN k
    ELSE IF ContentPlacement
    THEN [k EXCEPT !.deb = FALSE, !.pq = NoPartial, !.parked = [on |-> FALSE],
                   !.swid = IF k.swid \in {"cur", "typ"} THEN "stale" ELSE k.swid,
                   !.dec = [on |-> TRUE, anchor |-> opt, genOK |-> FALSE, out |-> <<>>,
                            done |-> FALSE, spec |-> TRUE],
                   !.phase = "generating", !.fin = FALSE, !.rendered = NoText]
    ELSE LET k1 == Materialize(k, opt)
         IN [k1 EXCEPT !.bet = [k |-> "await", exp |-> opt],
                       !.deb = FALSE, !.pq = NoPartial,
                       !.swid = IF k1.swid \in {"cur", "typ"} THEN "stale" ELSE k1.swid,
                       !.dec = [on |-> TRUE, anchor |-> opt, genOK |-> TRUE, out |-> <<>>,
                                done |-> FALSE, spec |-> TRUE],
                       !.phase = "generating", !.fin = FALSE, !.rendered = NoText]

BetPaid(k, t) == k.bet.k # "idle" /\ k.bet.exp = t

\* cancelRefill
CancelRefill(k) == [k EXCEPT !.rf = NoRefill, !.rsrc = NoText, !.swid = "none"]

\* SuggestionAnchorCache.record (capacity two here; a duplicate is replaced)
CacheRecord(k, pre, full, cont) ==
    IF full = <<>> \/ ~AnchorCache THEN k
    ELSE LET kept == SelectSeq(k.cache, LAMBDA e : ~(e.pre = pre /\ e.full = full))
             all == Append(kept, [pre |-> pre, full |-> full, cont |-> cont])
         IN [k EXCEPT !.cache = IF Len(all) > 2 THEN Drop(all, Len(all) - 2) ELSE all]

\* SuggestionAnchorCache.restore: the entry whose anchor plus some of its text is `t`, the
\* longest such prefix first, then the newest. 0 when none matches with text left.
CacheMatch(k, t) ==
    LET ok == {i \in 1..Len(k.cache) :
                 LET e == k.cache[i] IN IsPrefix(e.pre, t) /\ IsPrefix(Drop(t, Len(e.pre)), e.full)
                                        /\ Len(t) - Len(e.pre) < Len(e.full)
                                        /\ ~(FixRestoreBlank /\ AllSpace(Drop(e.full, Len(t) - Len(e.pre))))}
    IN IF ok = {} THEN 0
       ELSE CHOOSE i \in ok : \A j \in ok : (Len(t) - Len(k.cache[i].pre) > Len(t) - Len(k.cache[j].pre))
                                         \/ (Len(t) - Len(k.cache[i].pre) = Len(t) - Len(k.cache[j].pre) /\ i >= j)

\* The published snapshot shows an input method's marked text, and the host reports it.
AxMarked == HostReportsMarked /\ ime.axm

\* SuggestionDismissalMemory: the dismissed suggestion's first fragment after the text it was
\* shown for; a later proposal with the same fragment there is suppressed.
FirstFragment(t) == LET sp == SkipSpaces(t, 1) IN Pre(t, RunEnd(t, sp) - 1)
DmRecord(k, pre, comp) ==
    IF comp = <<>> THEN k
    ELSE LET all == Append(k.dm, [pre |-> pre, target |-> pre \o FirstFragment(comp)])
         IN [k EXCEPT !.dm = IF Len(all) > 2 THEN Tail(all) ELSE all]
Dismissed(k, live, comp) ==
    \E i \in 1..Len(k.dm) :
        LET e == k.dm[i]
            proposed == live \o FirstFragment(comp)
        IN IsPrefix(e.pre, live) /\ IsPrefix(live, e.target)
           /\ (IsPrefix(proposed, e.target) \/ IsPrefix(e.target, proposed))

\* holdForHostMarkedText: no generation, no ghost; the session is kept.
Hold(k) ==
    LET k1 == CancelWork(k)
        k2 == IF k1.ov.vis THEN [k1 EXCEPT !.ov = Hidden, !.armed = FALSE, !.queued = FALSE] ELSE k1
    IN [k2 EXCEPT !.hold = TRUE, !.phase = IF k.sess.on THEN k.phase ELSE "idle",
                  \* the host owns the keys while it composes: no Tab window stays open
                  !.armed = IF FixHoldBlocksPresent THEN FALSE ELSE k2.armed,
                  !.queued = IF FixHoldBlocksPresent THEN FALSE ELSE k2.queued]

\* clearSuggestion
ClearSuggestion(k) ==
    [CancelRefill(k) EXCEPT !.sess = NoSession, !.lag = Settled, !.fin = TRUE,
                            !.rendered = NoText, !.pq = NoPartial, !.flr = <<>>]

\* retireSuggestion
Retire(k) == [Hide(ClearSuggestion(k)) EXCEPT !.phase = "idle"]

\* invalidateActiveSuggestion: remembers the dying session for a rollback, then retires it.
Invalidate(k) ==
    LET s == k.sess
        k1 == IF s.on THEN CacheRecord(k, s.base, s.full, s.open /\ k.rsrc = s.full) ELSE k
    IN Retire(CancelWork(k1))

\* schedulePrediction: replaces the debounced work (a new work id)
\* schedulePrediction: nothing is asked for before a key at the caret (CaretTypingGate).
Schedule(k) == IF k.typed THEN [CancelWork(k) EXCEPT !.deb = TRUE, !.phase = "debouncing"]
               ELSE [CancelWork(k) EXCEPT !.phase = IF k.phase \in {"debouncing", "generating"} THEN "idle" ELSE k.phase]

\* schedulePredictionAfterHostPublishDelay: a new poll chain against the current text
SchedulePoll(k, Ax) == [k EXCEPT !.poll = [on |-> TRUE, base |-> Ax, change |-> FALSE]]
\* schedulePredictionAfterHostPublishDelay(requiresTextChange: true): at the ceiling without a
\* change of text, nothing is asked for (abandonAtCeiling).
SchedulePollForChange(k, Ax) == [k EXCEPT !.poll = [on |-> TRUE, base |-> Ax, change |-> TRUE]]

\* isAwaitingExtension
IsAwaitingExtension(k, s) ==
    \/ k.swid = "cur"
    \/ s.open /\ k.rsrc = s.full

\* refillIfRunningLow
RefillIfLow(k, s) ==
    IF ~k.rf.on /\ s.on /\ s.open /\ k.rsrc = s.full
       /\ (Exhausted(s) \/ TokensAhead(s) < Budget)
    THEN [k EXCEPT !.rf = [on |-> TRUE, req |-> s]]
    ELSE k

\* SuggestionSessionReconciler.reconcile (no trailing text, selection or focus change).
Reconcile(s, lag, live) ==
    LET awaitingSynth == lag.k = "synth" /\ lag.hi = s.consumed
        tolerate == [ok |-> TRUE, sess |-> s, lag |-> lag]
        invalid == [ok |-> FALSE, sess |-> s, lag |-> lag]
    IN IF ~IsPrefix(s.base, live) THEN (IF awaitingSynth THEN tolerate ELSE invalid)
       ELSE LET cs == Drop(live, Len(s.base))
            IN IF ~IsPrefix(cs, s.full) THEN (IF awaitingSynth THEN tolerate ELSE invalid)
               ELSE LET lag1 == IF lag.k = "synth" /\ Len(cs) >= s.consumed THEN Settled ELSE lag
                    IN IF Len(cs) < s.consumed
                       THEN (IF lag.k = "typed" /\ lag.hi = s.consumed /\ lag.lo <= Len(cs)
                             THEN tolerate
                             ELSE IF awaitingSynth THEN tolerate ELSE invalid)
                       ELSE LET s1 == WithConsumed(s, Len(cs))
                                \* HostPublicationLag.retiringPublishedTypedInput
                                lag2 == IF lag1.k = "typed" /\ IsPrefix(s1.base \o Pre(s1.full, lag1.hi), live)
                                        THEN Settled ELSE lag1
                            IN [ok |-> TRUE, sess |-> s1, lag |-> lag2]

\* HostPublicationLag.afterTypedAdvance
AfterTypedAdvance(lag, s, adv) ==
    CASE lag.k = "synth" -> [k |-> "synth", lo |-> 0, hi |-> adv.consumed]
      [] lag.k = "settled" -> IF Exhausted(adv) /\ ~FixTypedLag THEN lag ELSE [k |-> "typed", lo |-> s.consumed, hi |-> adv.consumed]
      [] OTHER -> IF Exhausted(adv) /\ ~FixTypedLag THEN lag ELSE [k |-> "typed", lo |-> lag.lo, hi |-> adv.consumed]

\* completeActiveSuggestion: retire, then ask again
Complete(k, Ax, awaitPublish) ==
    LET k1 == Retire(k)
        await == awaitPublish \/ (FixCompleteAwait /\ k.lag.k # "settled")
    IN IF await THEN SchedulePoll(k1, Ax) ELSE Schedule(k1)

\* flushQueuedPostExhaustionAcceptIfNeeded: closes the window; a queued accept runs now.
Flush(k) == IF FixHoldBlocksPresent /\ k.hold THEN k     \* nothing is shown, so nothing is taken
            ELSE [k EXCEPT !.armed = FALSE, !.queued = FALSE, !.flush = k.queued]

\* applyValidReconciliation; the ghost is drawn at the snapshot's caret (`live`).
\* SuggestionOverlayStabilityGate: re-present when hidden, when the text changed, or when the
\* caret moved and the host is not still publishing our own insert.
ApplyValid(k, live) ==
    LET s == k.sess IN
    IF Exhausted(s) /\ IsAwaitingExtension(k, s) THEN k
    ELSE IF Exhausted(s) THEN Complete(k, live, FALSE)
    ELSE LET k1 == [k EXCEPT !.phase = "ready"]
             awaiting == k.lag.k # "settled"
             anchor == IF FixSessionCaret THEN s.base \o Pre(s.full, s.consumed) ELSE live
         IN IF ~k.ov.vis \/ k.ov.text # Rem(s) \/ (~awaiting /\ k.ov.anchor # anchor)
            THEN Present(k1, Rem(s), anchor) ELSE k1

\* The field is the session's anchor plus some of its text: the user is following it.
Follows(f, s) == IsPrefix(s.base, f) /\ IsPrefix(Drop(f, Len(s.base)), s.full)

\* reconcileActiveSession(with: snapshot). Records a session dropped although the field (the
\* state variable: what the user sees) still follows it.
ReconcileActive(k, Ax) ==
    IF ~k.sess.on THEN Hide(k)
    ELSE LET k0 == Materialize(k, Ax)
             r == Reconcile(k0.sess, k0.lag, Ax)
         IN IF r.ok THEN ApplyValid([k0 EXCEPT !.sess = r.sess, !.lag = r.lag], Ax)
            ELSE LET k1 == IF k0.dropped = <<>> /\ Follows(field, k0.sess)
                           THEN [k0 EXCEPT !.dropped = <<k0.sess.base \o k0.sess.full, Ax>>] ELSE k0
                 IN Schedule(Invalidate(k1))

\* finishWaitingForExtension
FinishWaiting(k, Ax) ==
    IF ~k.sess.on THEN k
    ELSE LET s == k.sess IN
         IF ~Exhausted(s)
         THEN Flush(IF k.phase = "generating" THEN ReconcileActive([k EXCEPT !.phase = "ready"], Ax) ELSE k)
         ELSE IF IsAwaitingExtension(k, s) THEN k
         ELSE Complete(k, Ax, FALSE)

\* waitForExtension
WaitForExtension(k, s) ==
    RefillIfLow([Hide(k) EXCEPT !.phase = "generating", !.armed = TRUE], s)

\* P2: SuggestionInteractionState.install. A session that continues what is shown (its anchor
\* inside the shown text, its anchor plus text starting with all of it) shows at least that
\* much, wherever its caret is; the lag carries over only for the same anchor and position.
ShownAbs(p) == p.base \o Pre(p.full, FloorEnd(p))
Continues(p, s) == IsPrefix(s.base, ShownAbs(p)) /\ IsPrefix(ShownAbs(p), s.base \o s.full)
ContinuesShown(k, s) == ~k.sess.on \/ Continues(k.sess, s)
Install(k, s0) ==
    LET p == k.sess
        s == [s0 EXCEPT !.nw = k.nw]               \* install applies holdsFollowingWords
    IN IF ~(p.on /\ Continues(p, s)) THEN [k EXCEPT !.sess = s, !.lag = Settled]
       ELSE LET floor == Clamp(Max(s.shown, Len(ShownAbs(p)) - Len(s.base)), Len(s.full))
                keepsLag == p.base = s.base /\ p.consumed = s.consumed
            IN [k EXCEPT !.sess = [s EXCEPT !.shown = floor],
                         !.lag = IF keepsLag THEN k.lag ELSE Settled]

\* SuggestionInteractionState.startSession: carries the shown floor when the previous session
\* sits at the same caret, untouched, and the new text keeps what it showed (before P2).
StartSession(k, base, full, initVis, sp, open) ==
  IF InstallRule THEN Install(k, MkSession(base, full, initVis, sp, open, 0, -1)) ELSE
    LET p == k.sess
        carry == p.on /\ p.consumed = 0 /\ p.base = base /\ IsPrefix(Pre(p.full, ShownEnd(p)), full)
        s == [MkSession(base, full, initVis, sp, open, 0, IF carry THEN ShownEnd(p) ELSE -1) EXCEPT !.nw = k.nw]
    IN [k EXCEPT !.sess = s, !.lag = Settled]

\* startCompletionSession
StartCompletion(k, prediction, visible, live, final, wordOnly, sp, reachedLimit) ==
    LET full == Buffered(prediction, visible, final)
        open == IF final THEN reachedLimit /\ full = prediction ELSE TRUE   \* streaming off
        initVis == IF wordOnly \/ full # visible THEN Len(visible) ELSE -1
    IN StartSession(k, live, full, initVis, sp, open)

Spans(tokens) == [i \in 1..Len(tokens) |-> Len(tokens[i])]

\* The spans of the text after its first n characters (a rebased answer keeps the request's
\* tokens; SuggestionToken.spans finds the shorter text inside them).
RECURSIVE DropSpans(_, _)
DropSpans(sp, n) ==
    IF n = 0 \/ sp = <<>> THEN sp
    ELSE IF Head(sp) <= n THEN DropSpans(Tail(sp), n - Head(sp))
    ELSE <<Head(sp) - n>> \o Tail(sp)

-----------------------------------------------------------------------------
(* Predict Ahead: TypingPredictionCandidate (+TypingPrediction) *)

TypAccepts(t, snap) == IsPrefix(t.ctx, snap) /\ IsPrefix(snap, t.ctx \o t.typed)
TypPublished(t, snap) == snap = t.ctx \o t.typed
TypText(t) == IF t.latest = NoText THEN <<>> ELSE t.latest

\* TypingPredictionCandidate.append: the key extends the typed path, and the prediction so far
\* agrees with it (or is still behind it while not final). The catch-up window's expiry is the
\* TypExpires action.
TypAppend(t, ch, snap) ==
    LET next == Append(t.typed, ch)
        pred == TypText(t)
    IN IF TypAccepts(t, snap) /\ (IsPrefix(next, pred) \/ (~t.final /\ IsPrefix(pred, next)))
       THEN [t EXCEPT !.typed = next, !.behind = ~IsPrefix(next, pred)]
       ELSE NoTyp

\* restartTypingPrediction: drop everything and ask again (after the publish when one is owed).
RestartTyp(k, Ax) ==
    LET awaiting == k.typ.on /\ TypAccepts(k.typ, Ax) /\ ~TypPublished(k.typ, Ax)
        k1 == Hide(ClearSuggestion(CancelWork(k)))
    IN IF awaiting THEN SchedulePoll(k1, Ax) ELSE Schedule(k1)

-----------------------------------------------------------------------------
(* Tab: acceptSuggestion (+Acceptance). Returns [k, ins, consumed, viol]. `live` is the *)
(* snapshot's text; the session is reconciled against it only while a ghost shows.     *)

PassThrough(k) == Retire(CancelWork(k))     \* passTabThrough

\* What a Tab on `unit` should add to a field whose text is `f`: the unit without its leading
\* spaces when the field already ends with one (SuggestionSessionReconciler.insertionChunk).
TrimAfter(unit, f) == IF Len(f) > 0 /\ IsSpace(f[Len(f)]) THEN Drop(unit, SkipSpaces(unit, 1) - 1) ELSE unit

AcceptWord(k, live) ==
    LET s == k.sess IN
    IF ~s.on \/ (Exhausted(s) /\ IsAwaitingExtension(k, s)) \/ (FixHoldBlocksPresent /\ k.hold)
    THEN \* handleAcceptWithoutActiveSession: queue it in the window, or let it through
         IF k.armed
         THEN [k |-> [k EXCEPT !.queued = TRUE], ins |-> <<>>, consumed |-> TRUE, viol |-> "none"]
         ELSE [k |-> PassThrough(k), ins |-> <<>>, consumed |-> FALSE,
               viol |-> IF k.ov.vis THEN "TabLeakedWithGhostShown" ELSE "none"]
    ELSE LET k0 == Materialize(k, live)
             allows == ~k0.ov.vis \/ k0.ov.text = Rem(s)          \* overlayAllowsAcceptance
             r == IF k0.ov.vis THEN Reconcile(s, k0.lag, live) ELSE [ok |-> TRUE, sess |-> s, lag |-> k0.lag]
             s1 == r.sess
             advBy == s1.consumed - s.consumed
             offered == Drop(Rem(s), Max(advBy, 0))
             chunk == Chunk(Rem(s1))
             ok == allows /\ r.ok /\ ~Exhausted(s1) /\ Rem(s1) = offered /\ chunk # <<>>
         IN IF ~ok
            THEN [k |-> PassThrough(k0), ins |-> <<>>, consumed |-> FALSE,
                  viol |-> IF k.ov.vis THEN "TabLeakedWithGhostShown" ELSE "none"]
            ELSE LET ins == TrimAfter(chunk, IF FixInsertSpace THEN s1.base \o Pre(s1.full, s1.consumed) ELSE live)
                     k1 == [k0 EXCEPT !.sess = s1, !.lag = r.lag, !.tit = TitNote(k0.tit, ins, live), !.nw = FALSE]
                     adv == [Advancing(s1, Len(chunk)) EXCEPT !.nw = FALSE]   \* commitAcceptedChunk reveals
                     waits == Exhausted(adv) /\ IsAwaitingExtension(k1, s1)
                     k2 == IF k1.swid = "cur" /\ SessionTail
                           THEN [k1 EXCEPT !.poll = NoPoll, !.typ = NoTyp]
                           ELSE IF k1.swid = "cur"
                           THEN (IF FixTypedPoll THEN [k1 EXCEPT !.poll = NoPoll] ELSE k1)
                           ELSE IF k1.swid = "typ" /\ k1.dec.on
                           THEN \* the candidate's stream becomes a plain kept stream
                                [k1 EXCEPT !.swid = "cur", !.typ = NoTyp, !.poll = NoPoll]
                           ELSE IF k1.swid = "typ" /\ k1.typ.on /\ k1.typ.deliver
                           THEN \* its final answer, waiting for the publish, extends the session
                                [k1 EXCEPT !.swid = "cur", !.typ = NoTyp, !.poll = NoPoll, !.dl = [on |-> FALSE],
                                           !.dec = [on |-> TRUE, anchor |-> k1.typ.ctx, genOK |-> FALSE,
                                                    out |-> k1.typ.out, done |-> TRUE, spec |-> FALSE]]
                           ELSE CancelWork(k1)
                     synth == [k |-> "synth", lo |-> 0, hi |-> adv.consumed]
                     viol == IF ~k.ov.vis THEN "TabInsertedUnseenText"
                             ELSE IF chunk # Chunk(k.ov.text) THEN "TabNotShownUnit"
                             ELSE IF ins # TrimAfter(chunk, field) THEN "TabInsertedOtherText" ELSE "none"
                     knew ==
                       IF Exhausted(adv) /\ ~waits
                       THEN \* final chunk: retire, keep owning Tab, wait for the publish
                            SchedulePoll(SpecDispatch([Retire(k2) EXCEPT !.armed = ShouldGenerate(live \o ins)],
                                                      IF ContentPlacement THEN SpecOpt(k2, ins)
                                                      ELSE IF FixSpecBase THEN adv.base \o Pre(adv.full, adv.consumed)
                                                      ELSE live \o ins), live)
                       ELSE LET k3 == [k2 EXCEPT !.sess = adv, !.lag = synth, !.pir = TRUE]
                            IN IF Exhausted(adv) THEN WaitForExtension(k3, adv)
                               ELSE RefillIfLow(Present([k3 EXCEPT !.phase = "ready"], Rem(adv),
                                                        k.ov.anchor \o ins), adv)  \* advanceInline
                 IN [k |-> knew, ins |-> ins, consumed |-> TRUE, viol |-> viol]

Note(h, viol) == IF h.viol = "none" /\ viol # "none" THEN [h EXCEPT !.viol = viol] ELSE h

\* TextInTransit.awaitsReturn: a Return's effect on the text has not shown yet.
AwaitsReturn(t) == \E i \in 1..Len(t.queued) : t.queued[i].k = "ret"
\* isReturnInTransit, for the field reading `live`.
ReturnInTransit(k, live) == AwaitsReturn(TitObserve(k.tit, live))

\* Ends an asynchronous action: a queued accept that became due runs now.
\* The field changes to `f` (typing, an insert): the host publishes it later.
EditM(f, marked, comp) ==
    /\ field' = f
    /\ pend' = Append(pend, f)
    /\ ime' = [comp |-> comp, axm |-> ime.axm, pendm |-> Append(ime.pendm, marked)]
Edit(f) == EditM(f, FALSE, ime.comp)
\* An accepted unit: SuggestionInserter types its text in one press and the spaces that end it on
\* the space bar, so the host may publish the text before its spaces as a version of its own.
InsertEdit(ins) ==
    LET body == Pre(ins, VisibleLen(ins)) IN
    IF body = <<>> \/ body = ins THEN Edit(field \o ins)
    ELSE /\ field' = field \o ins
         /\ pend' = pend \o <<field \o body, field \o ins>>
         /\ ime' = [comp |-> ime.comp, axm |-> ime.axm, pendm |-> ime.pendm \o <<FALSE, FALSE>>]

Finish(k) ==
    IF k.flush
    THEN LET r == AcceptWord([k EXCEPT !.flush = FALSE], ax)
         IN /\ c' = r.k
            /\ IF r.ins = <<>> THEN UNCHANGED <<field, pend, ime>> ELSE InsertEdit(r.ins)
            /\ hist' = [Note(hist, r.viol) EXCEPT !.notes = @ \cup (IF r.consumed THEN {} ELSE {"QueuedTabDropped"})]
    ELSE /\ c' = k
         /\ UNCHANGED <<field, pend, ime, hist>>

-----------------------------------------------------------------------------
(* User and host actions *)

\* The coordinator with CaretTypingGate opened: every key the user presses (handleInputEvent).
Opened == [c EXCEPT !.typed = TRUE]

\* holdFollowingWordsWhileTyping -> SuggestionInteractionState.holdFollowingWords: a typed key
\* (an input method's included) holds every suggestion to its next unit, the one on screen too,
\* keeping its floor. It runs first, before the key is otherwise handled.
HoldWords(k) ==
    IF ~NextWordOnly THEN k
    ELSE LET s == k.sess
             held == [s EXCEPT !.shown = FloorEnd(s), !.nw = TRUE]
             k1 == [k EXCEPT !.nw = TRUE, !.sess = IF s.on /\ ~s.nw THEN held ELSE s]
         IN \* the ghost on screen is redrawn cut, where it is
            IF FixHeldFloor /\ s.on /\ ~s.nw /\ k.ov.vis /\ ~k.hold /\ Rem(held) # Rem(s)
            THEN Present(k1, Rem(held), k.ov.anchor) ELSE k1
OpenedTyping == HoldWords(Opened)

\* The user types one character; the event tap sees it before the host publishes it.
\* handleInputEvent (+Input) for a plain text mutation.
\* The coordinator's handling of a key whose characters are `ch` (handleInputEvent for a text
\* mutation). An input method's keys reach it the same way: the event tap sees the key first.
KeyEvent(ch) ==
       LET k == [OpenedTyping EXCEPT !.armed = FALSE, !.queued = FALSE,  \* releasePostExhaustionAcceptanceWindow
                          !.tit = TitNote(c.tit, <<ch>>, ax)]  \* noteTextInTransit
           s == k.sess
           t2 == IF k.typ.on THEN TypAppend(k.typ, ch, ax) ELSE NoTyp
           kept == t2.on                                          \* retainTypingPrediction
           kr == IF kept THEN SchedulePoll([k EXCEPT !.typ = t2, !.rendered = NoText], ax) ELSE k
       IN IF s.on
          THEN IF PredictedRemaining(s) # <<>> /\ PredictedRemaining(s)[1] = ch /\ ~ReturnInTransit(k, ax)
               THEN \* advanceActiveSessionIfTypedCharactersMatch
                    LET adv == Advancing(s, 1)
                        k1 == [kr EXCEPT !.sess = adv, !.lag = AfterTypedAdvance(k.lag, s, adv)]
                        k2 == IF kept THEN k1
                              ELSE IF k.swid = "cur"
                              THEN (IF FixTypedPoll THEN [k1 EXCEPT !.poll = NoPoll] ELSE k1)
                              ELSE CancelWork(k1)
                    IN IF Exhausted(adv)
                       THEN IF kept
                            THEN \* the candidate keeps decoding: drop the used-up session, wait
                                 c' = [Hide(k2) EXCEPT !.sess = NoSession, !.lag = Settled, !.phase = "generating"]
                            ELSE IF IsAwaitingExtension(k2, adv)
                            THEN c' = WaitForExtension(k2, adv)
                            ELSE c' = SchedulePoll(Retire(k2), ax)
                       ELSE LET k3 == RefillIfLow([k2 EXCEPT !.phase = "ready",
                                                             !.rendered = IF kept THEN Rem(adv) ELSE k2.rendered], adv)
                                slideAnchor == k3.ov.anchor \o <<ch>>
                                fallbackAnchor == adv.base \o Pre(adv.full, adv.consumed)
                            IN \/ /\ k3.ov.vis
                                  /\ c' = Present(k3, Rem(adv), slideAnchor)        \* advanceInline
                               \/ /\ SlideNondet \/ ~k3.ov.vis
                                  /\ c' = Present(k3, Rem(adv), fallbackAnchor)     \* presentOverlay(after:)
               ELSE \* diverged: invalidate, speculate on the key, then wait for the publish
                    LET known == s.base \o Pre(s.full, s.consumed)
                        base == IF IsPrefix(ax, known) THEN known ELSE ax
                        k1 == Invalidate(k)
                        opt == IF ContentPlacement THEN SpecOpt(k1, <<ch>>) ELSE Append(base, ch)
                    IN c' = SchedulePoll(IF (FixSpecBase /\ pend # <<>>) \/ AxMarked THEN k1 ELSE SpecDispatch(k1, opt), ax)
          ELSE IF kept
          THEN c' = kr                                            \* the request lives on
          ELSE \* schedulePredictionForInputWithoutSession
               LET k1 == Retire(CancelWork(k))
               IN c' = SchedulePoll(IF (FixSpecBase /\ pend # <<>>) \/ AxMarked THEN k1 ELSE SpecDispatch(k1, SpecOpt(k1, <<ch>>)), ax)

TypeChar(ch) ==
    /\ hist.typed < MaxTyped
    /\ Len(field) < MaxAbs
    /\ Edit(Append(field, ch))
    /\ UNCHANGED ax
    /\ ime.comp = <<>> /\ ~(Ime /\ IsLetter(ch))     \* with an input method, letters compose
    /\ hist' = [hist EXCEPT !.typed = @ + 1, !.last = "type"]
    /\ KeyEvent(ch)

\* The user types a letter with the input method on: it joins the composition, which the field
\* shows (marked) after the committed text.
ImeKey(ch) ==
    /\ Ime /\ IsLatin(ch)
    /\ hist.typed < MaxTyped
    /\ Len(field) < MaxAbs
    /\ EditM(Append(field, ch), TRUE, Append(ime.comp, ch))
    /\ UNCHANGED ax
    /\ hist' = [hist EXCEPT !.typed = @ + 1, !.last = "compose"]
    /\ IF FixImeSpace /\ ~(c.sess.on /\ PredictedRemaining(c.sess) # <<>> /\ PredictedRemaining(c.sess)[1] = ch)
       THEN \* handleComposingKey: the spelling is not text; nothing is asked for it
            LET k == [OpenedTyping EXCEPT !.tit = TitNote(c.tit, <<ch>>, ax)]
            IN c' = IF k.sess.on THEN Invalidate(k)
                    ELSE [Retire(CancelWork(k)) EXCEPT !.phase = "idle"]
       ELSE KeyEvent(ch)

\* handleInputEvent for a dismissal (Return): remember the dismissed suggestion, then retire it;
\* with no session, clear and go idle. Nothing is scheduled.
Dismiss(k) ==
    LET k0 == [k EXCEPT !.armed = FALSE, !.queued = FALSE]
        s == k0.sess
    IN IF s.on
       THEN Invalidate(DmRecord(Materialize(k0, ax), ax, Rem(s)))
       ELSE [Retire(CancelWork(k0)) EXCEPT !.phase = "idle"]

\* Return ends the composition: the letters typed are committed as they are (English), and the
\* candidate menu closes. The host publishes the text without its marked range.
ImeEnter ==
    /\ Ime /\ ime.comp # <<>>
    /\ EditM(field, FALSE, <<>>)
    /\ UNCHANGED ax
    /\ hist' = [Note(hist, IF c.sess.on /\ Follows(field, c.sess)
                               /\ (~FixEnterCommit \/ (EnterFixNeedsHold /\ ~c.hold))
                            THEN "EnterCommitDroppedFollowedSuggestion" ELSE "none")
                 EXCEPT !.last = "commit"]
    /\ LET k == IF FixEnterCommit /\ ~EnterFixNeedsHold THEN OpenedTyping   \* commits letters already noted
               ELSE [OpenedTyping EXCEPT !.tit = TitUnknown(c.tit, ax)] IN
       c' = IF ~FixEnterCommit \/ (EnterFixNeedsHold /\ ~k.hold) THEN Dismiss(k)
            ELSE IF EnterFixNeedsHold THEN k                               \* the input method's key
            ELSE IF k.sess.on \/ k.dec.on \/ k.deb \/ k.poll.on THEN k   \* what follows the text stays
            ELSE SchedulePoll(k, ax)                                       \* otherwise ask, after the publish

\* Space picks the menu's Chinese candidate: the composition becomes Han text. The event tap
\* sees a Space key.
ImePick ==
    /\ Ime /\ ime.comp # <<>>
    /\ EditM(Pre(field, Len(field) - Len(ime.comp)) \o <<"H">>, FALSE, <<>>)
    /\ UNCHANGED ax
    /\ hist' = [hist EXCEPT !.last = "commit"]
    /\ IF FixImeSpace
       THEN c' = SchedulePoll(Invalidate([OpenedTyping EXCEPT !.armed = FALSE, !.queued = FALSE,
                                               !.tit = TitUnknown(c.tit, ax)]), ax)
       ELSE KeyEvent(" ")

\* Return outside a composition (handleInputEvent for a returnKey). It does not dismiss the
\* suggestion: what it does to the text is unknown to the event tap (noteTextInTransit records an
\* unknown edit) and is left to the publish, which reconciles the session against the field. In
\* the field it sends the text, which empties the field, or does nothing (a single-line field, or a
\* key another app's UI took, as the screenshot toolbar does).
\* With no session, the request in flight was built for the text before Return and is cancelled,
\* and a new one is asked for once the field's text changes (schedulePredictionForInputWithoutSession);
\* a session's own tail keeps going, and an earlier
\* key's publish poll is retired: the publish of Return's result reconciles the session.
PlainReturn ==
    /\ PlainReturns
    /\ hist.typed < MaxTyped
    /\ ime.comp = <<>>
    /\ UNCHANGED ax
    /\ LET k == [Opened EXCEPT !.armed = FALSE, !.queued = FALSE, !.tit = TitReturn(c.tit, ax)]
       IN c' = IF k.sess.on THEN [k EXCEPT !.poll = NoPoll]
               ELSE SchedulePollForChange([CancelWork(k) EXCEPT !.phase = "idle"], ax)  \* asks again once the text changes
    /\ hist' = [hist EXCEPT !.typed = @ + 1, !.last = "return"]
    /\ \/ UNCHANGED <<field, pend, ime>>
       \/ field # <<>> /\ Edit(<<>>)


\* The user clicks at the caret without typing (notePointerDown): the text and caret stay, a ghost
\* already shown stays, and CaretTypingGate closes until the next key, so a request asked for
\* afterwards (a used-up session, a field that changed under the ghost, a poll's ceiling) starts nothing.
PlaceCaret ==
    /\ CaretPlacing
    /\ hist.places < 1
    /\ c' = [c EXCEPT !.typed = FALSE]
    /\ hist' = [hist EXCEPT !.places = @ + 1, !.last = "place"]
    /\ UNCHANGED <<field, ax, pend, ime>>

\* The user deletes the last character (a text mutation with no characters): the session
\* cannot advance, so it is invalidated; no speculation (no character to speculate on).
Backspace ==
    /\ Backspaces
    /\ hist.typed < MaxTyped
    /\ Len(field) > 1
    /\ Edit(Pre(field, Len(field) - 1))
    /\ UNCHANGED ax
    /\ ime.comp = <<>>
    /\ hist' = [hist EXCEPT !.typed = @ + 1, !.last = "delete"]
    /\ LET k == [OpenedTyping EXCEPT !.armed = FALSE, !.queued = FALSE, !.tit = TitDelete(c.tit, ax)]
       IN c' = SchedulePoll(IF k.sess.on THEN Invalidate(k) ELSE Retire(CancelWork(k)), ax)

\* Tab. The accept tap routes it to the coordinator only while a ghost shows or the window
\* is open; otherwise the host gets it (and the coordinator sees navigation).
Tab ==
    /\ hist.tabs < MaxTabs
    /\ ime.comp = <<>>                 \* the input method takes keys while it composes
    /\ UNCHANGED ax
    /\ IF ReturnInTransit(c, ax)
       THEN \* acceptSuggestion hands it to the host: it is meant for what Return left
            /\ c' = PassThrough(Opened)
            /\ UNCHANGED <<field, pend, ime>>
            /\ hist' = [hist EXCEPT !.tabs = @ + 1, !.hostTabs = @ + 1, !.last = "tab"]
       ELSE IF ~c.ov.vis /\ ~c.armed
       THEN /\ c' = IF c.sess.on THEN Invalidate(Opened) ELSE Opened
            /\ UNCHANGED <<field, pend, ime>>
            /\ hist' = [hist EXCEPT !.tabs = @ + 1, !.hostTabs = @ + 1, !.last = "tab",
                                    !.notes = @ \cup (IF c.sess.on THEN {"HostTabWithHiddenSession"} ELSE {})]
       ELSE LET r == AcceptWord(Opened, ax)
            IN /\ Len(field) + Len(r.ins) <= MaxAbs
               /\ c' = r.k
               /\ IF r.ins = <<>> THEN UNCHANGED <<field, pend, ime>> ELSE InsertEdit(r.ins)
               /\ hist' = [Note(hist, r.viol) EXCEPT !.tabs = @ + 1, !.last = "tab",
                                                    !.hostTabs = @ + (IF r.consumed THEN 0 ELSE 1)]

\* The host publishes some of its text (in order) and the focus tracker reports the new
\* snapshot: handleFocusSnapshotChange -> handleSupportedSnapshot.
Publish ==
    /\ pend # <<>>
    /\ \E n \in 1..Len(pend) :
         /\ ax' = pend[n]
         /\ pend' = Drop(pend, n)
         /\ ime' = [ime EXCEPT !.axm = ime.pendm[n], !.pendm = Drop(ime.pendm, n)]
         /\ LET t0 == TitObserve(c.tit, pend[n])
                retShown == AwaitsReturn(c.tit) /\ ~AwaitsReturn(t0)   \* this publish shows what Return did
                c0 == [c EXCEPT !.tit = t0, !.lag = IF retShown THEN Settled ELSE c.lag] IN
            c' = IF HostReportsMarked /\ ime.pendm[n]
                 THEN Hold(c0)                         \* updateHostMarkedTextHold
                 ELSE LET k1 == IF ~c0.hold THEN c0
                                ELSE IF c0.sess.on THEN [c0 EXCEPT !.hold = FALSE]
                                ELSE IF (FixReleaseAwait /\ Drop(pend, n) # <<>>)
                                        \/ (ContentPlacement /\ InTransit(c0.tit, pend[n]))
                                THEN SchedulePoll([c0 EXCEPT !.hold = FALSE], pend[n])
                                ELSE Schedule([c0 EXCEPT !.hold = FALSE])   \* the release asks again
                      IN IF k1.typ.on /\ ~TypAccepts(k1.typ, pend[n])
                         THEN RestartTyp(k1, pend[n])           \* handleSupportedSnapshot
                         ELSE IF ContentPlacement /\ k1.sess.on /\ InTransit(c0.tit, pend[n])
                         THEN \* a text the field only passes through on its way: not reconciled; a
                              \* ghost hidden meanwhile comes back at the session's own caret
                              IF ~k1.ov.vis /\ ~k1.hold /\ ~Exhausted(k1.sess)
                              THEN Present(k1, Rem(k1.sess), k1.sess.base \o Pre(k1.sess.full, k1.sess.consumed))
                              ELSE k1
                         ELSE ReconcileActive(k1, pend[n])
    /\ UNCHANGED <<field, hist>>

-----------------------------------------------------------------------------
(* Asynchronous coordinator callbacks *)

\* schedulePostInsertionRefresh: 30 ms after an insert, refresh and reconcile.
PostInsertionRefresh ==
    /\ c.pir
    /\ c' = ReconcileActive([c EXCEPT !.pir = FALSE], ax)
    /\ UNCHANGED <<field, ax, pend, ime, hist>>

\* revealFollowingWords: the user stopped typing for typingPauseBeforeFollowingWords. The held
\* suggestion shows its whole window again, re-presented by reconciling it.
RevealWords ==
    /\ c.nw
    /\ LET k == [c EXCEPT !.nw = FALSE, !.sess = IF c.sess.on THEN [c.sess EXCEPT !.nw = FALSE] ELSE c.sess]
       IN c' = IF c.sess.on /\ Rem(k.sess) # Rem(c.sess) THEN ReconcileActive(k, ax) ELSE k
    /\ UNCHANGED <<field, ax, pend, ime, hist>>

\* armPostExhaustionAcceptance's backstop timer (0.8 s).
WindowExpires ==
    /\ c.armed
    /\ c' = [c EXCEPT !.armed = FALSE, !.queued = FALSE]
    /\ hist' = [hist EXCEPT !.notes = @ \cup (IF c.queued THEN {"QueuedTabExpired"} ELSE {})]
    /\ UNCHANGED <<field, ax, pend, ime>>

\* inFlightRequestCovers: the request in flight (or parked) was built for exactly this text.
Req(k) == IF k.dec.on THEN k.dec.anchor ELSE IF k.parked.on THEN k.parked.anchor ELSE NoText
Covers(k) == Req(k) # NoText /\ Fit(<<>>, Req(k), ax, Target(k.tit, ax)) = [k |-> "fits", n |-> 0]

\* giveUpOnTextInTransit: stop waiting for what is in transit. A Return among it that never
\* showed leaves the field as it reads now as Return's answer: the session is judged against it
\* with no lag excused.
GiveUpOnTransit(k) ==
    LET k0 == [k EXCEPT !.tit = NoTit]
    IN IF AwaitsReturn(k.tit) /\ k.sess.on THEN ReconcileActive([k0 EXCEPT !.lag = Settled], ax) ELSE k0

\* pollForHostPublish: once the snapshot moved past the baseline, schedule; at the ceiling
\* (nothing published), schedule anyway.
PollTick ==
    /\ c.poll.on
    /\ SlowHost \/ (ax # c.poll.base /\ ~(ContentPlacement /\ InTransit(c.tit, ax))) \/ pend = <<>>
    /\ FixPollBaseline => pend = <<>>
    /\ LET published == ax # c.poll.base /\ ~(ContentPlacement /\ InTransit(c.tit, ax))
           k == IF published THEN [c EXCEPT !.poll = NoPoll]
                ELSE GiveUpOnTransit([c EXCEPT !.poll = NoPoll])   \* the ceiling gives up on it
           t == k.typ
       IN IF ~published /\ c.poll.change
          THEN \* abandonAtCeiling: the text never changed, so nothing is asked for
               c' = [c EXCEPT !.poll = NoPoll, !.armed = FALSE, !.queued = FALSE]
          ELSE IF t.on /\ t.typed # <<>> /\ TypAccepts(t, ax)
          THEN \* keepTypingPredictionAfterHostPublish: replay the latest partial at the new caret
               c' = IF ~t.final /\ t.lout # <<>>
                    THEN [k EXCEPT !.pq = [on |-> TRUE, out |-> t.lout, genOK |-> FALSE, spec |-> FALSE],
                                   !.drainSched = TRUE]
                    ELSE k
          ELSE IF ContentPlacement /\ published /\ Covers(k)
          THEN c' = k                                \* the request in flight was built for this text
          ELSE IF ax # c.poll.base /\ BetPaid(k, ax)
          THEN \* the publish matches the speculation: keep it; replay a parked result
               c' = IF k.bet.k = "parked" THEN [k EXCEPT !.replay = TRUE] ELSE k
          ELSE c' = Schedule(k)
    /\ UNCHANGED <<field, ax, pend, ime, hist>>

\* generateFromCurrentFocus after the debounce.
StartGeneration ==
    /\ c.deb
    /\ LET k == [c EXCEPT !.deb = FALSE]
           i == CacheMatch(k, ax)
       IN IF AxMarked THEN c' = Hold(k)                    \* passesPreGenerationGates
          ELSE IF ~ShouldGenerate(ax)
          THEN c' = IF k.sess.on THEN ReconcileActive(k, ax) ELSE Retire(k)
          ELSE IF AnchorCache /\ i # 0
          THEN \* restoreSuggestionFromAnchorCache
               LET k1 == Materialize(k, ax)
                   e == k1.cache[i]
                   rem == Drop(e.full, Len(ax) - Len(e.pre))
                   a == k1.sess
               IN IF a.on /\ ax = a.base \o Pre(a.full, a.consumed)
                     /\ (FixRestoreKeep \/ IsPrefix(rem, Drop(a.full, a.consumed)))
                  THEN c' = [k1 EXCEPT !.phase = "ready"]       \* already on screen: keep it
                  ELSE \E d \in Presentations(ax, rem, TRUE) :
                         IF d.kind # "show" \/ Dismissed(k1, ax, d.text)
                         THEN c' = [k1 EXCEPT !.phase = "generating",
                                              !.dec = [on |-> TRUE, anchor |-> ax, genOK |-> TRUE,
                                                       out |-> <<>>, done |-> FALSE, spec |-> FALSE],
                                              !.fin = FALSE, !.rendered = NoText, !.pq = NoPartial]
                         ELSE LET k2 == StartCompletion(CancelRefill(k1), rem, d.text, ax, TRUE, d.wordOnly,
                                                        Estimated(rem), e.cont)
                                  s2 == k2.sess
                                  k3 == [k2 EXCEPT !.rsrc = IF s2.open /\ e.cont THEN s2.full ELSE NoText,
                                                   !.phase = "ready"]
                                  k4 == IF FixRefillOnShow THEN RefillIfLow(k3, s2) ELSE k3
                              IN c' = Present(k4, Rem(s2), ax)
          ELSE LET k1 == Materialize(k, ax)
               IN c' = [k1 EXCEPT !.phase = "generating",
                                  !.typ = IF PredictAhead /\ k1.bet.k = "idle"
                                          THEN [on |-> TRUE, ctx |-> ax, typed |-> <<>>, final |-> FALSE,
                                                latest |-> NoText, lout |-> <<>>, behind |-> FALSE,
                                                deliver |-> FALSE, out |-> <<>>]
                                          ELSE NoTyp,
                                  !.dec = [on |-> TRUE, anchor |-> ax, genOK |-> TRUE,
                                           out |-> <<>>, done |-> FALSE, spec |-> FALSE],
                                  !.fin = FALSE, !.rendered = NoText, !.pq = NoPartial]
    /\ UNCHANGED <<field, ax, pend, ime, hist>>

\* The model decodes one more token and reports the partial: receiveTypingPartial ->
\* queueStreamedPartial (latest wins, one drain per runloop turn).
DecodeToken ==
    /\ c.dec.on /\ ~c.dec.done
    /\ Len(c.dec.out) < Budget
    /\ \E tok \in Vocab :
         LET out == Append(c.dec.out, tok)
             k == [c EXCEPT !.dec.out = out]
             t == k.typ
             text == LiveAdjusted(Concat(out), k.dec.anchor)
             queued == IF k.fin THEN k
                       ELSE [k EXCEPT !.pq = [on |-> TRUE, out |-> out, genOK |-> k.dec.genOK, spec |-> k.dec.spec],
                                      !.drainSched = TRUE]
         IN IF ~t.on \/ t.final THEN c' = queued
            ELSE IF t.latest # NoText /\ ~IsPrefix(t.latest, text) THEN c' = queued   \* out of order
            ELSE IF IsPrefix(t.typed, text) \/ IsPrefix(text, t.typed)
            THEN c' = [queued EXCEPT !.typ.latest = text, !.typ.lout = out,
                                     !.typ.behind = IF IsPrefix(t.typed, text) THEN FALSE ELSE t.behind]
            ELSE c' = RestartTyp(k, ax)          \* "Model output diverged from typed text"
    /\ UNCHANGED <<field, ax, pend, ime, hist>>

\* The decode stops: at its budget, or early because the model ended the text.
DecodeDone ==
    /\ c.dec.on /\ ~c.dec.done
    /\ c' = [c EXCEPT !.dec.done = TRUE]
    /\ UNCHANGED <<field, ax, pend, ime, hist>>

\* drainStreamedPartial -> applyStreamedPartial (streaming off: a word shows once complete).
DrainPartial ==
    /\ c.drainSched
    /\ LET k == [c EXCEPT !.drainSched = FALSE, !.pq = NoPartial]
           p == c.pq
           live == ax
           k0 == Materialize(k, live)
           raw == IF p.on THEN Concat(p.out) ELSE <<>>
           t == k.typ
           \* rebasedStreamedPartial. With a typing candidate: only once the host published exactly
           \* the typed path, and past the typed letters (TypingPredictionCandidate.rebased).
           \* Without: the live generation, or the bet's own request once the live text reads what
           \* it speculated (coversStreamedPartial).
           reqText == LiveAdjusted(raw, IF t.on THEN t.ctx ELSE live)
           anchor0 == IF c.dec.on THEN c.dec.anchor ELSE live
           ptg == Target(k.tit, live)
           pfit == Fit(LiveAdjusted(raw, anchor0), anchor0, live, ptg)
           pn == IF pfit.k = "fits" THEN pfit.n ELSE 0
           pok == c.dec.on /\ (pfit.k = "fits"
                               \/ (ptg.k = "reads" /\ live = anchor0 /\ IsPrefix(live, ptg.t)))
                  /\ ~(pn > 0 /\ AllSpace(Drop(LiveAdjusted(raw, anchor0), pn)))
           presented == IF t.on THEN Drop(reqText, Len(t.typed))
                        ELSE IF ContentPlacement /\ ~(p.genOK /\ live = k.lastSig)
                        THEN Drop(LiveAdjusted(raw, IF c.dec.on THEN c.dec.anchor ELSE live), pn)
                        ELSE reqText
           current == p.on /\
                      IF t.on THEN TypPublished(t, live) /\ IsPrefix(t.typed, reqText)
                                   /\ ~(t.typed # <<>> /\ AllSpace(presented))
                      ELSE IF ContentPlacement THEN (p.genOK /\ live = k.lastSig) \/ pok
                      ELSE (p.genOK /\ live = k.lastSig) \/ (p.spec /\ BetPaid(k, live))
           spaced == LiveAdjusted(presented, live)
           pspans == IF t.on THEN DropSpans(Spans(p.out), Len(t.typed))
                     ELSE IF ContentPlacement /\ ~(p.genOK /\ live = k.lastSig) THEN DropSpans(Spans(p.out), pn)
                     ELSE Spans(p.out)
           a0 == k0.sess
       IN IF ~p.on \/ k.fin \/ ~(UnitModule \/ HasCompleteFirstWord(raw)) \/ ~current
          THEN c' = k0
          ELSE IF FixPartialTyped /\ k0.swid = "cur" /\ a0.on /\ a0.consumed > 0
          THEN \* the stream's own session, partly typed through: grow it in place
               LET buf == CompletedBuffered(LiveAdjusted(raw, a0.base), a0.consumed)
               IN IF Len(buf) > Len(a0.full) /\ IsPrefix(a0.full, buf)
                  THEN LET ext == ExtendingPrediction(a0, buf, Drop(Covering(Len(buf), Spans(p.out)), Len(a0.sp)), TRUE)
                           k1 == [k0 EXCEPT !.sess = ext]
                       IN c' = IF Rem(ext) # k0.ov.text
                               THEN Present(k1, Rem(ext), ext.base \o Pre(ext.full, ext.consumed)) ELSE k1
                  ELSE c' = k0
          ELSE \E d \in Presentations(live, spaced, FALSE) :
                 IF d.kind # "show" THEN c' = k0
                 ELSE LET buffered == Buffered(spaced, d.text, FALSE)
                          cand == MkSession(live, buffered,
                                            IF d.wordOnly \/ buffered # d.text THEN Len(d.text) ELSE -1,
                                            pspans, TRUE, 0, -1)
                          visible == Rem(cand)
                          a == k0.sess
                          grows == a.on /\ Rem(a) = visible /\ Len(buffered) > Len(a.full) /\ IsPrefix(a.full, buffered)
                          canRender == visible # <<>> /\
                                       (k0.rendered = NoText \/ (Len(visible) > Len(k0.rendered) /\ IsPrefix(k0.rendered, visible)))
                          ok == ~Dismissed(k0, live, d.text) /\
                                IF InstallRule THEN ContinuesShown(k0, cand) /\ (visible # <<>> \/ a.on)
                                ELSE canRender \/ grows
                      IN IF ~ok THEN c' = k0
                         ELSE LET k1 == StartCompletion(k0, spaced, d.text, live, FALSE, d.wordOnly, pspans, FALSE)
                                  k2 == [k1 EXCEPT !.swid = IF t.on /\ ~SessionTail THEN (IF FixTabKeepsStream THEN "typ" ELSE "none") ELSE "cur"]
                              IN IF InstallRule
                                 THEN c' = IF k2.ov.vis /\ k2.ov.text = Rem(k1.sess) THEN k2
                                           ELSE Present(k2, Rem(k1.sess), live)
                                 ELSE IF grows THEN c' = k2
                                 ELSE c' = Present([k2 EXCEPT !.rendered = Rem(k1.sess)], Rem(k1.sess), live)
    /\ UNCHANGED <<field, ax, pend, ime, hist>>

\* apply(result:) -> extendStreamedSession / presentFreshResult.
ApplyOut(kin, out, drop, genOK, spec, req) ==
       LET reached == Len(out) = Budget
           k == [kin EXCEPT !.fin = TRUE, !.pq = NoPartial]
           live == ax
           k0 == Materialize(k, live)
           text == LiveAdjusted(Drop(Concat(out), drop), live)
           ospans == DropSpans(Spans(out), drop)
           s == k0.sess
       IN IF c.swid = "cur" /\ s.on /\ s.consumed > 0
          THEN \* extendStreamedSession
               LET k1 == [k0 EXCEPT !.swid = "none"]
                   abs == req \o LiveAdjusted(Concat(out), req)
                   full == IF FixRebasedExtend /\ IsPrefix(s.base, abs) THEN Drop(abs, Len(s.base))
                           ELSE LiveAdjusted(Drop(Concat(out), drop), s.base)
               IN IF ~(Len(full) > Len(s.full) /\ IsPrefix(s.full, full))
                  THEN LET closed == IF FixStreamClose /\ full = s.full
                                     THEN [k1 EXCEPT !.sess.open = reached,
                                                     !.rsrc = IF reached THEN full ELSE k1.rsrc]
                                     ELSE k1
                           k2 == IF closed.sess.open = s.open THEN closed ELSE ReconcileActive(closed, live)
                           k3 == IF k2.sess.on THEN RefillIfLow(k2, k2.sess) ELSE k2
                       IN Finish(FinishWaiting(k3, live))
                  ELSE \E d \in Presentations(s.base, full, TRUE) :
                         IF d.kind # "show" THEN Finish(FinishWaiting(k1, live))
                         ELSE LET ext == [MkSession(s.base, full,
                                             IF d.wordOnly \/ d.text # full THEN Len(d.text) ELSE -1,
                                             Spans(out), reached, s.consumed,
                                             IF FixStreamFloor \/ InstallRule THEN FloorEnd(s) ELSE -1)
                                          EXCEPT !.nw = k1.nw]     \* through install, which applies the hold
                                  k2 == [k1 EXCEPT !.sess = ext,
                                                   !.rsrc = IF reached THEN full ELSE k1.rsrc,
                                                   !.phase = "ready"]
                                  k3 == RefillIfLow(ReconcileActive(k2, live), ext)
                              IN Finish(FinishWaiting(k3, live))
          ELSE IF ~BetPaid(k0, live) /\ k0.bet.k # "idle" /\ spec
          THEN \* the speculative request finished before the host published its text: park it
               /\ c' = [k0 EXCEPT !.bet = [k |-> "parked", exp |-> k0.bet.exp, out |-> out]]
               /\ UNCHANGED <<field, pend, ime, hist>>
          ELSE IF ~BetPaid(k0, live) /\ (~genOK \/ live # k.lastSig)
          THEN \* stale-drop: hide the ghost (the session stays), ask again
               Finish(Schedule(Hide(k0)))
          ELSE \E d \in Presentations(live, text, TRUE) :
                 IF d.kind # "show"
                 THEN Finish([Retire(k0) EXCEPT !.nothing = live])   \* discardEmptyResult / seam guard
                 ELSE IF Dismissed(k0, live, d.text)
                 THEN Finish(Retire(k0))          \* "this suggestion was explicitly dismissed"
                 ELSE LET k1 == CancelRefill([k0 EXCEPT !.bet = [k |-> "idle"],
                                                        !.poll = IF FixPaidPoll /\ BetPaid(k0, live) THEN NoPoll ELSE k0.poll])
                          k2 == StartCompletion(k1, text, d.text, live, TRUE, d.wordOnly, ospans, reached)
                          s2 == k2.sess
                          k3 == CacheRecord([k2 EXCEPT !.rsrc = IF s2.open THEN s2.full ELSE NoText, !.phase = "ready"],
                                            live, s2.full, s2.open)
                          k4 == IF FixRefillOnShow THEN RefillIfLow(k3, s2) ELSE k3
                      IN Finish(Flush(IF AxMarked THEN Hold(k4) ELSE Present(k4, Rem(s2), live)))

\* apply(result:) with SuggestionPlacement: the stream's own extension first, then a result for
\* the live generation as is, else by its text: parked while the field has not published what
\* it follows, rebased past what the user typed into it, or dropped as stale.
PlaceOut(kin, out, genOK, req) ==
    LET text == LiveAdjusted(Concat(out), req)
        f == Fit(text, req, ax, Target(kin.tit, ax))
        rawDrop == f.n + (Len(Concat(out)) - Len(text))
    IN IF (c.swid = "cur" /\ kin.sess.on /\ kin.sess.consumed > 0) \/ (genOK /\ ax = kin.lastSig)
       THEN ApplyOut(kin, out, 0, genOK, FALSE, req)
       ELSE IF f.k = "pending"
       THEN /\ c' = [kin EXCEPT !.parked = [on |-> TRUE, out |-> out, anchor |-> req],
                                !.fin = TRUE, !.pq = NoPartial]
            /\ UNCHANGED <<field, pend, ime, hist>>
       ELSE IF f.k = "fits" /\ f.n > 0 /\ AllSpace(Drop(text, f.n))
       THEN Finish(Schedule(Retire([kin EXCEPT !.poll = NoPoll])))
       ELSE IF f.k = "fits"
       THEN ApplyOut(Materialize([kin EXCEPT !.poll = NoPoll, !.parked = [on |-> FALSE]], ax), out, rawDrop, TRUE, FALSE, req)
       ELSE ApplyOut(kin, out, 0, FALSE, FALSE, req)                     \* stale-drop

\* apply(result:) for the finished generation.
ApplyResult ==
    /\ c.dec.on /\ c.dec.done
    /\ LET k == [c EXCEPT !.dec = NoDecode]
           t == c.typ
           text == LiveAdjusted(Concat(c.dec.out), c.dec.anchor)
       IN IF ~t.on /\ ContentPlacement
          THEN PlaceOut(k, c.dec.out, c.dec.genOK, c.dec.anchor)
          ELSE IF ~t.on
          THEN ApplyOut(k, c.dec.out, 0, c.dec.genOK, c.dec.spec, c.dec.anchor)
          \* finishTypingPrediction: the final answer must cover what was typed
          ELSE IF ~IsPrefix(t.typed, text)
          THEN /\ c' = RestartTyp(k, ax)
               /\ UNCHANGED <<field, pend, ime, hist>>
          ELSE IF t.typed = <<>> /\ ContentPlacement
          THEN PlaceOut([k EXCEPT !.typ = NoTyp], c.dec.out, c.dec.genOK, c.dec.anchor)
          ELSE IF t.typed = <<>>
          THEN ApplyOut([k EXCEPT !.typ = NoTyp], c.dec.out, 0, c.dec.genOK, c.dec.spec, c.dec.anchor)
          ELSE \* deliverTypingPredictionWhenReady: wait for the host to publish the typed path
               /\ c' = [k EXCEPT !.typ.final = TRUE, !.typ.latest = text, !.typ.deliver = TRUE,
                                  !.typ.out = c.dec.out, !.fin = TRUE, !.pq = NoPartial,
                                  !.dl = [on |-> TRUE, out |-> c.dec.out, text |-> text, typed |-> t.typed, ctx |-> t.ctx]]
               /\ UNCHANGED <<field, pend, ime, hist>>
    /\ UNCHANGED ax

\* deliverTypingPredictionWhenReady's 20 ms loop: once the host published exactly the typed path,
\* rebase the answer past the typed letters and apply it; a field that left the path restarts.
TypDeliver ==
    /\ c.dl.on
    /\ LET t == c.typ
           d == c.dl
           text == d.text
           reb == Drop(text, Len(d.typed))
       IN IF ~t.on
          THEN \* a Tab into the stream dropped the candidate (P3)
               IF FixDeliverAfterTab
               THEN ApplyOut([c EXCEPT !.dl = [on |-> FALSE]], d.out, 0, TRUE, FALSE, d.ctx)
               ELSE /\ c' = RestartTyp(c, ax)
                    /\ UNCHANGED <<field, pend, ime, hist>>
          ELSE IF ~TypAccepts(t, ax)
          THEN /\ c' = RestartTyp(c, ax)
               /\ UNCHANGED <<field, pend, ime, hist>>
          ELSE /\ TypPublished(t, ax)
               /\ IF AllSpace(reb)
                  THEN /\ c' = RestartTyp(c, ax)       \* restartReason: typing used it up
                       /\ UNCHANGED <<field, pend, ime, hist>>
                  ELSE ApplyOut(Materialize([c EXCEPT !.typ = NoTyp, !.poll = NoPoll, !.dl = [on |-> FALSE]], ax),
                                t.out, Len(t.typed) + (Len(Concat(t.out)) - Len(text)), TRUE, FALSE, t.ctx)
    /\ UNCHANGED ax

\* The typing candidate's expiry timer: the model stayed behind the typed letters past its
\* catch-up window (or, with a slow host, the publish did not come in time).
TypExpires ==
    /\ c.typ.on
    /\ c.typ.behind \/ (SlowHost /\ ~TypPublished(c.typ, ax)) \/ ~TypAccepts(c.typ, ax)
    /\ c' = RestartTyp(c, ax)
    /\ UNCHANGED <<field, ax, pend, ime, hist>>

\* noteUnknownEditInTransit's timer: an unknown edit not shown within the host's publish ceiling
\* is forgotten, and a parked result is tried again.
TransitCeiling ==
    /\ ContentPlacement /\ InTransit(c.tit, ax)
    /\ pend = <<>> \/ SlowHost                \* the host is given its ceiling to publish
    /\ c' = GiveUpOnTransit(c)
    /\ UNCHANGED <<field, ax, pend, ime, hist>>

\* replayParkedResultIfPublished: once nothing is in transit, a parked result is applied again.
ApplyParkedText ==
    /\ ContentPlacement /\ c.parked.on
    /\ ~InTransit(c.tit, ax)
    /\ PlaceOut([c EXCEPT !.parked = [on |-> FALSE]], c.parked.out, FALSE, c.parked.anchor)
    /\ UNCHANGED ax

\* The publish poll replays a parked speculative result (takeParked, then apply).
ApplyParked ==
    /\ c.replay /\ c.bet.k = "parked"
    /\ ApplyOut([c EXCEPT !.replay = FALSE, !.bet = [k |-> "await", exp |-> c.bet.exp]], c.bet.out, 0, FALSE, TRUE, c.bet.exp)
    /\ UNCHANGED ax

\* The refill decode returns n tokens (open when it ran to its budget): appendRefill.
RefillDone ==
    /\ c.rf.on
    /\ \E n \in 0..RefillMax : \E toks \in [1..n -> Vocab] :
         LET req == c.rf.req
             k == [c EXCEPT !.rf = NoRefill]
             a == k.sess
             text == Concat(toks)
             before == IF a.on THEN Rem(a) ELSE <<>>
         IN IF ~(a.on /\ a.base = req.base /\ a.full = req.full)
            THEN Finish(k)
            ELSE LET ext == ExtendingPrediction(a, a.full \o text, Spans(toks), n = RefillMax)
                     k1 == [k EXCEPT !.sess = ext, !.rsrc = ext.full]
                     k2 == IF Rem(ext) # before THEN ReconcileActive([k1 EXCEPT !.phase = "ready"], ax) ELSE k1
                     k3 == IF text # <<>> /\ k2.sess.on THEN RefillIfLow(k2, ext) ELSE k2
                 IN Finish(FinishWaiting(k3, ax))
    /\ UNCHANGED ax

-----------------------------------------------------------------------------
Next ==
    \/ \E ch \in TypeChars : TypeChar(ch)
    \/ \E ch \in TypeChars : ImeKey(ch)
    \/ ImeEnter
    \/ ImePick
    \/ PlainReturn
    \/ PlaceCaret
    \/ Backspace
    \/ Tab
    \/ Publish
    \/ PostInsertionRefresh
    \/ RevealWords
    \/ WindowExpires
    \/ PollTick
    \/ StartGeneration
    \/ DecodeToken
    \/ DecodeDone
    \/ DrainPartial
    \/ ApplyResult
    \/ ApplyParked
    \/ ApplyParkedText
    \/ TransitCeiling
    \/ TypDeliver
    \/ TypExpires
    \/ RefillDone

Spec == Init /\ [][Next]_vars

Constraint ==
    /\ Len(field) <= MaxAbs
    /\ (c.sess.on => Len(c.sess.base) + Len(c.sess.full) <= MaxAbs + Budget)

-----------------------------------------------------------------------------
(* Properties *)

\* Every Tab taken while a ghost shows inserts exactly the ghost's next unit; Tab never
\* inserts text that is not shown, and never reaches the host while a ghost shows.
TabTakesShownUnit == hist.viol = "none"

\* A shown ghost only grows: within one suggestion, every ghost extends the last one.
NoShrink == c.shrunk = <<>>

\* A suggestion the user is still following is never dropped because a snapshot lags.
NoFalseDrop == c.dropped = <<>>

\* The ghost is drawn at the user's caret. Until the host publishes what a Return did, the ghost
\* stays where it was (Dec 5: only Escape dismisses), so that stretch is exempt.
GhostAtCaret == c.ov.vis => (c.ov.anchor = field \/ ReturnInTransit(c, ax))

\* While the user types fast (the next-word hold is on), the ghost shows at most one unit.
OneUnitWhileTyping == (c.nw /\ c.ov.vis) => ChunkLen(c.ov.text) = Len(c.ov.text)

\* The ghost shows the session's current offer.
GhostIsOffer == c.ov.vis => (c.sess.on /\ c.ov.text = Rem(c.sess))

Pending ==
    \/ c.deb \/ c.dec.on \/ c.drainSched \/ c.rf.on \/ c.poll.on \/ c.pir \/ c.flush \/ c.replay
    \/ c.typ.on /\ c.typ.behind
    \/ c.parked.on
    \/ InTransit(c.tit, ax)
    \/ c.dl.on
    \/ pend # <<>>
    \/ c.nw                      \* the reveal after the typing pause is due

\* Once nothing is pending, a live suggestion is on screen with something to take, and the
\* pipeline does not still claim to be generating.
SettledShowsSession ==
    (~Pending /\ ~c.hold) => /\ (c.sess.on => (c.ov.vis /\ ~Exhausted(c.sess)))
                /\ c.phase \notin {"generating", "debouncing"}

\* Once settled, a one-unit ghost appears only when nothing more is buffered after it or the
\* next unit does not fit the token limit.
NoSettledOneUnit ==
    (~Pending /\ ~c.hold /\ c.sess.on /\ c.ov.vis) =>
        LET s == c.sess
            r == Rem(s)
            held == s.initVis >= 0 /\ s.consumed < s.initVis    \* a first offer kept to a word ending
        IN ~(ChunkLen(r) = Len(r) /\ ~AllSpace(Drop(s.full, ShownEnd(s))) /\ ~IsCut(s) /\ ~held)

\* Settled, no ghost covers an input method's composition the host reports.
NoGhostWhileComposing == (~Pending /\ HostReportsMarked /\ ime.comp # <<>>) => ~c.ov.vis

\* Settled after the user committed a composition (English with Return, or a Chinese
\* candidate), a suggestion is on screen, unless the model had nothing to say for this text.
CommitGetsSuggestion ==
    (~Pending /\ hist.last = "commit" /\ ime.comp = <<>> /\ ShouldGenerate(field))
        => ((c.sess.on /\ c.ov.vis) \/ c.nothing = field)

=============================================================================
