/// The two independent facts a web keyboard run must establish: how WeChat translates a
/// physical key in the foreground editor, and whether it opened its native candidate window.
/// Live callers bind these operations to the owned editor. The CI check supplies observations
/// without opening an application, selecting an input source or posting keyboard events.
@MainActor
enum PinyinKeyboardPreflight {
    /// The selected TIS ID does not change when WeChat switches to English. Compare the
    /// translation of the *same* physical punctuation key on both sides of a single Shift tap.
    /// Hosts configured to keep English punctuation can still pass the independent syllable check.
    static func prepareLanguage(chineseComma: () async throws -> Bool, toggle: () async throws -> Void) async throws -> String {
        if try await chineseComma() { return "WeChat translated the physical comma before a language switch." }
        try await toggle()
        if try await chineseComma() { return "Shift changed the same HID comma from ASCII to Chinese punctuation." }
        try await toggle()
        return "Both Shift states produced ASCII punctuation; checking the native candidate window."
    }

    /// macOS gives each installed Chromium web app its own bundle identifier. Observe
    /// only the explicitly named one, and only with a pinned scratch document.
    static func permitsFrontmost(_ front: String?, browser: String, webApp: String?, hasScratchURL: Bool) -> Bool {
        guard let front else { return false }
        if front == browser { return true }
        return hasScratchURL && front == webApp && front.hasPrefix(browser + ".app.")
    }

    struct SourceConfirmation {
        let id: String
        private var firstMatch: Double?

        init(id: String) { self.id = id }

        mutating func observe(_ current: String?, at time: Double) -> Bool {
            guard current == id else {
                firstMatch = nil
                return false
            }
            if let firstMatch { return time - firstMatch >= 0.35 }
            firstMatch = time
            return false
        }
    }

    /// The driver cannot send the third letter or Tab after the two-key checkpoint fails.
    static func enterSpelling(_ keys: String, press: (Character, Int) async throws -> Void,
                              confirm: (String) async throws -> Void) async throws {
        for (index, letter) in keys.enumerated() {
            try await press(letter, index + 1)
            if index == 1 { try await confirm(String(keys.prefix(2))) }
        }
    }
}
