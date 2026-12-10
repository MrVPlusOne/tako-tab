import XCTest
@testable import Cotabby

/// Tests for the pure rules that turn an onboarding template into a concrete plan and decide which
/// template to recommend and which to warn about on a given Mac. Every tier installs its own
/// local GGUF. Each case pins one product decision so a future tweak has to update an obvious
/// assertion.
final class OnboardingTemplateRecommenderTests: XCTestCase {
    private func hardware(gigabytes: Double) -> HardwareCapability {
        HardwareCapability(
            physicalMemoryBytes: UInt64(gigabytes * 1_073_741_824)
        )
    }

    /// The catalog's memory label for a template's GGUF, so the expected warning copy tracks the
    /// measured figure instead of a number duplicated into the test.
    private func memoryLabel(_ template: OnboardingTemplate) -> String {
        let model = RuntimeModelCatalog.downloadableModels.first { $0.filename == template.openSourceModelFilename }
        return model?.memoryLabel ?? ""
    }

    private func openSourceAvailability(_ template: OnboardingTemplate, gigabytes: Double) -> OnboardingTemplateAvailability {
        OnboardingTemplateRecommender.availability(for: template, hardware: hardware(gigabytes: gigabytes))
    }

    // MARK: - resolvePlan

    func testTiersCarryTheirBehaviorFlags() {
        let quick = OnboardingTemplateRecommender.resolvePlan(for: .quick)
        XCTAssertEqual(quick.suggestionTokenLimit, 8)
        XCTAssertFalse(quick.enablesFastMode)
        XCTAssertFalse(quick.enablesMultiLine)

        let everyday = OnboardingTemplateRecommender.resolvePlan(for: .everyday)
        XCTAssertEqual(everyday.suggestionTokenLimit, 8)
        XCTAssertFalse(everyday.enablesFastMode)
        XCTAssertFalse(everyday.enablesMultiLine)
    }

    func testOpenSourceTiersMapToTheirLocalModels() {
        let expected: [OnboardingTemplate: String] = [
            // Granite 4 Micro is the getting-started default and Qwen2.5-Coder 1.5B the cheaper one
            // (Dec 9); both are trained for fill-in-the-middle.
            .quick: "Qwen2.5-Coder-1.5B.i1-Q6_K.gguf",
            .everyday: "granite-4.0-micro-base-Q6_K.gguf",
            .custom: "granite-4.0-micro-base-Q6_K.gguf"
        ]
        for (template, filename) in expected {
            let plan = OnboardingTemplateRecommender.resolvePlan(for: template)
            XCTAssertEqual(plan.modelToDownload?.filename, filename)
        }
    }

    func testCuratedTiersEachInstallADifferentModel() {
        // Two cards offering the same model make the choice meaningless (Dec 5).
        let filenames = OnboardingTemplate.curatedTiers.map(\.openSourceModelFilename)
        XCTAssertEqual(Set(filenames).count, filenames.count)
    }

    // MARK: - availability gating

    /// Granite uses about 3.8 GB, more than 40% of an 8 GB Mac, so its tiers warn there.
    func testEverydayAndCustomWarnWhereTheirModelTakesTooMuchMemory() {
        XCTAssertEqual(memoryLabel(.everyday), "about 3.8 GB of memory")
        for template in [OnboardingTemplate.everyday, .custom] {
            for gigabytes in [6.0, 8.0] {
                XCTAssertEqual(
                    openSourceAvailability(template, gigabytes: gigabytes).warning,
                    "Uses \(memoryLabel(template)), which may slow this Mac down.",
                    "\(template) at \(gigabytes) GB"
                )
            }
            XCTAssertNil(openSourceAvailability(template, gigabytes: 16).warning, "\(template) at 16 GB")
        }
    }

    /// Quick's model uses about 1.9 GB: fine on an 8 GB Mac, flagged only on a 4 GB one.
    func testQuickWarnsOnlyOnTheSmallestMacs() {
        let availability = openSourceAvailability(.quick, gigabytes: 8)

        XCTAssertNil(availability.warning)
        // On an 8 GB Mac Quick is also the recommended tier.
        XCTAssertTrue(availability.isRecommended)
        XCTAssertEqual(openSourceAvailability(.quick, gigabytes: 4).warning, "Uses \(memoryLabel(.quick)), which may slow this Mac down.")
    }

    // MARK: - recommendation

    func testRecommendsQuickOnLowMemory() {
        for gigabytes in [6.0, 8.0] {
            XCTAssertEqual(OnboardingTemplateRecommender.recommendedTemplate(hardware: hardware(gigabytes: gigabytes)), .quick)
        }
    }

    func testRecommendsEverydayFromSixteenGigabytes() {
        for gigabytes in [16.0, 36.0] {
            let recommended = OnboardingTemplateRecommender.recommendedTemplate(hardware: hardware(gigabytes: gigabytes))
            XCTAssertEqual(recommended, .everyday, "\(gigabytes) GB")
        }
    }

    func testRecommendedFlagMatchesRecommendedTemplate() {
        let host = hardware(gigabytes: 16)
        let availability = OnboardingTemplateRecommender.availability(for: .everyday, hardware: host)

        XCTAssertTrue(availability.isRecommended)

        let quickAvailability = OnboardingTemplateRecommender.availability(for: .quick, hardware: host)
        XCTAssertFalse(quickAvailability.isRecommended)
    }
}
