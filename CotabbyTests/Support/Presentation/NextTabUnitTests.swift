import AppKit
import XCTest
@testable import Cotabby

/// The ghost underlines exactly what the next Tab accepts: one acceptance unit after what the host
/// already holds, so "report," with its comma, then "and". The space a Tab also takes is left out.
final class NextTabUnitTests: XCTestCase {
    func test_nextUnitIsTheNextAcceptanceChunkAfterTheConsumedText() {
        let text = " the report, and then"
        XCTAssertEqual(NextTabUnit.range(in: text, consumedUTF16: 0), NSRange(location: 0, length: 4))
        XCTAssertEqual(NextTabUnit.range(in: text, consumedUTF16: 5), NSRange(location: 5, length: 7))
        XCTAssertEqual(NextTabUnit.range(in: text, consumedUTF16: 13), NSRange(location: 13, length: 3))
        XCTAssertEqual(NextTabUnit.range(in: text, consumedUTF16: 17), NSRange(location: 17, length: 4))
        XCTAssertNil(NextTabUnit.range(in: text, consumedUTF16: 21))
    }

    func testChineseCommaAndScriptSwitchUnderlineOnlyTheFirstWord() {
        XCTAssertEqual(NextTabUnit.range(in: "结果，查看", consumedUTF16: 0), NSRange(location: 0, length: 2))
        XCTAssertEqual(NextTabUnit.range(in: "cache命中", consumedUTF16: 0), NSRange(location: 0, length: 5))
    }

    func testPinyinUnderlineCoversTheMatchAndLeavesTrailingSpacesUnmarked() {
        XCTAssertEqual(NextTabUnit.underlineRange(of: "试试，"), NSRange(location: 0, length: 3))
        XCTAssertEqual(NextTabUnit.underlineRange(of: "two words "), NSRange(location: 0, length: 9))
        XCTAssertNil(NextTabUnit.underlineRange(of: " "))
    }

    /// A row's own offsets are mapped from the suggestion's, so a unit on a wrapped row, or one that
    /// continues onto the next row, is underlined where it is drawn.
    func test_theUnitIsFoundInTheRowItIsDrawnOn() {
        func row(_ location: Int, _ text: String) -> GhostTextLayout.Row {
            GhostTextLayout.Row(utf16Range: NSRange(location: location, length: (text as NSString).length), text: text,
                                penX: 0, baselineY: 0, width: 100)
        }
        let unit = NSRange(location: 4, length: 7)
        XCTAssertNil(GhostTextPanelView.localRange(of: unit, in: row(0, " the")))
        XCTAssertEqual(GhostTextPanelView.localRange(of: unit, in: row(4, " report, and then")), NSRange(location: 0, length: 7))
        XCTAssertEqual(GhostTextPanelView.localRange(of: unit, in: row(8, "ort, and")), NSRange(location: 0, length: 3))
    }
}
