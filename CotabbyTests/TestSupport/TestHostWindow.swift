import AppKit
import ApplicationServices
import XCTest

/// The windows the live Accessibility suites host their real AppKit fields in.
///
/// Those suites read the test host's own fields over Accessibility, so the fields need a real
/// window that is ordered in: Accessibility describes only what a window shows. Nothing of it may
/// reach the screen of whoever runs the suite, though. Agents run it many times a day on Jiayi's
/// Mac, and its "Cotabby resolver test host" windows kept appearing over their work (Dec 5 2026).
/// So the window is fully transparent, casts no shadow and lets every click through to what is
/// beneath: Accessibility still sees it and its fields as before, and the person at the Mac sees
/// and touches nothing.
enum TestHostWindow {
    @MainActor
    static func make(contentRect: NSRect, title: String = "Tako Tab test host") -> NSWindow {
        let window = NSWindow(contentRect: contentRect, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = title
        window.alphaValue = 0
        window.hasShadow = false
        window.ignoresMouseEvents = true
        return window
    }

    /// Skips before any window opens unless the test host is trusted for Accessibility. Untrusted, the
    /// host cannot read even its own windows: each live test used to open its window, wait three
    /// seconds for an Accessibility tree that never came and skip. On Jiayi's Mac, where a test host
    /// built in DerivedData is never on the Accessibility list, that was every one of them, a minute
    /// of each suite run with nothing tested (Dec 5 2026).
    static func requireTrustedHost() throws {
        guard AXIsProcessTrusted() else {
            throw XCTSkip("The test host is not trusted for Accessibility")
        }
    }

    /// Skips unless the run asked for the tests that read the system-wide focused element. Those
    /// need the test host frontmost with its field key, which takes the keyboard from whoever is
    /// typing, so they run only when asked: `TEST_RUNNER_COTABBY_LIVE_FOCUS_TESTS=1`.
    static func requireSystemFocusOptIn() throws {
        guard ProcessInfo.processInfo.environment["COTABBY_LIVE_FOCUS_TESTS"] == "1" else {
            throw XCTSkip("Takes the keyboard focus; set TEST_RUNNER_COTABBY_LIVE_FOCUS_TESTS=1 to run")
        }
        try requireTrustedHost()
    }
}
