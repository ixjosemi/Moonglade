import SwiftUI

import MoongladeCore

/// The setup window: what the notch shows, whether the agents are wired, and
/// whether a click can reach the terminals on this Mac. One page to read and
/// close, laid out like a Settings pane; `SetupController` decides everything
/// it says.
struct SetupView: View {
    let setup: SetupController
    let onJumpTested: () -> Void
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(SetupText.title)
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(SetupText.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 30)
            .padding(.top, 18)
            Form {
                SetupAgentsSection(setup: setup)
                SetupTerminalsSection(setup: setup, onJumpTested: onJumpTested)
            }
            .formStyle(.grouped)
            // One surface from the title to the button, as the form would
            // otherwise lay its own shade between them.
            .scrollContentBackground(.hidden)
            HStack {
                Text("You can open this again from Settings › General.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done", action: onDone)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 30)
            .padding(.vertical, 16)
        }
        .frame(width: 520, height: 640)
    }
}

private struct SetupAgentsSection: View {
    let setup: SetupController

    var body: some View {
        Section {
            if let integrations = setup.integrations {
                ForEach(integrations) { SetupIntegrationRow(integration: $0) }
            } else {
                LabeledContent("Checking…") { ProgressView().controlSize(.small) }
            }
            if setup.isSettingUp {
                LabeledContent("Setting up…") { ProgressView().controlSize(.small) }
            } else if setup.canSetUp {
                LabeledContent(SetupText.setUpExplanation) {
                    Button("Set Up") {
                        Task {
                            await setup.setUpIntegrations()
                            announce(setup.setUpProblem ?? "Setting up finished.")
                        }
                    }
                    .accessibilityLabel("Set up the agents")
                }
            }
        } header: {
            Text("Agents")
        } footer: {
            if let problem = setup.setUpProblem {
                SetupFootnote(text: problem)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            } else if setup.integrations != nil, !setup.needsSetUp {
                SetupFootnote(text: SetupText.restartReminder)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// A section's closing line. A footer aligns text that wraps to the trailing
/// edge unless told otherwise.
private struct SetupFootnote: View {
    let text: String

    var body: some View {
        Text(text)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            // In line with the rows' text.
            .padding(.horizontal, 10)
    }
}

private struct SetupIntegrationRow: View {
    let integration: SetupIntegration

    var body: some View {
        LabeledContent {
            Label(integration.status, systemImage: symbol)
                .foregroundStyle(.secondary)
        } label: {
            Text(integration.title)
            if case let .needsUser(advice) = integration.state {
                Text(advice)
                    .textSelection(.enabled)
            }
        }
        // VoiceOver reads the name and its state as one item.
        .accessibilityElement(children: .combine)
    }

    private var symbol: String {
        switch integration.state {
        case .ready: "checkmark.circle"
        case .notSetUp: "circle.dashed"
        case .needsUser: "exclamationmark.circle"
        }
    }
}

private struct SetupTerminalsSection: View {
    let setup: SetupController
    let onJumpTested: () -> Void

    var body: some View {
        Section {
            ForEach(setup.terminals) { SetupTerminalRow(terminal: $0, perform: perform) }
        } header: {
            Text("Terminals on this Mac")
        } footer: {
            if let note = setup.detectionOnlyNote {
                SetupFootnote(text: note)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func perform(_ action: SetupTerminal.Action, in app: TerminalApp) {
        switch action {
        case .allowAccess:
            Task {
                await setup.requestAccess(to: app)
                announceStatus(of: app)
            }
        case .openAutomationSettings:
            NSWorkspace.shared.open(Self.automationSettings)
        case .testJump:
            Task {
                await setup.testJump(to: app)
                onJumpTested()
                announceStatus(of: app)
            }
        }
    }

    private func announceStatus(of app: TerminalApp) {
        guard let terminal = setup.terminal(app) else { return }
        announce("\(app.name): \(terminal.status)")
    }

    private static let automationSettings =
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!
}

private struct SetupTerminalRow: View {
    let terminal: SetupTerminal
    let perform: (SetupTerminal.Action, TerminalApp) -> Void

    var body: some View {
        LabeledContent {
            if terminal.activity != nil {
                ProgressView().controlSize(.small)
            } else if let action = terminal.action {
                Button(action.title) { perform(action, terminal.app) }
                    .accessibilityLabel(action.accessibilityLabel(for: terminal.app))
            }
        } label: {
            Text(terminal.app.name)
            Text(terminal.status)
        }
    }
}

/// The result of a button lands in a line of text elsewhere in its row, and
/// after a jump in a window that no longer has the keyboard: VoiceOver would
/// not read it by itself.
@MainActor
private func announce(_ message: String) {
    AccessibilityNotification.Announcement(message).post()
}
