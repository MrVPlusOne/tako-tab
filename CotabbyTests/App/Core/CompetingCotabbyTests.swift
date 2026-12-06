import XCTest
@testable import Cotabby

/// Tako Tab offers to quit another Cotabby that would suggest in the same fields, but never
/// Cotabby's test host, which shares the release identity while it runs unit tests or a model eval.
@MainActor
final class CompetingCotabbyTests: XCTestCase {
    private func competes(_ bundle: String?, pid: pid_t = 42, testHosts: Set<pid_t> = []) -> Bool {
        AppDelegate.isCompetingCotabby(
            bundleIdentifier: bundle, processIdentifier: pid,
            ownBundleIdentifier: "com.mrvplusone.takotab", ownProcessIdentifier: 7,
            isTestHost: { testHosts.contains($0) }
        )
    }

    func testAnotherCotabbyCompetes() {
        XCTAssertTrue(competes("com.jacobfu.tabby"))
        XCTAssertTrue(competes("com.jacobfu.tabby.dev"))
        XCTAssertTrue(competes("com.mrvplusone.takotab"), "a second copy of this app")
    }

    func testTheTestHostAndOtherAppsDoNot() {
        XCTAssertFalse(competes("com.jacobfu.tabby", testHosts: [42]), "the test host running an eval")
        XCTAssertFalse(competes("com.mrvplusone.takotab", pid: 7), "this process itself")
        XCTAssertFalse(competes("com.apple.TextEdit"))
        XCTAssertFalse(competes(nil))
    }
}
