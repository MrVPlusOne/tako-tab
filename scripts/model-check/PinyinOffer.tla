---- MODULE PinyinOffer ----
EXTENDS Naturals
\* The web field and the input method report independently. The field can look accepted
\* even though the IME still owns a candidate. Space asks the IME to finish its session.
VARIABLES phase, field, dialog, ghost, tap, pastedOver, tailWitness, menu, web, pointer, shortcut, focus
vars == <<phase, field, dialog, ghost, tap, pastedOver, tailWitness, menu, web, pointer, shortcut, focus>>
Init == /\ phase = "search" /\ field = "base" /\ dialog = "closed" /\ ghost = FALSE /\ tap = FALSE
        /\ pastedOver = "none" /\ tailWitness = "none" /\ menu \in BOOLEAN /\ web \in BOOLEAN /\ pointer = FALSE /\ shortcut = FALSE /\ focus = "editor"
Owns(p, g) == p = "offer" \/ g
Evidence == (field \in {"marked", "segmented"} \/ (field = "literal" /\ dialog = "open") \/ (~web /\ field = "base"))
            /\ (~web \/ dialog = "open")
Publish == /\ phase # "done"
           /\ field' \in ({"base", "marked", "segmented", "literal", "committed", "hostPrediction", "unselectable", "partialSpelling"}
                         \cup (IF phase = "selecting" THEN {"selectedCandidate", "otherSelection"} ELSE {})
                         \cup (IF phase \in {"committing", "pasting"} THEN {"acceptedUnit"} ELSE {}))
           /\ dialog' \in {"open", "closed", "unavailable"}
           /\ UNCHANGED <<phase, ghost, tap, pastedOver, tailWitness, menu, web, pointer, shortcut, focus>>
SearchLands == /\ phase = "search"
               /\ phase' = IF menu /\ Evidence THEN "offer" ELSE IF web /\ menu THEN "awaitingHost" ELSE "done"
               /\ tap' = Owns(phase', ghost)
               /\ UNCHANGED <<field, dialog, ghost, pastedOver, tailWitness, menu, web, pointer, shortcut, focus>>
\* A decoded answer can arrive before Chrome's spelling or the candidate window. Late
\* verification only reveals it while the same composition is alive and all gates hold.
LateEvidence == /\ phase = "awaitingHost" /\ menu /\ Evidence
                /\ phase' = "offer" /\ tap' = TRUE
                /\ UNCHANGED <<field, dialog, ghost, pastedOver, tailWitness, menu, web, pointer, shortcut, focus>>
OrdinaryOverlayChanges == /\ ghost' = ~ghost /\ tap' = Owns(phase, ghost')
                          /\ UNCHANGED <<phase, field, dialog, ghost, pastedOver, tailWitness, menu, web, pointer, shortcut, focus>>
Accept == /\ phase = "offer" /\ tap /\ focus # "capture"
          /\ ~(focus = "returned" /\ field = "base" /\ dialog = "closed" /\ menu)
          /\ phase' = IF menu /\ Evidence THEN (IF web THEN "committing" ELSE "waiting") ELSE "done"
          /\ tap' = Owns(phase', ghost)
          /\ UNCHANGED <<field, dialog, ghost, pastedOver, tailWitness, menu, web, pointer, shortcut, focus>>
NewKeyOrFocus == /\ focus # "capture" /\ phase # "done" /\ phase' = "done" /\ tap' = ghost
                 /\ UNCHANGED <<field, dialog, ghost, pastedOver, tailWitness, menu, web, pointer, shortcut, focus>>
SelectCandidate == /\ phase = "committing" /\ field = "committed" /\ dialog = "closed"
                   /\ phase' = "selecting"
                   /\ UNCHANGED <<field, dialog, ghost, tap, pastedOver, tailWitness, menu, web, pointer, shortcut, focus>>
ConfirmTarget == /\ menu
                 /\ ((phase = "waiting" /\ field = "base") \/ (web /\ dialog = "closed" /\
                      ((phase = "committing" /\ field = "committed") \/ (phase = "selecting" /\ field = "selectedCandidate"))))
                 /\ pastedOver' = field /\ phase' = "pasting" /\ tap' = ghost
                 /\ UNCHANGED <<field, dialog, ghost, tailWitness, menu, web, pointer, shortcut, focus>>
ConfirmInsert == /\ phase \in {"committing", "pasting"} /\ field = "acceptedUnit" /\ (~web \/ dialog = "closed")
                 /\ tailWitness' = field /\ phase' = "done" /\ ghost' = TRUE /\ tap' = TRUE
                 /\ UNCHANGED <<field, dialog, pastedOver, menu, web, pointer, shortcut, focus>>
MenuChanges == /\ menu' = ~menu
               /\ UNCHANGED <<phase, field, dialog, ghost, tap, pastedOver, tailWitness, web, pointer, shortcut, focus>>
SystemShortcut == /\ shortcut' = ~shortcut
                  /\ UNCHANGED <<phase, field, dialog, ghost, tap, pastedOver, tailWitness, menu, web, pointer, focus>>
\* A physical pointer-down also starts a screenshot rectangle. Only a subsequent field
\* change proves the caret has moved. Pending writes still abort immediately on a click.
PointerDown == /\ pointer' = ~pointer
               /\ phase' = IF phase \in {"waiting", "committing", "selecting", "pasting", "search", "awaitingHost"} THEN "done" ELSE phase
               /\ tap' = Owns(phase', ghost)
               /\ UNCHANGED <<field, dialog, ghost, pastedOver, tailWitness, menu, web, shortcut, focus>>
\* Screenshot can take keyboard focus after its display-sized selection windows have closed.
\* A return to a different editor or an edited anchor discards the offer. Only a verified
\* return to the original field can take the shortcut for a composition macOS already cleared.
CaptureFocus == /\ phase = "offer" /\ focus \in {"editor", "returned"}
                /\ focus' = "capture"
                /\ UNCHANGED <<phase, field, dialog, ghost, tap, pastedOver, tailWitness, menu, web, pointer, shortcut>>
ReturnToOriginal == /\ focus = "capture" /\ focus' = "returned"
                    /\ field' \in {"base","marked","segmented","literal"} /\ dialog' \in {"open","closed","unavailable"}
                    /\ UNCHANGED <<phase, ghost, tap, pastedOver, tailWitness, menu, web, pointer, shortcut>>
\* A known original editor can publish the IME's edited preedit after capture.
\* The previous offer loses Tab before the search for that spelling may present one.
ReturnWithEditedSpelling == /\ focus = "capture" /\ web /\ focus' = "returned"
                           /\ field' = "segmented" /\ dialog' = "open" /\ phase' = "search" /\ tap' = ghost
                           /\ UNCHANGED <<ghost, pastedOver, tailWitness, menu, web, pointer, shortcut>>
ReturnElsewhere == /\ focus = "capture" /\ focus' = "elsewhere" /\ phase' = "done" /\ tap' = ghost
                   /\ UNCHANGED <<field, dialog, ghost, pastedOver, tailWitness, menu, web, pointer, shortcut>>
PasteAtRestoredCaret == /\ phase = "offer" /\ tap /\ focus = "returned" /\ field = "base" /\ dialog = "closed" /\ menu
                        /\ phase' = "pasting" /\ pastedOver' = "restoredBase" /\ tap' = ghost
                        /\ UNCHANGED <<field, dialog, ghost, tailWitness, menu, web, pointer, shortcut, focus>>
Next == CaptureFocus \/ ReturnWithEditedSpelling \/ ReturnToOriginal \/ ReturnElsewhere \/ PasteAtRestoredCaret \/ PointerDown \/ MenuChanges \/ SystemShortcut \/ Publish \/ SearchLands \/ LateEvidence \/ OrdinaryOverlayChanges \/ Accept \/ NewKeyOrFocus \/ SelectCandidate \/ ConfirmTarget \/ ConfirmInsert
MenuForOfferAndAccept == [][((phase \in {"search", "awaitingHost"} /\ phase' = "offer") \/ (phase = "offer" /\ phase' \in {"waiting", "committing"})) => menu]_vars
LateOfferRequiresEvidence == [][(phase = "awaitingHost" /\ phase' = "offer") => Evidence]_vars
NoAcceptForHostPrediction == [][(phase = "offer" /\ phase' \in {"waiting", "committing"}) => field # "hostPrediction"]_vars
PartialSpellingCannotOffer == [][(field = "partialSpelling" /\ phase \in {"search","awaitingHost","offer"})
                              => ~(phase' \in {"committing","waiting"} \/ (phase # "offer" /\ phase' = "offer"))]_vars
ScreenshotKeepsCard == [][(shortcut' # shortcut \/ (pointer' # pointer /\ phase = "offer")) => (phase' = phase /\ tap' = tap)]_vars
WebEditsOnlyAfterIMEClosed == [][(web /\ (pastedOver' # pastedOver \/ tailWitness' # tailWitness \/ (phase' = "selecting" /\ phase # "selecting"))) => dialog = "closed"]_vars
CaptureFocusRetainsOffer == [][(phase = "offer" /\ focus' = "capture") => phase' = "offer"]_vars
CannotEditInScreenshot == focus = "capture" => phase = "offer"
RestoredPasteIsAnchored == [][(pastedOver' = "restoredBase" /\ pastedOver # pastedOver') =>
                             (field = "base" /\ focus = "returned" /\ dialog = "closed" /\ menu)]_vars
NoWebEscape == web => phase # "waiting"
VisibleCardOwnsTab == tap = Owns(phase, ghost)
PasteOnlyAtTarget == pastedOver \in {"none", "base", "restoredBase"} \/ (web /\ pastedOver \in {"committed", "selectedCandidate"})
TailOnlyAfterPublishedUnit == tailWitness \in {"none", "acceptedUnit"}
====
