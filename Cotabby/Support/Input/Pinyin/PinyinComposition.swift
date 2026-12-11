import CoreGraphics
import Foundation

/// File overview:
/// The keys a Chinese input method is collecting, followed from Tako Tab's own key tap.
///
/// Pinyin suggestions need the typed keys themselves (`vswf`), not what the host shows: many hosts
/// report the composition as marked text, others as plain letters, and some not at all. While a
/// pinyin input source is selected, a lowercase letter starts or extends the composition (and `;`,
/// a final key, in Sogou Shuangpin); Backspace removes the last key and ends the composition once
/// none is left. Arrows, accept keys and nonmutating shortcuts preserve it. Space, a digit, Return,
/// Escape or another editing key ends it, since the input method then commits, picks a candidate or cancels. Ending is
/// reported with the reason, so the caller knows whether a candidate the input method chose will
/// appear in the field.
///
/// Pure; held in the coordinator's `PinyinSuggestionState` for its lifetime.
nonisolated struct PinyinComposition: Equatable, Sendable {
    /// Why the composition ended.
    enum Ending: Equatable, Sendable {
        /// Backspace removed the last key.
        case emptied
        /// Space or a digit: the input method put a candidate in the field.
        case pickedCandidate
        /// Return: the input method committed the letters as typed.
        case committedLetters
        /// Escape: the input method dropped the letters.
        case cancelled
        /// Any other key: what the input method does with it is not known.
        case other
    }

    /// What a key did.
    enum Change: Equatable, Sendable {
        /// The key is not part of a composition (none in progress, or not a composing key).
        case none
        /// The keys changed (a key added or removed).
        case keys
        case ended(Ending)
    }

    private(set) var keys = ""

    var isComposing: Bool { !keys.isEmpty }

    /// Applies one key-down. `characters` is what the key types (empty for non-text keys).
    mutating func apply(
        kind: CapturedInputEvent.Kind, keyCode: CGKeyCode, characters: String, scheme: PinyinScheme
    ) -> Change {
        if kind == .textMutation, characters.count == 1, let key = characters.first,
           scheme.composes(key), isComposing || key.isLetter {
            keys.append(key)
            return .keys
        }
        guard isComposing else { return .none }
        // Arrows move in the candidate list and accept keys belong to Cotabby or the input method:
        // the keys stay as they are.
        // Nonmutating shortcuts (including system screenshots) do not change the spelling.
        // If such a shortcut really moves focus or edits the field, its AX update decides that.
        if kind == .other || kind == .navigation || kind == .acceptance || kind == .fullAcceptance { return .none }
        if kind == .textMutation, keyCode == Self.backspaceKeyCode {
            keys.removeLast()
            return keys.isEmpty ? end(.emptied) : .keys
        }
        switch kind {
        case .returnKey:
            return end(.committedLetters)
        case .dismissal:
            return end(.cancelled)
        case .textMutation where characters == " " || characters.first?.isNumber == true:
            return end(.pickedCandidate)
        default:
            return end(.other)
        }
    }

    /// Matches the visible spelling at the original insertion point. An IME may add syllable
    /// separators between keystrokes, e.g. four keys displayed as two pairs with an apostrophe.
    /// A separator the user did not type is itself evidence of composition. For a literal echo
    /// the caller also needs the input method’s candidate window to rule out English pass-through.
    func matchesEcho(in live: String, after original: String, candidateVisible: @autoclosure () -> Bool) -> Bool {
        visibleSpelling(in: live, after: original, candidateVisible: candidateVisible()) != nil
    }

    /// The exact characters a range replacement may remove, including the IME's own separators.
    func visibleSpelling(in live: String, after original: String, candidateVisible: @autoclosure () -> Bool) -> String? {
        guard !keys.isEmpty else { return nil }
        var rest = live[...]
        var addedSeparators = 0
        for (index, key) in keys.reversed().enumerated() {
            if key == "'" {
                // A boundary the writer typed is part of the spelling, not evidence supplied
                // by the IME. It may be displayed as a typographic apostrophe.
                guard rest.last == "'" || rest.last == "’" else { return nil }
                rest.removeLast()
                continue
            }
            if index > 0, rest.last == "'" || rest.last == "’" {
                rest.removeLast()
                addedSeparators += 1
            }
            guard rest.popLast() == key else { return nil }
        }
        // A newly inserted spelling can push the start of a long document out of the AX window.
        let sameAnchor = rest == original || (live.utf16.count == FocusedInputSnapshot.textWindowUTF16
            && original.hasSuffix(rest))
        guard sameAnchor, addedSeparators > 0 || candidateVisible() else { return nil }
        return String(live.suffix(keys.count + addedSeparators))
    }

    /// Forgets the keys (focus moved, the input source changed, an accept cleared the composition).
    mutating func reset() {
        keys = ""
    }

    private mutating func end(_ ending: Ending) -> Change {
        keys = ""
        return .ended(ending)
    }

    static let backspaceKeyCode: CGKeyCode = 51
}
