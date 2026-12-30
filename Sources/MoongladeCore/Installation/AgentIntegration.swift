import Foundation

/// An agent Moonglade is connected to by writing into that agent's own
/// configuration. Convoy is not one: its runs are read without a hook. The raw
/// value is the name `moonglade install` takes.
public enum AgentIntegration: String, CaseIterable, Sendable {
    case claude
    case codex
    case opencode
    case antigravity
    case pi

    /// What its user types to run it.
    var command: String {
        self == .antigravity ? "agy" : rawValue
    }

    public var tool: AgentTool {
        switch self {
        case .claude: .claude
        case .codex: .codex
        case .opencode: .opencode
        case .pi: .pi
        case .antigravity: .antigravity
        }
    }

    /// The agent as people call it. `AgentTool.displayName` is the product in
    /// a session row, where Claude Code is told apart from Claude for Desktop.
    public var name: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .opencode: "OpenCode"
        case .pi: "Pi"
        case .antigravity: "Antigravity"
        }
    }

    /// Whether the agent itself is on this Mac, as far as files can tell: its
    /// command in a usual place, or anything in its own directories besides
    /// what Moonglade puts there. Nothing is run, and the app's own PATH says
    /// nothing about the user's shell, so an agent kept somewhere unusual is
    /// noticed once it has run.
    public func isInstalled(
        homeDirectoryURL: URL,
        systemDirectories: [String] = ["/opt/homebrew/bin", "/usr/local/bin"]
    ) -> Bool {
        let commandDirectories = systemDirectories
            + [".local/bin", ".opencode/bin"].map { homeDirectoryURL.appendingPathComponent($0).path }
        if commandDirectories.contains(where: { FileManager.default.isExecutableFile(atPath: "\($0)/\(command)") }) {
            return true
        }
        return ownDirectories.contains { directory in
            let path = homeDirectoryURL.appendingPathComponent(directory.path).path
            let contents = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
            return !Set(contents).subtracting(directory.writtenByMoonglade).subtracting([".DS_Store"]).isEmpty
        }
    }

    private var ownDirectories: [(path: String, writtenByMoonglade: Set<String>)] {
        switch self {
        case .claude: [(".claude", ["settings.json", "settings.json.moonglade-backup"])]
        case .codex: [(".codex", ["config.toml"])]
        case .opencode: [(".config/opencode", ["plugins"]), (".local/share/opencode", [])]
        case .pi: [(".pi/agent", ["extensions"])]
        // Not `.gemini/config`, which Antigravity's app and IDE share.
        case .antigravity: [(".gemini/antigravity-cli", ["settings.json", "settings.json.moonglade-backup"])]
        }
    }
}
