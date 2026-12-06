import SwiftUI

/// File overview:
/// "Appearance" detail pane: everything about how suggestions are presented. Two sections: Display
/// (where and how the suggestion shows) and Appearance (the ghost text's color, style, opacity, and
/// size). The `Suggestion Display` label matches the menu-bar quick control so users can connect
/// the two.
struct AppearancePaneView: View {
    @ObservedObject var suggestionSettings: SuggestionSettingsModel

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        SettingsPaneScaffold {
            Section("Display") {
                Picker(selection: suggestionSettings.binding(\.mirrorPreference) { $0.setMirrorPreference($1) }) {
                    ForEach(MirrorPreference.allCases) { preference in
                        Text(preference.displayLabel).tag(preference)
                    }
                } label: {
                    SettingsRowLabel(
                        title: "Suggestion Display",
                        description: "Auto picks inline ghost text when the app's caret position is reliable, " +
                            "and a popup card when it isn't. Inline or Popup pins one style for every app.",
                        systemImage: "text.cursor"
                    )
                }
                .pickerStyle(.menu)
                .settingsItem(.suggestionDisplay)

                Toggle(
                    isOn: suggestionSettings.binding(\.streamSuggestionsWhileGenerating) {
                        $0.setStreamSuggestionsWhileGenerating($1)
                    }
                ) {
                    SettingsRowLabel(
                        title: "Stream Suggestions While Generating",
                        description: "Reveal ghost text token-by-token as the model writes it, half-written " +
                            "words included. Off shows each word once it's finished.",
                        systemImage: "text.append"
                    )
                }
                .settingsItem(.streamWhileGenerating)

                Toggle(
                    isOn: suggestionSettings.binding(\.showsNextWordOnlyWhileTyping) {
                        $0.setShowsNextWordOnlyWhileTyping($1)
                    }
                ) {
                    SettingsRowLabel(
                        title: "Only Show the Next Word While Typing Fast",
                        description: "While you type quickly, show just the next word. The rest of the " +
                            "suggestion appears when you pause or accept a word with Tab.",
                        systemImage: "hare"
                    )
                }
                .settingsItem(.nextWordOnlyWhileTyping)

                Toggle(isOn: suggestionSettings.binding(\.fadeInSuggestions) { $0.setFadeInSuggestions($1) }) {
                    SettingsRowLabel(
                        title: "Fade In Suggestions",
                        description: "Let a new suggestion fade in smoothly instead of appearing all at once. " +
                            "Follows the system Reduce Motion setting.",
                        systemImage: "sparkles"
                    )
                }
                .settingsItem(.fadeInSuggestions)

                // Revealed only while the fade is on, mirroring how the custom word-count range
                // exposes its fields under its own toggle. The slider runs Slow -> Fast; the binding
                // reflects that onto the stored duration, so dragging right shortens the ramp.
                if suggestionSettings.fadeInSuggestions {
                    LabeledContent {
                        HStack(spacing: 8) {
                            Text("Slow")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TickMarkSlider(
                                value: fadeSpeedBinding,
                                range: SuggestionSettingsStore.minimumFadeInDuration
                                    ... SuggestionSettingsStore.maximumFadeInDuration,
                                step: SuggestionSettingsStore.fadeInDurationStep
                            )
                            .frame(width: 150)
                            Text("Fast")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } label: {
                        SettingsRowLabel(
                            title: "Fade Speed",
                            description: "Drag toward Fast to make a new suggestion fade in more quickly.",
                            systemImage: "speedometer"
                        )
                    }
                }

                Toggle(isOn: suggestionSettings.binding(\.showIndicator) { $0.setShowIndicator($1) }) {
                    SettingsRowLabel(
                        title: "Show Model Status",
                        description: "Show a small mark beside the field while Tako Tab is thinking, and when it has nothing to suggest.",
                        systemImage: "dot.viewfinder"
                    )
                }
                .settingsItem(.showFieldIndicator)

                Toggle(isOn: suggestionSettings.binding(\.isMenuBarIconVisible) { $0.setMenuBarIconVisible($1) }) {
                    SettingsRowLabel(
                        title: "Show Tako Tab in Menu Bar",
                        description: "Keep Tako Tab's icon in the menu bar. If hidden, open Tako Tab again to show Settings.",
                        systemImage: "menubar.rectangle"
                    )
                }
                .settingsItem(.showMenuBarIcon)

                Toggle(isOn: suggestionSettings.binding(\.showAcceptanceHint) { $0.setShowAcceptanceHint($1) }) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: "keyboard")
                            .foregroundStyle(.secondary)
                            .frame(width: 20, alignment: .center)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 4) {
                                Text("Show")
                                Text(suggestionSettings.acceptanceKeyLabel)
                                    .font(.system(.body, design: .rounded).weight(.semibold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .fill(.quaternary)
                                    )
                                Text("Key Hint")
                            }
                            Text("Show the accept-key badge next to the ghost text so you remember which key inserts it.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .settingsItem(.showKeyHint)
            }

            Section("Appearance") {
                GhostTextPreview(
                    ghostColor: resolvedGhostTextColor,
                    opacity: suggestionSettings.ghostTextOpacity,
                    fontSize: GhostTextPreview.baseFontSize,
                    isBold: suggestionSettings.isGhostTextBold,
                    isItalic: suggestionSettings.isGhostTextItalic
                )

                LabeledContent {
                    HStack(spacing: 8) {
                        ForEach(GhostTextColorPreset.all) { preset in
                            ghostColorSwatch(for: preset)
                        }
                    }
                } label: {
                    SettingsRowLabel(
                        title: "Ghost Text Color",
                        description: "The color of the inline suggestion. Automatic adapts to light and dark; " +
                            "White suits dark editors.",
                        systemImage: "paintpalette"
                    )
                }
                .settingsItem(.ghostTextColor)

                LabeledContent {
                    HStack(spacing: 12) {
                        Toggle("Bold", isOn: suggestionSettings.binding(\.isGhostTextBold) { $0.setGhostTextBold($1) })
                        Toggle("Italic", isOn: suggestionSettings.binding(\.isGhostTextItalic) { $0.setGhostTextItalic($1) })
                    }
                    .toggleStyle(.checkbox)
                } label: {
                    SettingsRowLabel(
                        title: "Ghost Text Style",
                        description: "Draw suggestions bold, italic, or both. Accepted text keeps the field's own style.",
                        systemImage: "bold.italic.underline"
                    )
                }
                .settingsItem(.ghostTextStyle)

                Toggle(isOn: suggestionSettings.binding(\.showsTabAcceptSparks) { $0.setTabAcceptSparks($1) }) {
                    SettingsRowLabel(
                        title: "Sparks on Tab",
                        description: "Throw a few sparks off each word Tab accepts; longer words throw more.",
                        systemImage: "flame"
                    )
                }
                .settingsItem(.tabAcceptSparks)

                LabeledContent {
                    valueSlider(
                        value: suggestionSettings.binding(\.ghostTextOpacity) { $0.setGhostTextOpacity($1) },
                        range: SuggestionSettingsStore.minimumGhostTextOpacity
                            ... SuggestionSettingsStore.maximumGhostTextOpacity,
                        step: SuggestionSettingsStore.ghostTextOpacityStep,
                        valueLabel: ghostTextOpacityLabel
                    )
                } label: {
                    SettingsRowLabel(
                        title: "Ghost Text Opacity",
                        description: "How faint the inline suggestion looks before you accept it.",
                        systemImage: "circle.lefthalf.filled"
                    )
                }
                .settingsItem(.ghostTextOpacity)
            }
        }
    }

    // MARK: - Sliders

    /// A tick-mark slider with its current value beside it. The fixed widths keep the slider still
    /// whatever its value's label reads.
    private func valueSlider(
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        valueLabel: String
    ) -> some View {
        HStack(spacing: 10) {
            TickMarkSlider(value: value, range: range, step: step)
                .frame(width: 180)

            Text(valueLabel)
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .trailing)
        }
    }

    // MARK: - Bindings

    /// The slider reads left-to-right as Slow -> Fast, but the stored value is a *duration*, which
    /// runs the other way (a faster fade is a shorter duration). Reflecting the duration across the
    /// midpoint of its range lets the plain `TickMarkSlider` — whose ticks and snapping assume an
    /// increasing value — present a speed axis with no custom AppKit work: the knob moves right as the
    /// duration shrinks. `FadeSpeedAxis.reflected` is an involution, so the same map serves get and set.
    private var fadeSpeedBinding: Binding<Double> {
        Binding(
            get: { FadeSpeedAxis.reflected(suggestionSettings.fadeInDurationSeconds) },
            set: { suggestionSettings.setFadeInDurationSeconds(FadeSpeedAxis.reflected($0)) }
        )
    }

    // MARK: - Ghost color swatch helpers

    /// Mirrors the overlay's automatic fallback (`OverlayController.ghostTextColor(for:)`) so the Automatic
    /// swatch previews the same gray the user will actually see.
    private var automaticGhostTextColor: Color {
        colorScheme == .dark
            ? Color(red: 0.65, green: 0.65, blue: 0.65)
            : Color(red: 0.45, green: 0.45, blue: 0.45)
    }

    /// Base color the live preview renders the ghost run in (before opacity): the user's custom pick,
    /// or the same adaptive gray the overlay falls back to, so the sample matches the real suggestion.
    private var resolvedGhostTextColor: Color {
        SuggestionTextColorCodec.color(fromHex: suggestionSettings.customSuggestionTextColorHex)
            ?? automaticGhostTextColor
    }

    private var ghostTextOpacityLabel: String {
        "\(Int((suggestionSettings.ghostTextOpacity * 100).rounded()))%"
    }

    @ViewBuilder
    private func ghostColorSwatch(for preset: GhostTextColorPreset) -> some View {
        let isSelected = GhostTextColorPreset.matching(
            hex: suggestionSettings.customSuggestionTextColorHex
        ) == preset

        Button {
            suggestionSettings.setCustomSuggestionTextColorHex(preset.hex)
        } label: {
            Circle()
                .fill(swatchFill(for: preset))
                .frame(width: 18, height: 18)
                .overlay(
                    Circle()
                        .strokeBorder(
                            Color.primary.opacity(isSelected ? 0.9 : 0.18),
                            lineWidth: isSelected ? 2 : 1
                        )
                )
        }
        .buttonStyle(.plain)
    }

    private func swatchFill(for preset: GhostTextColorPreset) -> Color {
        guard let hex = preset.hex,
              let color = SuggestionTextColorCodec.color(fromHex: hex)
        else {
            return automaticGhostTextColor
        }

        return color
    }
}
