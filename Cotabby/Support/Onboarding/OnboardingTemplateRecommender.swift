import Foundation

/// File overview:
/// Pure rules that turn an `OnboardingTemplate` into a concrete plan and decide which templates to
/// recommend, warn about, or disable on a given Mac. All functions are deterministic over their
/// inputs (`HardwareCapability`, Apple Intelligence availability) so the onboarding UI can stay a
/// thin renderer and the decisions can be unit-tested without a host.
enum OnboardingTemplateRecommender {
    /// Below this much memory, Powerful's model leaves too little headroom and the tier is disabled
    /// rather than offered as a trap: only sub-8 GB Macs (effectively pre-Apple-Silicon) are
    /// excluded. Sizes for the copy are read from the catalog, not hardcoded here.
    static let powerfulDisableBelowGigabytes = 8.0
    /// From here up a Mac counts as powerful enough for Powerful's model, and the card says so; below
    /// it Powerful is allowed but flagged as potentially slow under memory pressure from other apps.
    static let powerfulSuggestedFromGigabytes = 16.0
    /// Below this, the default (Everyday) model is flagged as potentially slow and Quick becomes the
    /// recommended tier. Only relevant when Apple Intelligence is unavailable; the Apple
    /// Intelligence path has no per-tier memory cost.
    static let everydayWarnBelowGigabytes = 8.0

    /// Resolves the model and behavior flags for a template under an explicitly chosen engine.
    ///
    /// The user picks the engine at the top of the onboarding step, independently of the tier, so a
    /// tier only contributes its behavior flags. Apple Intelligence downloads nothing; Open Source
    /// maps each tier to its local GGUF.
    static func resolvePlan(
        for template: OnboardingTemplate,
        engine: SuggestionEngineKind
    ) -> ResolvedTemplatePlan {
        let model: DownloadableRuntimeModel? =
            engine == .appleIntelligence
            ? nil
            : downloadableModel(filename: template.openSourceModelFilename)

        return ResolvedTemplatePlan(
            engine: engine,
            modelToDownload: model,
            suggestionTokenLimit: template.suggestionTokenLimit,
            enablesFastMode: template.enablesFastMode,
            enablesMultiLine: template.enablesMultiLine
        )
    }

    /// The plan the wizard actually applies, which differs from the template's own plan in one case:
    /// a returning user on the Custom path with the Open Source engine keeps the local model they
    /// already selected instead of the template default. The wizard deliberately writes no settings
    /// for that user, so the plan has to describe what they keep, or the done-step status and model
    /// activation would talk about a model that was never chosen. A current model that is not in
    /// the catalog (a manually added GGUF) cannot be expressed as a download, so it falls back to
    /// the template's plan.
    static func resolvePlan(
        for template: OnboardingTemplate,
        engine: SuggestionEngineKind,
        isReturningUser: Bool,
        currentModelFilename: String?
    ) -> ResolvedTemplatePlan {
        let base = resolvePlan(for: template, engine: engine)
        guard
            template == .custom,
            isReturningUser,
            engine == .llamaOpenSource,
            let currentModelFilename,
            currentModelFilename != base.modelToDownload?.filename,
            let currentModel = downloadableModel(filename: currentModelFilename)
        else {
            return base
        }
        return ResolvedTemplatePlan(
            engine: base.engine,
            modelToDownload: currentModel,
            suggestionTokenLimit: base.suggestionTokenLimit,
            enablesFastMode: base.enablesFastMode,
            enablesMultiLine: base.enablesMultiLine
        )
    }

    /// Whether the template step's primary button is enabled. With no tier chosen (`selectedPlan`
    /// is nil) it always is: the button reads "Set up later" and applies the neutral Custom path.
    /// With a tier chosen, engines that download nothing are immediately ready, while Open Source
    /// waits until that tier's model download is at least underway (it finishes in the background),
    /// so the user cannot reach the end of onboarding with no model on the way.
    static func canContinueFromTemplateStep(
        selectedPlan: ResolvedTemplatePlan?,
        modelDownloadState: ModelDownloadState?
    ) -> Bool {
        guard let selectedPlan else {
            return true
        }
        switch selectedPlan.engine {
        case .appleIntelligence, .openAICompatible:
            return true
        case .llamaOpenSource:
            guard let modelDownloadState else {
                return false
            }
            return modelDownloadState == .downloaded || modelDownloadState.isDownloading
        }
    }

    /// Whether a template should be recommended, disabled, or warned about under the chosen engine.
    ///
    /// Apple Intelligence has no per-tier download, so every tier is available there. The hardware
    /// disable/warn rules only apply to the Open Source engine, where each tier is a local model of
    /// a specific size.
    static func availability(
        for template: OnboardingTemplate,
        hardware: HardwareCapability,
        engine: SuggestionEngineKind
    ) -> OnboardingTemplateAvailability {
        let gigabytes = hardware.physicalMemoryGigabytes
        let recommended = recommendedTemplate(hardware: hardware, engine: engine)

        var isDisabled = false
        var warning: String?
        var fitNote: String?

        if engine == .llamaOpenSource {
            switch template {
            case .quick:
                break
            case .everyday, .custom:
                if gigabytes < everydayWarnBelowGigabytes {
                    warning = "Uses a \(modelSizeLabel(for: template)) model, which may run slowly on this Mac."
                }
            case .powerful:
                if gigabytes < powerfulDisableBelowGigabytes {
                    isDisabled = true
                    warning = "Needs more memory than this Mac has (uses a \(modelSizeLabel(for: template)) model)."
                } else if gigabytes < powerfulSuggestedFromGigabytes {
                    warning = "Uses a \(modelSizeLabel(for: template)) model; may run slowly with less than 16 GB of memory."
                } else {
                    fitNote = "Good fit for this Mac: the best suggestions, for Macs with 16 GB of memory or more."
                }
            }
        }

        return OnboardingTemplateAvailability(
            isRecommended: template == recommended,
            isDisabled: isDisabled,
            warning: warning,
            fitNote: fitNote
        )
    }

    /// The single tier to highlight as the safe default under the chosen engine. Apple Intelligence
    /// has no size cost, so Everyday is the obvious balance; on Open Source we keep low-memory Macs
    /// on Quick and everyone else on Everyday, the quick-to-download default. Powerful is never the
    /// default: Macs that suit it get a fit note on its card instead.
    static func recommendedTemplate(
        hardware: HardwareCapability,
        engine: SuggestionEngineKind
    ) -> OnboardingTemplate {
        if engine == .appleIntelligence {
            return .everyday
        }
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
