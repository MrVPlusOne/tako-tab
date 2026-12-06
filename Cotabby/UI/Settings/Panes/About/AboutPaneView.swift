import AppKit
import SwiftUI

/// File overview:
/// "About" detail pane: the version header, the credit to Cotabby, project links, uninstall
/// instructions, and an Acknowledgements sheet listing the third-party packages Cotabby ships with.
struct AboutPaneView: View {
    @State private var isShowingAcknowledgements = false

    var body: some View {
        SettingsPaneScaffold {
            Section { aboutHeader }
            Section("Resources") {
                creditRow.settingsItem(.basedOnCotabby)
                resourceRows
            }
            Section("Uninstall") { uninstallText.settingsItem(.uninstall) }
        }
        .sheet(isPresented: $isShowingAcknowledgements) {
            AcknowledgementsView { isShowingAcknowledgements = false }
        }
    }

    @ViewBuilder
    private var aboutHeader: some View {
        HStack(spacing: 12) {
            Image("TakoTabLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Cotabby")
                    .font(.system(size: 16, weight: .semibold, design: .rounded))

                Text("Local macOS AI Autocomplete, a fork of Cotabby")
                    .font(.system(size: 12, design: .rounded))
                    .foregroundStyle(.secondary)

                Text(appVersionText)
                    .font(.system(size: 11, design: .rounded))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)
        }
        .padding(.vertical, 4)
    }

    /// Tako Tab is a fork of Cotabby: one line credits it and links to it.
    @ViewBuilder
    private var creditRow: some View {
        if let cotabbyURL = URL(string: "https://github.com/FuJacob/Cotabby") {
            Link(destination: cotabbyURL) {
                Label("Based on Cotabby by Jacob Fu", systemImage: "heart")
            }
        }
    }

    /// One row per resource (rather than one stacked row) so each link is a separate form row that
    /// search can scroll to and pulse individually. The repository is Tako Tab's own; the wiki is
    /// upstream Cotabby's, which still describes the shared architecture.
    @ViewBuilder
    private var resourceRows: some View {
        if let repoURL = URL(string: "https://github.com/MrVPlusOne/tako-tab") {
            Link(destination: repoURL) {
                Label("GitHub Repository", systemImage: "chevron.left.forwardslash.chevron.right")
            }
            .settingsItem(.githubRepository)
        }
        if let wikiURL = URL(string: "https://github.com/FuJacob/Cotabby/wiki") {
            Link(destination: wikiURL) {
                Label("Wiki & Contributor Guide", systemImage: "book")
            }
            .settingsItem(.wiki)
        }
        Button {
            isShowingAcknowledgements = true
        } label: {
            Label("Acknowledgements", systemImage: "doc.text")
        }
        .buttonStyle(.link)
        .settingsItem(.acknowledgements)
    }

    @ViewBuilder
    private var uninstallText: some View {
        let dataDirectory = BundledRuntimeLocator.userRuntimeDirectoryURL().deletingLastPathComponent().path
        Text("Remove Tako Tab from Applications. To fully clean up model data, delete \(dataDirectory).")
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    /// The app bundle is the canonical source for human-facing version text.
    private var appVersionText: String {
        let shortVersion = Bundle.main.cotabbyShortVersion
        let buildNumber = Bundle.main.cotabbyBuildNumber

        switch (shortVersion, buildNumber) {
        case (let shortVersion?, let buildNumber?) where shortVersion != buildNumber:
            return "Version \(shortVersion) (\(buildNumber))"
        case (let shortVersion?, _):
            return "Version \(shortVersion)"
        case (_, let buildNumber?):
            return "Build \(buildNumber)"
        default:
            return "Unknown version"
        }
    }
}
