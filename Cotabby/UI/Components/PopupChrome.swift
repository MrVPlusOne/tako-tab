import SwiftUI

/// File overview:
/// The backdrop of the suggestion "popup" card (mirror mode), the surface that floats near the
/// caret. `PopupTheme`/`PopupHUDChrome` keep its look in one place.
///
/// The card follows the system appearance: it repeats the host's text in the host's own colors, and
/// on a dark card in a light system those colors read reversed. Each scheme gets a deterministic
/// gradient rather than an adaptive material, so the card reads the same over any host window.
enum PopupTheme {
    /// Corner radius. Continuous curvature; sized to look right on both the short single-line cards
    /// (~28pt tall) and taller multi-line cards without going pill-round.
    static let cornerRadius: CGFloat = 10

    /// The dark backdrop. A subtle top-to-bottom gradient (lighter crown, darker base) reads as a
    /// lit surface rather than a flat black rectangle, which is what keeps it from looking cheap.
    static let backgroundGradient = LinearGradient(
        colors: [Color(white: 0.17), Color(white: 0.11)],
        startPoint: .top,
        endPoint: .bottom
    )

    /// Hairline edge that separates the dark panel from a dark host behind it.
    static let hairline = Color.white.opacity(0.12)

    /// The light surface: near white with the same lit-crown gradient, and a darker hairline so it
    /// still separates from a white host.
    static let lightBackgroundGradient = LinearGradient(
        colors: [Color(white: 0.995), Color(white: 0.96)],
        startPoint: .top,
        endPoint: .bottom
    )
    static let lightHairline = Color.black.opacity(0.14)
}

/// Applies the backdrop, hairline border, and clip shape for the system's light or dark scheme, and
/// pins the subtree to that scheme so `.primary`/`.secondary` and nested chrome resolve against it.
struct PopupHUDChrome: ViewModifier {
    @Environment(\.colorScheme) private var systemScheme

    private var isLight: Bool { systemScheme == .light }

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: PopupTheme.cornerRadius, style: .continuous)
                    .fill(isLight ? PopupTheme.lightBackgroundGradient : PopupTheme.backgroundGradient)
            )
            .overlay(
                RoundedRectangle(cornerRadius: PopupTheme.cornerRadius, style: .continuous)
                    .strokeBorder(isLight ? PopupTheme.lightHairline : PopupTheme.hairline, lineWidth: 0.5)
            )
            .clipShape(RoundedRectangle(cornerRadius: PopupTheme.cornerRadius, style: .continuous))
            // Outermost so the backdrop, border, and all descendant content share the scheme.
            .environment(\.colorScheme, isLight ? .light : .dark)
    }
}

extension View {
    /// Wraps the view in the popup card's chrome, light or dark with the system.
    func popupHUDChrome() -> some View {
        modifier(PopupHUDChrome())
    }
}
