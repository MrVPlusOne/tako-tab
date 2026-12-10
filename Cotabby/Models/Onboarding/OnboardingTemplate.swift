import Foundation

/// File overview:
/// Value types for the onboarding "starting point" templates. A template is a curated bundle of
/// settings plus a recommended model, so a new user can pick one card instead of reasoning about
/// engines, model sizes, and completion length on their own.
///
/// The template only declares *intent* (which tier, which length, which behavior flags). The
/// downloadable model and its memory warnings are resolved by `OnboardingTemplateRecommender` because
/// that decision depends on runtime facts (installed RAM) that a
/// static value type should not capture. Keeping the data here and the rules in `Support/` keeps the
/// resolution pure and unit-testable.

/// One of the onboarding starting points. Quick and Everyday are the curated tiers shown as
/// selectable cards (`curatedTiers`). A third, Powerful (Gemma 4 E4B), was dropped on Dec 9, 2026:
/// Everyday's Granite 4 Micro writes better, and the useful second choice is a cheaper one. Custom
/// is the neutral "set it up yourself" option that applies lean defaults and has no card of its
/// own. The template step's "Set up later" button applies it under the hood so a user who does not
/// want a curated tier can still move forward and configure the rest in Settings.
enum OnboardingTemplate: String, CaseIterable, Equatable, Sendable {
    case quick
    case everyday
    case custom

    /// The curated tiers shown as selectable cards in onboarding, in display order. Excludes
    /// `.custom`, which is applied implicitly by the "Set up later" button rather than picked from a
    /// card. Kept distinct from `allCases` so the pure recommender still reasons over every tier.
    static let curatedTiers: [OnboardingTemplate] = [.quick, .everyday]

    var title: String {
        switch self {
        case .quick:
            return "Quick"
        case .everyday:
            return "Everyday"
        case .custom:
            return "Custom"
        }
    }

    /// One-line summary shown under the title on the card.
    var tagline: String {
        switch self {
        case .quick:
            return "Fast and lightweight"
        case .everyday:
            return "Balanced for daily writing"
        case .custom:
            return "Keep your settings, or start from defaults"
        }
    }

    /// Longer supporting copy describing the trade-off the user is opting into. Kept model-neutral
    /// because the model and its download size are shown in the per-tier footer.
    var detail: String {
        switch self {
        case .quick:
            return "Short, snappy completions that keep up with fast typing and stay light on resources."
        case .everyday:
            return "A balance of speed and quality for everyday writing."
        case .custom:
            return "Returning users keep every setting they've already tuned. "
                + "New users start from Tako Tab's lean defaults and fine-tune length, model, and behavior in Settings."
        }
    }

    var systemImageName: String {
        switch self {
        case .quick:
            return "hare.fill"
        case .everyday:
            return "sparkles"
        case .custom:
            return "slider.horizontal.3"
        }
    }

    /// Short suggestions are both faster (fewer generated tokens) and more often exactly right, and
    /// accepting a word reveals the next, so every tier starts at the default 8 tokens (see
    /// `SuggestionLength`).
    var suggestionTokenLimit: Int { 8 }

    /// Every preset keeps surrounding text available. The inverse flag remains compatible with
    /// the settings store; screen capture runs separately from suggestion generation.
    var enablesFastMode: Bool {
        false
    }

    /// Multi-line is off in every tier so a fresh user does not get long block completions before
    /// they have chosen that tradeoff in General.
    var enablesMultiLine: Bool { false }

    /// The local GGUF this template installs. Each curated tier has its own model (see
    /// `RuntimeModelCatalog.downloadableModels`). Everyday is the getting-started default, Granite 4.0
    /// Micro Base since Dec 9, 2026 (before it Qwen3.5 2B). Quick is Qwen2.5-Coder 1.5B, also trained
    /// for fill-in-the-middle: on replayed real typing it saved about a point more keystrokes than
    /// Qwen3.5 0.8B, the Quick model before it, at a third of Granite's memory and wait. Custom uses
    /// the default so it works out of the box, and the user can swap it later.
    var openSourceModelFilename: String {
        switch self {
        case .quick:
            return "Qwen2.5-Coder-1.5B.i1-Q6_K.gguf"
        case .everyday, .custom:
            return "granite-4.0-micro-base-Q6_K.gguf"
        }
    }
}

/// The concrete configuration a template resolves to. Every plan runs on the local (Open Source)
/// engine; `modelToDownload` is `nil` only when the template's model is missing from the catalog.
struct ResolvedTemplatePlan: Equatable, Sendable {
    let modelToDownload: DownloadableRuntimeModel?
    let suggestionTokenLimit: Int
    let enablesFastMode: Bool
    let enablesMultiLine: Bool
}

/// Whether a template is the one to recommend on the current Mac, plus an optional "this will work
/// but may be slow" note shown without blocking selection.
struct OnboardingTemplateAvailability: Equatable, Sendable {
    let isRecommended: Bool
    let warning: String?
}

/// A snapshot of the host's capability relevant to model selection.
struct HardwareCapability: Equatable, Sendable {
    let physicalMemoryBytes: UInt64

    /// Binary gigabytes (GiB), matching how macOS reports installed memory.
    var physicalMemoryGigabytes: Double {
        Double(physicalMemoryBytes) / 1_073_741_824
    }
}
