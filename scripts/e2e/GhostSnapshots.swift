import AppKit
import ApplicationServices

/// File overview:
/// The keyboard driver for pictures of the ghost in real apps, run by
/// `scripts/e2e/run_ghost_snapshots.sh` inside the "Cotabby E2E" app (it shares that app's
/// Accessibility grant).
///
/// It brings another app to the front (TextEdit, Chrome, the Takode app), types each phrase into
/// its focused field with real keystrokes, waits for Cotabby's ghost to settle (read from the ghost
/// trace, `COTABBY_GHOST_TRACE`), and asks Cotabby to capture it (`GhostSnapshotRecorder`, a
/// distributed notification). Then it presses Tab once and captures again, so the ghost is seen
/// both before and after the first word is taken. The field is cleared with
/// Command-A and Delete before each phrase and at the end, or, for a field that must start empty
/// (`GHOST_SNAPSHOT_EMPTY_FIELD`), with Backspace until it is empty again; Return is never pressed,
/// so nothing is sent unless a system shortcut below asks for it. Every keystroke first checks that the target
/// app is still in front, so a click elsewhere stops the run instead of typing into another app.
///
/// With system shortcuts (`GHOST_SNAPSHOT_SYSTEM_KEYS`, such as a screenshot key), they are pressed
/// once the ghost settles, before Cotabby's own capture, and the run log records what the ghost did
/// meanwhile: a screenshot shortcut must leave it on screen.
@MainActor
final class GhostSnapshotDriver: NSObject, NSApplicationDelegate {
    struct Configuration {
        let targetBundleID: String
        let phrases: [String]
        let label: String
        let snapshotFolder: URL
        let tracePath: String
        /// Text in the field's placeholder or description, to find and focus it when the target's
        /// focus is not already in an editable field (a web composer).
        let fieldHint: String?
        /// Part of the title of a window the run opened for itself; it is closed (Command-W) at the end.
        let closeTitle: String?
        /// Text typed first and left after the caret (the caret is moved back before it), so each
        /// phrase is typed mid-line and Cotabby shows its card instead of the inline ghost.
        let trailing: String?
        /// Shortcuts pressed in turn once each phrase's ghost settles, such as `ctrl-cmd-shift-3`
        /// (the screen to the clipboard) or `ctrl-opt-cmd-shift-p,return`; comma-separated.
        let systemKeys: [String]
        /// The field must be empty when the run starts, and it is cleared with Backspace only, until
        /// it is empty again (`GHOST_SNAPSHOT_EMPTY_FIELD=1`). For a field inside someone's document,
        /// such as a comment box in a shared canvas: Command-A there could select the document.
        let requiresEmptyField: Bool

        init?(environment: [String: String]) {
            guard let target = environment["GHOST_SNAPSHOT_TARGET"], let phrases = environment["GHOST_SNAPSHOT_PHRASES"],
                  let folder = environment["GHOST_SNAPSHOT_DIR"], let trace = environment["GHOST_E2E_TRACE"]
            else { return nil }
            targetBundleID = target
            self.phrases = phrases.components(separatedBy: "\n").filter { !$0.isEmpty }
            label = environment["GHOST_SNAPSHOT_LABEL"] ?? "ghost"
            snapshotFolder = URL(fileURLWithPath: folder, isDirectory: true)
            tracePath = trace
            fieldHint = environment["GHOST_SNAPSHOT_FIELD_HINT"]
            closeTitle = environment["GHOST_SNAPSHOT_CLOSE_TITLE"]
            trailing = environment["GHOST_SNAPSHOT_TRAILING"].flatMap { $0.isEmpty ? nil : $0 }
            systemKeys = (environment["GHOST_SNAPSHOT_SYSTEM_KEYS"] ?? "").split(separator: ",").map(String.init)
            requiresEmptyField = environment["GHOST_SNAPSHOT_EMPTY_FIELD"] == "1"
        }
    }

    private let configuration: Configuration
    private var target: NSRunningApplication?
    private var previousApp: NSRunningApplication?
    private var trace: FileHandle?
    private var pendingTrace = Data()
    /// The ghost's latest presented text (nil while hidden) and when the trace last changed.
    private var ghost: String?
    private var lastTraceChange = Date()
    /// Every ghost the trace reported, in order (nil for hidden), for what a shortcut did to it.
    private var ghostHistory: [String?] = []
    private var log: [String] = []
    /// The field the run types into, when it must stay the same empty field (`requiresEmptyField`).
    private var field: AXUIElement?

    init(configuration: Configuration) {
        self.configuration = configuration
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard CGPreflightPostEventAccess() else {
            CGRequestPostEventAccess()
            finish("Cotabby E2E needs the Accessibility permission (System Settings > Privacy & Security > Accessibility).")
            return
        }
        previousApp = NSWorkspace.shared.frontmostApplication
        Task {
            do {
                try await run()
                finish(nil)
            } catch {
                try? await clearField()
                finish("\(error)")
            }
        }
    }

    private func run() async throws {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: configuration.targetBundleID).first else {
            throw GhostE2EError.setup("\(configuration.targetBundleID) is not running")
        }
        target = app
        trace = try openTrace()
        app.activate()
        for _ in 0..<50 where NSWorkspace.shared.frontmostApplication != app {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard NSWorkspace.shared.frontmostApplication == app else { throw GhostE2EError.focusLost }
        try await focusEditableField(in: app)
        try? await Task.sleep(nanoseconds: 500_000_000)
        if configuration.requiresEmptyField {
            let root = AXUIElementCreateApplication(app.processIdentifier)
            guard let focused: AXUIElement = Self.attribute(root, kAXFocusedUIElementAttribute),
                  Self.text(of: focused).isEmpty
            else {
                throw GhostE2EError.setup("the focused field is not empty")
            }
            field = focused
        }
        for (index, phrase) in configuration.phrases.enumerated() {
            try await clearField()
            try await waitForGhost(toSettle: 0.8, timeout: 2)
            if let trailing = configuration.trailing {
                for character in trailing { try await type(character) }
                for _ in trailing { try await post(keyCode: 123, text: "") }
            }
            for character in phrase { try await type(character) }
            guard let shown = try await waitForGhost(toSettle: 0.8, timeout: 8) else {
                log.append("phrase \(index): no ghost after \(phrase.debugDescription)")
                continue
            }
            log.append("phrase \(index): \(phrase.debugDescription) -> \(shown.debugDescription)")
            try await pressSystemKeys()
            try await snapshot("\(configuration.label)-\(index)-a")
            try await post(keyCode: 48, text: "\t")
            if let after = try await waitForGhost(toSettle: 0.8, timeout: 4) {
                log.append("  after Tab -> \(after.debugDescription)")
                try await snapshot("\(configuration.label)-\(index)-b")
            }
        }
        try await clearField()
        try await closeOwnWindow(in: app)
    }

    /// Presses the configured system shortcuts, a second apart, and logs every ghost the trace
    /// reported meanwhile, so a shortcut that hid or changed the ghost shows in the run log.
    private func pressSystemKeys() async throws {
        guard !configuration.systemKeys.isEmpty else { return }
        readTrace()
        let mark = ghostHistory.count
        for combo in configuration.systemKeys {
            guard let key = Self.shortcut(combo) else { throw GhostE2EError.setup("unknown shortcut \(combo)") }
            try await post(keyCode: key.code, text: "", flags: key.flags)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        readTrace()
        let seen = ghostHistory[mark...].map { $0?.debugDescription ?? "hidden" }
        log.append("  after \(configuration.systemKeys.joined(separator: ", ")): \(seen.isEmpty ? "unchanged" : seen.joined(separator: " -> "))")
    }

    /// A shortcut such as `ctrl-cmd-shift-3` or `return`: modifiers, then one key.
    private static func shortcut(_ combo: String) -> (code: CGKeyCode, flags: CGEventFlags)? {
        var parts = combo.lowercased().split(separator: "-").map(String.init)
        guard let last = parts.popLast() else { return nil }
        let modifiers: [String: CGEventFlags] = ["ctrl": .maskControl, "opt": .maskAlternate, "cmd": .maskCommand, "shift": .maskShift]
        var flags: CGEventFlags = []
        for part in parts {
            guard let flag = modifiers[part] else { return nil }
            flags.insert(flag)
        }
        let named: [String: CGKeyCode] = ["return": 36, "escape": 53, "space": 49]
        guard let code = named[last] ?? (last.count == 1 ? usKeys[Character(last)]?.code : nil) else { return nil }
        return (code, flags)
    }

    /// Closes the window the run opened, only when the target's focused window carries its title.
    private func closeOwnWindow(in app: NSRunningApplication) async throws {
        guard let title = configuration.closeTitle else { return }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        let window: AXUIElement? = Self.attribute(root, kAXFocusedWindowAttribute)
        let windowTitle: String? = window.flatMap { Self.attribute($0, kAXTitleAttribute) }
        guard let windowTitle, windowTitle.contains(title) else {
            let shown = (windowTitle ?? "none").debugDescription
            log.append("left the window open: its title \(shown) does not contain \(title.debugDescription)")
            return
        }
        try await post(keyCode: 13, text: "w", flags: .maskCommand)
    }

    /// Makes sure typing lands in an editable field: the target's focused element when it is one,
    /// else the first text area whose placeholder or description contains the hint. A web page may
    /// ignore an Accessibility focus request (Chrome keeps the page focused), so the field is then
    /// clicked at its center, which is inside the window the run opened for itself.
    private func focusEditableField(in app: NSRunningApplication) async throws {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        if let focused: AXUIElement = Self.attribute(root, kAXFocusedUIElementAttribute), Self.isEditable(focused) { return }
        guard let hint = configuration.fieldHint, let field = Self.findField(under: root, hint: hint, depth: 0) else {
            throw GhostE2EError.setup("the target's focus is not in a text field")
        }
        AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        try? await Task.sleep(nanoseconds: 300_000_000)
        if let focused: AXUIElement = Self.attribute(root, kAXFocusedUIElementAttribute), Self.isEditable(focused) { return }
        guard let frame = Self.frame(of: field) else { throw GhostE2EError.setup("the field has no frame to click") }
        guard NSWorkspace.shared.frontmostApplication == app else { throw GhostE2EError.focusLost }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: center, mouseButton: .left)?.post(tap: .cghidEventTap)
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard let focused: AXUIElement = Self.attribute(root, kAXFocusedUIElementAttribute), Self.isEditable(focused) else {
            throw GhostE2EError.setup("could not focus the field")
        }
    }

    /// An element's frame in global top-left screen coordinates, as Accessibility and CGEvents use.
    static func frame(of element: AXUIElement) -> CGRect? {
        var position = CGPoint.zero, size = CGSize.zero
        guard let positionValue: AXValue = attribute(element, kAXPositionAttribute),
              let sizeValue: AXValue = attribute(element, kAXSizeAttribute),
              AXValueGetValue(positionValue, .cgPoint, &position), AXValueGetValue(sizeValue, .cgSize, &size)
        else { return nil }
        return CGRect(origin: position, size: size)
    }

    private static func isEditable(_ element: AXUIElement) -> Bool {
        let role: String? = attribute(element, kAXRoleAttribute)
        return ["AXTextArea", "AXTextField", "AXComboBox"].contains(role ?? "")
    }

    static func findField(under element: AXUIElement, hint: String, depth: Int, fromEnd: Bool = false) -> AXUIElement? {
        if isEditable(element) {
            let texts = [kAXPlaceholderValueAttribute, kAXDescriptionAttribute, kAXTitleAttribute]
                .compactMap { (name: String) -> String? in attribute(element, name) }
            if texts.contains(where: { $0.contains(hint) }) { return element }
        }
        guard depth < 40, let children: [AXUIElement] = attribute(element, kAXChildrenAttribute) else { return nil }
        // The composer is usually the last control after a long feed. Walk toward it first when
        // the caller wants that field, leaving the ordinary snapshot driver's search order intact.
        for index in children.indices {
            let child = children[fromEnd ? children.count - 1 - index : index]
            if let found = findField(under: child, hint: hint, depth: depth + 1, fromEnd: fromEnd) { return found }
        }
        return nil
    }

    /// Reads an Accessibility attribute as `T`; nil when it is missing or of another type.
    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    /// Asks Cotabby to capture the ghost and waits for its summary file.
    private func snapshot(_ label: String) async throws {
        let summary = configuration.snapshotFolder.appendingPathComponent("\(label).json")
        try? FileManager.default.removeItem(at: summary)
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("com.mrvplusone.cotabby.ghost-snapshot"), object: label, userInfo: nil, deliverImmediately: true
        )
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: summary.path) {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard FileManager.default.fileExists(atPath: summary.path) else {
            throw GhostE2EError.setup("Cotabby wrote no snapshot for \(label); was it launched with COTABBY_GHOST_SNAPSHOT_DIR?")
        }
    }

    /// Waits until the ghost trace has been quiet for `settle` seconds and returns what the ghost
    /// shows then (nil when hidden), or gives up after `timeout` seconds.
    @discardableResult
    private func waitForGhost(toSettle settle: TimeInterval, timeout: TimeInterval) async throws -> String? {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            readTrace()
            if Date().timeIntervalSince(lastTraceChange) >= settle, ghost != nil { return ghost }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return ghost
    }

    private func openTrace() throws -> FileHandle {
        if !FileManager.default.fileExists(atPath: configuration.tracePath) {
            FileManager.default.createFile(atPath: configuration.tracePath, contents: nil)
        }
        guard let handle = FileHandle(forReadingAtPath: configuration.tracePath) else {
            throw GhostE2EError.setup("cannot read the trace at \(configuration.tracePath)")
        }
        handle.seekToEndOfFile()
        return handle
    }

    private func readTrace() {
        guard let trace else { return }
        pendingTrace.append(trace.readDataToEndOfFile())
        while let newline = pendingTrace.firstIndex(of: 0x0A) {
            let line = pendingTrace[pendingTrace.startIndex..<newline]
            pendingTrace.removeSubrange(pendingTrace.startIndex...newline)
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            ghost = object["text"] as? String
            ghostHistory.append(ghost)
            lastTraceChange = Date()
        }
    }

    private func clearField() async throws {
        guard let field, let target else {
            try await post(keyCode: 0, text: "a", flags: .maskCommand)
            try await post(keyCode: 51, text: "\u{8}")
            return
        }
        // Only what the run typed is in the field, so deleting back to empty deletes nothing else;
        // stop at once if focus moved to another element.
        let root = AXUIElementCreateApplication(target.processIdentifier)
        for _ in 0..<400 {
            guard let focused: AXUIElement = Self.attribute(root, kAXFocusedUIElementAttribute), CFEqual(focused, field) else {
                throw GhostE2EError.focusLost
            }
            if Self.text(of: field).isEmpty { return }
            try await post(keyCode: 51, text: "\u{8}")
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        throw GhostE2EError.setup("the field did not empty")
    }

    /// The field's text without surrounding whitespace (an empty contenteditable may hold a newline).
    private static func text(of element: AXUIElement) -> String {
        let value: String? = attribute(element, kAXValueAttribute)
        return (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func type(_ character: Character) async throws {
        let key = usKeys[Character(character.lowercased())] ?? (0, false)
        try await post(keyCode: key.code, text: String(character), flags: character.isUppercase || key.shift ? .maskShift : [])
        try? await Task.sleep(nanoseconds: 45_000_000)
    }

    /// Posts one key down and up at the HID level, where Cotabby's taps see it before the app does.
    private func post(keyCode: CGKeyCode, text: String, flags: CGEventFlags = []) async throws {
        guard let target, NSWorkspace.shared.frontmostApplication == target else { throw GhostE2EError.focusLost }
        try await Self.postKey(keyCode: keyCode, text: text, flags: flags)
    }

    /// Shared native key path. Callers verify the app and editable field immediately before
    /// dispatch; an empty Unicode payload leaves the physical key for the input method to read.
    static func postKey(keyCode: CGKeyCode, text: String = "", flags: CGEventFlags = []) async throws {
        let source = CGEventSource(stateID: .hidSystemState)
        let units = Array(text.utf16)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            throw GhostE2EError.setup("Could not create the HID key press and release.")
        }
        for event in [down, up] {
            event.flags = flags
            if !units.isEmpty, flags.isEmpty || flags == .maskShift {
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
        }
        down.post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 12_000_000)
        up.post(tap: .cghidEventTap)
    }

    private func finish(_ error: String?) {
        var lines = log
        if let error { lines.append("aborted: \(error)") }
        try? FileManager.default.createDirectory(at: configuration.snapshotFolder, withIntermediateDirectories: true)
        try? (lines.joined(separator: "\n") + "\n").write(
            to: configuration.snapshotFolder.appendingPathComponent("\(configuration.label)-run.txt"), atomically: true, encoding: .utf8
        )
        previousApp?.activate()
        NSApp.terminate(nil)
    }
}
