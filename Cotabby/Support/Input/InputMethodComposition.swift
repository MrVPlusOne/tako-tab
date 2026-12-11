import CoreGraphics
import Foundation

/// File overview:
/// Whether an input method (Chinese, Japanese, ...) is composing, told from the keys themselves.
///
/// Accessibility reports a composition as marked text only in some hosts. Elsewhere the composing
/// letters look like typed text and nothing marks the key that ends the composition, so the
/// coordinator read Return (which commits English typed through a Chinese input method) as a
/// dismissal and Space (which picks a Chinese candidate) as a typed space (Dec 5, writing
/// English inside Chinese with WeChat's input method). This value follows the keys while a
/// composing input source is selected (`KeyboardInputSourceMonitor`) and names the role of each:
/// letters compose, Return or Enter commits them as typed, Space or a digit picks a candidate,
/// Escape cancels. The coordinator then waits for the host's publish instead of reading those keys
/// as text. Wrong guesses are harmless by construction: in an input method's direct-English mode a
/// "commit" or "pick" is only a key whose effect the coordinator waits to see.
///
/// Pure; the coordinator owns one for its lifetime.
nonisolated struct InputMethodComposition {
    /// What a key does to the composition.
    enum KeyRole: Equatable {
        /// Not part of a composition: handled as ordinary input.
        case ordinary
        /// Adds to, edits or moves within the composition (letters, Backspace, arrows).
        case composes
        /// Return or Enter: the letters are committed as typed.
        case commitsLetters
        /// Space or a digit: a candidate replaces the letters.
        case picksCandidate
        /// Escape: the letters are dropped.
        case cancels
    }

    private(set) var isComposing = false
    /// Optional scheme punctuation is composing only inside an existing spelling: Sogou’s
    /// semicolon is a final and Full Pinyin’s apostrophe separates syllables.
    var pinyinScheme: PinyinScheme?

    /// The role of `event`, given whether a composing input source is selected, and the
    /// composition after it.
    mutating func role(
        of kind: CapturedInputEvent.Kind, keyCode: CGKeyCode, characters: String, composingSourceActive: Bool
    ) -> KeyRole {
        guard composingSourceActive else {
            isComposing = false
            return .ordinary
        }
        if kind == .textMutation, characters.count == 1, let letter = characters.first, letter.isASCII, letter.isLetter {
            isComposing = true
            return .composes
        }
        if isComposing, kind == .textMutation, characters.count == 1, let key = characters.first, pinyinScheme?.composes(key) == true {
            return .composes
        }
        guard isComposing else { return .ordinary }
        switch (kind, keyCode) {
        case (.other, _):
            return .ordinary
        case (.returnKey, _):
            isComposing = false
            return .commitsLetters
        case (.dismissal, _):
            isComposing = false
            return .cancels
        case (.navigation, _), (.textMutation, Self.backspaceKeyCode):
            return .composes
        case (.textMutation, _) where characters == " " || characters.first?.isNumber == true:
            isComposing = false
            return .picksCandidate
        default:
            isComposing = false
            return .ordinary
        }
    }

    static let backspaceKeyCode: CGKeyCode = 51
}
