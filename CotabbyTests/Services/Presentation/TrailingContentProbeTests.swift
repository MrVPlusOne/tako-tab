import XCTest
@testable import Cotabby

/// Which carets get looked at, where, and that one look answers every presentation at that caret.
@MainActor
final class TrailingContentProbeTests: XCTestCase {
    private func webGeometry(caretX: CGFloat = 100, isCaretAtEndOfLine: Bool = true, fieldWidth: CGFloat = 400) -> SuggestionOverlayGeometry {
        SuggestionOverlayGeometry(
            caretRect: CGRect(x: caretX, y: 20, width: 2, height: 18),
            inputFrameRect: CGRect(x: 0, y: 10, width: fieldWidth, height: 40),
            caretQuality: .exact,
            isCaretAtEndOfLine: isCaretAtEndOfLine,
            observedCharWidth: nil,
            isRightToLeft: false,
            focusedInputIdentityKey: 7,
            isWebContentField: true,
            elementFrameRect: CGRect(x: 0, y: 10, width: fieldWidth, height: 40)
        )
    }

    func testStripStartsRightOfTheCaretOnItsLine() throws {
        let strip = try XCTUnwrap(TrailingContentProbe.strip(for: webGeometry()))
        XCTAssertEqual(strip.minX, 102 + TrailingContentProbe.caretGap)
        XCTAssertEqual(strip.width, TrailingContentProbe.stripWidth)
        XCTAssertEqual(strip.minY, 21)
        XCTAssertEqual(strip.height, 16)
    }

    /// Native fields report attachments in their text, a mid-line caret already gets the card, and
    /// a caret at the field's right edge has nothing after it to look at.
    func testOnlyWebCaretsAtTheEndOfTheirLineAreLookedAt() {
        let native = CotabbyTestFixtures.overlayGeometry()
        XCTAssertNil(TrailingContentProbe.strip(for: native))
        XCTAssertNil(TrailingContentProbe.strip(for: webGeometry(isCaretAtEndOfLine: false)))
        XCTAssertNil(TrailingContentProbe.strip(for: webGeometry(caretX: 396)))
    }

    func testOneLookAnswersEveryPresentationAtThatCaret() async {
        var captures = 0
        let probe = TrailingContentProbe(capture: { region in
            captures += 1
            // A yellow emoji filling the strip's left half.
            let width = Int(region.width * 2), height = Int(region.height * 2)
            var bytes = [UInt8](repeating: 255, count: width * height * 4)
            for row in 0..<height { for column in 0..<(width / 2) {
                let offset = (row * width + column) * 4
                bytes[offset + 2] = 40
            } }
            return HostPixelCapture.Capture(bitmap: RGBABitmap(width: width, height: height, bytes: bytes), scale: 2, region: region)
        }, permissionCheck: { true })
        let geometry = webGeometry()
        XCTAssertNil(probe.answer(for: geometry))

        let answered = expectation(description: "answered")
        probe.probe(geometry) { answer in
            XCTAssertEqual(answer, .content)
            answered.fulfill()
        }
        await fulfillment(of: [answered], timeout: 2)
        XCTAssertEqual(probe.answer(for: geometry), .content)
        XCTAssertEqual(geometry.withContentAfterCaret().isCaretAtEndOfLine, false)

        probe.probe(geometry)
        XCTAssertEqual(captures, 1)
    }
}
