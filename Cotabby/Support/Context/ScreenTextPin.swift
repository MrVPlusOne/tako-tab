import Foundation

/// File overview:
/// Holds the screen text requests use steady for as long as the user stays in a field. The screen
/// is read again every few seconds, and a busy page (a chat receiving messages) reads a little
/// differently each time. The screen text sits before the typed text in the prompt, and the hybrid
/// models in use cannot rewind to the middle of a prompt, so every change made the next request
/// reread the whole prompt (200-450 ms on the 2B model, about a second on 4B). Requests in the same
/// field keep the pinned text; it changes only when the field changes (another field, or the same
/// one focused again) or when the caller refreshes it at a pause in typing and reads the new
/// prompt into the model in the background, so a later request finds it ready (Dec 4).
nonisolated struct ScreenTextPin {
    /// Keystrokes closer together than this count as one stretch of typing.
    static let typingPause: TimeInterval = 2

    private var identity: FocusedInputIdentity?
    private var pinned: String?
    private var lastInputAt: TimeInterval = -.infinity

    mutating func noteInput(at time: TimeInterval) {
        lastInputAt = time
    }

    func isTyping(at time: TimeInterval) -> Bool {
        time - lastInputAt < Self.typingPause
    }

    /// The screen text for a request in `identity`'s field: the pinned text while one is held for
    /// that field, even when no current reading exists; otherwise `live`, which becomes the pin.
    mutating func text(for identity: FocusedInputIdentity, live: String?) -> String? {
        if identity == self.identity, let pinned {
            return pinned
        }
        self.identity = live == nil ? nil : identity
        pinned = live
        return live
    }

    /// The screen text requests in `identity`'s field were last given, without taking a newer one.
    func pinnedText(for identity: FocusedInputIdentity) -> String? {
        identity == self.identity ? pinned : nil
    }

    /// At a pause in typing, takes the newest reading for `identity`'s field. True when the pin
    /// changed, so the caller reads the new prompt into the model. No reading keeps the old one.
    mutating func refresh(for identity: FocusedInputIdentity, live: String?, at time: TimeInterval) -> Bool {
        guard let live, !isTyping(at: time), identity != self.identity || live != pinned else { return false }
        self.identity = identity
        pinned = live
        return true
    }

    /// Forgets the pin (screen recording was revoked).
    mutating func clear() {
        identity = nil
        pinned = nil
    }
}
