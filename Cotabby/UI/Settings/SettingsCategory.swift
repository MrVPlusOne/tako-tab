import SwiftUI

/// File overview:
/// The catalog of sidebar rows in the Settings window. The sidebar renders these as visually
/// clustered groups (see `sidebarGroups`) without header text: System Settings-style labeled
/// headers were tried earlier but the extra chrome ate sidebar width and pushed labels into
/// truncation, so the grouping is carried by spacing alone. Engine-specific content (Apple
/// Intelligence vs. Open Source) lives inside the single Engine & Model pane and is switched via
/// the engine dropdown at the top of that pane.
///
/// Order reflects a top-down reading: whether Tako Tab runs, what suggestions do and how they look,
/// what the model reads and which model it is, the keys and apps, permissions, then statistics,
/// debugging and info.
enum SettingsCategory: String, CaseIterable, Hashable, Identifiable {
    case home
    case general
    case suggestions
    case appearance
    case context
    case engineAndModel
    case shortcuts
    case apps
    case permissions
    case statistics
    case debug
    case about

    var id: String { rawValue }

    var label: String {
        switch self {
        case .home: return "Home"
        case .general: return "General"
        case .suggestions: return "Suggestions"
        case .appearance: return "Appearance"
        case .context: return "Context"
        case .engineAndModel: return "Engine & Model"
        case .shortcuts: return "Shortcuts"
        case .apps: return "Apps"
        case .permissions: return "Permissions"
        case .statistics: return "Statistics"
        case .debug: return "Debug"
        case .about: return "About"
        }
    }

    /// SF Symbol displayed in the sidebar tile and anywhere else the category is represented.
    var systemImage: String {
        switch self {
        case .home: return "house.fill"
        case .general: return "gearshape.fill"
        case .suggestions: return "text.badge.plus"
        case .appearance: return "paintbrush.fill"
        case .context: return "doc.text"
        case .engineAndModel: return "cpu.fill"
        case .shortcuts: return "keyboard.fill"
        case .apps: return "app.badge.fill"
        case .permissions: return "lock.shield.fill"
        case .statistics: return "chart.bar.fill"
        case .debug: return "ladybug.fill"
        case .about: return "info.circle.fill"
        }
    }

    /// Tile tint behind the white symbol, mirroring System Settings' colored sidebar icons. The
    /// same tint colors the category's search results and Home quick links so a pane keeps one
    /// identity everywhere it appears.
    var tint: Color {
        switch self {
        case .home: return .blue
        case .general: return .gray
        case .suggestions: return .indigo
        case .appearance: return .purple
        case .context: return .teal
        case .engineAndModel: return .orange
        case .shortcuts: return .pink
        case .apps: return .red
        case .permissions: return .cyan
        case .statistics: return .mint
        case .debug: return .green
        case .about: return .gray
        }
    }

    /// One-line caption used by the Home quick-link cards.
    var summary: String {
        switch self {
        case .home: return "Overview and search"
        case .general: return "On or off, login, and menu bar"
        case .suggestions: return "Length, timing, and languages"
        case .appearance: return "Ghost text and display"
        case .context: return "Screen, app, and your notes"
        case .engineAndModel: return "Choose the engine and models"
        case .shortcuts: return "Keys that accept suggestions"
        case .apps: return "Where Tako Tab stays quiet"
        case .permissions: return "System access and privacy"
        case .statistics: return "Typing Tab saved, by day and app"
        case .debug: return "Recording, latency, and resources"
        case .about: return "Version, support, and licenses"
        }
    }

    /// Sidebar clusters, in display order. Spacing between groups (not headers) carries the
    /// structure: landing, everyday behavior and look, the intelligence itself, control and
    /// access, then diagnostics and info. Every case must appear exactly once; a unit test
    /// pins that invariant so a new pane cannot silently vanish from the sidebar.
    static let sidebarGroups: [[SettingsCategory]] = [
        [.home],
        [.general, .suggestions, .appearance],
        [.context, .engineAndModel],
        [.shortcuts, .apps, .permissions],
        [.statistics, .debug, .about]
    ]
}

extension SettingsCategory {
    /// Resolves the pane persisted from an earlier session, mapping raw values that no longer
    /// name a case so a returning user lands on the pane that replaced the one they left open.
    static func restored(fromStoredRawValue rawValue: String) -> SettingsCategory {
        if let category = SettingsCategory(rawValue: rawValue) {
            return category
        }
        // The sidebar once had separate Apple Intelligence and Open Source rows; both became the
        // unified Engine & Model pane.
        if rawValue == "appleIntelligence" || rawValue == "openSource" {
            return .engineAndModel
        }
        // The Advanced pane was renamed to Context.
        if rawValue == "advanced" {
            return .context
        }
        // Dec 5, 2026: Writing became Suggestions and Performance became Debug (its usage numbers
        // moved to Statistics). Anything else, such as the removed Emoji pane, opens General.
        switch rawValue {
        case "writing": return .suggestions
        case "performance": return .debug
        default: break
        }
        return .general
    }
}
