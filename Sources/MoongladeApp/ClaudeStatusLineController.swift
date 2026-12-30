import Foundation
import Observation

import MoongladeCore

/// Settings > Usage's side of Claude Code's status line, which is the only
/// place its plan limits come from. Nothing is written until the user asks.
@MainActor
@Observable
final class ClaudeStatusLineController {
    private(set) var isConnected = false
    private(set) var errorMessage: String?
    @ObservationIgnored private let installer: Installer

    init(installer: Installer) {
        self.installer = installer
        refresh()
    }

    /// The file belongs to the user, who can change it at any time.
    func refresh() {
        isConnected = (try? installer.isClaudeStatusLineConnected()) ?? false
    }

    func connect() {
        perform(installer.connectClaudeStatusLine)
    }

    func disconnect() {
        guard isConnected else { return }
        perform(installer.disconnectClaudeStatusLine)
    }

    private func perform(_ change: () throws -> Void) {
        errorMessage = nil
        do {
            try change()
        } catch {
            errorMessage = "Could not change Claude Code's status line: \(error)"
        }
        refresh()
    }
}
