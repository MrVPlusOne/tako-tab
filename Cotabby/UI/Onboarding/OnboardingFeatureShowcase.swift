import SwiftUI

/// File overview:
/// A decorative, self-playing demo shown on the final onboarding screen ("You're all set") and in
/// Settings Home: inline autocomplete ghost text, accepted with Tab. It uses hardcoded strings and
/// local state.
///
/// Nothing here touches the real suggestion pipeline, settings, Accessibility, or the event tap. The
/// card is inert content, so it can never steal focus or affect a real suggestion. The keycap and
/// ghost color are the real overlay's, so the demo cannot drift from what the feature draws.
///
/// Lifecycle: the card holds one `DemoTypingPhase` and plays its `DemoTypingTimeline` from a
/// `.task`, which SwiftUI cancels automatically when the view leaves the hierarchy. Each card also
/// keeps a *fixed* height so the onboarding window never resizes mid-loop. Continuous looping is
/// skipped when the system Reduce Motion setting is on (or when not animating, see below), in which
/// case the card shows a static resting frame.
///
/// `autoplay`: the one-time onboarding screen passes `true` so the demos play on their own. The
/// persistent Settings Home pane passes `false`, which keeps the loops idle (static resting frame)
/// until the pointer is over the showcase. Without that gate the looping animations would burn CPU
/// the entire time the Settings window sits on Home.
struct OnboardingFeatureShowcase: View {
    var autoplay: Bool = true

    @State private var isHovering = false

    private var animating: Bool { autoplay || isHovering }

    var body: some View {
        VStack(spacing: 12) {
            GhostTextDemoCard(animating: animating)
        }
        .onHover { isHovering = $0 }
        // Purely decorative looping demo: hide it from VoiceOver so the
        // mid-animation text fragments are never read out to AT users.
        .accessibilityHidden(true)
    }
}

// MARK: - Shared card chrome

/// A captioned "mock text field" panel. Mirrors the `OnboardingPermissionCard` look (regular
/// material plus a hairline stroke) at a tighter corner radius. The content area is pinned to a fixed
/// height so a card whose inner popup appears and disappears never changes the window's height.
private struct DemoCard<Content: View>: View {
    let caption: String
    let contentHeight: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(caption)
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)

            content
                .frame(maxWidth: .infinity, minHeight: contentHeight, maxHeight: contentHeight, alignment: .topLeading)
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(.regularMaterial)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(.white.opacity(0.08), lineWidth: 0.5)
                )
        }
    }
}

// MARK: - Inline autocomplete ghost text

private struct GhostTextDemoCard: View {
    let animating: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var phase = DemoTypingPhase.typing(count: 0)

    private let base = "Thanks for the"
    private let ghost = " quick reply!"

    private static let timeline = DemoTypingTimeline(
        emptyHoldMilliseconds: 350,
        perCharacterMilliseconds: 55,
        offerAnimationDuration: 0.18,
        offerHoldMilliseconds: 1300,
        acceptAnimationDuration: 0.22,
        acceptedHoldMilliseconds: 900,
        resetAnimationDuration: 0.30,
        resetHoldMilliseconds: 600
    )

    var body: some View {
        DemoCard(caption: "Autocomplete", contentHeight: 40) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text(String(base.prefix(phase.typedCount(outOf: base.count))))
                        .foregroundStyle(.primary)
                    if phase.showsOffer {
                        Text(ghost)
                            .foregroundStyle(phase.isAwaitingAccept ? ghostColor : Color.primary)
                    }
                }
                .font(.system(size: 16))

                if phase.isAwaitingAccept {
                    GhostKeycap(label: "Tab")
                }

                Spacer(minLength: 0)
            }
        }
        .task(id: [reduceMotion, animating]) {
            await runLoop()
        }
    }

    /// The default inline ghost-text color (no user customization in a demo).
    private var ghostColor: Color {
        GhostTextPalette.automaticTextColor(dark: colorScheme == .dark)
    }

    private func runLoop() async {
        // Idle (not animating) shows the same finished frame as reduce-motion, so the card looks
        // complete at rest and only plays the full typing demo while hovered.
        guard animating, !reduceMotion else {
            phase = .accepted
            return
        }
        await DemoTypingPlayer.play(Self.timeline, characterCount: { base.count }, setPhase: { phase = $0 })
    }
}
