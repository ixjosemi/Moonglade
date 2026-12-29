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
        elapsed: String
    ) -> String {
        "\(tool.displayName), \(title), \(status.accessibilityName), \(elapsed)"
    }
}
