---- MODULE PinyinOffer ----
EXTENDS Naturals
\* One composition beside the ordinary ghost. Native cancellation and web range selection
\* both need a host read-back. Web fields may never take the Escape route.
VARIABLES phase, field, dialog, ghost, tap, pastedOver, tailWitness, menu, web, shortcut
vars == <<phase, field, dialog, ghost, tap, pastedOver, tailWitness, menu, web, shortcut>>
Init == /\ phase = "search" /\ field = "base" /\ dialog = FALSE /\ ghost = FALSE /\ tap = FALSE
        /\ pastedOver = "none" /\ tailWitness = "none" /\ menu \in BOOLEAN /\ web \in BOOLEAN /\ shortcut = FALSE

Owns(p, g) == p = "offer" \/ g
Evidence == field \in {"marked", "segmented"} \/ (field = "literal" /\ dialog) \/ (~web /\ field = "base")
Publish == /\ phase # "done"
           /\ field' \in ({"base", "marked", "segmented", "literal", "committed", "hostPrediction", "unselectable"}
                         \cup (IF phase = "selecting" THEN {"selectedSpelling", "otherSelection"} ELSE {})
                         \cup (IF phase = "pasting" THEN {"acceptedUnit"} ELSE {}))
           /\ dialog' \in BOOLEAN
           /\ UNCHANGED <<phase, ghost, tap, pastedOver, tailWitness, menu, web, shortcut>>
SearchLands == /\ phase = "search"
               /\ phase' = IF menu /\ Evidence THEN "offer" ELSE "done"
               /\ tap' = Owns(phase', ghost)
               /\ UNCHANGED <<field, dialog, ghost, pastedOver, tailWitness, menu, web, shortcut>>
OrdinaryOverlayChanges == /\ ghost' = ~ghost /\ tap' = Owns(phase, ghost')
                          /\ UNCHANGED <<phase, field, dialog, pastedOver, tailWitness, menu, web, shortcut>>
Accept == /\ phase = "offer" /\ tap
          /\ phase' = IF menu /\ Evidence THEN (IF web THEN "selecting" ELSE "waiting") ELSE "done"
          /\ tap' = Owns(phase', ghost)
          /\ UNCHANGED <<field, dialog, ghost, pastedOver, tailWitness, menu, web, shortcut>>
NewKeyOrFocus == /\ phase # "done" /\ phase' = "done" /\ tap' = ghost
                 /\ UNCHANGED <<field, dialog, ghost, pastedOver, tailWitness, menu, web, shortcut>>
ConfirmTarget == /\ menu
                 /\ ((phase = "waiting" /\ field = "base") \/ (phase = "selecting" /\ field \in {"base", "selectedSpelling"}))
                 /\ pastedOver' = field /\ phase' = "pasting" /\ tap' = ghost
                 /\ UNCHANGED <<field, dialog, ghost, tailWitness, menu, web, shortcut>>
ConfirmInsert == /\ phase = "pasting" /\ field = "acceptedUnit"
                 /\ tailWitness' = field /\ phase' = "done" /\ ghost' = TRUE /\ tap' = TRUE
                 /\ UNCHANGED <<field, dialog, pastedOver, menu, web, shortcut>>
MenuChanges == /\ menu' = ~menu
               /\ UNCHANGED <<phase, field, dialog, ghost, tap, pastedOver, tailWitness, web, shortcut>>
SystemShortcut == /\ shortcut' = ~shortcut
                  /\ UNCHANGED <<phase, field, dialog, ghost, tap, pastedOver, tailWitness, menu, web>>
Next == MenuChanges \/ SystemShortcut \/ Publish \/ SearchLands \/ OrdinaryOverlayChanges \/ Accept \/ NewKeyOrFocus \/ ConfirmTarget \/ ConfirmInsert
MenuForOfferAndAccept == [][((phase = "search" /\ phase' = "offer") \/ (phase = "offer" /\ phase' \in {"waiting", "selecting"})) => menu]_vars
NoAcceptForHostPrediction == [][(phase = "offer" /\ phase' \in {"waiting", "selecting"}) => field # "hostPrediction"]_vars
ScreenshotKeepsCard == [][(shortcut' # shortcut) => (phase' = phase /\ tap' = tap)]_vars
NoWebEscape == web => phase # "waiting"
VisibleCardOwnsTab == tap = Owns(phase, ghost)
PasteOnlyAtTarget == pastedOver \in {"none", "base"} \/ (web /\ pastedOver = "selectedSpelling")
TailOnlyAfterPublishedUnit == tailWitness \in {"none", "acceptedUnit"}
====
