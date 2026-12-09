import SwiftUI

/// File overview:
/// The onboarding personalization step: name and languages share one screen.
///
/// The language editor is the real settings component (`LanguageTagsEditor`) writing through
/// `SuggestionSettingsModel`; this view only supplies onboarding's card framing.
struct WelcomePersonalizeStepView: View {
    @ObservedObject var suggestionSettings: SuggestionSettingsModel

    var body: some View {
        VStack(spacing: 24) {
            OnboardingStepHeader(
                systemImage: "person.crop.circle.fill",
                title: "Make it yours",
                subtitle: "Tako Tab writes in your languages and can address you by name."
            )
            .onboardingReveal(0)

            VStack(spacing: 12) {
                personalizeCard(icon: "textformat", title: "Your name", index: 1) {
                    TextField("What should Tako Tab call you? (Optional)", text: Binding(
                        get: { suggestionSettings.userName },
                        set: { suggestionSettings.set(\.context.userName, $0) }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                }

                personalizeCard(icon: "globe", title: "Languages", index: 2) {
                    LanguageTagsEditor(suggestionSettings: suggestionSettings, showsTitleHeader: false)
                }
            }
        }
    }

    private func personalizeCard(
        icon: String,
        title: String,
        index: Int,
        @ViewBuilder content: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(CotabbyBrand.accent)

                Text(title)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
            }

            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onboardingCard()
        .onboardingReveal(index)
    }
}
