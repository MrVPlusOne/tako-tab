import AppKit
import ApplicationServices
import Foundation
import Logging

/// File overview:
/// Commits accepted suggestions back into the host app by synthesizing Unicode keyboard events.
/// This keeps acceptance simple and app-agnostic, while pairing with suppression to avoid loops.
///
/// `insert(_:)` commits a continuation: its text in one key press (or a paste while an input
/// method is active), and any spaces that end it as presses of the space bar (see `keystrokes(for:)`).
@MainActor
final class SuggestionInserter {
    private let suppressionController: InputSuppressionController

    private(set) var lastErrorMessage: String?

    /// Reads whether a composing IME (Japanese kana, Chinese pinyin, Korean hangul, ...) is currently
    /// active. Wired to `KeyboardInputSourceMonitor` in `CotabbyAppEnvironment`. When true, `insert(_:)`
    /// commits through an IME-safe channel (Accessibility write, then clipboard paste) instead of a
    /// synthetic keystroke, which an active input method would otherwise re-absorb into composition so
    /// the accept silently fails. Defaults to "no IME" so tests and previews need no wiring.
    var isComposingIMEActiveProvider: @MainActor () -> Bool = { false }

    /// In-flight state for the opt-in paste path. The user's real clipboard is snapshotted once and
    /// restored after the paste lands. While a restore is pending, a second paste must NOT re-snapshot
    /// (the pasteboard then holds OUR completion, which would leak back to the user), so overlapping
    /// pastes coalesce onto this single saved clipboard and reschedule the one pending restore.
    private var pendingPasteboardRestore: DispatchWorkItem?
    private var savedClipboardForRestore: [PasteboardItemSnapshot]?

    /// One pasteboard item's representations in the order its writer declared them. Order matters: a
    /// reader takes the first type it understands, so the writer lists its richest form first, and a
    /// restore that reorders them can paste plain text where the user copied rich text.
    private typealias PasteboardItemSnapshot = [(type: NSPasteboard.PasteboardType, data: Data)]

    /// Paste menu items located by `AXHelper.pasteMenuItem(forApplicationPID:)`, cached per app so
    /// repeat accepts skip the menu-bar walk. A cached item is validated by its `AXPress` result;
    /// a failure (menu rebuilt, app quit) evicts and re-walks once.
    private var cachedPasteMenuItems: [pid_t: AXUIElement] = [:]

    /// Virtual key code for the `V` key, used to synthesize Cmd-V in the paste insertion path.
    private static let vKeyCode: CGKeyCode = 0x09

    /// UserDefaults key (no UI) that routes long or multi-line completions through a clipboard paste
    /// instead of a synthetic Unicode keystroke. Default-off: paste touches the user's clipboard and
    /// its restore timing needs on-device validation, so it stays a hidden dogfood toggle until then.
    private static let pasteInsertionDefaultsKey = "cotabbyPasteInsertionEnabled"
    private static var isPasteInsertionEnabled: Bool {
        UserDefaults.standard.bool(forKey: pasteInsertionDefaultsKey)
    }

    /// How long to leave the completion on the pasteboard before restoring the user's clipboard. Long
    /// enough for the host to service Cmd-V (a busy Chromium page can take a couple hundred ms),
    /// short enough that the user's clipboard is theirs again almost immediately. Catalogued in
    /// `docs/POLLING_AND_DELAYS.md`; tune on device.
    private static let pasteboardRestoreDelay: TimeInterval = 0.3

    init(suppressionController: InputSuppressionController) {
        self.suppressionController = suppressionController
    }

    /// Commits the accepted suggestion and reports any insertion failure: its text through a paste
    /// or one Unicode key press, then any spaces that end it as presses of the space bar (see
    /// `keystrokes(for:)`).
    func insert(_ suggestion: String) -> Bool {
        let normalized = suggestion.replacingOccurrences(of: "\r", with: "")
        guard !normalized.isEmpty else {
            lastErrorMessage = "Suggestion was empty."
            CotabbyLogger.suggestion.warning("Insertion skipped: suggestion was empty after normalization")
            return false
        }
        let keystrokes = Self.keystrokes(for: normalized)
        var pressed = keystrokes[...]
        if let text = keystrokes.first, text.virtualKey != Self.spaceKeyCode, pasteIfPreferred(text.text) {
            pressed = pressed.dropFirst()
        }
        guard press(pressed) else { return false }
        lastErrorMessage = nil
        CotabbyLogger.suggestion.debug("Inserted \(normalized.count) characters (\(pressed.count) key presses)")
        return true
    }

    /// Pastes `text` when a key press would not land as literal text, or when the opt-in paste
    /// strategy asks for it. False when the text is still to be typed.
    private func pasteIfPreferred(_ text: String) -> Bool {
        // A composing IME (Japanese kana, Chinese pinyin, Korean hangul, ...) is active. A synthetic
        // Unicode keystroke would be re-absorbed into composition by the input method (the placeholder
        // keycode-0 event re-enters the IME) instead of landing as literal text, so the accepted
        // suggestion never commits and the session desyncs against the live field, which surfaced as
        // "Tab regenerates instead of accepting" for Japanese users. Commit via a clipboard paste:
        // Cmd-V is a command shortcut the app services directly, so the input method never touches it.
        // (An Accessibility `AXSelectedText` write was tried first and rejected: Chromium contenteditable
        // accepts the set, reports `.success`, then silently no-ops, so the text never lands and the
        // session desyncs exactly as before. Paste actually inserts there.) The clipboard is snapshotted
        // and restored around the paste; only the last-resort keystroke can still be swallowed. The
        // space bar presses that follow are passed through by an input method with nothing composed.
        if isComposingIMEActiveProvider() {
            if insertViaPaste(text) {
                CotabbyLogger.suggestion.debug("Pasted \(text.count) characters (IME active)")
                return true
            }
            let fallbackMessage = "IME-safe paste failed for \(text.count) characters; "
                + "falling back to a synthetic keystroke the input method may swallow"
            CotabbyLogger.suggestion.warning("\(fallbackMessage)")
        }

        // Paste path (opt-in): a long or multi-line completion is steadier as a clipboard paste in
        // apps that mishandle a big synthetic Unicode string. On any failure we fall through to the
        // reliable keystroke path, so paste is never worse than the default keystroke insert.
        guard InsertionStrategySelector.strategy(forChunk: text, pasteEnabled: Self.isPasteInsertionEnabled) == .paste,
              insertViaPaste(text) else {
            return false
        }
        CotabbyLogger.suggestion.debug("Pasted \(text.count) characters via clipboard paste")
        return true
    }

    /// Posts `keystrokes` in order, each as a key down and up carrying its text.
    private func press(_ keystrokes: ArraySlice<Keystroke>) -> Bool {
        var events: [(down: CGEvent, up: CGEvent)] = []
        for keystroke in keystrokes {
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: keystroke.virtualKey, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: keystroke.virtualKey, keyDown: false) else {
                lastErrorMessage = "Unable to create a synthetic keyboard event."
                CotabbyLogger.suggestion.error("Failed to create synthetic keyboard events for insertion")
                return false
            }
            let utf16CodeUnits = Array(keystroke.text.utf16)
            down.keyboardSetUnicodeString(stringLength: utf16CodeUnits.count, unicodeString: utf16CodeUnits)
            up.keyboardSetUnicodeString(stringLength: utf16CodeUnits.count, unicodeString: utf16CodeUnits)
            // Tag the synthetic events so both taps ignore them by identity. The observer also has a
            // countdown, but the consuming accept tap relies on this marker because these events
            // arrive with the placeholder `virtualKey: 0`, which would otherwise match an accept key
            // bound to keyCode 0.
            suppressionController.markSynthetic(down)
            suppressionController.markSynthetic(up)
            events.append((down, up))
        }
        suppressionController.registerSyntheticInsertion(expectedKeyDownCount: events.count)
        for event in events {
            event.down.post(tap: .cghidEventTap)
            event.up.post(tap: .cghidEventTap)
        }
        return true
    }

    /// One synthetic key press: the text it carries and the key it claims to be.
    struct Keystroke: Equatable {
        let text: String
        let virtualKey: CGKeyCode
    }

    /// Virtual key code of the space bar.
    private static let spaceKeyCode: CGKeyCode = 49

    /// The key presses that type `text`: the text up to its trailing spaces as one press, then one
    /// space-bar press per trailing space.
    ///
    /// A Tab unit ends with the space after its word ("report, "). Slack's canvas editor drops the
    /// trailing space of inserted text (measured Dec 10, 2026: a pasted "new " left "new" in a
    /// canvas comment, and the next Backspace removed the "w"), while a space typed on its own is
    /// kept, as in every editor. The ghost and the next Tab then disagreed with the field by that
    /// space: the rest of a suggestion was drawn against the word, and a space the user typed after
    /// it showed the ghost a space too far right. Pressing the space bar for those spaces is what
    /// the user's own typing does, so every host keeps them.
    static func keystrokes(for text: String) -> [Keystroke] {
        let body = text.reversed().drop(while: { $0 == " " })
        let trailingSpaces = text.count - body.count
        var keystrokes: [Keystroke] = []
        if !body.isEmpty {
            keystrokes.append(Keystroke(text: String(body.reversed()), virtualKey: 0))
        }
        keystrokes += Array(repeating: Keystroke(text: " ", virtualKey: spaceKeyCode), count: trailingSpaces)
        return keystrokes
    }

    func cancelInputMethodComposition() -> Bool {
        postCompositionKey(Self.escapeKeyCode)
    }

    func commitInputMethodCandidate() -> Bool {
        postCompositionKey(49) // kVK_Space
    }

    private func postCompositionKey(_ keyCode: CGKeyCode) -> Bool {
        guard let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) else {
            lastErrorMessage = "Unable to create an input-method key event."
            return false
        }
        keyDown.flags = []
        keyUp.flags = []
        // The input method needs the ordinary key route. Tag it so our tap does not treat it
        // as new user input and interrupt the acceptance it belongs to.
        suppressionController.registerSyntheticInsertion(expectedKeyDownCount: 1)
        suppressionController.markSynthetic(keyDown)
        suppressionController.markSynthetic(keyUp)
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        return true
    }

    func supportsCompositionPaste(in processIdentifier: Int32) -> Bool {
        // A disabled menu item can become enabled once the suggestion is on the clipboard, so
        // look for the command itself. Check again on the next composition if the host lacks it.
        if let item = cachedPasteMenuItems[processIdentifier],
           AXHelper.isCommandVMenuItem(item) {
            return true
        }
        let item = AXHelper.pasteMenuItem(forApplicationPID: processIdentifier)
        cachedPasteMenuItems[processIdentifier] = item
        return item != nil
    }

    func preparePinyinSelection(_ spelling: String, in field: FocusedInputSnapshot) -> PinyinTextSelection? {
        AXHelper.pinyinTextSelection(spelling, in: field)
    }

    func pasteOnly(_ text: String, into processIdentifier: Int32, while valid: () -> Bool) -> Bool {
        let normalized = text.replacingOccurrences(of: "\r", with: "")
        guard !normalized.isEmpty, insertViaPaste(normalized, requiringMenuIn: processIdentifier, while: valid) else {
            lastErrorMessage = "Paste failed for \(normalized.count) characters."
            return false
        }
        lastErrorMessage = nil
        return true
    }

    /// Virtual key code for Escape.
    private static let escapeKeyCode: CGKeyCode = 53

    /// Commits `text` by placing it on the pasteboard and synthesizing Cmd-V, then restoring the
    /// user's clipboard shortly after. Returns false (having already restored the clipboard) if any
    /// synthetic event could not be created, so the caller falls back to keystroke insertion. The
    /// Cmd-V is tagged synthetic the same way `insert(_:)` tags its keydown so the consuming tap
    /// ignores it.
    private func insertViaPaste(
        _ text: String, requiringMenuIn processIdentifier: Int32? = nil, while valid: () -> Bool = { true }
    ) -> Bool {
        let pasteboard = NSPasteboard.general
        // Snapshot the user's clipboard only when no restore is already pending. If one is (an
        // overlapping paste), the pasteboard currently holds our previous completion, so re-snapshotting
        // would save that and leak it back to the user; reuse the already-saved real clipboard.
        if pendingPasteboardRestore == nil {
            savedClipboardForRestore = Self.snapshotPasteboard(pasteboard)
        }
        let saved = savedClipboardForRestore ?? []

        pasteboard.clearContents()
        guard pasteboard.writeObjects([Self.completionPasteboardItem(for: text)]) else {
            pendingPasteboardRestore?.cancel()
            Self.restorePasteboard(saved, to: pasteboard)
            clearPendingPasteboardRestore()
            return false
        }
        let expectedChangeCount = pasteboard.changeCount

        // Preferred trigger: press the host's real Edit > Paste menu item via Accessibility. No key
        // event exists, so neither an active IME nor the HID modifier state machine can interfere.
        // Synthetic Cmd-V is the fallback, and it has a real failure mode this path avoids: observed
        // on-device, Cmd-V posted source-nil at the HID tap had its Command flag stripped (only Tab is
        // physically down during an accept), and re-posting at the annotated session tap with a
        // session source still never pasted in Chrome. The menu press drives the same paste command
        // those key events would have reached, one IPC hop earlier.
        if pressPasteMenuItem(requiring: processIdentifier, while: valid) {
            CotabbyLogger.suggestion.debug("Paste committed via Edit > Paste menu press")
        } else if processIdentifier != nil {
            // The input method has already been cleared. A disappearing host action or changed
            // focus must never turn this into a best-guess Cmd-V sent to a different target.
            pendingPasteboardRestore?.cancel()
            if pasteboard.changeCount == expectedChangeCount { Self.restorePasteboard(saved, to: pasteboard) }
            clearPendingPasteboardRestore()
            return false
        } else {
            // Fallback synthetic Cmd-V: session source + annotated session tap so the event's own
            // `.maskCommand` flag survives (the HID tap merges flags with live hardware state). The
            // suppression filter keeps the physically held accept key from interleaving during the post.
            let source = CGEventSource(stateID: .combinedSessionState)
            source?.setLocalEventsFilterDuringSuppressionState(
                [.permitLocalMouseEvents, .permitSystemDefinedEvents],
                state: .eventSuppressionStateSuppressionInterval
            )
            guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: Self.vKeyCode, keyDown: true),
                  let keyUp = CGEvent(keyboardEventSource: source, virtualKey: Self.vKeyCode, keyDown: false) else {
                pendingPasteboardRestore?.cancel()
                Self.restorePasteboard(saved, to: pasteboard)
                clearPendingPasteboardRestore()
                return false
            }
            keyDown.flags = .maskCommand
            keyUp.flags = .maskCommand
            suppressionController.markSynthetic(keyDown)
            suppressionController.markSynthetic(keyUp)
            suppressionController.registerSyntheticInsertion(expectedKeyDownCount: 1)
            keyDown.post(tap: .cgAnnotatedSessionEventTap)
            keyUp.post(tap: .cgAnnotatedSessionEventTap)
            CotabbyLogger.suggestion.debug("Paste committed via synthetic Cmd-V (no Paste menu item found)")
        }

        // Give the host time to service Cmd-V, then hand the clipboard back, but only if our completion
        // is still the thing on it. If the user copied something during the window, `changeCount`
        // advanced and we leave their new clipboard alone. An overlapping paste cancels this restore
        // and reschedules one for the same saved clipboard.
        pendingPasteboardRestore?.cancel()
        let restore = DispatchWorkItem { [weak self] in
            if NSPasteboard.general.changeCount == expectedChangeCount {
                Self.restorePasteboard(saved, to: NSPasteboard.general)
            }
            self?.clearPendingPasteboardRestore()
        }
        pendingPasteboardRestore = restore
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pasteboardRestoreDelay, execute: restore)
        return true
    }

    /// Presses the focused app's Edit > Paste menu item via Accessibility. The owning app is resolved
    /// from the focused element (not the frontmost app) so accessory panels that hold focus without
    /// frontmost status still target the right process. The located item is cached per pid; a cached
    /// press that fails (menu rebuilt, app relaunched into the same pid) evicts and re-walks once.
    private func pressPasteMenuItem(requiring expectedPID: Int32?, while valid: () -> Bool) -> Bool {
        guard let focusedElement = AXHelper.focusedElement(),
              let application = AXHelper.owningApplication(of: focusedElement) else {
            return false
        }
        let pid = application.processIdentifier
        guard expectedPID == nil || pid == expectedPID else { return false }
        if let cached = cachedPasteMenuItems[pid] {
            guard valid() else { return false }
            if AXUIElementPerformAction(cached, kAXPressAction as CFString) == .success {
                return true
            }
            cachedPasteMenuItems[pid] = nil
        }
        guard let item = AXHelper.pasteMenuItem(forApplicationPID: pid), valid(),
              AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else {
            return false
        }
        cachedPasteMenuItems[pid] = item
        return true
    }

    /// Clears the in-flight paste-restore bookkeeping once a restore has run (or been abandoned on a
    /// failure path), so the next paste snapshots the user's real clipboard afresh.
    private func clearPendingPasteboardRestore() {
        pendingPasteboardRestore = nil
        savedClipboardForRestore = nil
    }

    /// The pasteboard item that carries a completion for the paste insert. Besides the text it carries
    /// the nspasteboard.org transient and concealed markers, so clipboard managers do not record the
    /// completion into their history during the restore window: it is there only a few hundred
    /// milliseconds, and it was built from the user's typing and screen.
    static func completionPasteboardItem(for text: String) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        // Readers test for the marker's presence; its data is ignored, so an empty value is enough.
        for marker in ["org.nspasteboard.TransientType", "org.nspasteboard.ConcealedType"] {
            item.setData(Data(), forType: NSPasteboard.PasteboardType(marker))
        }
        return item
    }

    /// Captures every representation of every pasteboard item, in declared order, so the user's
    /// clipboard can be restored exactly, not just its plain-text form.
    private static func snapshotPasteboard(_ pasteboard: NSPasteboard) -> [PasteboardItemSnapshot] {
        (pasteboard.pasteboardItems ?? []).map { item in
            // One read per type: a promised (lazy) representation can be costly for the owning app
            // to produce, so it is not asked for twice.
            item.types.compactMap { type in
                item.data(forType: type).map { (type: type, data: $0) }
            }
        }
    }

    private static func restorePasteboard(
        _ snapshot: [PasteboardItemSnapshot],
        to pasteboard: NSPasteboard
    ) {
        pasteboard.clearContents()
        guard !snapshot.isEmpty else { return }
        let items = snapshot.map { representations -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for representation in representations {
                item.setData(representation.data, forType: representation.type)
            }
            return item
        }
        pasteboard.writeObjects(items)
    }
}

extension SuggestionInserter: SuggestionInserting {}
