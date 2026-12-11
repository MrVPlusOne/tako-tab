import AppKit
import ApplicationServices
import Carbon.HIToolbox
import IOKit.hidsystem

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
    private var languageShiftOutstanding = false
    private(set) var languageSetup: String?
    private(set) var languageShiftRestored: Bool?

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
        try requireUnlockedDesktop()
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
            throw GhostE2EError.setup("The signed keyboard driver needs Accessibility permission.")
        }
        guard !hint.isEmpty, let app = NSRunningApplication.runningApplications(withBundleIdentifier: host).first else {
            throw GhostE2EError.setup("The designated host must already be running.")
        }
        app.activate()
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.15)
        // Chromium can leave a newly opened tab's renderer AX tree dormant until an assistive
        // client requests it, as in the app's ChromiumAccessibilityEnabler.
        let manualAX = "AXManualAccessibility" as CFString
        var settable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(root, manualAX, &settable) == .success, settable.boolValue {
            _ = AXUIElementSetAttributeValue(root, manualAX, kCFBooleanTrue)
        }
        var stage = "waiting for the front window"
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 120_000_000)
            guard NSWorkspace.shared.frontmostApplication == app,
                  let window = PinyinEditorObservation.element(PinyinEditorObservation.attribute(kAXFocusedWindowAttribute, root)) else { continue }
            var pageCount = 0
            guard let page = page(in: window, window: window, matching: url, pageCount: &pageCount) else {
                stage = pageCount == 0 ? "Chrome has not exposed a web area in the front window"
                    : "the front window exposed a web area but not the owned scratch document"
                continue
            }
            stage = "the page matched, but no editable field had the expected placeholder"
            guard let field = GhostSnapshotDriver.findField(under: page, hint: hint, depth: 0, fromEnd: true) else { continue }
            guard isEditor(field) else { throw GhostE2EError.setup("The designated control is not a plain text editor.") }
            // Focusing is read-only with respect to the draft. It can remove a collapsed
            // placeholder and expose the actual editable value before we decide to post any key.
            _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            try await Task.sleep(nanoseconds: 120_000_000)
            if let bound = boundField(root: root, target: field, page: page, hint: hint) {
                guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
                    throw GhostE2EError.setup("Could not read the initial input source.")
                }
                return PinyinEditorKeys(app: app, window: window, field: bound, page: page, url: url, source: source)
            }
            guard isEmptyEditor(field) else {
                let raw = PinyinEditorObservation.textAttribute(kAXValueAttribute, field)
                let hint = PinyinEditorObservation.textAttribute(kAXPlaceholderValueAttribute, field)
                let count = PinyinEditorObservation.attribute(kAXNumberOfCharactersAttribute, field) as? NSNumber
                let length = raw.map { String($0.utf16.count) } ?? "unreported"
                let hintLength = hint.map { String($0.utf16.count) } ?? "unreported"
                throw GhostE2EError.setup("Scratch is not verified empty. AXValue length=\(length), placeholder length=\(hintLength), " +
                                          "character count=\(count?.stringValue ?? "unreported"). No keys posted.")
            }
            // A collapsed composer can paint its placeholder over the transparent textarea.
            // Clicking within the already identified empty field lets the page expand it.
            stage = "the empty composer matched, but did not take focus"
            guard NSWorkspace.shared.frontmostApplication == app, matches(page, window: window, url: url), isEmptyEditor(field),
                  let frontWindow = PinyinEditorObservation.element(PinyinEditorObservation.attribute(kAXFocusedWindowAttribute, root)),
                  CFEqual(window, frontWindow), let frame = GhostSnapshotDriver.frame(of: field),
                  let visible = GhostSnapshotDriver.frame(of: window), !frame.isEmpty,
                  visible.contains(CGPoint(x: frame.midX, y: frame.midY)) else { continue }
            let point = CGPoint(x: frame.midX, y: frame.midY)
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit) == .success,
                  let hit, CFEqual(hit, field) || placeholderHit(hit, hint: hint) else {
                stage = "the target's center was covered by another control"
                continue
            }
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
            }
            try await Task.sleep(nanoseconds: 180_000_000)
            if let bound = boundField(root: root, target: field, page: page, hint: hint),
               let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() {
                return PinyinEditorKeys(app: app, window: window, field: bound, page: page, url: url, source: source)
            }
        }
        throw GhostE2EError.setup("Scratch focus failed: " + stage + ". No keys posted.")
    }

    private static func placeholderHit(_ hit: AXUIElement, hint: String) -> Bool {
        guard PinyinEditorObservation.attribute(kAXRoleAttribute, hit) as? String == kAXStaticTextRole as String else { return false }
        let label = PinyinEditorObservation.attribute(kAXValueAttribute, hit) as? String
        return label?.localizedCaseInsensitiveContains(hint) == true
    }

    private static func isEditor(_ field: AXUIElement) -> Bool {
        guard let role = PinyinEditorObservation.attribute(kAXRoleAttribute, field) as? String,
              role == kAXTextAreaRole as String || role == kAXTextFieldRole as String else { return false }
        return PinyinEditorObservation.attribute(kAXSubroleAttribute, field) as? String != kAXSecureTextFieldSubrole as String
    }

    private static func isEmptyEditor(_ field: AXUIElement) -> Bool {
        isEditor(field) && PinyinEditorObservation.editorText(field) == ""
    }

    private static func boundField(root: AXUIElement, target: AXUIElement, page: AXUIElement, hint: String) -> AXUIElement? {
        guard let focused = PinyinEditorObservation.element(PinyinEditorObservation.attribute(kAXFocusedUIElementAttribute, root)),
              isEmptyEditor(focused) else { return nil }
        if CFEqual(focused, target) { return focused }
        // Expanding a composer can replace its AX element. Verify the replacement by the same
        // specific placeholder in the same page before binding the keyboard to it.
        guard let replacement = GhostSnapshotDriver.findField(under: page, hint: hint, depth: 0, fromEnd: true),
              CFEqual(focused, replacement) else { return nil }
        return focused
    }

    func begin(observe: (String) throws -> Void) async throws {
        guard try value() == "", let layout = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() else {
            throw GhostE2EError.setup("An empty field and ASCII layout are required for the seed text.")
        }
        let query = [kTISPropertyInputSourceID as String: "com.tencent.inputmethod.wetype.pinyin"]
        guard let ime = (TISCreateInputSourceList(query as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource])?.first else {
            throw GhostE2EError.setup("WeChat Pinyin is not enabled.")
        }
        try await select(layout)
        var prefix = ""
        for character in PinyinEditorObservation.samplePrefix {
            guard try value() == prefix else { throw GhostE2EError.setup("The seed field changed.") }
            startedTyping = true
            try await key(0, text: String(character))
            prefix.append(character)
            try await waitForValue(prefix)
        }
        try await select(ime)
        try observe("Input source selected")
        let setup = try await PinyinKeyboardPreflight.prepareLanguage(
            chineseComma: { try await self.comma(after: prefix, observe: observe) == "，" },
            toggle: {
                try await self.tapLanguageShift()
                try observe("Sent a standalone left Shift")
            },
            reselect: { try await self.reselectFromEditor(ime, layout: layout, seed: prefix, observe: observe) }
        )
        languageSetup = setup
        try observe(setup)
        try await PinyinKeyboardPreflight.enterSpelling(PinyinEditorObservation.sampleKeys, press: { letter, index in
            try await self.key(usKeys[letter]!.code)
            try await Task.sleep(nanoseconds: 80_000_000)
            try observe("Spelling key \(index)")
        }, confirm: { pair in
            try await self.confirmCandidate(pair, after: prefix, observe: observe)
        })
    }

    private func confirmCandidate(_ pair: String, after prefix: String, observe: (String) throws -> Void) async throws {
        let deadline = Date().addingTimeInterval(1)
        var dialog: Bool?
        repeat {
            let text = try value()
            dialog = PinyinEditorObservation.candidateDialog()
            if dialog == true, text.hasPrefix(prefix),
               text.dropFirst(prefix.count).filter({ $0 != "'" && $0 != "’" }) == pair {
                try observe("First two keys confirmed in the native candidate window")
                return
            }
            try await Task.sleep(nanoseconds: 35_000_000)
        } while Date() < deadline
        try observe("Two-key composition check failed")
        let status = dialog.map { $0 ? "open with a different spelling" : "closed" } ?? "unreadable"
        throw GhostE2EError.setup("Stopped after the first two spelling keys (\(pair)): the WeChat candidate window was \(status).")
    }

    private func comma(after seed: String, observe: (String) throws -> Void) async throws -> String {
        try await waitForValue(seed)
        try await key(CGKeyCode(kVK_ANSI_Comma))
        let deadline = Date().addingTimeInterval(0.7)
        var text: String
        repeat {
            text = try value()
            if (text == seed + "," || text == seed + "，") && caretAtEnd(of: text) { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        } while Date() < deadline
        guard text == seed + "," || text == seed + "，", caretAtEnd(of: text) else {
            throw GhostE2EError.setup("WeChat did not publish one recognizable comma at the scratch caret.")
        }
        try observe("Physical comma: " + String(text.suffix(1)))
        try await key(CGKeyCode(kVK_Delete))
        try await waitForValue(seed)
        return String(text.suffix(1))
    }

    /// When used alone Shift switches language; as part of the system source shortcut,
    /// Control must actually be held while Space arrives. Balance both modifier edges even
    /// if focus changes or the shortcut fails. The paired events contain no Unicode payload.
    private func withModifier(_ code: CGKeyCode, flags: CGEventFlags, whileHeld: () async throws -> Void) async throws {
        try verifyKeyTarget()
        let held = CGEventSource.flagsState(.hidSystemState)
        guard held.intersection([.maskShift, .maskControl, .maskCommand, .maskAlternate, .maskAlphaShift]).isEmpty else {
            throw GhostE2EError.setup("A modifier or Caps Lock is active; a controlled language probe is unavailable.")
        }
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
            throw GhostE2EError.setup("Could not create both input-source modifier events.")
        }
        down.type = .flagsChanged
        down.flags = flags
        up.type = .flagsChanged
        up.flags = []
        down.post(tap: .cghidEventTap)
        defer { up.post(tap: .cghidEventTap) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        try await whileHeld()
    }

    private func tapLanguageShift() async throws {
        let flags: CGEventFlags = [.maskShift, CGEventFlags(rawValue: UInt64(NX_DEVICELSHIFTKEYMASK))]
        try await withModifier(CGKeyCode(kVK_Shift), flags: flags) {}
        languageShiftOutstanding.toggle()
        languageShiftRestored = languageShiftOutstanding ? false : nil
        try await Task.sleep(nanoseconds: 180_000_000)
    }

    /// A background TIS selection and the foreground editor's input context can disagree.
    /// Switch temporarily to the seed layout, then let the system's configured Previous Input
    /// Source shortcut reactivate WeChat for Chrome. Check both the source ID and the document.
    private func reselectFromEditor(_ ime: TISInputSource, layout: TISInputSource, seed: String,
                                    observe: (String) throws -> Void) async throws -> Bool {
        let bindings = UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys")
        guard let binding = bindings?["60"] as? [String: Any], binding["enabled"] as? Bool == true,
              let value = binding["value"] as? [String: Any], let params = value["parameters"] as? [NSNumber],
              params.count == 3, params[1].intValue == kVK_Space, params[2].uint64Value == CGEventFlags.maskControl.rawValue,
              let wanted = Self.identifier(ime) else { return false }
        try await select(layout)
        let control: CGEventFlags = [.maskControl, CGEventFlags(rawValue: UInt64(NX_DEVICELCTLKEYMASK))]
        try await withModifier(CGKeyCode(kVK_Control), flags: control) {
            try await self.key(CGKeyCode(kVK_Space), flags: control)
        }
        let deadline = Date().addingTimeInterval(0.8)
        while Self.currentSourceID() != wanted && Date() < deadline { try await Task.sleep(nanoseconds: 30_000_000) }
        let activated = Self.currentSourceID() == wanted
        if activated { selectedSourceID = wanted } else { try await select(ime) }
        if try self.value() == seed + " ", let end = selection(), end.length == 0, end.location == seed.utf16.count + 1 {
            // Some hosts receive an ordinary Space when the system shortcut is unavailable.
            // Remove exactly its observed insertion in our field before falling back.
            try await key(CGKeyCode(kVK_Delete))
            try await waitForValue(seed)
        }
        guard try self.value() == seed else { throw GhostE2EError.setup("The configured input-source shortcut changed the scratch text.") }
        try observe(activated ? "Foreground shortcut selected WeChat" : "Foreground shortcut did not select WeChat")
        return activated
    }

    /// Reproduce the start of an actual macOS region capture, including the pointer-down that a
    /// rectangular selection uses. Cancel an empty selection so no pixels go to disk or clipboard.
    func checkScreenshotSelection(cardIsVisible: () -> Bool) async throws {
        let before = try value()
        guard let frame = GhostSnapshotDriver.frame(of: field), !frame.isEmpty else { throw GhostE2EError.focusLost }
        let originalWindows = Self.screenshotWindows()
        let binding = try Self.regionScreenshotBinding()
        try await key(binding.code, flags: binding.flags)
        let deadline = Date().addingTimeInterval(2)
        while Self.screenshotWindows().subtracting(originalWindows).isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let picker = Self.screenshotWindows().subtracting(originalWindows)
        guard !picker.isEmpty else { throw GhostE2EError.setup("The configured region shortcut did not open a verifiable screenshot picker.") }
        let point = CGPoint(x: frame.midX, y: frame.midY)
        let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)
        let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
        let openedWithCard = cardIsVisible()
        var keptCard = false
        var pressed = false
        defer { if pressed { up?.post(tap: .cghidEventTap) } }
        if openedWithCard, let down, up != nil, !picker.isDisjoint(with: Self.screenshotWindows()) {
            down.post(tap: .cghidEventTap)
            pressed = true
            try? await Task.sleep(nanoseconds: 150_000_000)
            keptCard = cardIsVisible()
        }
        // Escape is only for the verified picker we just opened, never a fallback for the host.
        if !picker.isDisjoint(with: Self.screenshotWindows()) {
            try await GhostSnapshotDriver.postKey(keyCode: 53)
        }
        if pressed, let up {
            up.post(tap: .cghidEventTap)
            pressed = false
        }
        let end = Date().addingTimeInterval(2)
        while !picker.isDisjoint(with: Self.screenshotWindows()), Date() < end { try await Task.sleep(nanoseconds: 30_000_000) }
        guard picker.isDisjoint(with: Self.screenshotWindows()), openedWithCard, keptCard, try value() == before, cardIsVisible() else {
            throw GhostE2EError.setup("Screenshot check failed: card on opening=\(openedWithCard), during selection=\(keptCard).")
        }
    }

    private static func regionScreenshotBinding() throws -> (code: CGKeyCode, flags: CGEventFlags) {
        let shortcuts = UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys")
        guard let setting = shortcuts?["31"] as? [String: Any] else { return (21, [.maskCommand, .maskShift, .maskControl]) }
        guard setting["enabled"] as? Bool == true, let value = setting["value"] as? [String: Any],
              let params = value["parameters"] as? [NSNumber], params.count == 3 else {
            throw GhostE2EError.setup("The system region-to-clipboard shortcut is disabled or unreadable.")
        }
        return (params[1].uint16Value, CGEventFlags(rawValue: params[2].uint64Value))
    }

    private static func screenshotWindows() -> Set<Int> {
        let owners = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.screencaptureui").map(\.processIdentifier))
        guard !owners.isEmpty, let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, .zero) as? [[String: Any]] else { return [] }
        return Set(list.compactMap { window in
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, owners.contains(pid) else { return nil }
            return window[kCGWindowNumber as String] as? Int
        })
    }

    func tab() async throws { try await key(48) }

    func nextSpelling() async throws {
        let prefix = try value()
        try await key(CGKeyCode(kVK_ANSI_N))
        try await Task.sleep(nanoseconds: 100_000_000)
        try await key(CGKeyCode(kVK_ANSI_I))
        try await confirmCandidate("ni", after: prefix, observe: { _ in })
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
        let seed = PinyinEditorObservation.samplePrefix
        let permitted = Set(seed + (card ?? "") + PinyinEditorObservation.sampleKeys + "'’ni")
        let probeEdit = [",", "，", " "].contains { previous == seed + $0 }
        guard previous.isEmpty || previous == freshCommit || seed.hasPrefix(previous) || probeEdit
                || (previous.hasPrefix(seed) && previous.allSatisfy(permitted.contains)) else {
            throw GhostE2EError.setup("Cleanup left unexpected text in the scratch intact.")
        }
        var restoreError: Error?
        while !previous.isEmpty {
            // At the original seed the composition is gone and the punctuation A/B has
            // exactly the same context. Put the IME back before deleting the seed.
            if previous == seed, languageShiftOutstanding {
                do { try await restoreLanguage(after: seed) } catch {
                    // A failed mode confirmation does not make the verified seed somebody else's draft.
                    guard try value() == seed else { throw error }
                    restoreError = error
                }
            }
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
        if let restoreError { throw restoreError }
        if languageShiftOutstanding { try await restoreLanguage(after: "") }
    }

    private func restoreLanguage(after seed: String) async throws {
        languageShiftRestored = false
        try await tapLanguageShift()
        languageShiftRestored = false
        languageShiftRestored = try await comma(after: seed, observe: { _ in }) == ","
        guard languageShiftRestored == true else {
            throw GhostE2EError.setup("Could not confirm the original punctuation mode during cleanup.")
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
              CFEqual(win, window), Self.matches(page, window: window, url: url),
              let focused = PinyinEditorObservation.element(PinyinEditorObservation.attribute(kAXFocusedUIElementAttribute, root)),
              CFEqual(focused, field), let text = PinyinEditorObservation.editorText(field)
        else { throw GhostE2EError.focusLost }
        return text
    }

    private static func requireUnlockedDesktop() throws {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            throw GhostE2EError.setup("No active macOS desktop is available.")
        }
        if session["CGSSessionScreenIsLocked"] as? Bool == true {
            throw GhostE2EError.setup("The Mac is locked. Unlock it before running the keyboard check.")
        }
    }

    private func verifyKeyTarget() throws {
        try Self.requireUnlockedDesktop()
        _ = try value()
        guard selectedSourceID == nil || selectedSourceID == Self.currentSourceID() else {
            throw GhostE2EError.setup("The input source changed during the keyboard run.")
        }
    }

    private func key(_ code: CGKeyCode, text: String = "", flags: CGEventFlags = []) async throws {
        try verifyKeyTarget()
        try await GhostSnapshotDriver.postKey(keyCode: code, text: text, flags: flags)
    }

    private func caretAtEnd(of text: String) -> Bool {
        guard let range = selection() else { return false }
        return range.length == 0 && range.location == text.utf16.count
    }

    private func waitForValue(_ text: String) async throws {
        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline {
            if try value() == text, caretAtEnd(of: text) { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw GhostE2EError.setup("The scratch editor did not publish the expected text and end caret.")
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
        guard let selectedSourceID, selectedSourceID == Self.currentSourceID(), (try? value()) != nil else { return }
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

    private static func matches(_ page: AXUIElement, window: AXUIElement, url: URL) -> Bool {
        guard let wanted = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        let address = webAddress(page, kAXURLAttribute)
        // Some bridges publish only the origin on the web area and put the actual document URL
        // on the top-level window. A different explicit query on the web area is never accepted.
        if let address, matches(address, wanted) { return true }
        if let address, address.query != nil || !sameLocation(address, wanted) { return false }
        guard let document = webAddress(window, kAXDocumentAttribute) ?? webAddress(window, kAXURLAttribute) else { return false }
        return matches(document, wanted)
    }

    private static func webAddress(_ element: AXUIElement, _ attribute: String) -> URLComponents? {
        guard let raw = PinyinEditorObservation.attribute(attribute, element) else { return nil }
        let url = (raw as? URL) ?? (raw as? String).flatMap(URL.init(string:))
        return url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
    }

    private static func sameLocation(_ lhs: URLComponents, _ rhs: URLComponents) -> Bool {
        lhs.scheme == rhs.scheme && lhs.host == rhs.host && lhs.port == rhs.port
            && (lhs.path.isEmpty ? "/" : lhs.path) == (rhs.path.isEmpty ? "/" : rhs.path)
    }

    private static func matches(_ actual: URLComponents, _ wanted: URLComponents) -> Bool {
        guard sameLocation(actual, wanted), actual.query == wanted.query else { return false }
        // A per-run query nonce identifies an independently opened document even when the
        // single-page editor changes its fragment after loading. Both sides must carry it.
        let ownsDocument = wanted.queryItems?.contains {
            $0.name == "pinyin-check" && $0.value.flatMap(UUID.init(uuidString:)) != nil
        } == true
        return ownsDocument || actual.fragment == nil || actual.fragment == wanted.fragment
    }

    private static func page(in element: AXUIElement, window: AXUIElement, matching url: URL,
                             depth: Int = 0, pageCount: inout Int) -> AXUIElement? {
        if PinyinEditorObservation.attribute(kAXRoleAttribute, element) as? String == "AXWebArea" {
            pageCount += 1
            return matches(element, window: window, url: url) ? element : nil
        }
        guard depth < 24, let children = PinyinEditorObservation.attribute(kAXChildrenAttribute, element) as? [AXUIElement] else { return nil }
        for child in children {
            if let found = page(in: child, window: window, matching: url, depth: depth + 1, pageCount: &pageCount) { return found }
        }
        return nil
    }
}
