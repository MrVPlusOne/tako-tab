import AppKit
import SwiftUI

/// File overview:
/// Owns the one "Recent Completions" window, reusing it when opened again from the menu.
@MainActor
final class CompletionLogWindowCoordinator: NSObject, NSWindowDelegate {
    // Deinit runs off the main actor: see `OverlayController` on the macOS 15 back-deploy abort.
    nonisolated deinit {}

    private let store: CompletionLogStore
    private let replayer: CompletionReplayer
    private var windowController: NSWindowController?

    init(store: CompletionLogStore, replayer: CompletionReplayer) {
        self.store = store
        self.replayer = replayer
        super.init()
        observeSnapshotRequests()
    }

    /// For design reviews only (launched with `COTABBY_GHOST_SNAPSHOT_DIR`, see
    /// `GhostSnapshotRecorder`): a `snapshotNotification` whose object is "light" or "dark" opens
    /// this window in that appearance and saves a picture of it as `completion-log-<object>.png`.
    private func observeSnapshotRequests() {
        guard GhostSnapshotRecorder.snapshotFolder != nil else { return }
        DistributedNotificationCenter.default().addObserver(
            forName: Self.snapshotNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let appearance = (notification.object as? String) ?? "light"
            MainActor.assumeIsolated {
                guard let self else { return }
                self.show(activate: false)
                guard let window = self.windowController?.window else { return }
                window.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    try? await GhostSnapshotRecorder.captureWindow(window, file: "completion-log-\(appearance).png")
                    window.appearance = nil
                    window.close()
                }
            }
        }
    }

    static let snapshotNotification = Notification.Name("com.mrvplusone.cotabby.completion-log-snapshot")

    /// Opens the window, or brings it back. `activate: false` only orders it in front, leaving the
    /// keyboard focus where it is (the design-review pictures, taken while someone may be typing).
    func show(activate: Bool = true) {
        if let window = windowController?.window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            bringToFront(window, activate: activate)
            return
        }
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1100, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Recent Completions"
        window.center()
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 820, height: 520)
        window.setFrameAutosaveName("CotabbyCompletionLogWindow")
        window.delegate = self
        window.contentViewController = NSHostingController(
            rootView: CompletionLogView(store: store, replayer: replayer)
        )
        windowController = NSWindowController(window: window)
        bringToFront(window, activate: activate)
    }

    private func bringToFront(_ window: NSWindow, activate: Bool) {
        guard activate else {
            window.orderFrontRegardless()
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        windowController = nil
    }
}
