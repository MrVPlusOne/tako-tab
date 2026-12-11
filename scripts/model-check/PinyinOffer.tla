---- MODULE PinyinOffer ----
EXTENDS Naturals
\* The web field and the input method report independently. The field can look accepted
\* even though the IME still owns a candidate. Space asks the IME to finish its session.
VARIABLES phase, field, dialog, ghost, tap, pastedOver, tailWitness, menu, web, pointer, shortcut
vars == <<phase, field, dialog, ghost, tap, pastedOver, tailWitness, menu, web, pointer, shortcut>>
Init == /\ phase = "search" /\ field = "base" /\ dialog = "closed" /\ ghost = FALSE /\ tap = FALSE
        /\ pastedOver = "none" /\ tailWitness = "none" /\ menu \in BOOLEAN /\ web \in BOOLEAN /\ pointer = FALSE /\ shortcut = FALSE
Owns(p, g) == p = "offer" \/ g
Evidence == (field \in {"marked", "segmented"} \/ (field = "literal" /\ dialog = "open") \/ (~web /\ field = "base"))
            /\ (~web \/ dialog = "open")
Publish == /\ phase # "done"
           /\ field' \in ({"base", "marked", "segmented", "literal", "committed", "hostPrediction", "unselectable"}
                         \cup (IF phase = "selecting" THEN {"selectedCandidate", "otherSelection"} ELSE {})
                         \cup (IF phase \in {"committing", "pasting"} THEN {"acceptedUnit"} ELSE {}))
           /\ dialog' \in {"open", "closed", "unavailable"}
           /\ UNCHANGED <<phase, ghost, tap, pastedOver, tailWitness, menu, web, pointer, shortcut>>
SearchLands == /\ phase = "search"
               /\ phase' = IF menu /\ Evidence THEN "offer" ELSE IF web /\ menu THEN "awaitingHost" ELSE "done"
               /\ tap' = Owns(phase', ghost)
               /\ UNCHANGED <<field, dialog, ghost, pastedOver, tailWitness, menu, web, pointer, shortcut>>
\* A decoded answer can arrive before Chrome's spelling or the candidate window. Late
\* verification only reveals it while the same composition is alive and all gates hold.
LateEvidence == /\ phase = "awaitingHost" /\ menu /\ Evidence
                /\ phase' = "offer" /\ tap' = TRUE
                /\ UNCHANGED <<field, dialog, ghost, pastedOver, tailWitness, menu, web, pointer, shortcut>>
OrdinaryOverlayChanges == /\ ghost' = ~ghost /\ tap' = Owns(phase, ghost')
                          /\ UNCHANGED <<phase, field, dialog, ghost, pastedOver, tailWitness, menu, web, pointer, shortcut>>
Accept == /\ phase = "offer" /\ tap
          /\ phase' = IF menu /\ Evidence THEN (IF web THEN "committing" ELSE "waiting") ELSE "done"
          /\ tap' = Owns(phase', ghost)
          /\ UNCHANGED <<field, dialog, ghost, pastedOver, tailWitness, menu, web, pointer, shortcut>>
NewKeyOrFocus == /\ phase # "done" /\ phase' = "done" /\ tap' = ghost
                 /\ UNCHANGED <<field, dialog, ghost, pastedOver, tailWitness, menu, web, pointer, shortcut>>
SelectCandidate == /\ phase = "committing" /\ field = "committed" /\ dialog = "closed"
                   /\ phase' = "selecting"
                   /\ UNCHANGED <<field, dialog, ghost, tap, pastedOver, tailWitness, menu, web, pointer, shortcut>>
ConfirmTarget == /\ menu
                 /\ ((phase = "waiting" /\ field = "base") \/ (web /\ dialog = "closed" /\
                      ((phase = "committing" /\ field = "committed") \/ (phase = "selecting" /\ field = "selectedCandidate"))))
                 /\ pastedOver' = field /\ phase' = "pasting" /\ tap' = ghost
                 /\ UNCHANGED <<field, dialog, ghost, tailWitness, menu, web, pointer, shortcut>>
ConfirmInsert == /\ phase \in {"committing", "pasting"} /\ field = "acceptedUnit" /\ (~web \/ dialog = "closed")
                 /\ tailWitness' = field /\ phase' = "done" /\ ghost' = TRUE /\ tap' = TRUE
                 /\ UNCHANGED <<field, dialog, pastedOver, menu, web, pointer, shortcut>>
MenuChanges == /\ menu' = ~menu
               /\ UNCHANGED <<phase, field, dialog, ghost, tap, pastedOver, tailWitness, web, pointer, shortcut>>
SystemShortcut == /\ shortcut' = ~shortcut
                  /\ UNCHANGED <<phase, field, dialog, ghost, tap, pastedOver, tailWitness, menu, web, pointer>>
\* A physical pointer-down also starts a screenshot rectangle. Only a subsequent field
\* change proves the caret has moved. Pending writes still abort immediately on a click.
PointerDown == /\ pointer' = ~pointer
               /\ phase' = IF phase \in {"waiting", "committing", "selecting", "pasting", "search", "awaitingHost"} THEN "done" ELSE phase
               /\ tap' = Owns(phase', ghost)
               /\ UNCHANGED <<field, dialog, ghost, pastedOver, tailWitness, menu, web, shortcut>>
Next == PointerDown \/ MenuChanges \/ SystemShortcut \/ Publish \/ SearchLands \/ LateEvidence \/ OrdinaryOverlayChanges \/ Accept \/ NewKeyOrFocus \/ SelectCandidate \/ ConfirmTarget \/ ConfirmInsert
MenuForOfferAndAccept == [][((phase \in {"search", "awaitingHost"} /\ phase' = "offer") \/ (phase = "offer" /\ phase' \in {"waiting", "committing"})) => menu]_vars
LateOfferRequiresEvidence == [][(phase = "awaitingHost" /\ phase' = "offer") => Evidence]_vars
NoAcceptForHostPrediction == [][(phase = "offer" /\ phase' \in {"waiting", "committing"}) => field # "hostPrediction"]_vars
ScreenshotKeepsCard == [][(shortcut' # shortcut \/ (pointer' # pointer /\ phase = "offer")) => (phase' = phase /\ tap' = tap)]_vars
WebEditsOnlyAfterIMEClosed == [][(web /\ (pastedOver' # pastedOver \/ tailWitness' # tailWitness \/ (phase' = "selecting" /\ phase # "selecting"))) => dialog = "closed"]_vars
NoWebEscape == web => phase # "waiting"
VisibleCardOwnsTab == tap = Owns(phase, ghost)
PasteOnlyAtTarget == pastedOver \in {"none", "base"} \/ (web /\ pastedOver \in {"committed", "selectedCandidate"})
TailOnlyAfterPublishedUnit == tailWitness \in {"none", "acceptedUnit"}
====
