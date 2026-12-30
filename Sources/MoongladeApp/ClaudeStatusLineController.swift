import Foundation
import Observation

import MoongladeCore

/// Settings > Usage's side of Claude Code's status line, which is the only
/// place its plan limits come from. Nothing is read until the pane asks, and
/// nothing is written until the user does.
@MainActor
@Observable
final class ClaudeStatusLineController {
    private(set) var isConnected = false
    private(set) var errorMessage: String?
    @ObservationIgnored private let installer: Installer

    init(installer: Installer) {
        self.installer = installer
    }

    /// The file belongs to the user, who can change it at any time.
    func refresh() {
        perform {}
    }

    func connect() {
        perform(installer.connectClaudeStatusLine)
    }

    func disconnect() {
        perform(installer.disconnectClaudeStatusLine)
    }

    private func perform(_ change: () throws -> Void) {
        errorMessage = nil
        do {
            try change()
            isConnected = try installer.isClaudeStatusLineConnected()
        } catch {
            isConnected = (try? installer.isClaudeStatusLineConnected()) ?? false
            errorMessage = switch error {
            case let InstallationError.invalidClaudeSettings(path, reason): "Moonglade cannot change \(path): \(reason)."
            default: "Moonglade could not change Claude Code's status line: \(error)"
            }
        }
    }
}
