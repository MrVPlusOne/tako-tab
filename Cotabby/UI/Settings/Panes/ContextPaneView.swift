import SwiftUI

/// File overview:
/// "Context" detail pane of the Settings window. It leads with a live preview: a real, native text
/// field that the running app completes in exactly as it does anywhere else. Typing in it drives the
/// production focus -> suggestion -> overlay pipeline end to end, so the gray suggestion, Tab to
/// accept, and Esc to dismiss are the real thing, not an in-app reimplementation. Below it sit the
/// Words and Names to Know editor (stored as Extended Context, a free-form note folded into every
/// prompt) with its cost warning co-located, a short "how this is used" note, and the Typing History
/// section.
///
/// Why the field is real: `FocusTracker` lifts its "never complete in our own UI" rule for this one
/// element (keyed on `ContextLivePreview.accessibilityIdentifier`) and the real overlay draws the
/// suggestion at the caret, so the text view owns its string outright and nothing competes with the
/// user's typing. See `ContextLivePreviewField` for why an in-app ghost renderer cannot do that.
///
/// It also holds the other things the model reads: screen and app context (Sources) and the
/// user's name (About You). Languages stay in Suggestions, since they say what a suggestion is
/// written in.
///
/// The Words and Names to Know editor binds through `SuggestionSettingsModel.setExtendedContext`, which
/// length-caps the value on write. Whitespace is intentionally NOT trimmed in the setter so the user
/// can type a trailing space; `SuggestionRequestFactory` does the once-per-request trim instead.
struct ContextPaneView: View {
    @ObservedObject var suggestionSettings: SuggestionSettingsModel
    /// Screen context is offered only while Screen Recording is granted.
    @ObservedObject var permissionManager: PermissionManager
    /// Owned by `CotabbyAppEnvironment`; drives the Typing History section.
    @ObservedObject var typingHistory: TypingHistoryStore

    private static let previewEditorMinHeight: CGFloat = 132
    private static let extendedContextEditorMinHeight: CGFloat = 120

    var body: some View {
        SettingsPaneScaffold {
            sourcesSection
            aboutYouSection
            livePreviewSection
            extendedContextSection
            howThisIsUsedSection
            TypingHistorySectionView(store: typingHistory)
        }
    }

    // MARK: - Sources

    /// What the model may read besides the field itself: the screen around it and which app and
    /// window it is in (both were in General until Dec 5, 2026).
    private var sourcesSection: some View {
        Section("Sources") {
            Toggle(isOn: screenContextUnavailable ? .constant(false) : screenContextEnabledBinding) {
                SettingsRowLabel(
                    title: "Use screen context",
                    description: screenContextDescription,
                    systemImage: "text.viewfinder"
                )
            }
            .disabled(screenContextUnavailable)
            .settingsItem(.useScreenContext)

            Toggle(isOn: suggestionSettings.binding(\.isSurfaceContextEnabled) { $0.setSurfaceContextEnabled($1) }) {
                SettingsRowLabel(
                    title: "Include App Context",
                    description: "Include the app and window name in suggestions. " +
                        "With an endpoint selected, this context is sent to that server.",
                    systemImage: "macwindow"
                )
            }
            .settingsItem(.includeAppContext)
        }
    }

    /// Keep the positive UI control compatible with the existing inverse stored preference.
    private var screenContextEnabledBinding: Binding<Bool> {
        Binding(
            get: { !suggestionSettings.isFastModeEnabled },
            set: { suggestionSettings.setFastModeEnabled(!$0) }
        )
    }

    /// Permission availability changes the displayed state without overwriting the user's choice.
    /// Granting Screen Recording restores that choice through the settings model.
    private var screenContextUnavailable: Bool {
        !permissionManager.screenRecordingGranted
    }

    private var screenContextDescription: String {
        if screenContextUnavailable {
            return "Unavailable while Screen Recording is off. Grant permission to help suggestions " +
                "understand surrounding text."
        }
        return "Help suggestions understand surrounding text using screenshots of the focused window."
    }

    // MARK: - About you

    private var aboutYouSection: some View {
        Section("About You") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Name")
                    .font(.system(size: 13, weight: .medium))
                TextField(
                    "What should Tako Tab call you?",
                    text: suggestionSettings.binding(\.userName) { $0.setUserName($1) }
                )
                .textFieldStyle(.roundedBorder)
                Text("Passed to the model so suggestions can use your name, as in a sign-off.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 6)
            .settingsItem(.name)
        }
    }

    // MARK: - Live preview

    private var livePreviewSection: some View {
        Section("Live preview") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Type below and Tako Tab completes as you go, using the same engine and settings " +
                    "it uses everywhere. Press Tab to accept the gray suggestion, Esc to dismiss.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                ContextLivePreviewField()
                    .frame(minHeight: Self.previewEditorMinHeight)
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color(nsColor: .textBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                    )
                    .accessibilityLabel("Live preview input")

                // The active engine, so the user knows which backend they're exercising. The live
                // suggestion, latency, and accept cues come from the real overlay, not this pane.
                Text(suggestionSettings.selectedEngine.displayLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text(Self.livePreviewPrivacyNote(for: suggestionSettings.selectedEngine))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 6)
            .settingsItem(.contextLivePreview)
        }
    }

    /// The preview drives the real pipeline, so its privacy note must follow the selected engine.
    /// Apple Intelligence and Open Source keep the typed text on this Mac; a configured endpoint,
    /// which may be on the LAN or the internet, receives it exactly as it would from any field.
    /// Cotabby can only speak for itself: what the endpoint retains is that server's policy.
    static func livePreviewPrivacyNote(for engine: SuggestionEngineKind) -> String {
        switch engine {
        case .appleIntelligence, .llamaOpenSource:
            return "Nothing here is saved or shared; it only exercises the on-device model."
        case .openAICompatible:
            return "Tako Tab doesn't save this text, but like any other field it's sent to your configured endpoint, "
                + "which may keep it."
        }
    }

    // MARK: - Words and Names to Know

    /// Stored as `extendedContext` (the setting's name until Dec 5, 2026): what it is for is words
    /// the model cannot see when they are typed, so the pane names that use instead of the mechanism.
    private var extendedContextSection: some View {
        Section("Words and Names to Know") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Names, terms and spellings you type often that aren't on screen when you type them. " +
                    "For example: \"Priya Raman, PRF = pull request feedback, Qwen3.5\".")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)

                // The cost warning sits next to the editor it describes so the trade-off is read
                // right where the user is about to paste a big block.
                SettingsCalloutView(
                    callout: SettingsPaneCallout(
                        tone: .warning,
                        message: "This goes to the model with every suggestion. A long list slows " +
                            "suggestions down and leaves less room for the text you are continuing."
                    )
                )

                TextEditor(text: suggestionSettings.binding(\.extendedContext) { $0.setExtendedContext($1) })
                    .font(.system(size: 13, design: .monospaced))
                    .frame(minHeight: Self.extendedContextEditorMinHeight)
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color(nsColor: .textBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                    )
                    .accessibilityLabel("Words and names to know")

                HStack(spacing: 10) {
                    Gauge(value: Double(suggestionSettings.extendedContext.count),
                          in: 0...Double(SuggestionSettingsStore.maximumExtendedContextCharacters)) {
                        EmptyView()
                    }
                    .gaugeStyle(.accessoryLinearCapacity)
                    .tint(isApproachingLimit ? .orange : .accentColor)
                    .frame(maxWidth: 160)
                    .accessibilityLabel("Length")

                    Text(characterCountLabel)
                        .font(.caption)
                        .foregroundStyle(isApproachingLimit ? .orange : .secondary)
                        .monospacedDigit()

                    Spacer(minLength: 0)

                    Button("Clear", role: .destructive) {
                        suggestionSettings.setExtendedContext("")
                    }
                    .disabled(suggestionSettings.extendedContext.isEmpty)
                }
            }
            .padding(.vertical, 6)
            .settingsItem(.extendedContext)
        }
    }

    private var howThisIsUsedSection: some View {
        Section("How this is used") {
            VStack(alignment: .leading, spacing: 8) {
                bulletLine(
                    "Sent on every suggestion as reference material, not as instructions."
                )
                bulletLine(
                    "Subordinate to Tako Tab's base autocomplete rules, so it cannot override " +
                        "core behavior."
                )
                bulletLine(
                    "Capped at \(SuggestionSettingsStore.maximumExtendedContextCharacters) " +
                        "characters. Anything pasted beyond that is trimmed automatically."
                )
                bulletLine(
                    "Stored locally on this Mac. Included in requests to your selected " +
                        "engine, including a configured endpoint."
                )
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.vertical, 6)
        }
    }

    // MARK: - Helpers

    private var characterCountLabel: String {
        let current = suggestionSettings.extendedContext.count
        let maximum = SuggestionSettingsStore.maximumExtendedContextCharacters
        return "\(current) / \(maximum) characters"
    }

    /// Visual nudge when the user is within 10% of the cap so a long paste doesn't silently truncate
    /// without the user noticing the counter creeping toward the limit.
    private var isApproachingLimit: Bool {
        let current = suggestionSettings.extendedContext.count
        let maximum = SuggestionSettingsStore.maximumExtendedContextCharacters
        return current >= Int(Double(maximum) * 0.9)
    }

    @ViewBuilder
    private func bulletLine(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("•")
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
