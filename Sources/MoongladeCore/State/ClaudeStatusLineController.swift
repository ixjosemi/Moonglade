import Foundation
import Observation

/// Settings > Usage's side of Claude Code's status line, which is the only
/// place its plan limits come from. Nothing is read until the pane asks, and
/// nothing is written until the user does.
@MainActor
@Observable
public final class ClaudeStatusLineController {
    public enum Connection: Equatable, Sendable {
        /// Nothing says that Claude Code reaches Moonglade.
        case missing
        /// It does, and has not said yet how much is used.
        case waiting
        case reporting
    }

    public private(set) var errorMessage: String?
    private var isConnected = false
    @ObservationIgnored private let installer: Installer

    public init(installer: Installer) {
        self.installer = installer
    }

    /// Someone who hands over the figures from a script of their own is
    /// connected too, which only recent ones can tell.
    public func connection(reports: [UsageLimitReport]?, now: Date = Date()) -> Connection {
        let report = reports?.first { $0.tool == .claude }
        guard isConnected else { return report?.isRecent(at: now) == true ? .reporting : .missing }
        return report?.isCurrent(at: now) == true ? .reporting : .waiting
    }

    /// The file belongs to the user, who can change it at any time.
    public func refresh() {
        perform {}
    }

    public func connect() {
        perform(installer.connectClaudeStatusLine)
    }

    /// Follows the setting. Off leaves no change to the user's status line.
    public func limitsAreShown(_ areShown: Bool) {
        perform(areShown ? {} : installer.disconnectClaudeStatusLine)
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
