import AppKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// File overview:
/// Pictures of the inline ghost in its host, for reviewing how the ghost looks
/// (`scripts/e2e/run_ghost_snapshots.sh`).
///
/// Launch with `COTABBY_GHOST_SNAPSHOT_DIR=<folder>`; then every `notificationName` distributed
/// notification (its object is a label) captures the ghost on screen with the host's own text
/// before it as `<folder>/<label>.png`, and `<label>.json`, written last, says what the ghost showed
/// and which part of it the next Tab takes. `CompletionLogWindowCoordinator` uses the same folder
/// for pictures of the Recent Completions window. Without the variable nothing is observed or
/// captured.
///
/// Owned by `OverlayController`, which hands it what is on screen: the inline ghost, or the card
/// shown when text follows the caret.
@MainActor
final class GhostSnapshotRecorder {
    static let notificationName = Notification.Name("com.mrvplusone.cotabby.ghost-snapshot")

    /// What the overlay shows.
    enum Visible {
        case inline(GhostTextPanelView, NSPanel)
        case card(MirrorOverlayLayout, NSPanel)
    }

    private let folder: URL
    /// The overlay while one is on screen, else nil.
    private let visibleGhost: () -> Visible?
    private var observer: NSObjectProtocol?
    private var isCapturing = false

    nonisolated deinit {}

    /// Where pictures go; nil unless launched with `COTABBY_GHOST_SNAPSHOT_DIR`.
    static let snapshotFolder: URL? = ProcessInfo.processInfo.environment["COTABBY_GHOST_SNAPSHOT_DIR"]
        .map { URL(fileURLWithPath: $0, isDirectory: true) }

    init?(visibleGhost: @escaping () -> Visible?) {
        guard let folder = Self.snapshotFolder else { return nil }
        self.folder = folder
        self.visibleGhost = visibleGhost
        observer = DistributedNotificationCenter.default().addObserver(
            forName: Self.notificationName, object: nil, queue: .main
        ) { [weak self] notification in
            let label = (notification.object as? String) ?? "ghost"
            MainActor.assumeIsolated {
                guard let self, !self.isCapturing else { return }
                self.isCapturing = true
                Task { @MainActor in
                    await self.capture(label: label)
                    self.isCapturing = false
                }
            }
        }
    }

    /// Captures the ghost on screen with the host's text before it.
    private func capture(label: String) async {
        var summary: [String: Any] = ["label": label, "dark": NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua]
        let region: CGRect
        switch visibleGhost() {
        case let .inline(view, panel)?:
            guard let content = view.content else {
                summary["error"] = "no ghost on screen"
                write(summary, label: label)
                return
            }
            summary["ghost"] = content.layout.rows.map(\.text).joined()
            summary["nextUnit"] = content.nextUnitRange.map { unit in
                content.layout.rows.compactMap { row in
                    GhostTextPanelView.localRange(of: unit, in: row).map { (row.text as NSString).substring(with: $0) }
                }.joined()
            }
            // The host's text before the caret sits left of the ghost on its first row.
            region = panel.frame.insetBy(dx: -8, dy: -14).union(
                CGRect(x: panel.frame.minX - 320, y: panel.frame.maxY - 30, width: 320, height: 30)
            )
        case let .card(layout, panel)?:
            summary["mode"] = "card"
            summary["ghost"] = layout.suggestionText
            summary["nextUnit"] = layout.highlightedPrefix
            summary["caretContext"] = layout.caretContext
            // The caret's line sits just above the card, the host's text before and after the caret.
            region = panel.frame.insetBy(dx: -60, dy: -8).union(
                CGRect(x: panel.frame.minX - 60, y: panel.frame.maxY, width: panel.frame.width + 120, height: 40)
            )
        case nil:
            summary["error"] = "no ghost on screen"
            write(summary, label: label)
            return
        }
        summary["app"] = NSWorkspace.shared.frontmostApplication?.localizedName
        do {
            try Self.writePNG(try await Self.capture(region), to: folder.appendingPathComponent("\(label).png"))
            summary["file"] = "\(label).png"
        } catch {
            summary["error"] = "\(error)"
        }
        write(summary, label: label)
    }

    private func write(_ summary: [String: Any], label: String) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let data = try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: folder.appendingPathComponent("\(label).json"))
    }

    /// Captures `region` (global Cocoa coordinates) with every window in it, Cotabby's ghost included:
    /// unlike `HostPixelCapture`, which leaves Cotabby out so it reads only the host.
    private static func capture(_ region: CGRect) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let regionCG = DisplayCoordinateConverter.flippedBetweenAppKitAndCoreGraphics(
            region, primaryDisplayHeight: CGDisplayBounds(CGMainDisplayID()).height
        )
        guard let display = content.displays.first(where: { $0.frame.contains(CGPoint(x: regionCG.midX, y: regionCG.midY)) }) else {
            throw HostPixelCapture.CaptureError.noDisplay
        }
        let scale = NSScreen.screens.first { $0.frame.contains(CGPoint(x: region.midX, y: region.midY)) }?.backingScaleFactor ?? 2
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = regionCG.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        configuration.width = Int((region.width * scale).rounded())
        configuration.height = Int((region.height * scale).rounded())
        configuration.showsCursor = false
        return try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: configuration
        )
    }

    /// Captures one of Cotabby's own windows by itself, whatever covers it, into the pictures folder.
    static func captureWindow(_ window: NSWindow, file: String) async throws {
        guard let folder = snapshotFolder else { return }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let shareable = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
            throw HostPixelCapture.CaptureError.noImage
        }
        let configuration = SCStreamConfiguration()
        let scale = window.backingScaleFactor
        configuration.width = Int((shareable.frame.width * scale).rounded())
        configuration.height = Int((shareable.frame.height * scale).rounded())
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: shareable), configuration: configuration
        )
        try writePNG(image, to: folder.appendingPathComponent(file))
    }

    private static func writePNG(_ image: CGImage, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw HostPixelCapture.CaptureError.noImage
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw HostPixelCapture.CaptureError.noImage }
    }
}
