import Foundation
import XCTest
@testable import Cotabby

/// Tests the `defaults write` escape hatches for the decode gates against an isolated suite, so
/// the confidence floor and the argmax-EOG stop are provably adjustable in the field without a
/// rebuild (and without touching process-global defaults from the test host).
@MainActor
final class LlamaDecodeGateDefaultsTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = IsolatedUserDefaults.make()
    }

    override func tearDown() {
        defaults = nil
        super.tearDown()
    }

    /// The gate ships OFF: a -1.5 floor withheld ~56% of real completions, so confidence
    /// suppression is opt-in until it is recalibrated against real usage. -infinity also turns off
    /// the per-token logprob computation, so this lock guards both the coverage and the latency.
    func test_confidenceFloor_shippedOff_byDefault() {
        XCTAssertEqual(LlamaSuggestionEngine.defaultConfidenceFloor, -.infinity)
        XCTAssertEqual(LlamaSuggestionEngine.resolvedConfidenceFloor(defaults), -.infinity)
    }

    func test_confidenceFloor_overrideWins_includingDisable() {
        defaults.set(-0.8, forKey: LlamaSuggestionEngine.confidenceFloorOverrideKey)
        XCTAssertEqual(LlamaSuggestionEngine.resolvedConfidenceFloor(defaults), -0.8)

        defaults.set(-Double.infinity, forKey: LlamaSuggestionEngine.confidenceFloorOverrideKey)
        XCTAssertEqual(LlamaSuggestionEngine.resolvedConfidenceFloor(defaults), -.infinity)
    }

    func test_argmaxStop_onByDefault_andDisableToggleWorks() {
        XCTAssertTrue(LlamaSuggestionEngine.resolvedStopAtArgmaxEOG(defaults))

        defaults.set(true, forKey: LlamaSuggestionEngine.argmaxStopDisabledKey)
        XCTAssertFalse(LlamaSuggestionEngine.resolvedStopAtArgmaxEOG(defaults))
    }

    // MARK: - Certainty cutoff

    /// A fresh install has the cutoff off; switched on, it uses the shipped floor.
    func test_certaintyCutoff_offByDefaultAndOnAtTheShippedFloor() {
        XCTAssertFalse(LlamaSuggestionEngine.resolvedCertaintyCutoffEnabled(defaults))
        XCTAssertEqual(LlamaSuggestionEngine.resolvedSequenceProbabilityFloor(defaults), 0)
        defaults.set(true, forKey: LlamaSuggestionEngine.certaintyCutoffEnabledKey)
        XCTAssertEqual(LlamaSuggestionEngine.resolvedSequenceProbabilityFloor(defaults), 0.2)
    }

    /// A floor saved above zero before the switch existed still means on.
    func test_certaintyCutoff_oldPositiveFloorReadsAsOn() {
        defaults.set(0.15, forKey: LlamaSuggestionEngine.sequenceProbabilityFloorOverrideKey)
        XCTAssertTrue(LlamaSuggestionEngine.resolvedCertaintyCutoffEnabled(defaults))
        XCTAssertEqual(LlamaSuggestionEngine.resolvedSequenceProbabilityFloor(defaults), 0.15)
    }

    /// The switch turns the cutoff off without losing the floor, which applies again once it is on.
    func test_certaintyCutoff_switchKeepsTheFloor() {
        defaults.set(0.35, forKey: LlamaSuggestionEngine.sequenceProbabilityFloorOverrideKey)
        defaults.set(false, forKey: LlamaSuggestionEngine.certaintyCutoffEnabledKey)
        XCTAssertEqual(LlamaSuggestionEngine.resolvedSequenceProbabilityFloor(defaults), 0)
        defaults.set(true, forKey: LlamaSuggestionEngine.certaintyCutoffEnabledKey)
        XCTAssertEqual(LlamaSuggestionEngine.resolvedSequenceProbabilityFloor(defaults), 0.35)
    }

    /// Before the switch, a floor of zero meant off; such an install stays off until the switch is
    /// used, and switching on with that old zero uses the shipped floor.
    func test_certaintyCutoff_oldZeroFloorReadsAsOff() {
        defaults.set(0, forKey: LlamaSuggestionEngine.sequenceProbabilityFloorOverrideKey)
        XCTAssertFalse(LlamaSuggestionEngine.resolvedCertaintyCutoffEnabled(defaults))
        XCTAssertEqual(LlamaSuggestionEngine.resolvedSequenceProbabilityFloor(defaults), 0)
        defaults.set(true, forKey: LlamaSuggestionEngine.certaintyCutoffEnabledKey)
        XCTAssertEqual(LlamaSuggestionEngine.resolvedSequenceProbabilityFloor(defaults), 0.2)
    }
}
