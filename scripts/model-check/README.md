# A TLA+ model of the suggestion state machine

`SuggestionSession.tla` models how a suggestion is shown, grown and taken while the user types.
TLC tries every interleaving of the asynchronous events in a small world and checks the rules
the product relies on. Rerun it after changing how suggestions are shown, grown, refilled,
streamed, speculated, restored or accepted (the `SuggestionCoordinator` extensions,
`SuggestionInteractionState`, `ActiveSuggestionSession`, `HostPublicationLag`, the reconciler or
the window). When the change alters one of those rules, change the model's matching operator
first: each one is named after the Swift function it models.

## What is modelled

One focused field with no text after the caret, and:

- **The user:** typing a character, Backspace, Tab (word acceptance), and Return outside an input
  method's composition (`PlainReturns`), which sends the text (the field empties) or does nothing
  (a single-line field, a key another app's UI took). The event tap sees each key before the host
  processes it. Only Escape dismisses a suggestion, so Return leaves the ghost until the host
  publishes what it did; until then a Tab goes to the host and a letter does not type through.
  With `CaretPlacing` the user may also click at the caret without typing: a suggestion already
  shown stays, but nothing is asked for again until the next key (`CaretTypingGate`; a click that
  moves the caret is a caret move, which is not modelled). The run starts right after the user
  typed the initial field, with a request pending.
- **The host:** it publishes its text to Accessibility later than the user sees it, version by
  version (`pend`), so the coordinator's snapshot can lag by several keys.
- **The coordinator**, one main-actor callback per action:
  - the debounce, generation and its decode partials (streaming off), and the final result
    (`apply`, `extendStreamedSession`, `presentFreshResult`);
  - refills, the host-publish poll, the post-insert refresh, the post-exhaustion Tab window and
    the stale-result drop;
  - speculative generation (typed keys and final accepts), with the bet's park and replay;
  - Predict Ahead's typing candidate: partial collection, rebase, delivery after the publish,
    expiry;
  - the anchor cache's record and restore, including keeping the suggestion already on screen.
- **The text rules:** the Tab unit, the window (`SuggestionWindow`), the shown floor and
  `install`, `remainingText` (with the next-word hold of "Only show the next word while typing fast":
  a typed key holds every suggestion, the one on screen included, to its next unit until a pause
  (`RevealWords`) or a Tab), the publication lag, the reconciler, and the seam guard's
  word-ending decision (spelling verdicts are free choices).

Text is a sequence of one-character strings over a tiny alphabet: `a b` (letters), space, `.`
(punctuation), `H h` (a Han character that starts a word, and one that continues it, standing in
for ICU segmentation) and `,` (CJK clause punctuation). The English and Chinese configurations
differ in the model's vocabulary and in the keys the user types.

With `Ime` on, letters typed with an input method build a composition that the field shows
after the committed text; Return commits it as English and Space picks a Chinese candidate. The
host publishes the composition and the commit as separate versions, with or without reporting
the marked range (`HostReportsMarked`), and the coordinator's marked-text hold, its release and the
dismissal memory are modelled.

Not modelled: the typo pause, history phrases and prepared continuations, text after the caret,
selection, focus changes, screen context, the presentation delay, full acceptance, and timing beyond
"this can happen before that".

## Properties

| Property | Meaning |
|---|---|
| `TabTakesShownUnit` | A Tab taken while a ghost shows inserts exactly the ghost's next unit (its leading space dropped only when the field already ends in one); Tab never inserts text that is not shown, and never reaches the host while a ghost shows. |
| `NoShrink` | Within one suggestion, every ghost shown extends the one before it, as absolute text (what is before the ghost plus the ghost). While the next-word hold is on, a ghost may be cut short of what was shown; the earlier ghost stays the floor, so every ghost after the hold must extend it again. |
| `OneUnitWhileTyping` | While the next-word hold is on (a key since the last pause or Tab), the ghost shows at most one unit. |
| `NoFalseDrop` | A suggestion the user is still following (the field is its anchor plus some of its text) is never dropped because a snapshot lags. A lost refill shows up here. |
| `GhostAtCaret` | The ghost is drawn right after the text the user sees, not at a stale caret, except while a Return's result is unpublished (the ghost stays where it was until then, by design). |
| `GhostIsOffer` | The ghost shows the session's current offer. |
| `SettledShowsSession` | Once nothing is pending, a live suggestion is on screen with something to take, and the pipeline does not claim to be generating. |
| `NoSettledOneUnit` | Once settled, a one-unit ghost appears only when nothing more is buffered after it, the next unit does not fit the token limit, or the first offer is deliberately a word ending. |
| `CommitGetsSuggestion` | Once settled after an input-method commit (English with Return, or a Chinese candidate), a suggestion shows, unless the model had nothing to say for that text. |
| `NoGhostWhileComposing` | Once settled, no ghost covers a composition the host reports. |

## Switches

Feature switches choose what a run includes: `Speculation`, `PredictAhead` (always on in the app), `AnchorCache`,
`Backspaces`, `PlainReturns`, `CaretPlacing`, `SlideNondet` (the overlay's slide may fail and fall back), `SeamNondet` and
`SlowHost` (the host may publish after the poll's ceiling), and `NextWordOnly` (the "Only show the next word while
typing fast" option, on by default in the app). Design switches choose the
restructured design: `UnitModule` (one text-unit module), `InstallRule` (one never-shrink rule),
`SessionTail` (the session owns where its next words come from) and `ContentPlacement` (one rule
decides where a result fits, by its text and the keys still in transit, `SuggestionPlacement` and
`TextInTransit`; it replaces the speculative bet, and with it `FixPollBaseline` and `FixSpecBase`).

Each `Fix…` switch is the fix for one counterexample TLC found. Turn one off and TLC finds that
bug again. `cex/<switch>.txt` keeps the trace that found it, printed by the model version of
that day (`InstallRule.txt` is the floor dropped by Predict Ahead's answer at a moved caret). Status as of the fork's main
at `8d948eef` (the restructuring, its input-method fixes, and content-addressed placement):

| Switch | The bug it fixes | In the code |
|---|---|---|
| `FixTypedLag` | Typing through the last shown word while more was coming left the lag settled, so a refill landing before the publish read "partially undone" and dropped the session and its refill. | yes |
| `FixCompleteAwait` | A suggestion that ended while the host owed text asked again at once, reading text without the user's last keys. | yes |
| `FixSessionCaret` | Words grown by a refill or a stream's end were drawn at the snapshot's caret, over the word just accepted. | yes |
| `FixInsertSpace` | Tab decided the unit's leading space from a lagging snapshot and glued words ("foobar"). | yes |
| `FixRefillOnShow` | An open result (or cache restore) whose window held back everything showed nothing and never refilled. | yes |
| `FixStreamFloor` | A stream's final result after typing dropped the shown floor. | yes (install rule) |
| `FixPartialTyped` | A partial after a typed-through letter restarted the ghost at the old caret; a Tab could duplicate the letter. | yes |
| `FixStreamClose` | A stream's final result that added nothing left the session open, so its last unit was never offered. | yes |
| `FixTypedPoll` | An earlier key's publish poll outlived Tab or typing into a kept stream and then cancelled it. | yes |
| `FixRestoreBlank` | The cache restored a remainder of only spaces: a ready session with nothing shown. | yes |
| `FixPaidPoll`, `FixRestoreKeep` | A paid-off speculation's poll asked again, and the restore preferred an older cached suggestion over the one on screen. | yes |
| `FixTabKeepsStream` | A Tab into a stream that had a typing candidate cancelled the stream (old design; `SessionTail` covers it). | yes (session tail) |
| `FixDeliverAfterTab` | A Tab while Predict Ahead's final answer waited for the publish cleared the candidate; the delivery loop then restarted and destroyed the session. | yes |
| `FixRebasedExtend` | Predict Ahead's final answer, rebased past typed letters, never extended its stream session (compared with the session's older anchor). | yes |
| `FixEnterCommit` | Return that commits an input method's composition was taken as a dismissal: the ghost went, its words were remembered as turned down, and nothing asked again. | yes (composition followed from the keyboard input source, so also for hosts that report no marked text; `EnterFixNeedsHold` models the earlier fix that needed a marked-text hold) |
| `FixHoldBlocksPresent` | During a marked-text hold, a refill or a stream's end drew the ghost over the composition, and a Tab (or a queued one) inserted a word nobody could see. | yes |
| `FixReleaseAwait` | The hold's release asked for a suggestion at once, with keys typed after the commit still unpublished. | yes (the release waits for keys in transit) |
| `FixImeSpace` | With no marked text reported, the Space that picks a Chinese candidate advanced a ghost that started with a space. | yes (composition followed from the keyboard input source) |
| `FixPollBaseline` | An earlier key's publish satisfied a later key's poll, so a suggestion was built one letter behind the caret. Needs freshness that counts the keys in transit. | yes (content placement: the poll waits for keys in transit) |
| `FixSpecBase` | Speculation built from a lagging snapshot paid off on an intermediate publish (a double letter). Needs the same freshness. | yes (content placement: speculation is built for the text in transit) |
| `FixHeldFloor` | A suggestion shown whole before the typing began kept every word through the next-word hold (the floor came after the cut), so more than one word showed while typing fast. With the fix the hold cuts after the floor, redraws the ghost at once, and keeps the floor from before the cut through typed letters and refills, so the words come back with the pause. | yes |

The configurations turn every fix on and `ContentPlacement` with it, so a run checks the code as it
is on main. `cex/ContentPlacement-*.txt` and `cex/Transit{RepeatedText,TwoUnknownEdits,PrefixOnTheWay}.txt`
are gaps of content placement that the code has since fixed; the last (a suggestion reconciled against
the Backspace's intermediate text and dropped) is fixed by not reconciling against any publish while
keys are in transit, which a ghost hidden meanwhile survives by being shown at the session's own caret.

## Running

Configurations: `MC_en.cfg` (English, token limit 1), `MC_en_L2.cfg` (English, token limit 2) and
`MC_zh.cfg` (Chinese), all with every feature on; `MC_ime.cfg` and `MC_ime_marked.cfg` (module
`MC_ime`: Chinese text with English committed through an input method, the host reporting no
marked text or reporting it).

The separate pinyin suggestion card is checked with `./run.sh PinyinOffer`. It interleaves field changes, keyboard shortcuts and Paste-menu availability with showing and
accepting the card. A native edit can paste once the host confirms that Escape cleared composition.
A search that finishes before the web editor publishes the spelling stays pending for the same
composition. It may show a card on a later publication only with verified evidence and a Paste command.
The screenshot tool can temporarily own focus after the rectangle is captured. Keeping a visible
offer through that transfer grants no edit there. If the identical editor returns at its original
bare caret and the IME has closed, Tab can paste the saved unit directly; a different document or
changed anchor retires the card.
A web edit commits the highlighted candidate with Space. The model varies the candidate dialog
independently of the field text, including failed AX reads. Replacing a committed homophone,
appending punctuation and releasing the tail all require positive evidence that the dialog closed. Screenshot shortcuts and the initial pointer-down for a region capture preserve the card. A subsequent field change can retire it. The ordinary tail starts
only after the host publishes the accepted text. The coordinator and live checks cover how the
input method actually reports its spelling and candidate window.

**Budget: at most about 1 CPU-hour per change, 10 in all.** Every counterexample so far appeared
within a minute on 4 cores; the long runs that found nothing cost almost all of the 60-80 CPU-hours
spent. Check a change with 1-2 minute local runs of the configurations it touches, with only the
features it involves switched on and small bounds, and reach for a long run only to answer a
specific question.

`run.sh` needs a Java 11 or later and `tla2tools.jar` from the
[TLA+ releases](https://github.com/tlaplus/tlaplus/releases):

```bash
export TLA2TOOLS=~/tools/tla2tools.jar
./run.sh MC_en -dumpTrace json /tmp/cex.json   # module MC_en with MC_en.cfg
./run.sh MC_en MC_en_L2                        # module MC_en with MC_en_L2.cfg
python3 trace.py /tmp/cex.json                 # a counterexample, one line per event
```

A counterexample usually appears within a minute. A run that finds none does not finish on a
laptop: with every feature on, the state space exceeds 100 million states. Run long checks on a
machine with more cores and memory instead: copy this directory there and run `run.sh` with
`TLC_WORKERS` and `TLC_HEAP` raised, then print its counterexample with `trace.py`. A trace line
shows the field, what the host published, the ghost drawn after its anchor, the session
(`base+[consumed|rest]`, its floor and first offer), the lag and pending work.

## Results (Dec 5, 2026)

The model found 15 counterexamples in the code before the restructuring (`ecffdf75`), two more in
the restructuring itself (the `FixDeliverAfterTab` and `FixRebasedExtend` rows) and five in
input-method composition (the `FixEnterCommit`, `FixHoldBlocksPresent`, `FixReleaseAwait` and
`FixImeSpace` rows). All of these are fixed in the code. Content-addressed placement then brought five
more: four fixed, one open (see Switches). With every fix
on and the restructured design modelled, 45-minute runs on a 128-core host explored 135M
(`MC_en`), 123M (`MC_en_L2`) and 109M (`MC_zh`) distinct states without a violation, without
finishing. This is bounded evidence: the field holds at most 5-6 characters, and a run explores at
most 2-3 Tabs and 2 keys.

Return stopped dismissing suggestions on Dec 5 (only Escape does). Modelling it found four
counterexamples in the first version, all fixed in the code: a Tab before the host showed what
Return did inserted the old ghost's word after a sent message (it now goes to the host); a letter
typed in that gap typed through the ghost (it now does not); an earlier key's publish poll reached
its ceiling while Return was unpublished and replaced the ghost on screen (Return retires it); and
a sent, emptied field read as the lag of a Tab insert not yet published, which kept the ghost on
the empty field (the publish that shows Return's result, or the ceiling giving up on it, is judged
with no lag excused). With `Backspaces` off, since the open counterexample above needs it and is
found first, 2.5-3-minute local runs of every configuration found no violation.

The next-word hold was modelled on Dec 8 (`NextWordOnly`, `RevealWords`, `OneUnitWhileTyping`).
With `FixHeldFloor` off, `MC_en_L2` finds a ghost shown whole that keeps two units after a typed
space within seconds (`cex/FixHeldFloor.txt`). With it on, 1-2-minute runs of every configuration
found no violation, after two more counterexamples were fixed in the same change: a stream's final
result built its session without the hold, and typing through a held word (then a Tab) lowered the
floor to the cut, so the words shown before the hold did not come back.

Since Dec 9 a Tab unit is a word with the punctuation and spaces that end it (`ChunkLen`, as
`SuggestionUnits.next`); before, punctuation and spaces led the next unit. A unit at the end of an
open buffer shows once it ends in a space or punctuation, and its tokens are counted without its
trailing spaces. Modelling it surfaced two counterexamples, both fixed in that change: a publish
skipped while keys were in transit (the shipped rule for the in-between text) left a ghost hidden by
an input method's hold hidden, and an armed Tab window accepted it unseen; and `NoShrink` compared a
new suggestion with a ghost whose session and work were already gone (the floor now resets when no
session is left). With those, 1-2-minute runs of every configuration found no violation.

Since Dec 10 a Tab types its unit's text in one key press and the spaces that end it on the space
bar (`InsertEdit`, as `SuggestionInserter.keystrokes`), because a host can drop the trailing space
of inserted text (Slack's canvas editor kept "new" of a pasted "new "). The host may then publish
the text before its spaces as a version of its own. 2.5-minute runs of every configuration found no
violation.
