import AppKit
import WebKit

/// File overview:
/// The hidden-content scenario of the keyboard ghost test (`GHOST_E2E_SCENARIO=hidden-content`).
///
/// A web page puts an emoji image right after the caret and hides it from Accessibility, the way
/// Slack's composer does (read 2026-12-04: the emoji is in neither its text nor its element tree), so
/// Accessibility says the caret ends its line. Cotabby must still see the emoji and show the card,
/// not an inline ghost over it. As a control, with the caret moved past the emoji to the real end of
/// the line, the ghost must be inline: the check must not send ordinary end-of-line ghosts to the
/// card. Nothing here types outside this app's own window.
extension GhostE2EDriver {
    private static let emoji = "data:image/svg+xml;utf8,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 20 20'>"
        + "<circle cx='10' cy='10' r='9' fill='%23FFC83D'/><circle cx='7' cy='8' r='1.4'/><circle cx='13' cy='8' r='1.4'/>"
        + "<path d='M6 12 Q10 16 14 12' stroke='black' stroke-width='1.2' fill='none'/></svg>"

    private static let page = """
    <html><body style="margin:0;background:#fff;color:#1d1c1d;font:17px -apple-system">
    <div id="f" contenteditable="true" style="padding:16px;outline:none;line-height:26px">\
    Thanks for the quick update. I think we should <img aria-hidden="true" alt="" src="\(emoji)" \
    style="width:22px;height:22px;vertical-align:-5px"></div>
    <script>
    function caretBeforeImage() {
      const f = document.getElementById('f'); f.focus();
      const r = document.createRange(); r.setStartBefore(f.querySelector('img')); r.collapse(true);
      const s = getSelection(); s.removeAllRanges(); s.addRange(r);
    }
    </script></body></html>
    """

    func makeWebWindow() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Cotabby E2E (typing test, do not click)"
        let web = WKWebView(frame: window.contentView!.bounds)
        web.autoresizingMask = [.width, .height]
        web.loadHTMLString(Self.page, baseURL: nil)
        window.contentView = web
        webView = web
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Types once with the emoji right after the caret and once at the true end of the line, and
    /// checks how the settled ghost is shown each time.
    func runHiddenContent() async throws -> GhostTypingReport {
        var report = GhostTypingReport()
        guard let web = webView as? WKWebView else { throw GhostE2EError.setup("no web view") }
        try await pause(1.5)
        window.makeFirstResponder(web)
        _ = try? await web.evaluateJavaScript("caretBeforeImage()")
        try await pause(1)

        try await typeWeb(" move")
        let before = await settledGhost(timeout: 90)
        report.checkpoints.append(.init(label: "emoji after the caret", textBeforeCaret: "…we should move", ghost: before?.text,
                                        ghostEnds: before?.ends ?? false, ghostCut: before?.cut ?? false, firstGhostMilliseconds: nil))
        if before?.text == nil {
            report.failures.append("No ghost with the emoji after the caret")
        } else if before?.mode != "mirror" {
            report.failures.append("Ghost \"\(before?.text ?? "")\" was drawn \(before?.mode ?? "?") over the emoji after the caret; expected the card")
        }

        // Cmd-Right: to the end of the line, past the emoji. Escape first, so the key moves the
        // caret instead of meeting a suggestion.
        try await post(keyCode: 53, text: "\u{1b}", flags: [])
        try await pause(0.3)
        try await post(keyCode: 124, text: "", flags: .maskCommand)
        try await pause(0.5)
        try await typeWeb(" Also")
        let after = await settledGhost(timeout: 10)
        report.checkpoints.append(.init(label: "end of the line", textBeforeCaret: "…🙂 Also", ghost: after?.text,
                                        ghostEnds: after?.ends ?? false, ghostCut: after?.cut ?? false, firstGhostMilliseconds: nil))
        if after?.text == nil {
            report.failures.append("No ghost at the end of the line")
        } else if after?.mode != "inline" {
            report.failures.append("Ghost \"\(after?.text ?? "")\" at the end of the line was shown \(after?.mode ?? "?"); expected inline")
        }
        report.passed = report.failures.isEmpty
        return report
    }

    private func typeWeb(_ text: String) async throws {
        for character in text {
            try await press(character)
            try await pause(0.09)
        }
    }

    /// The last presentation once nothing has changed for 0.8 s while a ghost shows, or at `timeout`.
    private func settledGhost(timeout: Double) async -> GhostPresentation? {
        let start = Date()
        var seen = -1
        var changedAt = Date()
        while Date().timeIntervalSince(start) < timeout {
            refresh()
            if presentations.count != seen {
                seen = presentations.count
                changedAt = Date()
            }
            if presentations.last?.text != nil, Date().timeIntervalSince(changedAt) >= 0.8 { break }
            try? await pause(0.05)
        }
        return presentations.last
    }

    private func pause(_ seconds: Double) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}
