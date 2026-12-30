import Foundation
import Darwin

public enum FocusAction: Equatable, Sendable {
    case run(
        executable: String,
        arguments: [String],
        environment: [String: String]
    )
    case appleScript(String)
    case focusTmuxHost(socketPath: String)
    case closeTmuxPane(socketPath: String, pane: String, tty: String)

    /// Source-compatible construction helper for existing tmux and
    /// process-close plans; those actions carry no environment overrides.
    public static func run(executable: String, arguments: [String]) -> FocusAction {
        .run(executable: executable, arguments: arguments, environment: [:])
    }
}

public enum FocusError: Error, Equatable, Sendable {
    case invalidTmuxPane(String)
    case invalidTmuxBinding
    case tmuxPaneTTYChanged
    case invalidHerdrBinding
    case invalidOrcaHandle
    case missingTerminalTarget
    /// macOS never put the named app in front.
    case hostNotRaised(String)
    case sessionUnavailable
    case commandFailed(String, Int32)
}

public enum FocusPlanner {
    public static func actions(for session: AgentSession) throws -> [FocusAction] {
        if let herdrAction = try herdrAction(for: session) {
            var actions = [herdrAction]
            if isOrcaHosted(session) {
                // Herdr chooses the exact pane first; switching to its exact
                // Orca host then raises the pane's containing terminal. Plan
                // both targets up front so missing or malformed Orca identity
                // fails before the Herdr command is allowed to run.
                actions.append(try orcaAction(for: session))
            } else if let activation = outerTerminalActivationAction(for: session.terminal) {
                actions.append(activation)
            }
            return actions
        }

        if isOrcaHosted(session) {
            return [try orcaAction(for: session)]
        }

        guard let pane = session.terminal.tmuxPane else {
            return [try terminalAction(for: session)]
        }
        guard validTmuxPane(pane) else { throw FocusError.invalidTmuxPane(pane) }
        guard let socket = session.terminal.tmuxSocketPath, validSocketPath(socket) else {
            throw FocusError.invalidTmuxBinding
        }
        let selection: [FocusAction] = [
            .run(executable: "tmux", arguments: ["-S", socket, "select-window", "-t", pane]),
            .run(executable: "tmux", arguments: ["-S", socket, "select-pane", "-t", pane]),
        ]
        // tmux 3.2+ exports TERM_PROGRAM=tmux, which names no host. Its
        // attached clients do, so a missing host never discards the selection.
        do {
            return selection + [try terminalAction(for: session)]
        } catch FocusError.missingTerminalTarget {
            return selection + [.focusTmuxHost(socketPath: socket)]
        }
    }

    package static let tmuxClientFormat = "#{client_activity} #{client_pid} #{client_tty}"

    /// The most recently active client is the one the user is looking at:
    /// its tty selects the Terminal tab or iTerm session, and its process
    /// ancestry names the app. Other hosts can only be raised.
    package static func tmuxHostAction(
        clients: String,
        hostProgram: (pid_t) -> String?
    ) -> FocusAction? {
        guard let client = clients.split(separator: "\n").compactMap(TmuxClient.init).max(by: {
            $0.activity < $1.activity
        }), let program = hostProgram(client.processID) else { return nil }
        switch program {
        case "Apple_Terminal":
            return .appleScript(terminalScript(tty: client.tty))
        case "iTerm.app":
            return .appleScript(iTermScript(identifier: nil, tty: client.tty))
        default:
            return outerTerminalActivationAction(for: TerminalContext(termProgram: program))
        }
    }

    private struct TmuxClient {
        let activity: UInt64
        let processID: pid_t
        let tty: String

        init?(_ line: Substring) {
            let fields = line.split(separator: " ", omittingEmptySubsequences: false)
            guard fields.count == 3,
                  let activity = UInt64(fields[0]),
                  let processID = pid_t(fields[1]), processID > 1,
                  fields[2].utf8.count <= 256,
                  fields[2].range(of: #"^/dev/[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil
            else { return nil }
            self.activity = activity
            self.processID = processID
            self.tty = String(fields[2])
        }
    }

    package static func validTmuxPane(_ value: String) -> Bool {
        value.range(of: #"^%[0-9]+$"#, options: .regularExpression) != nil
    }

    private static func herdrAction(for session: AgentSession) throws -> FocusAction? {
        let paneID = session.terminal.herdrPaneID
        let socketPath = session.terminal.herdrSocketPath
        guard paneID != nil || socketPath != nil else { return nil }
        guard let paneID, let socketPath,
              validLocalIdentifier(paneID), validSocketPath(socketPath) else {
            throw FocusError.invalidHerdrBinding
        }
        return .run(
            executable: "herdr",
            arguments: ["agent", "focus", paneID],
            environment: ["HERDR_SOCKET_PATH": socketPath]
        )
    }

    /// Herdr pane IDs and Orca handles are opaque identifiers, not paths or
    /// shell fragments. Keep the validation deliberately structural so future
    /// formats remain usable while rejecting argument injection, control
    /// characters, and unbounded state-file input. The leading dash is checked
    /// by byte: `hasPrefix` compares characters, and a dash followed by a
    /// combining mark is a different character that still reads as an option.
    private static func validLocalIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty,
              value.utf8.count <= 256,
              value.utf8.first != 0x2D,
              value == value.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return value.rangeOfCharacter(from: .controlCharacters) == nil
            && value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
    }

    package static func validSocketPath(_ value: String) -> Bool {
        guard !value.isEmpty,
              value.utf8.count <= 4_096,
              value.hasPrefix("/"),
              value == value.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return value.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private static func orcaAction(for session: AgentSession) throws -> FocusAction {
        guard let handle = session.terminal.orcaTerminalHandle else {
            throw FocusError.missingTerminalTarget
        }
        guard validLocalIdentifier(handle) else {
            throw FocusError.invalidOrcaHandle
        }
        return .run(
            executable: "orca",
            arguments: ["terminal", "switch", "--terminal", handle, "--json"]
        )
    }

    private static func isOrcaHosted(_ session: AgentSession) -> Bool {
        if session.terminal.termProgram?.lowercased() == "orca" {
            return true
        }
        return SystemProcessScanner.hostTerminalProgram(of: session.pid)?.lowercased() == "orca"
    }

    /// Herdr owns exact pane selection. Once it has done that work, only raise
    /// the host application; using the inherited PTY or cwd here would select
    /// an inner Herdr endpoint as though it were an outer terminal session.
    private static func outerTerminalActivationAction(for terminal: TerminalContext) -> FocusAction? {
        if let surfaceID = terminal.cmuxSurfaceID, !surfaceID.isEmpty {
            return .appleScript(applicationActivationScript("cmux"))
        }
        switch terminal.termProgram?.lowercased() {
        case "goatty":
            return .appleScript(bundleActivationScript(TerminalContext.goattyBundleIdentifier))
        case "ghostty":
            return .appleScript(applicationActivationScript("Ghostty"))
        case "iterm.app":
            return .appleScript(applicationActivationScript("iTerm2"))
        case "apple_terminal":
            return .appleScript(applicationActivationScript("Terminal"))
        case "claude_desktop":
            return .appleScript(bundleActivationScript(claudeDesktopBundleIdentifier))
        default:
            return nil
        }
    }

    private static func applicationActivationScript(_ application: String) -> String {
        let escaped = appleScriptString(application)
        return """
        tell application "\(escaped)"
          activate
        end tell
        """
    }

    private static func terminalAction(for session: AgentSession) throws -> FocusAction {
        // cmux ships Ghostty's engine and reports TERM_PROGRAM=ghostty, so it
        // must be resolved before the Ghostty branch — otherwise its sessions
        // address an application that need not be installed at all.
        if let surfaceID = session.terminal.cmuxSurfaceID, !surfaceID.isEmpty {
            return .appleScript(cmuxScript(surfaceID: surfaceID))
        }
        // Goatty draws its panes with Ghostty's engine and its children
        // inherit TERM_PROGRAM=ghostty, but it is another app, and its panes
        // live in herdr-core rather than in it. It has no scripting dictionary
        // or URL scheme and herdr-core has no focus command, so raising the
        // app is the most it can do; the Ghostty script would raise or launch
        // Ghostty and never find the pane.
        if session.terminal.termProgram == TerminalContext.goattyTermProgram {
            return .appleScript(bundleActivationScript(TerminalContext.goattyBundleIdentifier))
        }
        if session.terminal.termProgram?.lowercased() == "ghostty" {
            return .appleScript(ghosttyScript(for: session))
        }
        if let identifier = session.terminal.itermSessionID {
            let normalizedIdentifier = normalizedITermIdentifier(identifier)
            if !normalizedIdentifier.isEmpty {
                return .appleScript(iTermScript(
                    identifier: normalizedIdentifier,
                    tty: session.terminal.tty
                ))
            }
            if let tty = session.terminal.tty {
                return .appleScript(iTermScript(identifier: nil, tty: tty))
            }
            throw FocusError.missingTerminalTarget
        }
        if session.terminal.termProgram == "iTerm.app",
           let tty = session.terminal.tty {
            return .appleScript(iTermScript(identifier: nil, tty: tty))
        }
        if let tty = session.terminal.tty,
           session.terminal.termProgram == "Apple_Terminal" {
            return .appleScript(terminalScript(tty: tty))
        }
        // Claude for Desktop sessions have no TTY / surface identity. The only
        // reliable action is app-level activation of the desktop host. Key off
        // process ancestry (or a scanner-recorded Claude_Desktop term program),
        // never off "missing terminal identity" alone — that would also match
        // stale Ghostty hooks and daemon-hosted tools (#15).
        if isClaudeDesktopHosted(session) {
            return .appleScript(bundleActivationScript(claudeDesktopBundleIdentifier))
        }
        throw FocusError.missingTerminalTarget
    }

    private static func isClaudeDesktopHosted(_ session: AgentSession) -> Bool {
        if session.terminal.termProgram == SystemProcessScanner.claudeDesktopTermProgram {
            return true
        }
        return SystemProcessScanner.hostTerminalProgram(of: session.pid)
            == SystemProcessScanner.claudeDesktopTermProgram
    }

    private static let claudeDesktopBundleIdentifier = "com.anthropic.claudefordesktop"

    /// Bundle-id activation for hosts with no scripting dictionary — Claude
    /// for Desktop and Goatty: a specific session cannot be selected, only
    /// the app can be raised.
    private static func bundleActivationScript(_ bundleIdentifier: String) -> String {
        """
        tell application id "\(appleScriptString(bundleIdentifier))"
          activate
        end tell
        """
    }

    /// cmux exposes the same scripting vocabulary as Ghostty — a `terminal`
    /// class keyed by `id` plus a `focus` command — and its `CMUX_SURFACE_ID`
    /// equals that `id` exactly, so identity is always strong. There is no
    /// working-directory fallback: a stale surface is reported, never guessed at.
    private static func cmuxScript(surfaceID: String) -> String {
        let identifier = appleScriptString(surfaceID)
        return """
        tell application "cmux"
          set matches to every terminal whose id is "\(identifier)"
          if (count of matches) is not 1 then error "Moonglade could not uniquely identify the cmux terminal"
          focus item 1 of matches
          activate
        end tell
        """
    }

    private static func ghosttyScript(for session: AgentSession) -> String {
        let cwd = appleScriptString(session.cwd)
        // The reported session name is what the agent's TUI wrote into its own
        // pane title; the window title hint is a synthesized "<project> —
        // <tool>" that matches no pane at all when enrichment never ran.
        let hint = appleScriptString(
            session.sessionTitle ?? session.terminal.windowTitleHint
                ?? GhosttySessionMatcher.distinctiveProjectName(forDirectory: session.cwd) ?? ""
        )
        let identifier = session.terminal.ghosttyTerminalID.map(appleScriptString)
        if let identifier {
            // A surface ID is strong identity. If it disappeared, choosing a
            // different same-project tab would be worse than reporting that
            // the target is stale.
            return """
            tell application "Ghostty"
              set matches to every terminal whose id is "\(identifier)"
              if (count of matches) is not 1 then error "Moonglade could not uniquely identify the Ghostty terminal"
              focus item 1 of matches
              activate
            end tell
            """
        }
        // Ghostty 1.3 exposes surface ID, title, and working directory but not
        // TTY/PID. Newer versions let the scanner use those fields to obtain
        // an exact ID; focus itself remains compatible with 1.3.
        return """
        tell application "Ghostty"
          set matches to every terminal whose working directory is "\(cwd)"
        \(ghosttyTitleSearchOutsideDirectory(session.sessionTitle))
          if (count of matches) is not 1 then
            set titleMatches to {}
            if "\(hint)" is not "" then
              repeat with aTerminal in matches
                if name of aTerminal contains "\(hint)" then set end of titleMatches to contents of aTerminal
              end repeat
            end if
            if (count of titleMatches) is 1 then set matches to titleMatches
          end if
          if (count of matches) is not 1 then error "Moonglade could not uniquely identify the Ghostty terminal"
          focus item 1 of matches
          activate
        end tell
        """
    }

    /// A pane whose shell left the session's directory reports another cwd.
    /// Only the name the agent gave the session may then pick a tab among
    /// all of them: a project name or synthesized hint is too loose there.
    private static func ghosttyTitleSearchOutsideDirectory(_ sessionTitle: String?) -> String {
        guard let sessionTitle, !sessionTitle.isEmpty else { return "" }
        return """
          if (count of matches) is 0 then set matches to every terminal whose name is "\(appleScriptString(sessionTitle))"
        """
    }

    private static func iTermScript(identifier: String?, tty: String?) -> String {
        let predicate: String
        if let identifier, !identifier.isEmpty {
            predicate = "unique ID of aSession is \"\(appleScriptString(identifier))\""
        } else if let tty {
            predicate = "tty of aSession is \"\(appleScriptString(tty))\""
        } else {
            // terminalAction never plans this form, but keep generation
            // fail-closed if a future caller violates that invariant.
            predicate = "false"
        }
        return """
        tell application "iTerm2"
          set matchCount to 0
          set targetWindow to missing value
          set targetTab to missing value
          set targetSession to missing value
          repeat with aWindow in windows
            repeat with aTab in tabs of aWindow
              repeat with aSession in sessions of aTab
                if \(predicate) then
                  set matchCount to matchCount + 1
                  set targetWindow to aWindow
                  set targetTab to aTab
                  set targetSession to aSession
                end if
              end repeat
            end repeat
          end repeat
          if matchCount is not 1 then error "Moonglade could not uniquely identify the iTerm session"
          select targetSession
          select targetTab
          select targetWindow
          activate
        end tell
        """
    }

    private static func terminalScript(tty: String) -> String {
        let normalizedTTY = tty.hasPrefix("/dev/") ? tty : "/dev/\(tty)"
        let value = appleScriptString(normalizedTTY)
        return """
        tell application "Terminal"
          set matchCount to 0
          set targetWindow to missing value
          set targetTab to missing value
          repeat with aWindow in windows
            repeat with aTab in tabs of aWindow
              if (tty of aTab) is "\(value)" then
                set matchCount to matchCount + 1
                set targetWindow to aWindow
                set targetTab to aTab
              end if
            end repeat
          end repeat
          if matchCount is not 1 then error "Moonglade could not uniquely identify the Terminal tab"
          set selected tab of targetWindow to targetTab
          set frontmost of targetWindow to true
          activate
        end tell
        """
    }

    private static func normalizedITermIdentifier(_ identifier: String) -> String {
        identifier.split(separator: ":", omittingEmptySubsequences: false).last.map(String.init)
            ?? identifier
    }

    package static func appleScriptString(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\", options: .literal)
            .replacingOccurrences(of: "\"", with: "\\\"", options: .literal)
            .replacingOccurrences(of: "\n", with: " ", options: .literal)
            .replacingOccurrences(of: "\r", with: " ", options: .literal)
    }
}

public enum FocusService {
    public static func focus(_ session: AgentSession) throws {
        try FocusActionRunner.run(FocusPlanner.actions(for: session))
    }
}

/// Executes planned terminal actions — subprocess or AppleScript — for both
/// focusing and terminating sessions. Every action runs even after an
/// earlier one fails, so a dead tmux binding never blocks the terminal
/// action behind it; the first failure is still reported.
package enum FocusActionRunner {
    package static func run(_ actions: [FocusAction]) throws {
        var firstError: Error?
        for action in actions {
            do {
                let resolvedExecutableURL: URL
                let arguments: [String]
                let environment: [String: String]
                switch action {
                case let .focusTmuxHost(socketPath):
                    try focusTmuxHost(socketPath: socketPath)
                    continue
                case let .closeTmuxPane(socketPath, pane, tty):
                    try closeTmuxPane(socketPath: socketPath, pane: pane, tty: tty) { arguments in
                        try tmux(arguments)
                    }
                    continue
                case let .run(executable, actionArguments, overrides):
                    resolvedExecutableURL = try executableURL(named: executable)
                    arguments = actionArguments
                    environment = overrides
                case let .appleScript(script):
                    resolvedExecutableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                    arguments = ["-e", script]
                    environment = [:]
                }
                let result = try BoundedProcessRunner.run(
                    executableURL: resolvedExecutableURL,
                    arguments: arguments,
                    environment: environment,
                    timeout: 10
                )
                if result.status != 0, firstError == nil {
                    firstError = FocusError.commandFailed(
                        resolvedExecutableURL.path,
                        result.status
                    )
                }
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }

    private static func tmux(_ arguments: [String]) throws -> BoundedProcessResult {
        try BoundedProcessRunner.run(
            executableURL: executableURL(named: "tmux"), arguments: arguments,
            timeout: 2, maximumOutputBytes: 64 * 1_024
        )
    }

    package static func closeTmuxPane(
        socketPath: String, pane: String, tty: String,
        command: ([String]) throws -> BoundedProcessResult
    ) throws {
        let prefix = ["-S", socketPath]
        let verification = try command(prefix + ["display-message", "-p", "-t", pane, "#{pane_tty}"])
        if verification.status != 0 {
            if try tmuxPaneIsAbsent(pane, socketPath: socketPath, command: command) { return }
            throw FocusError.commandFailed("tmux display-message", verification.status)
        }
        let observedTTY = String(decoding: verification.output, as: UTF8.self)
            .trimmingCharacters(in: .newlines)
        let expectedTTY = tty.hasPrefix("/dev/") ? tty : "/dev/\(tty)"
        guard observedTTY == expectedTTY else { throw FocusError.tmuxPaneTTYChanged }
        let result = try command(prefix + ["kill-pane", "-t", pane])
        if result.status != 0, try !tmuxPaneIsAbsent(pane, socketPath: socketPath, command: command) {
            throw FocusError.commandFailed("tmux kill-pane", result.status)
        }
    }

    /// Killing the agent usually takes its pane with it, so a failed tmux
    /// command after a successful kill is only an error while the pane lives.
    private static func tmuxPaneIsAbsent(
        _ pane: String, socketPath: String,
        command: ([String]) throws -> BoundedProcessResult
    ) throws -> Bool {
        let result = try command(["-S", socketPath, "list-panes", "-a", "-F", "#{pane_id}"])
        if result.status == 0 {
            return !String(decoding: result.output, as: UTF8.self).split(separator: "\n").contains(Substring(pane))
        }
        // The last pane's process can take its entire server down. A missing
        // captured socket is also an already-closed container, not a kill error.
        var metadata = stat()
        return Darwin.lstat(socketPath, &metadata) != 0 && errno == ENOENT
    }

    /// No attached client means nobody is looking at the server: the pane
    /// is selected for the next attach and there is no host to raise.
    private static func focusTmuxHost(socketPath: String) throws {
        let clients = try tmux(["-S", socketPath, "list-clients", "-F", FocusPlanner.tmuxClientFormat])
        guard clients.status == 0 else {
            throw FocusError.commandFailed("tmux list-clients", clients.status)
        }
        guard let host = FocusPlanner.tmuxHostAction(
            clients: String(decoding: clients.output, as: UTF8.self),
            hostProgram: SystemProcessScanner.hostTerminalProgram(of:)
        ) else { return }
        try run([host])
    }

    package static func executableURL(named executable: String) throws -> URL {
        if executable.hasPrefix("/") {
            return URL(fileURLWithPath: executable)
        }
        return try executableURL(named: executable, in: trustedDirectories(for: executable))
    }

    /// The resolved target is what gets validated and what runs, so a link
    /// swapped after the check cannot redirect the launch. Mise's shims are
    /// the exception: each is a symlink to `mise`, which dispatches on the
    /// name it was invoked by and would not know what `herdr` meant.
    package static func executableURL(named executable: String, in directories: [String]) throws -> URL {
        for directory in directories {
            let invocation = URL(fileURLWithPath: directory).appendingPathComponent(executable)
            let candidate = invocation.resolvingSymlinksInPath()
            var metadata = stat()
            guard Darwin.lstat(candidate.path, &metadata) == 0,
                  metadata.st_mode & S_IFMT == S_IFREG,
                  metadata.st_mode & 0o022 == 0,
                  metadata.st_uid == 0 || metadata.st_uid == getuid(),
                  FileManager.default.isExecutableFile(atPath: candidate.path) else {
                continue
            }
            return directory.hasSuffix("/\(miseShimsDirectory)") ? invocation : candidate
        }
        throw CocoaError(.fileNoSuchFile)
    }

    /// Herdr, Orca and herdr-core document an `~/.local/bin` fallback. Keep
    /// user-writable lookup scoped to those integrations so it cannot silently
    /// broaden established command execution. Herdr also supports its
    /// documented mise and Nix shim locations. The home directory is the
    /// account's own, never `$HOME`, and `PATH` is never consulted.
    /// Relative to the account's home directory.
    private static let miseShimsDirectory = ".local/share/mise/shims"

    package static func trustedDirectories(for executable: String) -> [String] {
        let systemDirectories = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
        ]
        guard ["herdr", "orca", "herdr-core"].contains(executable) else { return systemDirectories }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let userLocalDirectory = "\(home)/.local/bin"
        guard executable == "herdr" else {
            return systemDirectories + [userLocalDirectory]
        }
        return systemDirectories + [
            userLocalDirectory,
            "\(home)/\(miseShimsDirectory)",
            "\(home)/.nix-profile/bin",
        ]
    }
}
