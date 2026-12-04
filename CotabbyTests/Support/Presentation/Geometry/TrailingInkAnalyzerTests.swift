import XCTest
@testable import Cotabby

/// The strip right of the caret holds content when something is painted there: an emoji image
/// (color), or dark text. A blank strip, a stray pixel or the host's caret bar alone is not content.
final class TrailingInkAnalyzerTests: XCTestCase {
    /// A white strip with `paint` applied to pixels (column, row) -> RGB in 0...255.
    private func strip(width: Int = 96, height: Int = 32, paint: (Int, Int) -> (UInt8, UInt8, UInt8)?) -> RGBABitmap {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for row in 0..<height {
            for column in 0..<width {
                guard let (red, green, blue) = paint(column, row) else { continue }
                let offset = (row * width + column) * 4
                bytes[offset] = red
                bytes[offset + 1] = green
                bytes[offset + 2] = blue
            }
        }
        return RGBABitmap(width: width, height: height, bytes: bytes)
    }

    func testBlankStripHasNoContent() {
        XCTAssertFalse(TrailingInkAnalyzer.hasContent(strip { _, _ in nil }))
    }

    /// A yellow disc, like Slack's emoji image right after the caret.
    func testColoredEmojiIsContent() {
        let bitmap = strip { column, row in
            let dx = column - 20, dy = row - 16
            return dx * dx + dy * dy <= 144 ? (250, 200, 40) : nil
        }
        XCTAssertTrue(TrailingInkAnalyzer.hasContent(bitmap))
    }

    func testDarkTextIsContent() {
        let bitmap = strip { column, row in (8...40).contains(column) && (10...22).contains(row) && column % 3 != 0 ? (30, 30, 30) : nil }
        XCTAssertTrue(TrailingInkAnalyzer.hasContent(bitmap))
    }

    /// The host's caret bar at the strip's left edge (two columns) and a lone antialiased pixel.
    func testCaretBarAndStrayPixelAreNotContent() {
        let bitmap = strip { column, row in
            if column < 2 && (4...28).contains(row) { return (0, 0, 0) }
            return column == 60 && row == 10 ? (120, 120, 120) : nil
        }
        XCTAssertFalse(TrailingInkAnalyzer.hasContent(bitmap))
    }

    /// Columns Cotabby's own panel covers come back black and are left out.
    func testIgnoredColumnsAreLeftOut() {
        let bitmap = strip { column, _ in column >= 50 ? (0, 0, 0) : nil }
        XCTAssertTrue(TrailingInkAnalyzer.hasContent(bitmap))
        XCTAssertFalse(TrailingInkAnalyzer.hasContent(bitmap, ignoredColumns: 50..<96))
    }
}
