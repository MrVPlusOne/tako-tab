import AppKit
import ApplicationServices

/// File overview:
/// Opens Cotabby Dev's menu bar menu for a picture, run by `scripts/e2e/snapshot_menu.sh`.
///
/// The menu is the real SwiftUI panel with the real settings, so a picture of it shows exactly what
/// the user sees. Opening it from a script needs the Accessibility permission, which this app (the
/// "Cotabby E2E" test app) already holds: it presses Cotabby Dev's status item through the
/// Accessibility tree, without moving the mouse or typing. It then writes the panel's window number
/// to a file for the script, which captures that one window with `screencapture -l` (the script's
/// own Screen Recording grant), waits for the script to say it is done, and closes the menu again.
@MainActor
final class MenuSnapshotDriver: NSObject, NSApplicationDelegate {
    struct Configuration {
        let cotabbyBundleID: String
        /// Where the panel's window number goes once it is on screen.
        let windowFile: URL
        /// The script creates this file once it has the picture; the menu is then closed.
        let doneFile: URL

        init?(environment: [String: String]) {
            guard let window = environment["MENU_SNAPSHOT_WINDOW_FILE"], let done = environment["MENU_SNAPSHOT_DONE_FILE"]
            else { return nil }
            cotabbyBundleID = environment["MENU_SNAPSHOT_BUNDLE"] ?? "com.mrvplusone.tabby.dev"
            windowFile = URL(fileURLWithPath: window)
            doneFile = URL(fileURLWithPath: done)
        }
    }

    private let configuration: Configuration

    init(configuration: Configuration) {
        self.configuration = configuration
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            do {
                try await run()
            } catch {
                FileHandle.standardError.write(Data("\(error)\n".utf8))
                try? "error: \(error)".write(to: configuration.windowFile, atomically: true, encoding: .utf8)
            }
            NSApp.terminate(nil)
        }
    }

    private func run() async throws {
        guard AXIsProcessTrusted() else {
            throw GhostE2EError.setup("Cotabby E2E needs the Accessibility permission.")
        }
        guard let cotabby = NSRunningApplication.runningApplications(withBundleIdentifier: configuration.cotabbyBundleID).first
        else { throw GhostE2EError.setup("\(configuration.cotabbyBundleID) is not running.") }
        let item = try statusItem(of: cotabby)
        AXUIElementPerformAction(item, kAXPressAction as CFString)
        defer { AXUIElementPerformAction(item, kAXPressAction as CFString) }

        let windowNumber = try await panelWindowNumber(of: cotabby.processIdentifier)
        // Let SwiftUI finish its first layout pass and the refresh it runs on presentation.
        try await Task.sleep(nanoseconds: 800_000_000)
        try "\(windowNumber)".write(to: configuration.windowFile, atomically: true, encoding: .utf8)
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: configuration.doneFile.path) {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// The app's menu bar extra: the first item of its `AXExtrasMenuBar`.
    private func statusItem(of app: NSRunningApplication) throws -> AXUIElement {
        let element = AXUIElementCreateApplication(app.processIdentifier)
        var bar: CFTypeRef?
        var children: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXExtrasMenuBar" as CFString, &bar) == .success,
              let bar, CFGetTypeID(bar) == AXUIElementGetTypeID(),
              // The Core Foundation type was checked above, so this cast cannot fail.
              AXUIElementCopyAttributeValue(bar as! AXUIElement, kAXChildrenAttribute as CFString, &children) == .success,
              let items = children as? [AXUIElement], let first = items.first
        else { throw GhostE2EError.setup("Found no menu bar item for \(app.localizedName ?? "the app").") }
        return first
    }

    /// The menu panel: the app's largest on-screen window, which appears once the item is pressed.
    private func panelWindowNumber(of pid: pid_t) async throws -> Int {
        for _ in 0..<40 {
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            let panel = windows
                .filter { ($0[kCGWindowOwnerPID as String] as? pid_t) == pid }
                .compactMap { info -> (number: Int, area: CGFloat)? in
                    guard let number = info[kCGWindowNumber as String] as? Int,
                          let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
                          let width = bounds["Width"], let height = bounds["Height"], height > 120
                    else { return nil }
                    return (number, width * height)
                }
                .max { $0.area < $1.area }
            if let panel { return panel.number }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw GhostE2EError.setup("The menu did not open.")
    }
}
