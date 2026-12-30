import Foundation

/// Every location the installer writes and the doctor inspects, in one place
/// so the two cannot drift apart.
struct InstallationPaths {
    /// The CLI inside the installed app. Recovery advice names it rather than
    /// a bare `moonglade`: nothing puts one on PATH, and the copy in
    /// ~/.moonglade/bin may be the very thing that is broken.
    static let bundledCommandLinePath = "/Applications/Moonglade.app/Contents/Resources/bin/moonglade"
    /// Puts back Moonglade's own files without connecting an agent the user
    /// left out, which `install` with no names would.
    static let refreshCommand = "\(bundledCommandLinePath) install --connected"

    static func installCommand(for agent: AgentIntegration) -> String {
        "\(bundledCommandLinePath) install \(agent.rawValue)"
    }

    let homeDirectoryURL: URL

    var moongladeDirectory: URL { homeDirectoryURL.appendingPathComponent(".moonglade") }
    var binaryDirectory: URL { moongladeDirectory.appendingPathComponent("bin") }
    var stateDirectory: URL { moongladeDirectory.appendingPathComponent("state") }
    var claudeHookScript: URL { binaryDirectory.appendingPathComponent("claude-hook.sh") }
    var codexNotifyScript: URL { binaryDirectory.appendingPathComponent("codex-notify.sh") }

    var claudeSettings: URL { homeDirectoryURL.appendingPathComponent(".claude/settings.json") }
    var codexConfig: URL { homeDirectoryURL.appendingPathComponent(".codex/config.toml") }
    var openCodePlugin: URL { homeDirectoryURL.appendingPathComponent(".config/opencode/plugins/moonglade.js") }
    var piExtension: URL { homeDirectoryURL.appendingPathComponent(".pi/agent/extensions/moonglade.ts") }

    /// The file an agent is connected through. Its directory is the agent's,
    /// and dotfile setups may symlink it.
    func integrationFile(of agent: AgentIntegration) -> URL {
        switch agent {
        case .claude: claudeSettings
        case .codex: codexConfig
        case .opencode: openCodePlugin
        case .pi: piExtension
        }
    }
}
