import SwiftUI

import MoongladeCore

/// The Settings window: a sidebar of panes, each opening on its own title
/// and one line on what it governs, with the version and the support link
/// resting at the foot of the sidebar.
struct MoongladeSettingsView: View {
    /// Read when the Sessions pane is built, never when the scene is
    /// declared: the store does not exist until launch has finished.
    let store: @MainActor () -> StateStore?
    let permissionPrompts: @MainActor () -> PermissionPromptController?
    let observationScheduler: @MainActor () -> ObservationScheduler?
    let claudeStatusLine: @MainActor () -> ClaudeStatusLineController?
    let updates: UpdateController
    let showSetup: @MainActor () -> Void
    /// Kept between openings, and set by the menu when it leads to a pane.
    @AppStorage(SettingsPane.selectionDefaultsKey) private var selection: SettingsPane = .general
    /// Held here rather than in the General pane, which is rebuilt each
    /// time the sidebar selection changes and would drop the message.
    @State private var loginItemError: String?

    var body: some View {
        // The sidebar toggle is removed and an accessory app has no View
        // menu, so a collapsed sidebar could never come back: pin it open.
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(SettingsPane.allCases, selection: $selection) { pane in
                SettingsSidebarRow(pane: pane)
                    .tag(pane)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                SettingsSidebarFooter(updates: updates)
            }
            .navigationSplitViewColumnWidth(170)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            detail(for: selection)
                .navigationTitle("")
                .toolbarBackground(.hidden, for: .windowToolbar)
        }
        .frame(width: 620, height: 420)
    }

    @ViewBuilder
    private func detail(for pane: SettingsPane) -> some View {
        switch pane {
        case .general: GeneralSettingsPane(errorMessage: $loginItemError, updates: updates, showSetup: showSetup)
        case .sounds: SoundsSettingsPane()
        case .appearance: AppearanceSettingsPane()
        case .sessions: SessionsSettingsPane(store: store(), permissionPrompts: permissionPrompts())
        case .usage: UsageSettingsPane(
            store: store(),
            observationScheduler: observationScheduler(),
            claudeStatusLine: claudeStatusLine()
        )
        }
    }
}

enum SettingsPane: String, CaseIterable, Identifiable {
    case general
    case sounds
    case appearance
    case sessions
    case usage

    static let selectionDefaultsKey = "settingsPane"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .sounds: "Sounds"
        case .appearance: "Appearance"
        case .sessions: "Sessions"
        case .usage: "Usage"
        }
    }

    var summary: String {
        switch self {
        case .general: "How Moonglade starts, which screen it lives on, and how it updates."
        case .sounds: "What you hear when a session needs you or finishes its turn."
        case .appearance: "How the glass looks below the notch and on external displays."
        case .sessions: "The names you give sessions, how they open, and what you can answer from the notch."
        case .usage: "How much of your plans is used, beside the settings button."
        }
    }
}

private struct SettingsSidebarRow: View {
    let pane: SettingsPane

    var body: some View {
        Label {
            Text(pane.title)
        } icon: {
            SettingsPaneIcon(pane: pane)
        }
    }
}

private struct SettingsSidebarFooter: View {
    let updates: UpdateController

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Moonglade \(MoongladeVersion.text)")
                .foregroundStyle(.secondary)
            if let update = updates.availableUpdate {
                Label("\(update.version.description) available", systemImage: "arrow.down.circle.fill")
                    .foregroundStyle(.tint)
                    .help("Install it from General")
            }
            SupportLink()
                .foregroundStyle(.tint)
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
    }
}

/// The one way to support Moonglade. It hands the page to the default
/// browser; the app itself opens no connection for it.
private struct SupportLink: View {
    private static let destination = URL(string: "https://buymeacoffee.com/ixjosemi")!

    var body: some View {
        Link(destination: Self.destination) {
            Label("Buy Me a Coffee", systemImage: "cup.and.saucer.fill")
        }
        .help("Opens buymeacoffee.com in your browser")
        .accessibilityHint("Opens buymeacoffee.com in your browser")
    }
}

private enum MoongladeVersion {
    /// `swift run` executes outside the app bundle, where no Info.plist
    /// version exists — label those builds instead of hiding the row.
    static var text: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "development"
    }
}
