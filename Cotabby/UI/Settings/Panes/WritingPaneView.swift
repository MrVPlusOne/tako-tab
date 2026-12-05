import SwiftUI

/// File overview:
/// "Writing" detail pane. Owns how the completion reads: preferred length, what an accept inserts
/// beyond the word, typo handling and the word dictionaries, the profile (display name), preferred
/// response languages, and the user's custom style rules.
struct WritingPaneView: View {
    @ObservedObject var suggestionSettings: SuggestionSettingsModel

    var body: some View {
        SettingsPaneScaffold {
            Section("Length") {
                LabeledContent {
                    HStack(spacing: 8) {
                        TextField("", value: tokenLimitBinding, format: .number)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 56)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Suggestion length in tokens")
                        Stepper("", value: tokenLimitBinding, in: SuggestionLength.tokenLimits)
                            .labelsHidden()
                            .accessibilityLabel("Suggestion length in tokens")
                    }
                } label: {
                    SettingsRowLabel(
                        title: "Length (tokens)",
                        description: "Show the whole words that fit in this many tokens, always at least one. " +
                            "About four tokens make three English words. Accepting a word shows the next one.",
                        systemImage: "ruler"
                    )
                }
                .settingsItem(.length)
            }

            // What an accept inserts beyond the bare word. These shape the written output, so they sit
            // with Writing rather than General; the accept keys themselves live in the Shortcuts pane.
            Section("Acceptance") {
                Toggle(isOn: suggestionSettings.binding(\.addSpaceAfterAccept) { $0.setAddSpaceAfterAccept($1) }) {
                    SettingsRowLabel(
                        title: "Add Space After Accepting",
                        description: "When accepting a suggestion finishes a word, also add a space so you can " +
                            "keep typing. Skipped when it already ends in punctuation or a space.",
                        systemImage: "space"
                    )
                }
                .settingsItem(.addSpaceAfterAccept)
            }

            // Typo handling is a dependency chain, so the UI discloses it progressively: the master
            // gate ("Hide Suggestions on Typo") detects misspellings, and the correction actions only
            // function while it is on. Revealing the actions only while they can act, instead of
            // dimming them in place, makes the hierarchy unmistakable: turning the gate off removes
            // the controls that depend on it, the same master/dependent idiom `EmojiPaneView` uses.
            Section("Typos") {
                Toggle(isOn: suggestionSettings.binding(\.suppressCompletionsOnTypo) { $0.setSuppressCompletionsOnTypo($1) }) {
                    SettingsRowLabel(
                        title: "Hide Suggestions on Typo",
                        description: "Pauses normal completions when a finished word looks misspelled. " +
                            "Turn this on to use the correction options.",
                        systemImage: "eye.slash"
                    )
                }
                .settingsItem(.hideSuggestionsOnTypo)
            }

            if suggestionSettings.suppressCompletionsOnTypo {
                Section("Corrections") {
                    Toggle(isOn: suggestionSettings.binding(\.offerTypoCorrections) { $0.setOfferTypoCorrections($1) }) {
                        SettingsRowLabel(
                            title: "Offer Corrections on Typo",
                            description: "After you finish a word, shows a green replacement you can apply with your accept key.",
                            systemImage: "checkmark.bubble"
                        )
                    }
                    .settingsItem(.offerTypoCorrections)

                    Toggle(isOn: suggestionSettings.binding(\.automaticallyFixTypos) { $0.setAutomaticallyFixTypos($1) }) {
                        SettingsRowLabel(
                            title: "Automatically Fix Typos",
                            description: "After you press Space, replaces a misspelled word without requiring your accept key.",
                            systemImage: "checkmark.circle"
                        )
                    }
                    .settingsItem(.automaticallyFixTypos)
                }

            }

            // These local dictionaries also supply exact-prefix word endings when model output is
            // unusable, so their language selection remains relevant with corrections disabled.
            Section("Word Dictionaries") {
                SpellingDictionaryPicker(suggestionSettings: suggestionSettings)
                    .settingsItem(.spellingDictionaries)
            }

            Section("Profile") {
                VStack(alignment: .leading, spacing: 16) {
                    // Introduces the personalization inputs passed to the AI. The custom-rules input
                    // is gated (CustomRulesCatalog.isUserFacingEnabled), so this copy and the Rules
                    // section below are dropped together while the feature is hidden.
                    Text(CustomRulesCatalog.isUserFacingEnabled
                        ? "Your name, languages, and rules are passed to the AI to help personalize your completions."
                        : "Your name and languages are passed to the AI to help personalize your completions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Name")
                            .font(.system(size: 13, weight: .medium))

                        TextField(
                            "What should Tako Tab call you?",
                            text: suggestionSettings.binding(\.userName) { $0.setUserName($1) }
                        )
                        .textFieldStyle(.roundedBorder)
                    }
                }
                .padding(.vertical, 6)
                .settingsItem(.name)
            }

            // The editors suppress their own titles here so the Section headers ("Languages"/"Rules")
            // carry the heading, matching the explicit-header pattern used across the pane.
            Section("Languages") {
                LanguageTagsEditor(suggestionSettings: suggestionSettings, showsTitleHeader: false)
                    .padding(.vertical, 6)
                    .settingsItem(.languages)
            }

            // Hidden while custom rules are gated off (CustomRulesCatalog.isUserFacingEnabled). The
            // editor and its storage are intentionally kept so re-enabling is a one-line flip.
            if CustomRulesCatalog.isUserFacingEnabled {
                Section("Rules") {
                    CustomRulesEditor(suggestionSettings: suggestionSettings, showsTitleHeader: false)
                        .padding(.vertical, 6)
                        .settingsItem(.customRules)
                }
            }
        }
    }

    /// The field commits a parsed integer on Return or focus loss, and the setter clamps it, so a
    /// typed and a stepped value land in the same range.
    private var tokenLimitBinding: Binding<Int> {
        suggestionSettings.binding(\.suggestionTokenLimit) { $0.setSuggestionTokenLimit($1) }
    }
}
