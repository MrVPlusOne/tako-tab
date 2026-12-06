import AppKit
import SwiftUI
import XCTest

/// Draws a SwiftUI view offscreen at 2x into PNG data, for the opt-in render tests that let a
/// window or pane be looked at without opening the app (`TEST_RUNNER_COTABBY_RENDER_OUT`). The
/// view is hosted in a real, unordered window so AppKit-backed controls lay out, given a moment to
/// settle (selection, charts), then cached. Offscreen dark mode draws some controls (segmented
/// pickers, bordered buttons) white, so dark renders are approximate.
@MainActor
enum OffscreenViewRenderer {
    static func png(_ view: some View, size: CGSize, appearance: NSAppearance.Name = .aqua) async throws -> Data {
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.appearance = NSAppearance(named: appearance)
        window.contentViewController = NSHostingController(rootView: view)
        window.setContentSize(size)
        window.orderBack(nil)
        for _ in 0..<10 {
            try await Task.sleep(nanoseconds: 100_000_000)
            window.contentView?.layoutSubtreeIfNeeded()
        }
        let content = try XCTUnwrap(window.contentView)
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        bitmap.size = content.bounds.size
        content.cacheDisplay(in: content.bounds, to: bitmap)
        window.orderOut(nil)
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }
}
