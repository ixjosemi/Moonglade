import Foundation

public extension AgentTool {
    /// The product name a person knows the tool by, spoken by VoiceOver
    /// where the row shows only the brand mark.
    var displayName: String {
        switch self {
        case .antigravity: "Antigravity"
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .convoy: "Convoy"
        case .opencode: "OpenCode"
        case .pi: "Pi"
        }
    }
}

/// VoiceOver wording for a session row. The label sits on the row's focus
/// button alone: a label on the row's container would be inherited by every
/// control inside it, Kill included.
public enum SessionAccessibility {
    public static func rowLabel(
        tool: AgentTool,
        title: String,
        status: SessionStatusSummary.StatusEntry.Kind,
        elapsed: String,
        runningSubagents: Int = 0,
        pendingPermissionRequests: Int = 0
    ) -> String {
        var row = "\(tool.displayName), \(title), \(status.accessibilityName), \(elapsed)"
        if runningSubagents > 0 {
            row += ", \(SubagentCountFormatter.string(for: runningSubagents)) running"
        }
        switch pendingPermissionRequests {
        case ..<1: return row
        case 1: return row + ", 1 permission request pending"
        default: return row + ", \(pendingPermissionRequests) permission requests pending"
        }
    }

    /// Several blocks can be on screen with the same buttons, so each one says
    /// what it acts on.
    public static func permissionButtonLabel(
        action: String,
        request: InteractionRequest,
        sessionTitle: String
    ) -> String {
        let asker = request.agentType.map { ", from subagent \($0)" } ?? ""
        return "\(action), \(request.content.toolName), \(request.content.summary)\(asker), \(sessionTitle)"
    }
}

/// A diff line carries its side in words and in a prefix, never in colour
/// alone.
public extension InteractionContent.Section {
    var displayText: String {
        switch kind {
        case .plain, .note: text
        case .removed: prefixingLines(with: "- ")
        case .added: prefixingLines(with: "+ ")
        }
    }

    var spokenText: String {
        switch kind {
        case .plain, .note: text
        case .removed: prefixingLines(with: "Removed: ")
        case .added: prefixingLines(with: "Added: ")
        }
    }

    private func prefixingLines(with prefix: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { prefix + $0 }
            .joined(separator: "\n")
    }
}
