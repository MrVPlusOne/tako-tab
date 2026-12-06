import XCTest
@testable import Cotabby

/// Tests for the overlay fade-in gate: the fade plays only on a genuine appearance, and the system
/// Reduce Motion preference vetoes it. These two inputs are exactly the distinctions that, if wrong,
/// would either flicker stable ghost text on every keystroke or animate when the user asked for no
/// motion.
final class SuggestionFadeInPolicyTests: XCTestCase {
    func test_fadesInOnlyOnAGenuineAppearanceWithMotionAllowed() {
        // Every combination is listed so no single veto can silently stop mattering. The reasons
        // name which rule decides each row.
        let cases: [(wasVisible: Bool, reduceMotion: Bool, fades: Bool, reason: String)] = [
            (false, false, true, "first paint"),
            // A reposition / streamed extension / word-by-word advance re-enters the show path while
            // the panel stays on screen; restarting the ramp there is the flicker the gate prevents.
            (true, false, false, "update to an overlay already on screen"),
            (false, true, false, "Reduce Motion vetoes the first paint"),
            (true, true, false, "Reduce Motion and already visible")
        ]

        for row in cases {
            XCTAssertEqual(
                SuggestionFadeInPolicy.shouldFadeIn(
                    overlayWasVisible: row.wasVisible,
                    reduceMotionEnabled: row.reduceMotion
                ),
                row.fades,
                row.reason
            )
        }
    }
}
