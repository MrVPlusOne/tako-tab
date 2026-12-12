import AppKit
import ApplicationServices

/// Drives one real WeChat composition in the harness's own text view. The keyboard driver checks
/// focus before posting each key. The answer comes from the on-screen app panel, independently
/// of the engine's logits, the app's logs and the text the test field subsequently receives.
@MainActor
enum PinyinCardCheck {
    static let prefill = "这个办法值得"

    static func run(
        in field: CompositionTextView, appID: String, press: (CGKeyCode) async throws -> Void
    ) async throws -> GhostTypingReport {
        let sourceID = "com.tencent.inputmethod.wetype.pinyin"
        guard let context = field.inputContext, let previousSource = context.selectedKeyboardInputSource,
              context.keyboardInputSources?.contains(sourceID) == true else {
            throw GhostE2EError.setup("WeChat Pinyin is unavailable in the test window.")
        }
        // Select it for this field and return the input source after the scenario, including
        // aborts. If someone deliberately switched away in the meantime, keep their selection.
        if previousSource != sourceID { context.selectedKeyboardInputSource = sourceID }
        defer {
            if previousSource != sourceID, context.selectedKeyboardInputSource == sourceID {
                context.selectedKeyboardInputSource = previousSource
            }
        }
        let sourceDeadline = Date().addingTimeInterval(2)
        while context.selectedKeyboardInputSource != sourceID, Date() < sourceDeadline {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        guard context.selectedKeyboardInputSource == sourceID else {
            throw GhostE2EError.setup("The test field could not select WeChat Pinyin.")
        }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: appID).first else {
            throw GhostE2EError.setup("The autocomplete app is not running.")
        }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.1)
        var report = GhostTypingReport()
        // The original programmatic test app has no Edit menu. Probe it as shipped, then give
        // the responder chain the same ordinary Paste command a document editor exposes.
        let originalControl = try await ordinaryTab(in: field, prefix: "The months are January, February,", pid: app.processIdentifier, press: press)
        let native = try await menuLessComposition(in: field, app: appElement, pid: app.processIdentifier, press: press)
        installPasteMenu()
        let editorControl = try await ordinaryTab(in: field, prefix: "The days are Monday, Tuesday,", pid: app.processIdentifier, press: press)
        report.controls = ["Original host: " + originalControl.detail, "Menu-less pinyin: " + native.detail,
                           "Host with Edit > Paste: " + editorControl.detail]
        if !native.passed { report.failures.append("The menu-less host did not retain a usable native composition.") }
        if !editorControl.inserted { report.failures.append("Ordinary Tab did not insert via Paste in the document-style host.") }

        try await reset(field, text: prefill, press: press)
        let keys = "uiui"
        for key in keys {
            try await press(usKeys[key]!.code)
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let composing = field.string
            let echo = composing.dropFirst(prefill.count)
            let matches = composing.hasPrefix(prefill) && echo.filter { $0 != "'" && $0 != "’" } == keys
            if matches, field.hasMarkedText() || echo.count > keys.count,
               let offer = visibleOffer(in: appElement, pid: app.processIdentifier) {
                let shown = offer.chunk + offer.tail
                report.checkpoints.append(.init(label: "pinyin card", textBeforeCaret: composing, ghost: shown,
                                                ghostEnds: false, ghostCut: false, firstGhostMilliseconds: nil))
                if shown.hasPrefix("试试，"), offer.chunk != "试试，" {
                    report.failures.append("uiui should take 试试， on this card; the underline covers \(offer.chunk.debugDescription).")
                }
                report.controls?.append("First Tab on card: \(offer.chunk.debugDescription)")
                if let underline = offer.underline {
                    report.controls?.append("Underline reported by the card: \(underline.debugDescription)")
                    if underline != String(offer.chunk.reversed().drop(while: \.isWhitespace).reversed()) {
                        report.failures.append("Underline and accepted unit disagree.")
                    }
                } else {
                    report.controls?.append("The card did not expose underline attributes through Accessibility.")
                }
                try await press(48)
                let expected = prefill + offer.chunk
                let pasteDeadline = Date().addingTimeInterval(3)
                while Date() < pasteDeadline, field.string != expected || field.hasMarkedText() {
                    try await Task.sleep(nanoseconds: 30_000_000)
                }
                report.steps.append(.init(kind: "tab", shownBefore: shown, input: field.string, shownAfter: nil))
                guard field.string == expected, !field.hasMarkedText() else {
                    report.failures.append("After Tab expected \(expected.debugDescription), got \(field.string.debugDescription).")
                    return report
                }
                if !offer.tail.isEmpty {
                    let result = try await takeOrdinaryTab(in: field, pid: app.processIdentifier, press: press)
                    report.controls?.append("Remaining tail: " + result.detail)
                    if !result.inserted || !offer.tail.hasPrefix(result.added) {
                        report.failures.append("A second Tab did not take the start of the displayed remainder.")
                    }
                }
                report.passed = report.failures.isEmpty
                return report
            }
            try await Task.sleep(nanoseconds: 60_000_000)
        }
        let frames = overlayFrames(pid: app.processIdentifier)
        let windows = attribute(kAXWindowsAttribute, on: appElement) as? [AXUIElement] ?? []
        let visible = windows.filter { window in
            GhostSnapshotDriver.frame(of: window).map { frames.contains($0.integral) } == true
        }
        let cardLabels = visible.flatMap { staticLabels(in: $0) }.filter { $0.id == "PinyinCompletion" }
        report.controls?.append("On-screen overlays=\(frames.count), matching AX windows=\(visible.count), completion labels=\(cardLabels.count).")
        report.failures.append("No visible, readable pinyin card for the real composition. Field: \(field.string.debugDescription).")
        return report
    }

    /// Without a host Paste command no Tako Tab card may take ownership. Prove the spelling
    /// survived long enough to select a native candidate with Space, without any paste action.
    private static func menuLessComposition(
        in field: CompositionTextView, app: AXUIElement, pid: pid_t, press: (CGKeyCode) async throws -> Void
    ) async throws -> (passed: Bool, detail: String) {
        try await reset(field, text: prefill, press: press)
        let pastes = field.pasteActions
        for key in "uiui" {
            try await press(usKeys[key]!.code)
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        let deadline = Date().addingTimeInterval(1)
        var sawOffer = false
        while Date() < deadline {
            if visibleOffer(in: app, pid: pid) != nil { sawOffer = true }
            try await Task.sleep(nanoseconds: 60_000_000)
        }
        let before = field.string
        let spelling = before.dropFirst(prefill.count).filter { $0 != "'" && $0 != "’" }
        let hadComposition = before.hasPrefix(prefill) && spelling == "uiui" && field.hasMarkedText()
        try await press(49)
        let commitDeadline = Date().addingTimeInterval(1)
        while Date() < commitDeadline, field.hasMarkedText() || field.string == before {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        let addition = field.string.dropFirst(prefill.count)
        let committed = field.string.hasPrefix(prefill) && !field.hasMarkedText()
            && addition.unicodeScalars.contains { $0.properties.isIdeographic }
        return (!sawOffer && hadComposition && committed && field.pasteActions == pastes,
                "card=\(sawOffer), before Space=\(before.debugDescription), after Space=\(field.string.debugDescription), pastes=\(field.pasteActions - pastes)")
    }

    /// The input method stays selected for the ordinary Tab so the app chooses its normal IME
    /// paste path. The probe observes the host's responder and its actual text independently.
    private static func ordinaryTab(
        in field: CompositionTextView, prefix: String, pid: pid_t, press: (CGKeyCode) async throws -> Void
    ) async throws -> (inserted: Bool, added: String, detail: String) {
        try await reset(field, text: prefix, press: press)
        try await press(49)
        try await Task.sleep(nanoseconds: 160_000_000)
        return try await takeOrdinaryTab(in: field, pid: pid, press: press)
    }

    private static func takeOrdinaryTab(
        in field: CompositionTextView, pid: pid_t, press: (CGKeyCode) async throws -> Void
    ) async throws -> (inserted: Bool, added: String, detail: String) {
        let untilShown = Date().addingTimeInterval(6)
        var frames = overlayFrames(pid: pid)
        while frames.isEmpty, Date() < untilShown {
            try await Task.sleep(nanoseconds: 50_000_000)
            frames = overlayFrames(pid: pid)
        }
        guard !frames.isEmpty else { return (false, "", "no ordinary overlay appeared") }
        let before = field.string, pasteCount = field.pasteActions, tabCount = field.receivedTabs
        try await press(48)
        let untilInserted = Date().addingTimeInterval(1)
        while field.string == before, Date() < untilInserted { try await Task.sleep(nanoseconds: 30_000_000) }
        let added = field.string.hasPrefix(before) ? String(field.string.dropFirst(before.count)) : ""
        let passed = !added.isEmpty && added != "\t" && field.receivedTabs == tabCount && field.pasteActions > pasteCount
        let detail = "raw Tab=\(field.receivedTabs - tabCount), Paste actions=\(field.pasteActions - pasteCount), inserted=\(added.debugDescription)"
        return (passed, added, detail)
    }

    private static func reset(
        _ field: CompositionTextView, text: String, press: (CGKeyCode) async throws -> Void
    ) async throws {
        try await press(53)
        field.insertText(text, replacementRange: NSRange(location: 0, length: field.string.utf16.count))
        field.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
        try await Task.sleep(nanoseconds: 300_000_000)
    }

    private static func installPasteMenu() {
        let menu = NSApp.mainMenu ?? NSMenu()
        if menu.items.isEmpty {
            let appItem = NSMenuItem()
            menu.addItem(appItem)
            appItem.submenu = NSMenu(title: "Cotabby E2E")
        }
        let editItem = NSMenuItem()
        menu.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editItem.submenu = edit
        NSApp.mainMenu = menu
    }

    /// AX can retain hidden windows. Match its window frame to a WindowServer window belonging
    /// to the same process, then read the card's two labels (suggestion and Tab hint).
    private static func overlayFrames(pid: pid_t) -> [CGRect] {
        Array(overlayWindows(pid: pid).values)
    }

    static func overlayWindows(pid: pid_t) -> [CGWindowID: CGRect] {
        let onScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], .zero) as? [[String: Any]] ?? []
        var windows: [CGWindowID: CGRect] = [:]
        for info in onScreen {
            guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let layer = info[kCGWindowLayer as String] as? Int, layer > NSWindow.Level.statusBar.rawValue,
                  let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = bounds["X"], let y = bounds["Y"], let w = bounds["Width"], let h = bounds["Height"]
            else { continue }
            windows[id] = CGRect(x: x, y: y, width: w, height: h).integral
        }
        return windows
    }

    struct VisibleOffer {
        let chunk: String
        let tail: String
        let underline: String?
        let windowID: CGWindowID
    }

    static func visibleOffer(in app: AXUIElement, pid: pid_t) -> VisibleOffer? {
        let windows = overlayWindows(pid: pid)
        guard !windows.isEmpty else { return nil }
        for window in attribute(kAXWindowsAttribute, on: app) as? [AXUIElement] ?? [] {
            guard let frame = GhostSnapshotDriver.frame(of: window) else { continue }
            let matches = windows.filter { $0.value == frame.integral }
            guard matches.count == 1, let id = matches.first?.key else { continue }
            let labels = staticLabels(in: window)
            guard let label = labels.first(where: { $0.id == "PinyinCompletion" }),
                  let help = labels.first(where: { $0.value == "Tab" })?.help, help.hasPrefix("Accept ") else { continue }
            let chunk = String(help.dropFirst("Accept ".count))
            let text = label.value
            if !chunk.isEmpty, text.hasPrefix(chunk) {
                return VisibleOffer(chunk: chunk, tail: String(text.dropFirst(chunk.count)),
                                    underline: underlinedText(of: label.element, text: text), windowID: id)
            }
        }
        return nil
    }

    private static func staticLabels(in element: AXUIElement) -> [(id: String?, value: String, help: String?, element: AXUIElement)] {
        if attribute(kAXRoleAttribute, on: element) as? String == kAXStaticTextRole as String,
           let value = attribute(kAXValueAttribute, on: element),
           let text = (value as? String) ?? (value as? NSAttributedString)?.string {
            return [(attribute(kAXIdentifierAttribute, on: element) as? String, text,
                     attribute(kAXHelpAttribute, on: element) as? String, element)]
        }
        let children = attribute(kAXChildrenAttribute, on: element) as? [AXUIElement] ?? []
        return children.flatMap { staticLabels(in: $0) }
    }

    private static func underlinedText(of label: AXUIElement, text: String) -> String? {
        var range = CFRange(location: 0, length: text.utf16.count)
        guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
        var result: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            label, kAXAttributedStringForRangeParameterizedAttribute as CFString, parameter, &result
        ) == .success, let styled = result as? NSAttributedString, styled.string == text else { return nil }
        var underlined = ""
        styled.enumerateAttributes(in: NSRange(location: 0, length: styled.length)) { attributes, span, _ in
            let key = NSAttributedString.Key(kAXUnderlineTextAttribute.takeUnretainedValue() as String)
            let style = (attributes[key] ?? attributes[.underlineStyle]) as? NSNumber
            if style?.intValue ?? 0 != 0 { underlined += (text as NSString).substring(with: span) }
        }
        return underlined.isEmpty ? nil : underlined
    }

    private static func attribute(_ name: String, on element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
}
