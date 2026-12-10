import Foundation

/// File overview:
/// Pure rules that turn an `OnboardingTemplate` into a concrete plan and decide which templates to
/// recommend, warn about, or disable on a given Mac. All functions are deterministic over their
/// input (`HardwareCapability`) so the onboarding UI can stay a thin renderer and the decisions can
/// be unit-tested without a host. Every tier is a local model (Apple Intelligence was removed on
/// Dec 5, 2026), so the memory rules always apply.
enum OnboardingTemplateRecommender {
    /// Below this, the default (Everyday) model is flagged as potentially slow and Quick becomes the
    /// recommended tier. Granite 4 Micro uses about 5 GB in the app, as much as the dropped Powerful
    /// tier's model, which was flagged below 16 GB too; Quick's model uses about 2 GB. Sizes for the
    /// copy are read from the catalog, not hardcoded here.
    static let everydayWarnBelowGigabytes = 16.0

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

    /// Whether a template should be recommended, disabled, or warned about on this Mac.
    static func availability(
        for template: OnboardingTemplate,
        hardware: HardwareCapability
    ) -> OnboardingTemplateAvailability {
        let isSlow = template != .quick && hardware.physicalMemoryGigabytes < everydayWarnBelowGigabytes
        return OnboardingTemplateAvailability(
            isRecommended: template == recommendedTemplate(hardware: hardware),
            warning: isSlow ? "Uses a \(modelSizeLabel(for: template)) model, which may run slowly on this Mac." : nil
        )
    }

    /// The single tier to highlight as the safe default: Macs with less memory than Everyday's model
    /// wants get Quick, and everyone else Everyday.
    static func recommendedTemplate(hardware: HardwareCapability) -> OnboardingTemplate {
        if hardware.physicalMemoryGigabytes < everydayWarnBelowGigabytes {
            return .quick
        }
        return .everyday
    }

    private static func downloadableModel(filename: String) -> DownloadableRuntimeModel? {
        RuntimeModelCatalog.downloadableModels.first { $0.filename == filename }
    }

    /// Human-readable size of the GGUF a template installs, read from the catalog so warning copy stays
    /// in sync with the actual model instead of a hardcoded number. Falls back to a generic phrase if
    /// the filename is missing from the catalog.
    private static func modelSizeLabel(for template: OnboardingTemplate) -> String {
        downloadableModel(filename: template.openSourceModelFilename)?.approximateSizeLabel ?? "local"
    }
}
