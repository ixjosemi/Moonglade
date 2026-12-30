import ServiceManagement
import SwiftUI

import MoongladeCore

/// A pane's body: its title and summary sit above the grouped form,
/// aligned with the rows' text, so every pane reads the same way from the
/// top and the first section keeps its own header.
private struct SettingsPaneForm<Content: View>: View {
    let pane: SettingsPane
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(pane.title)
                    .font(.title3.weight(.semibold))
                Text(pane.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 30)
            .padding(.top, 18)
            Form {
                content
            }
            .formStyle(.grouped)
        }
    }
}

struct GeneralSettingsPane: View {
    @AppStorage("hideWhenEmpty") private var hideWhenEmpty = false
    @AppStorage("screenSelectionMode") private var screenSelectionMode = ScreenSelectionMode.pointer.rawValue
    @State private var loginItemEnabled = SMAppService.mainApp.status == .enabled
    @Binding var errorMessage: String?
    let updates: UpdateController
    let showSetup: @MainActor () -> Void

    var body: some View {
        SettingsPaneForm(pane: .general) {
            Section {
                Toggle("Launch Moonglade at login", isOn: Binding(
                    get: { loginItemEnabled },
                    set: updateLoginItem
                ))
                Picker("Show the notch on", selection: $screenSelectionMode) {
                    Text("Screen with pointer").tag(ScreenSelectionMode.pointer.rawValue)
                    Text("Screen with focused window").tag(ScreenSelectionMode.focusedWindow.rawValue)
                    Text("All displays").tag(ScreenSelectionMode.allDisplays.rawValue)
                }
                Toggle("Hide when no sessions are active", isOn: $hideWhenEmpty)
            } footer: {
                if let errorMessage {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                }
            }
            UpdatesSection(updates: updates)
            Section {
                Button("Set Up Moonglade…", action: showSetup)
                Button("Quit Moonglade") {
                    NSApp.terminate(nil)
                }
            }
        }
    }

    private func updateLoginItem(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            loginItemEnabled = enabled
            errorMessage = nil
        } catch {
            loginItemEnabled = SMAppService.mainApp.status == .enabled
            errorMessage = "Could not update the login item."
        }
    }
}

/// Automatic checks are off until the user turns them on: with them off,
/// Moonglade makes no connection unless asked to here.
private struct UpdatesSection: View {
    let updates: UpdateController
    @AppStorage(UpdateController.automaticChecksDefaultsKey) private var automaticChecks = false

    var body: some View {
        Section {
            Toggle("Check for updates automatically", isOn: $automaticChecks)
                .disabled(!updates.isSupported)
                .onChange(of: automaticChecks) { _, enabled in
                    guard enabled else { return }
                    Task { await updates.checkIfAutomatic() }
                }
            if updates.isSupported {
                UpdateStatusRow(updates: updates)
            }
        } header: {
            Text("Updates")
        } footer: {
            if let reason = updates.unsupportedReason {
                Text(reason)
            } else {
                Text("A check asks GitHub for the latest release, once a day when automatic. Nothing about your Mac or your sessions is sent.")
            }
        }
    }
}

private struct UpdateStatusRow: View {
    let updates: UpdateController

    var body: some View {
        switch updates.status {
        case .idle:
            LabeledContent("Moonglade \(updates.installedVersion)") { checkButton }
        case .checking:
            LabeledContent("Checking for updates…") { ProgressView().controlSize(.small) }
        case .upToDate:
            LabeledContent("Moonglade \(updates.installedVersion) is up to date") { checkButton }
        case let .available(update):
            LabeledContent {
                Button("Update and Restart") { updates.install() }
                    .buttonStyle(.borderedProminent)
            } label: {
                Text("Moonglade \(update.version.description) is available")
                Link("What's new", destination: update.releaseNotesURL)
            }
        case .installing:
            LabeledContent {
                ProgressView().controlSize(.small)
            } label: {
                Text("Installing Moonglade…")
                Text("It quits and reopens when the new version is in place.")
            }
        case let .failed(message):
            LabeledContent {
                checkButton
            } label: {
                Text(message)
                    .foregroundStyle(.red)
            }
        }
    }

    private var checkButton: some View {
        Button("Check Now") {
            Task { await updates.check() }
        }
    }
}

struct SoundsSettingsPane: View {
    @AppStorage("attentionSoundEnabled") private var attentionSoundEnabled = true
    @AppStorage("turnCompleteSoundEnabled") private var turnCompleteSoundEnabled = true

    var body: some View {
        SettingsPaneForm(pane: .sounds) {
            Section {
                Toggle("Play the alert sound when a session needs you", isOn: $attentionSoundEnabled)
                Toggle("Play a soft sound when a session finishes its turn", isOn: $turnCompleteSoundEnabled)
            }
        }
    }
}

struct AppearanceSettingsPane: View {
    @AppStorage("glassFrostRadiusNotch") private var notchFrostRadius = NotchGlassStyle.defaultFrostRadius
    @AppStorage("glassTintOpacityNotch") private var notchTintOpacity = NotchGlassStyle.defaultTintOpacity
    @AppStorage("glassFrostRadiusPill") private var pillFrostRadius = NotchGlassStyle.defaultFrostRadius
    @AppStorage("glassTintOpacityPill") private var pillTintOpacity = NotchGlassStyle.defaultTintOpacity

    var body: some View {
        SettingsPaneForm(pane: .appearance) {
            Section {
                GlassAppearanceControls(frost: $notchFrostRadius, tint: $notchTintOpacity)
            } header: {
                Text("Notch display")
            } footer: {
                Text("The band beside the camera always stays black; Tint sets how dark the glass below it fades.")
            }
            Section {
                GlassAppearanceControls(frost: $pillFrostRadius, tint: $pillTintOpacity)
            } header: {
                Text("External displays")
            } footer: {
                Text("Frosted diffuses what shows through the glass; Tint darkens its base. Each kind of display keeps its own values.")
            }
        }
    }
}

/// One pair of appearance sliders; each display kind gets its own pair
/// bound to its own stored values, plus a reset that appears only once
/// that pair leaves the hand-tuned defaults.
private struct GlassAppearanceControls: View {
    @Binding var frost: Double
    @Binding var tint: Double

    var body: some View {
        Slider(value: $frost, in: NotchGlassStyle.frostRadiusRange) {
            Text("Frosted")
        } minimumValueLabel: {
            sliderEnd("drop", label: "Clear glass")
        } maximumValueLabel: {
            sliderEnd("snowflake", label: "Frosted glass")
        }
        Slider(value: $tint, in: NotchGlassStyle.tintOpacityRange) {
            Text("Tint")
        } minimumValueLabel: {
            sliderEnd("sun.max", label: "Transparent tint")
        } maximumValueLabel: {
            sliderEnd("moon", label: "Dark tint")
        }
        if frost != NotchGlassStyle.defaultFrostRadius || tint != NotchGlassStyle.defaultTintOpacity {
            Button("Reset to default appearance") {
                frost = NotchGlassStyle.defaultFrostRadius
                tint = NotchGlassStyle.defaultTintOpacity
            }
        }
    }

    private func sliderEnd(_ symbol: String, label: String) -> some View {
        Image(systemName: symbol)
            .foregroundStyle(.secondary)
            .accessibilityLabel(label)
    }
}

struct SessionsSettingsPane: View {
    let store: StateStore?
    let permissionPrompts: PermissionPromptController?

    var body: some View {
        SettingsPaneForm(pane: .sessions) {
            Section {
                Toggle("Answer Claude Code permission prompts from the notch", isOn: Binding(
                    get: { permissionPrompts?.isEnabled ?? false },
                    set: { permissionPrompts?.setEnabled($0) }
                ))
                .disabled(permissionPrompts == nil)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if let errorMessage = permissionPrompts?.errorMessage {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                    }
                    Text("While a request is pending, Moonglade reads the command or file content it is about. The prompt in the terminal always stays available. If the hooks were only just installed, restart the agents that are already running.")
                }
            }
            PaneSearchSection()
            Section {
                Button("Reset custom session names") {
                    store?.clearAllSessionNames()
                }
                .disabled(store == nil)
            } footer: {
                Text("Sessions renamed from the notch menu go back to their live tab titles.")
            }
        }
    }
}

/// Off until the user turns it on, which is when macOS asks for the
/// permission: nothing else in Moonglade needs it.
private struct PaneSearchSection: View {
    @AppStorage(AccessibilityWindows.enabledDefaultsKey) private var isEnabled = false
    @State private var isAllowed = AccessibilityWindows.isAllowed
    private static let settings = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    )!

    var body: some View {
        Section {
            Toggle("Find the exact tab or pane in any app", isOn: $isEnabled)
                .onChange(of: isEnabled) { _, enabled in
                    if enabled, !isAllowed { AccessibilityWindows.requestAccess() }
                }
            if isEnabled, !isAllowed {
                LabeledContent("Waiting for Accessibility access") {
                    Button("Open System Settings") { NSWorkspace.shared.open(Self.settings) }
                }
            }
        } footer: {
            Text("For apps with no way to select a session. When you open one, Moonglade looks for its name in that app's windows and clicks it. This needs Accessibility access, and does not work in every app.")
        }
        // The permission changes in another app, which tells nobody.
        .task(id: isEnabled) {
            isAllowed = AccessibilityWindows.isAllowed
            while isEnabled, !isAllowed, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                isAllowed = AccessibilityWindows.isAllowed
            }
        }
    }
}

/// Everything there is to choose about plan limits, so the menu shows only
/// the figures.
struct UsageSettingsPane: View {
    let store: StateStore?
    /// Nil in a demo, which reads no limits and shows its own.
    let observationScheduler: ObservationScheduler?
    let claudeStatusLine: ClaudeStatusLineController?
    @AppStorage(UsageLimitDisplay.enabledDefaultsKey) private var isEnabled = false
    private var settings = UsageLimitSettings()

    init(
        store: StateStore?,
        observationScheduler: ObservationScheduler?,
        claudeStatusLine: ClaudeStatusLineController?
    ) {
        self.store = store
        self.observationScheduler = observationScheduler
        self.claudeStatusLine = claudeStatusLine
    }

    private var isDemo: Bool { observationScheduler == nil }
    private var isOn: Bool { isEnabled || isDemo }

    var body: some View {
        SettingsPaneForm(pane: .usage) {
            Section {
                Toggle("Show plan limits", isOn: Binding(get: { isOn }, set: setEnabled))
                    .disabled(isDemo)
            }
            Section {
                claudeRow
                Toggle(isOn: settings.$showsCodex) { agent(.codex) }
            } footer: {
                if let errorMessage = claudeStatusLine?.errorMessage {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                } else if claudeConnection == .missing {
                    Text("Claude Code reports its limits only to its status line. Connect adds Moonglade there and keeps yours as it is.")
                }
            }
            .disabled(!isOn)
            Section {
                Picker("Limit", selection: settings.$headline) {
                    Text("5-hour").tag(UsageLimitDisplay.Headline.fiveHours)
                    Text("Weekly").tag(UsageLimitDisplay.Headline.week)
                    Text("Whichever is tighter").tag(UsageLimitDisplay.Headline.tightest)
                }
                Picker("Show as", selection: settings.$showsRemaining) {
                    Text("Used").tag(false)
                    Text("Left").tag(true)
                }
            }
            .disabled(!isOn)
        }
        .onAppear {
            if isOn { claudeStatusLine?.refresh() }
        }
    }

    private var claudeConnection: ClaudeStatusLineController.Connection {
        claudeStatusLine?.connection(reports: store?.usageLimitReports) ?? .reporting
    }

    private var claudeRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                agent(.claude)
                if claudeConnection == .waiting {
                    Text("Waiting for its next answer")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if claudeConnection == .missing {
                Button("Connect") { claudeStatusLine?.connect() }
                    .accessibilityLabel("Connect Claude")
            }
            Toggle("Claude", isOn: settings.$showsClaude)
                .labelsHidden()
        }
    }

    private func agent(_ tool: AgentTool) -> some View {
        Label {
            Text(UsageLimitSummary.name(of: tool))
        } icon: {
            // The marks are drawn for the panel's black.
            AgentIconView(tool: tool, size: 14)
                .frame(width: 20, height: 20)
                .background(Color(hex: 0x1B1C26), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .accessibilityHidden(true)
        }
    }

    /// Off leaves nothing behind: neither the figures nor the change to the
    /// user's status line.
    private func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        observationScheduler?.setReadsUsageLimits(enabled)
        claudeStatusLine?.limitsAreShown(enabled)
    }
}
