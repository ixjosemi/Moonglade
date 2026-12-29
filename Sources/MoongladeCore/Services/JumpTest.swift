import Foundation

/// Tries a jump before there is a session to jump to. It asks the terminal
/// which tab is in front, describes that tab the way a session in it would,
/// and hands it to `FocusService`, so what runs is what a click on a row
/// runs. It proves that macOS lets Moonglade control the terminal and that
/// Moonglade can find and raise one of its tabs; it cannot prove that an
/// agent will report the right tab, because no agent takes part.
public enum JumpTest {
    public enum Outcome: Equatable, Sendable {
        case reached
        /// The terminal is running without a window to jump to.
        case noWindow
        /// The jump ran, but the terminal is not the frontmost app.
        case notInFront
        case failed
    }

    private static let noWindowAnswer = "no window"
    /// Tells an identifier from an empty one, which cmux returns while its
    /// AppleScript support is off.
    private static let identifierPrefix = "id "

    /// Blocks until the terminal has answered; keep it off the main thread.
    public static func run(in app: TerminalApp) -> Outcome {
        run(in: app, query: queryFrontTab, focus: FocusService.focus)
    }

    package static func run(
        in app: TerminalApp,
        query: (_ script: String) throws -> BoundedProcessResult,
        focus: (AgentSession) throws -> Void
    ) -> Outcome {
        do {
            var identifier = ""
            if let script = frontTabScript(for: app) {
                let result = try query(script)
                let answer = String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .newlines)
                if result.status == 0, answer == noWindowAnswer { return .noWindow }
                guard result.status == 0, answer.hasPrefix(identifierPrefix) else { return .failed }
                identifier = String(answer.dropFirst(identifierPrefix.count))
                guard !identifier.isEmpty else { return .failed }
            }
            guard let terminal = context(for: app, frontTab: identifier) else { return .failed }
            try focus(session(in: terminal))
            return .reached
        } catch {
            return .failed
        }
    }

    /// Nil where a jump only raises the app: there is no tab to ask about.
    private static func frontTabScript(for app: TerminalApp) -> String? {
        let frontTab: String
        switch app {
        case .ghostty, .cmux: frontTab = "id of focused terminal of selected tab of front window"
        case .iTerm: frontTab = "unique ID of current session of current window"
        case .terminal: frontTab = "tty of selected tab of front window"
        default: return nil
        }
        return """
        tell application "\(app.name)"
          if (count of windows) is 0 then return "\(noWindowAnswer)"
          return "\(identifierPrefix)" & (\(frontTab))
        end tell
        """
    }

    private static func context(for app: TerminalApp, frontTab identifier: String) -> TerminalContext? {
        switch app {
        case .ghostty: TerminalContext(termProgram: "ghostty", ghosttyTerminalID: identifier)
        case .cmux: TerminalContext(termProgram: "ghostty", cmuxSurfaceID: identifier)
        case .iTerm: TerminalContext(termProgram: "iTerm.app", itermSessionID: identifier)
        case .terminal: TerminalContext(termProgram: "Apple_Terminal", tty: identifier)
        case .goatty: TerminalContext(termProgram: TerminalContext.goattyTermProgram)
        default: nil
        }
    }

    /// Lives only for the length of the test; it is never saved, so it never
    /// becomes a row.
    private static func session(in terminal: TerminalContext) -> AgentSession {
        let now = Date()
        return AgentSession(
            tool: .claude, sessionID: "jump-test", pid: ProcessInfo.processInfo.processIdentifier,
            status: .idle, cwd: "/", startedAt: now, updatedAt: now, terminal: terminal
        )
    }

    private static func queryFrontTab(_ script: String) throws -> BoundedProcessResult {
        try BoundedProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/osascript"),
            arguments: ["-e", script],
            timeout: 5,
            maximumOutputBytes: 4_096
        )
    }
}
