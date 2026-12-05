import AppKit
import SwiftUI
import XCTest
@testable import Cotabby

/// Pictures of the card shown when text follows the caret, under a line of host text, to judge its
/// look without a real app or keyboard. Opt-in: `TEST_RUNNER_COTABBY_RENDER_OUT=<folder>` writes
/// `mirror-card.png` there: English and Chinese lines in light and dark mode, side by side. Run with
/// `-only-testing:CotabbyTests/MirrorOverlayRenderTests`.
@MainActor
final class MirrorOverlayRenderTests: XCTestCase {
    private struct Example {
        let typed: String
        let after: String
        let suggestion: String
    }

    private static let examples = [
        Example(typed: "So I think the an", after: " is it", suggestion: "swer is yes. It's not"),
        Example(typed: "这个是被那个sft的问", after: " is it", suggestion: "答模式搞的，我试了一下")
    ]
    private static let hostFont = NSFont.systemFont(ofSize: 15)
    private static let cellSize = CGSize(width: 440, height: 92)

    func test_renderTheCardUnderHostText() async throws {
        guard let out = ProcessInfo.processInfo.environment["COTABBY_RENDER_OUT"] else {
            throw XCTSkip("Set TEST_RUNNER_COTABBY_RENDER_OUT")
        }
        var rows: [[NSImage]] = []
        for example in Self.examples {
            var row: [NSImage] = []
            for dark in [false, true] {
                row.append(try await render(example, dark: dark))
            }
            rows.append(row)
        }
        let sheet = Self.sheet(rows)
        try XCTUnwrap(sheet).write(to: URL(fileURLWithPath: out).appendingPathComponent("mirror-card.png"))
    }

    /// One host line with its caret and the card laid out by `MirrorOverlayLayout` under it, the way
    /// the overlay places it on screen.
    private func render(_ example: Example, dark: Bool) async throws -> NSImage {
        let lineOrigin = CGPoint(x: 24, y: 18)
        let typedWidth = MirrorOverlayLayout.measuredWidth(of: example.typed, font: Self.hostFont)
        // Screen coordinates are bottom-up; the scene is top-down, so the caret's line box sits at
        // the scene's top and the card's frame is flipped back below it.
        let caret = CGRect(x: lineOrigin.x + typedWidth, y: 1000 - lineOrigin.y - 20, width: 0, height: 20)
        let layout = MirrorOverlayLayout.make(
            suggestion: example.suggestion,
            geometry: CotabbyTestFixtures.overlayGeometry(
                caretRect: caret, inputFrameRect: nil, isCaretAtEndOfLine: false, lineTextBeforeCaret: example.typed
            ),
            visibleFrame: CGRect(x: 0, y: 0, width: 2000, height: 2000),
            showsAcceptanceHint: false, hostFont: Self.hostFont, reason: .caretMidLine
        )
        let cardTop = 1000 - layout.panelFrame.maxY
        let scene = ZStack(alignment: .topLeading) {
            (dark ? Color(white: 0.12) : Color.white)
            (Text(example.typed) + Text(example.after))
                .font(Font(Self.hostFont))
                .foregroundStyle(dark ? Color.white : Color.black)
                .offset(x: lineOrigin.x, y: lineOrigin.y)
            Rectangle().fill(Color.accentColor)
                .frame(width: 1.5, height: 20)
                .offset(x: caret.minX, y: lineOrigin.y)
            MirrorOverlayView(layout: layout, customColor: nil, keycapLabel: nil, opacity: 1, isCorrection: false)
                .frame(width: layout.panelFrame.width, height: layout.panelFrame.height)
                .offset(x: layout.panelFrame.minX, y: cardTop)
        }
        .frame(width: Self.cellSize.width, height: Self.cellSize.height, alignment: .topLeading)

        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: Self.cellSize), styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentViewController = NSHostingController(rootView: scene)
        window.setContentSize(Self.cellSize)
        window.orderBack(nil)
        for _ in 0..<5 {
            try await Task.sleep(nanoseconds: 100_000_000)
            window.contentView?.layoutSubtreeIfNeeded()
        }
        let content = try XCTUnwrap(window.contentView)
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        window.orderOut(nil)
        let image = NSImage(size: content.bounds.size)
        image.addRepresentation(bitmap)
        return image
    }

    /// The cells in a grid, rows top to bottom, as a 2x PNG.
    private static func sheet(_ rows: [[NSImage]]) -> Data? {
        let columns = rows.map(\.count).max() ?? 0
        let size = CGSize(width: cellSize.width * CGFloat(columns), height: cellSize.height * CGFloat(rows.count))
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        bitmap.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        for (rowIndex, row) in rows.enumerated() {
            for (column, image) in row.enumerated() {
                let origin = CGPoint(x: cellSize.width * CGFloat(column), y: size.height - cellSize.height * CGFloat(rowIndex + 1))
                image.draw(in: CGRect(origin: origin, size: cellSize))
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .png, properties: [:])
    }
}
