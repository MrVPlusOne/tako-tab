import Foundation

/// File overview:
/// Whether the user has typed at the caret since it was put where it is. A suggestion is only
/// asked for once they have: placing the caret (a click, an arrow or other navigation key, moving
/// to another field or app) never starts one on its own. Clicking into the middle of an existing
/// message showed a suggestion there at once, before the user had decided to write anything
/// (Dec 7, 2026).
///
/// Why its own type: the rule has two inputs from different places (keys from the input monitor,
/// caret placement from pointer events and focus changes) and one question (`allowsSuggestion`),
/// asked by every path that schedules a request. Pure; the coordinator owns one for its lifetime.
nonisolated struct CaretTypingGate: Equatable {
    /// True once a key that edits or writes at the caret has been pressed since the caret was
    /// placed. Starts open: before the first focus change is seen there is no caret to protect.
    private(set) var allowsSuggestion = true

    /// A key the coordinator handled. Anything that writes at the caret opens the gate: a typed
    /// character, Backspace or Delete (an edit at this spot), a paste, cut or undo, Return, and Tab
    /// (accepted or handed to the app). A navigation key places the caret elsewhere and closes it.
    /// Escape and other shortcuts leave it as it was: they neither write nor move the caret, and a
    /// shortcut that does move it (Cmd-Tab, Cmd-W) is a focus change.
    mutating func note(_ kind: CapturedInputEvent.Kind) {
        switch kind {
        case .textMutation, .shortcutMutation, .returnKey, .acceptance, .fullAcceptance:
            allowsSuggestion = true
        case .navigation:
            allowsSuggestion = false
        case .dismissal, .other:
            break
        }
    }

    /// The caret was put somewhere by something other than typing: a click, or focus moving to
    /// another field or app.
    mutating func caretPlaced() {
        allowsSuggestion = false
    }
}
