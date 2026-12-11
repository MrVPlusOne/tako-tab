---- MODULE PinyinOffer ----
EXTENDS Naturals
\* The web field and the input method report independently. The field can look accepted
\* even though the IME still owns a candidate. Space asks the IME to finish its session.
VARIABLES phase, field, dialog, ghost, tap, pastedOver, tailWitness, menu, web, shortcut
vars == <<phase, field, dialog, ghost, tap, pastedOver, tailWitness, menu, web, shortcut>>
Init == /\ phase = "search" /\ field = "base" /\ dialog = "closed" /\ ghost = FALSE /\ tap = FALSE
        /\ pastedOver = "none" /\ tailWitness = "none" /\ menu \in BOOLEAN /\ web \in BOOLEAN /\ shortcut = FALSE
Owns(p, g) == p = "offer" \/ g
Evidence == (field \in {"marked", "segmented"} \/ (field = "literal" /\ dialog = "open") \/ (~web /\ field = "base"))
            /\ (~web \/ dialog = "open")
Publish == /\ phase # "done"
           /\ field' \in ({"base", "marked", "segmented", "literal", "committed", "hostPrediction", "unselectable"}
                         \cup (IF phase = "selecting" THEN {"selectedCandidate", "otherSelection"} ELSE {})
                         \cup (IF phase \in {"committing", "pasting"} THEN {"acceptedUnit"} ELSE {}))
           /\ dialog' \in {"open", "closed", "unavailable"}
           /\ UNCHANGED <<phase, ghost, tap, pastedOver, tailWitness, menu, web, shortcut>>
SearchLands == /\ phase = "search"
               /\ phase' = IF menu /\ Evidence THEN "offer" ELSE "done"
               /\ tap' = Owns(phase', ghost)
               /\ UNCHANGED <<field, dialog, ghost, pastedOver, tailWitness, menu, web, shortcut>>
OrdinaryOverlayChanges == /\ ghost' = ~ghost /\ tap' = Owns(phase, ghost')
                          /\ UNCHANGED <<phase, field, dialog, ghost, pastedOver, tailWitness, menu, web, shortcut>>
Accept == /\ phase = "offer" /\ tap
          /\ phase' = IF menu /\ Evidence THEN (IF web THEN "committing" ELSE "waiting") ELSE "done"
          /\ tap' = Owns(phase', ghost)
          /\ UNCHANGED <<field, dialog, ghost, pastedOver, tailWitness, menu, web, shortcut>>
NewKeyOrFocus == /\ phase # "done" /\ phase' = "done" /\ tap' = ghost
                 /\ UNCHANGED <<field, dialog, ghost, pastedOver, tailWitness, menu, web, shortcut>>
SelectCandidate == /\ phase = "committing" /\ field = "committed" /\ dialog = "closed"
                   /\ phase' = "selecting"
                   /\ UNCHANGED <<field, dialog, ghost, tap, pastedOver, tailWitness, menu, web, shortcut>>
ConfirmTarget == /\ menu
                 /\ ((phase = "waiting" /\ field = "base") \/ (web /\ dialog = "closed" /\
                      ((phase = "committing" /\ field = "committed") \/ (phase = "selecting" /\ field = "selectedCandidate"))))
                 /\ pastedOver' = field /\ phase' = "pasting" /\ tap' = ghost
                 /\ UNCHANGED <<field, dialog, ghost, tailWitness, menu, web, shortcut>>
ConfirmInsert == /\ phase \in {"committing", "pasting"} /\ field = "acceptedUnit" /\ (~web \/ dialog = "closed")
                 /\ tailWitness' = field /\ phase' = "done" /\ ghost' = TRUE /\ tap' = TRUE
                 /\ UNCHANGED <<field, dialog, pastedOver, menu, web, shortcut>>
MenuChanges == /\ menu' = ~menu
               /\ UNCHANGED <<phase, field, dialog, ghost, tap, pastedOver, tailWitness, web, shortcut>>
SystemShortcut == /\ shortcut' = ~shortcut
                  /\ UNCHANGED <<phase, field, dialog, ghost, tap, pastedOver, tailWitness, menu, web>>
Next == MenuChanges \/ SystemShortcut \/ Publish \/ SearchLands \/ OrdinaryOverlayChanges \/ Accept \/ NewKeyOrFocus \/ SelectCandidate \/ ConfirmTarget \/ ConfirmInsert
MenuForOfferAndAccept == [][((phase = "search" /\ phase' = "offer") \/ (phase = "offer" /\ phase' \in {"waiting", "committing"})) => menu]_vars
NoAcceptForHostPrediction == [][(phase = "offer" /\ phase' \in {"waiting", "committing"}) => field # "hostPrediction"]_vars
ScreenshotKeepsCard == [][(shortcut' # shortcut) => (phase' = phase /\ tap' = tap)]_vars
WebEditsOnlyAfterIMEClosed == [][(web /\ (pastedOver' # pastedOver \/ tailWitness' # tailWitness \/ (phase' = "selecting" /\ phase # "selecting"))) => dialog = "closed"]_vars
NoWebEscape == web => phase # "waiting"
VisibleCardOwnsTab == tap = Owns(phase, ghost)
PasteOnlyAtTarget == pastedOver \in {"none", "base"} \/ (web /\ pastedOver \in {"committed", "selectedCandidate"})
TailOnlyAfterPublishedUnit == tailWitness \in {"none", "acceptedUnit"}
====
