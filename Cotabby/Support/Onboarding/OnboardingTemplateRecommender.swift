import Foundation

/// File overview:
/// Pure rules that turn an `OnboardingTemplate` into a concrete plan and decide which templates to
/// recommend or warn about on a given Mac. All functions are deterministic over their
/// input (`HardwareCapability`) so the onboarding UI can stay a thin renderer and the decisions can
/// be unit-tested without a host. Every tier is a local model (Apple Intelligence was removed on
/// Dec 5, 2026), so the memory rules always apply.
enum OnboardingTemplateRecommender {
    /// The share of the Mac's memory a template's model may use (`approximateMemoryInGigabytes`)
    /// before its card warns that it may slow the Mac down; above it Everyday also loses the
    /// recommendation to Quick. macOS and the apps people write in need the rest: on an 8 GB Mac
    /// this leaves Tako Tab about 3.4 GB, less than Granite 4 Micro's 3.8, and on 16 GB 6.9.
    static let comfortableMemoryShare = 0.4

    /// Resolves a template's local model and behavior flags.
    static func resolvePlan(for template: OnboardingTemplate) -> ResolvedTemplatePlan {
        ResolvedTemplatePlan(
            modelToDownload: downloadableModel(filename: template.openSourceModelFilename),
            suggestionTokenLimit: template.suggestionTokenLimit,
            enablesFastMode: template.enablesFastMode,
            enablesMultiLine: template.enablesMultiLine
        )
    }

    /// The plan the wizard actually applies, which differs from the template's own plan in one case:
    /// a returning user on the Custom path keeps the local model they already selected instead of
    /// the template default. The wizard deliberately writes no settings for that user, so the plan
    /// has to describe what they keep, or the done-step status and model activation would talk
    /// about a model that was never chosen. A current model that is not in the catalog (a manually
    /// added GGUF) cannot be expressed as a download, so it falls back to the template's plan.
    static func resolvePlan(
        for template: OnboardingTemplate,
        isReturningUser: Bool,
        currentModelFilename: String?
    ) -> ResolvedTemplatePlan {
        let base = resolvePlan(for: template)
        guard
            template == .custom,
            isReturningUser,
            let currentModelFilename,
            currentModelFilename != base.modelToDownload?.filename,
            let currentModel = downloadableModel(filename: currentModelFilename)
        else {
            return base
        }
        return ResolvedTemplatePlan(
            modelToDownload: currentModel,
            suggestionTokenLimit: base.suggestionTokenLimit,
            enablesFastMode: base.enablesFastMode,
            enablesMultiLine: base.enablesMultiLine
        )
    }

    /// Whether the template step's primary button is enabled. With no tier chosen (`selectedPlan`
    /// is nil) it always is: the button reads "Set up later" and applies the neutral Custom path.
    /// With a tier chosen it waits until that tier's model download is at least underway (it
    /// finishes in the background), so the user cannot reach the end of onboarding with no model on
    /// the way.
    static func canContinueFromTemplateStep(
        selectedPlan: ResolvedTemplatePlan?,
        modelDownloadState: ModelDownloadState?
    ) -> Bool {
        guard selectedPlan != nil else {
            return true
        }
        guard let modelDownloadState else {
            return false
        }
        return modelDownloadState == .downloaded || modelDownloadState.isDownloading
    }

    /// Whether a template should be recommended or warned about on this Mac.
    static func availability(
        for template: OnboardingTemplate,
        hardware: HardwareCapability
    ) -> OnboardingTemplateAvailability {
        let memory = downloadableModel(filename: template.openSourceModelFilename)?.memoryLabel ?? "a lot of memory"
        return OnboardingTemplateAvailability(
            isRecommended: template == recommendedTemplate(hardware: hardware),
            warning: isTight(template, hardware: hardware) ? "Uses \(memory), which may slow this Mac down." : nil
        )
    }

    /// The single tier to highlight as the safe default: Everyday, unless its model would take more
    /// of this Mac's memory than is comfortable; then Quick.
    static func recommendedTemplate(hardware: HardwareCapability) -> OnboardingTemplate {
        isTight(.everyday, hardware: hardware) ? .quick : .everyday
    }

    /// Whether the template's model would use more than `comfortableMemoryShare` of the Mac's memory.
    /// A model without a measured figure is never flagged.
    private static func isTight(_ template: OnboardingTemplate, hardware: HardwareCapability) -> Bool {
        guard let gigabytes = downloadableModel(filename: template.openSourceModelFilename)?.approximateMemoryInGigabytes
        else { return false }
        return gigabytes * 1e9 > comfortableMemoryShare * Double(hardware.physicalMemoryBytes)
    }

    private static func downloadableModel(filename: String) -> DownloadableRuntimeModel? {
        RuntimeModelCatalog.downloadableModels.first { $0.filename == filename }
    }

}
