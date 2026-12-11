import AppKit
import ApplicationServices

/// File overview:
/// The keyboard driver of Cotabby's ghost end-to-end test, run by `scripts/e2e/run_ghost_e2e.sh`.
///
/// The scenario and its checks live in `CotabbyTests/Evals/GhostTypingScenario.swift`, shared with
/// the in-process test; the script compiles both files into a small app. This app opens its own
/// window with a plain text view and types into it with real keystrokes posted to the system, so
/// Cotabby sees them exactly as it sees a person typing: through its event taps, the Accessibility
/// tree, its real model and its real ghost window. Cotabby writes every presented ghost to a trace
/// file (`GhostTrace`, enabled by `COTABBY_GHOST_TRACE`), and the app reads it back.
///
/// Posting keystrokes needs the Accessibility permission for this app. Every keystroke first checks
/// that this window still has the keyboard focus, so a click elsewhere stops the run instead of
/// typing into another app.
@main
@MainActor
enum GhostE2EApp {
    private static var driver: GhostE2EDriver?
    private static var snapshotDriver: GhostSnapshotDriver?
    private static var menuDriver: MenuSnapshotDriver?

    static func main() {
        let environment = ProcessInfo.processInfo.environment
        if let output = environment["PINYIN_OBSERVATION_REPORT"], let host = environment["PINYIN_OBSERVATION_APP"],
           let title = environment["PINYIN_OBSERVATION_WINDOW"], let target = environment["GHOST_E2E_TARGET_ID"] {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            Task { @MainActor in
                await PinyinEditorObservation.record(host: host, window: title, target: target, output: output)
                app.terminate(nil)
            }
            app.run()
            return
        }
        // The same app also drives the ghost pictures in other apps (`run_ghost_snapshots.sh`).
        if let configuration = GhostSnapshotDriver.Configuration(environment: environment) {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let driver = GhostSnapshotDriver(configuration: configuration)
            snapshotDriver = driver
            app.delegate = driver
            app.run()
            return
        }
        // And opens Cotabby's menu bar menu for its picture (`snapshot_menu.sh`).
        if let configuration = MenuSnapshotDriver.Configuration(environment: environment) {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let driver = MenuSnapshotDriver(configuration: configuration)
            menuDriver = driver
            app.delegate = driver
            app.run()
            return
        }
        guard let tracePath = environment["GHOST_E2E_TRACE"], let reportPath = environment["GHOST_E2E_REPORT"] else {
            FileHandle.standardError.write(Data("Set GHOST_E2E_TRACE and GHOST_E2E_REPORT\n".utf8))
            exit(2)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let script: GhostTypingScript = switch environment["GHOST_E2E_SCRIPT"] {
        case "chinese": .chinese
        case "mixed": .mixed
        default: .english
        }
        let driver = GhostE2EDriver(
            tracePath: tracePath,
            reportPath: reportPath,
            script: script,
            pinyinTarget: environment["GHOST_E2E_SCRIPT"] == "pinyin"
                ? (environment["GHOST_E2E_TARGET_ID"] ?? "com.mrvplusone.takotab") : nil,
            phraseLimit: environment["GHOST_E2E_PHRASES"].flatMap(Int.init)
        )
        self.driver = driver
        app.delegate = driver
        app.run()
    }
}

enum GhostE2EError: Error, CustomStringConvertible {
    case setup(String)
    case focusLost

    var description: String {
        switch self {
        case .setup(let message): message
        case .focusLost: "The test window lost the keyboard focus; stopped typing."
        }
    }
}

@MainActor
final class GhostE2EDriver: NSObject, NSApplicationDelegate, GhostTypingSurface {
    private let tracePath: String
    private let reportPath: String
    private let script: GhostTypingScript
    private let pinyinTarget: String?
    private let phraseLimit: Int?
    private var trace: FileHandle?
    private var pendingTrace = Data()
    private var window: NSWindow!
    private var textView: CompositionTextView!
    private var previousApp: NSRunningApplication?

    private(set) var presentations: [GhostPresentation] = []

    init(tracePath: String, reportPath: String, script: GhostTypingScript, pinyinTarget: String?, phraseLimit: Int?) {
        self.tracePath = tracePath
        self.reportPath = reportPath
        self.script = script
        self.pinyinTarget = pinyinTarget
        self.phraseLimit = phraseLimit
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Posting keystrokes to other processes' event taps needs the Accessibility permission. The
        // request shows the system prompt the first time; the run cannot continue until it is granted.
        guard CGPreflightPostEventAccess() else {
            CGRequestPostEventAccess()
            var report = GhostTypingReport()
            report.aborted = "Cotabby E2E needs the Accessibility permission (System Settings > Privacy & Security > Accessibility)."
            finish(report)
            return
        }
        previousApp = NSWorkspace.shared.frontmostApplication
        makeWindow()
        Task { await run() }
    }

    private func run() async {
        var report: GhostTypingReport
        do {
            if let pinyinTarget {
                try await waitForFocus()
                let result = try await PinyinCardCheck.run(in: textView, appID: pinyinTarget) { keyCode in
                    try await self.post(keyCode: keyCode, text: nil, shift: false)
                }
                finish(result)
                return
            }
            try openTrace()
            try await waitForFocus()
            // 0.35 s: Tako Tab's `typingPauseBeforeFollowingWords`, after which a suggestion shows more
            // than its next word (this driver is built apart from the app and cannot read it).
            report = await GhostTypingScenario(
                surface: self, script: script, phraseLimit: phraseLimit, fullGhostDelay: 0.35
            ).run()
        } catch {
            report = GhostTypingReport()
            report.aborted = "\(error)"
        }
        finish(report)
    }

    private func makeWindow() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 420),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Cotabby E2E (typing test, do not click)"
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        textView = CompositionTextView(frame: scroll.bounds)
        textView.reportsMarkedText = script.reportsMarkedText
        textView.autoresizingMask = [.width]
        textView.font = .systemFont(ofSize: 16)
        textView.textContainerInset = NSSize(width: 12, height: 12)
        // A person's field does not rewrite what they type; AppKit's helpers would (smart quotes,
        // corrections, its own inline predictions), and the typed text must match the ghost exactly.
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.inlinePredictionType = .no
        textView.string = pinyinTarget == nil ? script.prefill : PinyinCardCheck.prefill
        scroll.documentView = textView
        window.contentView = scroll
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(textView)
        // Keystrokes carry US key codes: a Chinese or other non-Roman input source would compose them
        // instead of inserting them, so this field accepts Roman sources only, as password fields do.
        if pinyinTarget == nil {
            textView.inputContext?.allowedInputSourceLocales = [NSAllRomanInputSourcesLocaleIdentifier]
        }
        textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        NSApp.activate(ignoringOtherApps: true)
    }

    /// macOS only lets an app take the focus another app holds when that app yields it, so a run
    /// started while, say, a browser window is frontmost stays in the background (measured
    /// 2026-12-04, macOS 26). The Accessibility permission this app already has for posting keys
    /// lets it make itself frontmost the way assistive apps do.
    private func waitForFocus() async throws {
        let ownApplication = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        for _ in 0..<50 where !(NSApp.isActive && window.isKeyWindow) {
            NSApp.activate(ignoringOtherApps: true)
            AXUIElementSetAttributeValue(ownApplication, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            window.makeKeyAndOrderFront(nil)
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard NSApp.isActive, window.isKeyWindow else { throw GhostE2EError.focusLost }
        try? await Task.sleep(nanoseconds: 1_000_000_000)
    }

    private func finish(_ report: GhostTypingReport) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var summary = report.summary
        if pinyinTarget != nil {
            let shown = report.checkpoints.last?.ghost
            let field = report.steps.first(where: { $0.kind == "tab" })?.input
            let inserted = field.flatMap { value in
                value.hasPrefix(PinyinCardCheck.prefill) ? String(value.dropFirst(PinyinCardCheck.prefill.count)) : nil
            }
            summary += "\nCard: \(shown?.debugDescription ?? "(none)")"
            summary += "\nInserted after Tab: \(inserted?.debugDescription ?? "(not observed)")"
            summary += "\nField after Tab: \(field?.debugDescription ?? "(not observed)")"
        }
        do {
            // The JSON is the completion marker consumed by the runner. Publish it only after
            // the human-readable summary is complete, including on an aborted scenario.
            let data = try encoder.encode(report)
            try summary.write(toFile: reportPath + ".txt", atomically: true, encoding: .utf8)
            try data.write(to: URL(fileURLWithPath: reportPath), options: .atomic)
        } catch {
            FileHandle.standardError.write(Data("Could not write report at \(reportPath): \(error)\n".utf8))
        }
        previousApp?.activate()
        NSApp.terminate(nil)
    }

    // MARK: GhostTypingSurface

    var textBeforeCaret: String { textView.string }

    /// Reads the lines Cotabby appended to the trace since the last call.
    func refresh() {
        guard let trace else { return }
        pendingTrace.append(trace.readDataToEndOfFile())
        while let newline = pendingTrace.firstIndex(of: 0x0A) {
            let line = pendingTrace[pendingTrace.startIndex..<newline]
            pendingTrace.removeSubrange(pendingTrace.startIndex...newline)
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let time = object["t"] as? Double
            else { continue }
            presentations.append(GhostPresentation(
                time: time, text: object["text"] as? String, ends: object["ends"] as? Bool ?? false,
                cut: object["cut"] as? Bool ?? false
            ))
        }
    }

    func press(_ character: Character) async throws {
        let key = usKeys[Character(character.lowercased())] ?? (0, false)
        try await post(keyCode: key.code, text: String(character), shift: character.isUppercase || key.shift)
    }

    func pressTab() async throws {
        try await post(keyCode: 48, text: "\t", shift: false)
    }

    /// Types a word the way a Chinese input method does: real keys, one per character, which the
    /// text view composes as marked text (`CompositionTextView`), then Space to commit a Chinese word
    /// or Return to commit English letters as typed. Punctuation, digits and spaces are typed as keys.
    func commit(_ word: String) async throws {
        guard GhostTypingScript.isComposed(word) else {
            for character in word { try await press(character) }
            return
        }
        let isChinese = word.contains(where: GhostTypingScript.isSpaceless)
        textView.pendingWord = word
        for character in word {
            if isChinese {
                try await post(keyCode: 7, text: "x", shift: false)
            } else {
                let key = usKeys[Character(character.lowercased())] ?? (0, false)
                try await post(keyCode: key.code, text: String(character), shift: character.isUppercase || key.shift)
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        try await post(keyCode: isChinese ? 49 : 36, text: isChinese ? " " : "\r", shift: false)
    }

    /// Starts reading the trace from its current end: only this run's presentations count.
    private func openTrace() throws {
        if !FileManager.default.fileExists(atPath: tracePath) {
            FileManager.default.createFile(atPath: tracePath, contents: nil)
        }
        guard let handle = FileHandle(forReadingAtPath: tracePath) else {
            throw GhostE2EError.setup("cannot read the trace at \(tracePath)")
        }
        handle.seekToEndOfFile()
        trace = handle
    }

    /// Posts one key down and up at the HID level, where Cotabby's session taps see it before the
    /// focused app does, as with a real keyboard.
    private func post(keyCode: CGKeyCode, text: String?, shift: Bool) async throws {
        guard NSApp.isActive, window.isKeyWindow, window.firstResponder === textView else { throw GhostE2EError.focusLost }
        let source = CGEventSource(stateID: .hidSystemState)
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: isDown) else { continue }
            // Set, not added to: an event from the HID source starts with whatever modifiers that
            // source last saw, and a stray one makes Tab no longer match the accept key.
            event.flags = shift ? .maskShift : []
            // The real input method must translate the hardware key itself. Ordinary ghost
            // scenarios supply literal Unicode to make their scripted text layout-independent.
            if let text {
                let units = Array(text.utf16)
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
            event.post(tap: .cghidEventTap)
            if isDown { try? await Task.sleep(nanoseconds: 12_000_000) }
        }
    }
}

/// The test field, which stands in for an input method while `pendingWord` is set: each key adds a
/// letter to a marked span (the composition, which Accessibility reports as `AXTextInputMarkedRange`)
/// and Space or Return replaces it with the word (a Chinese word for Space, the typed letters for
/// Return). A real Chinese input source cannot be driven reliably from a
/// script (candidate choice, user dictionaries), and this gives Cotabby the same keys and marked text.
final class CompositionTextView: NSTextView {
    var pendingWord: String?
    private(set) var receivedTabs = 0
    private(set) var pasteActions = 0

    override func paste(_ sender: Any?) {
        pasteActions += 1
        super.paste(sender)
    }
    /// False stands in for hosts that report no marked text: the composing letters go in as plain
    /// text, which the commit then replaces (Space) or keeps (Return).
    var reportsMarkedText = true
    private var spelling = ""

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 48 { receivedTabs += 1 }
        guard let word = pendingWord else { return super.keyDown(with: event) }
        if event.characters == " " || event.keyCode == 36 {
            if reportsMarkedText {
                insertText(word, replacementRange: NSRange(location: NSNotFound, length: 0))
            } else {
                let length = (spelling as NSString).length
                let end = selectedRange().location
                insertText(word, replacementRange: NSRange(location: end - length, length: length))
            }
            pendingWord = nil
            spelling = ""
        } else {
            let key = event.characters ?? ""
            spelling += key
            if reportsMarkedText {
                setMarkedText(
                    spelling, selectedRange: NSRange(location: (spelling as NSString).length, length: 0),
                    replacementRange: NSRange(location: NSNotFound, length: 0)
                )
            } else {
                insertText(key, replacementRange: NSRange(location: NSNotFound, length: 0))
            }
        }
    }
}

/// ANSI (US) virtual key codes for the characters the scenario and the model's text use; `shift`
/// marks characters typed with Shift. Anything else is posted with key code 0 and its text, which
/// text views insert from the text alone. Shared with `GhostSnapshotDriver`.
let usKeys: [Character: (code: CGKeyCode, shift: Bool)] = [
    "a": (0, false), "s": (1, false), "d": (2, false), "f": (3, false), "h": (4, false), "g": (5, false),
    "z": (6, false), "x": (7, false), "c": (8, false), "v": (9, false), "b": (11, false), "q": (12, false),
    "w": (13, false), "e": (14, false), "r": (15, false), "y": (16, false), "t": (17, false), "1": (18, false),
    "2": (19, false), "3": (20, false), "4": (21, false), "6": (22, false), "5": (23, false), "9": (25, false),
    "7": (26, false), "-": (27, false), "8": (28, false), "0": (29, false), "o": (31, false), "u": (32, false),
    "i": (34, false), "p": (35, false), "l": (37, false), "j": (38, false), "'": (39, false), "k": (40, false),
    ";": (41, false), ",": (43, false), "/": (44, false), "n": (45, false), "m": (46, false), ".": (47, false),
    " ": (49, false), "?": (44, true), "!": (18, true), ":": (41, true), "\"": (39, true), "(": (25, true),
    ")": (29, true)
]
