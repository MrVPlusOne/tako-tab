import XCTest
@testable import Cotabby

/// Tests for the pure rules that turn an onboarding template into a concrete plan and decide which
/// templates to recommend, warn about, or disable on a given Mac. The engine is now an explicit
/// input (chosen at the top of the onboarding step), so every tier follows the selected engine:
/// Apple Intelligence downloads nothing, Open Source maps each tier to its local GGUF. Each case
/// pins one product decision so a future tweak has to update an obvious assertion.
final class OnboardingTemplateRecommenderTests: XCTestCase {
    private func hardware(gigabytes: Double) -> HardwareCapability {
        HardwareCapability(
            physicalMemoryBytes: UInt64(gigabytes * 1_073_741_824)
        )
    }

    /// The catalog's size label for a template's GGUF, so the expected warning copy tracks the real
    /// model size instead of a number duplicated into the test.
    private func sizeLabel(_ template: OnboardingTemplate) -> String {
        let model = RuntimeModelCatalog.downloadableModels.first { $0.filename == template.openSourceModelFilename }
        return model?.approximateSizeLabel ?? "local"
    }

    private func openSourceAvailability(_ template: OnboardingTemplate, gigabytes: Double) -> OnboardingTemplateAvailability {
        OnboardingTemplateRecommender.availability(
            for: template,
            hardware: hardware(gigabytes: gigabytes),
            engine: .llamaOpenSource
        )
    }

    // MARK: - resolvePlan: Apple Intelligence engine (no downloads, tier tunes behavior)

    func testAppleIntelligenceTiersDownloadNothing() {
        for template in OnboardingTemplate.allCases {
            let plan = OnboardingTemplateRecommender.resolvePlan(for: template, engine: .appleIntelligence)
            XCTAssertEqual(plan.engine, .appleIntelligence)
            XCTAssertNil(plan.modelToDownload, "\(template) on Apple Intelligence must download nothing.")
        }
    }

    func testAppleIntelligenceStillCarriesTierBehaviorFlags() {
        let quick = OnboardingTemplateRecommender.resolvePlan(for: .quick, engine: .appleIntelligence)
        XCTAssertEqual(quick.suggestionTokenLimit, 8)
        XCTAssertFalse(quick.enablesFastMode)
        XCTAssertFalse(quick.enablesMultiLine)

        let everyday = OnboardingTemplateRecommender.resolvePlan(for: .everyday, engine: .appleIntelligence)
        XCTAssertEqual(everyday.suggestionTokenLimit, 8)
        XCTAssertFalse(everyday.enablesFastMode)
        XCTAssertFalse(everyday.enablesMultiLine)

        let powerful = OnboardingTemplateRecommender.resolvePlan(for: .powerful, engine: .appleIntelligence)
        XCTAssertEqual(powerful.suggestionTokenLimit, 26)
        XCTAssertFalse(powerful.enablesMultiLine)
    }

    // MARK: - resolvePlan: Open Source engine (each tier maps to its GGUF)

    func testOpenSourceTiersMapToTheirLocalModels() {
        let expected: [OnboardingTemplate: String] = [
            // Gemma 4 E4B is the default model (Jiayi, Dec 5); Quick is the lighter Qwen3.5 2B fallback.
            .quick: "Qwen3.5-2B-Base.i1-Q6_K.gguf",
            .everyday: "gemma-4-E4B.i1-Q4_K_M.gguf",
            .powerful: "gemma-4-E4B.i1-Q4_K_M.gguf",
            .custom: "gemma-4-E4B.i1-Q4_K_M.gguf"
        ]
        for (template, filename) in expected {
            let plan = OnboardingTemplateRecommender.resolvePlan(for: template, engine: .llamaOpenSource)
            XCTAssertEqual(plan.engine, .llamaOpenSource)
            XCTAssertEqual(plan.modelToDownload?.filename, filename)
        }
    }

    // MARK: - availability gating (Open Source engine)

    /// The tiers that install the default model share its memory rules.
    private let defaultModelTiers: [OnboardingTemplate] = [.everyday, .custom, .powerful]

    func testDefaultModelTiersDisabledOnLowMemoryMacOpenSource() {
        // Sub-8 GB Macs (effectively pre-Apple-Silicon) cannot comfortably hold the default model, so
        // its tiers are excluded there.
        for template in defaultModelTiers {
            let availability = openSourceAvailability(template, gigabytes: 6)

            XCTAssertTrue(availability.isDisabled, "\(template)")
            XCTAssertEqual(
                availability.warning,
                "Needs more memory than this Mac has (uses a \(sizeLabel(template)) model).",
                "\(template)"
            )
        }
    }

    func testDefaultModelTiersWarnBetweenDisableFloorAndComfortCeiling() {
        // 8 GB is the disable floor: allowed, not excluded, but still flagged below the 16 GB comfort
        // ceiling, where Quick's lighter model is recommended instead.
        for template in defaultModelTiers {
            let availability = openSourceAvailability(template, gigabytes: 8)

            XCTAssertFalse(availability.isDisabled, "\(template)")
            XCTAssertEqual(
                availability.warning,
                "Uses a \(sizeLabel(template)) model; may run slowly with less than 16 GB of memory.",
                "\(template)"
            )
        }
    }

    func testDefaultModelTiersCleanFromTheComfortCeilingUp() {
        for template in defaultModelTiers {
            for gigabytes in [16.0, 32.0] {
                let availability = openSourceAvailability(template, gigabytes: gigabytes)
                XCTAssertFalse(availability.isDisabled, "\(template) at \(gigabytes) GB")
                XCTAssertNil(availability.warning, "\(template) at \(gigabytes) GB")
            }
        }
    }

    func testQuickWarnsOnlyBelowEightGigabytes() {
        let low = openSourceAvailability(.quick, gigabytes: 6)
        XCTAssertFalse(low.isDisabled)
        XCTAssertEqual(low.warning, "Uses a \(sizeLabel(.quick)) model, which may run slowly on this Mac.")
        XCTAssertNil(openSourceAvailability(.quick, gigabytes: 8).warning)
    }

    // MARK: - availability gating (Apple Intelligence engine: never blocked)

    func testAppleIntelligenceNeverDisablesOrWarnsEvenOnLowMemory() {
        for template in OnboardingTemplate.allCases {
            let availability = OnboardingTemplateRecommender.availability(
                for: template,
                hardware: hardware(gigabytes: 6),
                engine: .appleIntelligence
            )
            XCTAssertFalse(availability.isDisabled, "\(template) must be available on Apple Intelligence.")
            XCTAssertNil(availability.warning, "\(template) must not warn on Apple Intelligence.")
        }
    }

    func testQuickIsNeverDisabledAndRecommendedOnLowMemory() {
        let availability = openSourceAvailability(.quick, gigabytes: 4)

        XCTAssertFalse(availability.isDisabled)
        // On a low-memory Mac Quick is also the recommended tier.
        XCTAssertTrue(availability.isRecommended)
    }

    // MARK: - recommendation

    func testRecommendsEverydayOnAppleIntelligence() {
        let recommended = OnboardingTemplateRecommender.recommendedTemplate(
            hardware: hardware(gigabytes: 8),
            engine: .appleIntelligence
        )

        XCTAssertEqual(recommended, .everyday)
    }

    func testRecommendsQuickBelowSixteenGigabytesOpenSource() {
        // Below 16 GB the default model may run slowly, so the lighter fallback is recommended.
        for gigabytes in [6.0, 8.0, 15.0] {
            let recommended = OnboardingTemplateRecommender.recommendedTemplate(
                hardware: hardware(gigabytes: gigabytes),
                engine: .llamaOpenSource
            )
            XCTAssertEqual(recommended, .quick, "\(gigabytes) GB")
        }
    }

    func testRecommendsEverydayFromSixteenGigabytesOpenSource() {
        // 16 GB is inclusive: the Quick fallback applies strictly below it.
        for gigabytes in [16.0, 36.0] {
            let recommended = OnboardingTemplateRecommender.recommendedTemplate(
                hardware: hardware(gigabytes: gigabytes),
                engine: .llamaOpenSource
            )
            XCTAssertEqual(recommended, .everyday, "\(gigabytes) GB")
        }
    }

    func testAppleIntelligenceRecommendsEverydayEvenOnLowMemory() {
        let availability = OnboardingTemplateRecommender.availability(
            for: .everyday,
            hardware: hardware(gigabytes: 4),
            engine: .appleIntelligence
        )
        XCTAssertTrue(availability.isRecommended)
    }

    func testRecommendedFlagMatchesRecommendedTemplate() {
        let host = hardware(gigabytes: 16)
        let availability = OnboardingTemplateRecommender.availability(
            for: .everyday,
            hardware: host,
            engine: .llamaOpenSource
        )

        XCTAssertTrue(availability.isRecommended)

        let quickAvailability = OnboardingTemplateRecommender.availability(
            for: .quick,
            hardware: host,
            engine: .llamaOpenSource
        )
        XCTAssertFalse(quickAvailability.isRecommended)
    }
}
