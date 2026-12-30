import Foundation

public enum CLIError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidArguments([String])

    public var description: String {
        switch self {
        case let .invalidArguments(arguments):
            let given = arguments.isEmpty ? "no command given" : "unrecognized arguments: \(arguments.joined(separator: " "))"
            return "\(given)\n\n\(CLICommand.usage)"
        }
    }
}

public enum InstallSelection: Equatable, Sendable {
    case agents([AgentIntegration])
    /// The agents already connected and no others, which is what an update
    /// refreshes: which ones to connect is the user's choice.
    case connected
}

public enum CLICommand: Equatable, Sendable {
    case help
    case debug
    case install(InstallSelection)
    case uninstall
    case doctor
    case claudeHook(event: String, processID: Int32)
    case claudePermission(processID: Int32)
    case codexNotify(processID: Int32)
    case antigravityHook(event: String, processID: Int32)
    case antigravityStatusLine(processID: Int32)
    case claudeLimits

    /// The `hook` commands are left out: agents run them through the
    /// installed hook scripts, never a person.
    public static let usage = """
        usage: moonglade <command>

        commands:
          install         connect every agent, or only those named: claude, codex, opencode,
                          antigravity, pi; with --connected, refresh those already connected
          uninstall       remove them and ~/.moonglade (quit the app and agents first)
          doctor          check the installation; exits non-zero when something is broken
          debug           print the sessions Moonglade currently tracks
          claude-limits   keep the plan limits in the status line JSON on stdin; prints nothing
          help            show this message
        """

    public static func parse(arguments: [String]) throws -> CLICommand {
        if [["help"], ["--help"], ["-h"]].contains(arguments) {
            return .help
        }
        if arguments == ["debug"] {
            return .debug
        }
        if arguments == ["install"] {
            return .install(.agents(AgentIntegration.allCases))
        }
        if arguments == ["install", "--connected"] {
            return .install(.connected)
        }
        if arguments.first == "install" {
            let agents = arguments.dropFirst().compactMap(AgentIntegration.init)
            guard agents.count == arguments.count - 1 else { throw CLIError.invalidArguments(arguments) }
            return .install(.agents(agents))
        }
        if arguments == ["uninstall"] {
            return .uninstall
        }
        if arguments == ["doctor"] {
            return .doctor
        }
        if arguments == ["claude-limits"] {
            return .claudeLimits
        }
        if arguments.count == 5,
           arguments[0] == "hook",
           arguments[1] == "claude",
           arguments[3] == "--pid",
           let processID = Int32(arguments[4]) {
            return .claudeHook(event: arguments[2], processID: processID)
        }
        if arguments.count == 4,
           arguments[0] == "hook",
           arguments[1] == "claude-permission",
           arguments[2] == "--pid",
           let processID = Int32(arguments[3]) {
            return .claudePermission(processID: processID)
        }
        if arguments.count == 4,
           arguments[0] == "hook",
           arguments[1] == "codex-notify",
           arguments[2] == "--pid",
           let processID = Int32(arguments[3]) {
            return .codexNotify(processID: processID)
        }
        if arguments.count == 5,
           arguments[0] == "hook",
           arguments[1] == "antigravity",
           arguments[3] == "--pid",
           let processID = Int32(arguments[4]) {
            return .antigravityHook(event: arguments[2], processID: processID)
        }
        if arguments.count == 4,
           arguments[0] == "hook",
           arguments[1] == "antigravity-statusline",
           arguments[2] == "--pid",
           let processID = Int32(arguments[3]) {
            return .antigravityStatusLine(processID: processID)
        }
        throw CLIError.invalidArguments(arguments)
    }
}
