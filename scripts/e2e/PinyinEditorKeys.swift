import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Native keyboard input for the installed autocomplete app's real-editor integration check.
/// It binds to one initially empty, explicitly designated editor. It has no submit action.
@MainActor
final class PinyinEditorKeys {
    private let app: NSRunningApplication
    private let window: AXUIElement
    let field: AXUIElement
    private let page: AXUIElement
    private let url: URL
    private let originalSource: TISInputSource
    private var selectedSourceID: String?
    private var startedTyping = false

    private init(app: NSRunningApplication, window: AXUIElement, field: AXUIElement, page: AXUIElement, url: URL,
                 source: TISInputSource) {
        self.app = app
        self.window = window
        self.field = field
        self.page = page
        self.url = url
        originalSource = source
    }

    /// The caller opens its scratch URL in an already running host. Search only the web area
    /// for that URL and the named composer, never the address bar or another text field.
    static func focus(host: String, url: URL, hint: String) async throws -> PinyinEditorKeys {
        guard !hint.isEmpty, let app = NSRunningApplication.runningApplications(withBundleIdentifier: host).first else {
            throw GhostE2EError.setup("The designated host must already be running.")
        }
        app.activate()
        let root = AXUIElementCreateApplication(app.processIdentifier)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 80_000_000)
            guard NSWorkspace.shared.frontmostApplication == app,
                  let window = PinyinEditorObservation.element(PinyinEditorObservation.attribute(kAXFocusedWindowAttribute, root)),
                  let page = page(in: window, matching: url),
                  let field = GhostSnapshotDriver.findField(under: page, hint: hint, depth: 0) else { continue }
            guard PinyinEditorObservation.attribute(kAXRoleAttribute, field) as? String == kAXTextAreaRole as String,
                  PinyinEditorObservation.attribute(kAXValueAttribute, field) as? String == "" else {
                throw GhostE2EError.setup("The designated scratch field is not empty and editable.")
            }
            _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            try await Task.sleep(nanoseconds: 120_000_000)
            guard let focused = PinyinEditorObservation.element(PinyinEditorObservation.attribute(kAXFocusedUIElementAttribute, root)),
                  CFEqual(focused, field), let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { continue }
            return PinyinEditorKeys(app: app, window: window, field: field, page: page, url: url, source: source)
        }
        throw GhostE2EError.setup("Could not focus the empty scratch editor with the expected URL and placeholder.")
    }

    func begin() async throws {
        guard try value() == "", let layout = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() else {
            throw GhostE2EError.setup("An empty field and ASCII layout are required for the seed text.")
        }
        let query = [kTISPropertyInputSourceID as String: "com.tencent.inputmethod.wetype.pinyin"]
        guard let ime = (TISCreateInputSourceList(query as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource])?.first else {
            throw GhostE2EError.setup("WeChat Pinyin is not enabled.")
        }
        try await select(layout)
        var prefix = ""
        for character in PinyinCardCheck.prefill {
            guard try value() == prefix else { throw GhostE2EError.setup("The seed field changed.") }
            startedTyping = true
            try await key(0, text: String(character))
            prefix.append(character)
            try await waitForValue(prefix)
        }
        try await select(ime)
        for letter in "uiui" {
            try await key(usKeys[letter]!.code)
            try await Task.sleep(nanoseconds: 80_000_000)
        }
    }

    func tab() async throws { try await key(48) }

    func nextSpelling() async throws {
        try await key(usKeys["n"]!.code)
        try await Task.sleep(nanoseconds: 100_000_000)
        try await key(usKeys["i"]!.code)
    }

    func space() async throws { try await key(49) }

    /// Backspace only in the same initially empty field. Wait for each edit to land before
    /// posting another, so a delayed AX read can never send an extra Backspace into an empty box.
    func cleanUp(card: String?, freshCommit: String?) async throws {
        defer { restoreSourceIfOwned() }
        guard startedTyping else { return }
        var previous = try value()
        // The leased scratch started empty. If someone has since added unrelated words, leave
        // them intact. Repeated copies or stale pinyin from a failed accept are ours to clear.
        let seed = PinyinCardCheck.prefill
        let permitted = Set(seed + (card ?? "") + "ui'’ni")
        guard previous.isEmpty || previous == freshCommit || seed.hasPrefix(previous)
                || (previous.hasPrefix(seed) && previous.allSatisfy(permitted.contains)) else {
            throw GhostE2EError.setup("Cleanup left unexpected text in the scratch intact.")
        }
        while !previous.isEmpty {
            guard let range = selection(), range.length == 0,
                  range.location == previous.utf16.count else {
                throw GhostE2EError.setup("Cleanup stopped because the caret moved away from the test suffix.")
            }
            try await key(51)
            let deadline = Date().addingTimeInterval(0.7)
            var current = try value()
            while current == previous && Date() < deadline {
                try await Task.sleep(nanoseconds: 20_000_000)
                current = try value()
            }
            guard current.utf16.count < previous.utf16.count else {
                throw GhostE2EError.setup("Cleanup stopped because Backspace did not shorten the test text.")
            }
            previous = current
        }
    }

    private func selection() -> CFRange? {
        guard let raw = PinyinEditorObservation.attribute(kAXSelectedTextRangeAttribute, field),
              CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var range = CFRange(location: 0, length: 0)
        return AXValueGetValue(raw as! AXValue, .cfRange, &range) ? range : nil
    }

    func value() throws -> String {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard NSWorkspace.shared.frontmostApplication == app,
              let win = PinyinEditorObservation.element(PinyinEditorObservation.attribute(kAXFocusedWindowAttribute, root)),
              CFEqual(win, window), Self.matches(page, url),
              let focused = PinyinEditorObservation.element(PinyinEditorObservation.attribute(kAXFocusedUIElementAttribute, root)),
              CFEqual(focused, field), let text = PinyinEditorObservation.attribute(kAXValueAttribute, field) as? String
        else { throw GhostE2EError.focusLost }
        return text
    }

    private func key(_ code: CGKeyCode, text: String = "") async throws {
        _ = try value()
        guard selectedSourceID == nil || selectedSourceID == Self.currentSourceID() else {
            throw GhostE2EError.setup("The input source changed during the keyboard run.")
        }
        try await GhostSnapshotDriver.postKey(keyCode: code, text: text)
    }

    private func waitForValue(_ text: String) async throws {
        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline {
            if try value() == text { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw GhostE2EError.setup("The editor did not publish the expected seed text.")
    }

    private func select(_ source: TISInputSource) async throws {
        _ = try value()
        guard let id = Self.identifier(source), TISSelectInputSource(source) == noErr else {
            throw GhostE2EError.setup("Could not select the keyboard input source.")
        }
        selectedSourceID = id
        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline {
            if Self.currentSourceID() == id {
                try await Task.sleep(nanoseconds: 200_000_000)
                return
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        throw GhostE2EError.setup("The requested input source did not activate.")
    }

    private func restoreSourceIfOwned() {
        guard let selectedSourceID, selectedSourceID == Self.currentSourceID(),
              NSWorkspace.shared.frontmostApplication == app else { return }
        _ = TISSelectInputSource(originalSource)
    }

    private static func currentSourceID() -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
        return identifier(source)
    }

    private static func identifier(_ source: TISInputSource) -> String? {
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    }

    private static func matches(_ element: AXUIElement, _ url: URL) -> Bool {
        guard let raw = PinyinEditorObservation.attribute(kAXURLAttribute, element) else { return false }
        let actual = (raw as? URL) ?? (raw as? String).flatMap(URL.init(string:))
        guard let actual, let a = URLComponents(url: actual, resolvingAgainstBaseURL: false),
              let b = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        // Some AX bridges omit the fragment. The designated composer placeholder, empty field
        // and pinned window/field still apply. A bridge exposing the fragment must match it.
        return a.scheme == b.scheme && a.host == b.host && a.port == b.port && a.path == b.path && a.query == b.query
            && (a.fragment == nil || a.fragment == b.fragment)
    }

    private static func page(in element: AXUIElement, matching url: URL, depth: Int = 0) -> AXUIElement? {
        if PinyinEditorObservation.attribute(kAXRoleAttribute, element) as? String == "AXWebArea" {
            return matches(element, url) ? element : nil
        }
        guard depth < 24, let children = PinyinEditorObservation.attribute(kAXChildrenAttribute, element) as? [AXUIElement] else { return nil }
        for child in children {
            if let found = page(in: child, matching: url, depth: depth + 1) { return found }
        }
        return nil
    }
}
