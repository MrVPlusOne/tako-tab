import CoreGraphics
import XCTest
@testable import Cotabby

/// The ghost keeps the host's size, but no ghost is drawn below the legibility backstop.
final class GhostFontSizeLimitsTests: XCTestCase {
    private let backstop = GhostFontSizeLimits.absoluteMinimumPointSize

    func test_legible_keepsTheHostsSizeAboveTheBackstop() {
        XCTAssertEqual(GhostFontSizeLimits.legible(13), 13)
        XCTAssertEqual(GhostFontSizeLimits.legible(72), 72)
        XCTAssertEqual(GhostFontSizeLimits.legible(6), backstop)
    }
}
