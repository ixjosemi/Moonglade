import Foundation
import Darwin

public enum FocusAction: Equatable, Sendable {
    case run(
        executable: String,
        arguments: [String],
        environment: [String: String]
    )
    case appleScript(String)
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
    /// No client is attached to the pane's session, so no window shows it.
    case tmuxHasNoClient
    case invalidHerdrBinding
    case invalidOrcaHandle
    /// The host can select a session, but nothing recorded names this one's
    /// tab or pane.
    case missingSelectionTarget
    /// No running app was found for the session.
    case missingHost
    /// The session's pane was selected in a multiplexer, but no running app
    /// was found showing it.
    case paneWithoutHost
    /// macOS never put the named app in front.
    case hostNotRaised(String)
    /// The app shows nothing that names the session.
    case sessionNotShown
    /// macOS does not let Moonglade look into other apps' windows.
    case accessibilityNotAllowed
    case sessionUnavailable
    case commandFailed(String, Int32)
    case commandTimedOut(String)

    /// Whether a script failed, or macOS did not let it run.
    package static func isFromAppleScript(_ error: any Error) -> Bool {
        switch error as? FocusError {
        case let .commandFailed(executablePath, _), let .commandTimedOut(executablePath):
            URL(fileURLWithPath: executablePath).lastPathComponent == "osascript"
        default:
            false
        }
    }
}

/// What a click on a session achieved.
public enum FocusOutcome {
    /// The session's own tab or pane is in front.
    case selected
    /// Only its app is known to be. `failure` is why the session was not
    /// selected in it; nil when the app, or what runs inside it, offers no way
    /// to, and when what names the session was opened without a sign that it
    /// is now in front.
    case raised(HostApplication, failure: (any Error)?)
}

/// The commands that select a session, in order, and how far they get.
package struct FocusPlan: Equatable {
    package enum Reach: Equatable {
        /// Nothing is selected: the host can only be raised.
        case app
        /// A pane inside a multiplexer. Which of the host's tabs shows it is
        /// not known.
        case pane
        /// The host's own tab, in an app that stays where it was.
        case tab
        /// The host's own tab, by a script that also activates the app.
        case tabInFront
    }

    package let actions: [FocusAction]
    package let reach: Reach
}

/// A pane and the server it lives in, both validated.
package struct TmuxBinding: Equatable {
    package let pane: String
    package let socketPath: String

    /// The session's own pane on this server. The recorded one is inherited: a
    /// daemon that every Codex or OpenCode window shares reports the pane of
    /// whichever started it. The agent is in the pane whose TTY it has, or
    /// whose first process is above it when something in between gave it
    /// another. Nil when it is in none. A server that does not answer keeps the
    /// recorded pane, and the commands sent to it report why.
    package func holding(
        _ session: AgentSession,
        isAgentBelow: (pid_t) -> Bool,
        tmux: ([String]) throws -> BoundedProcessResult
    ) -> TmuxBinding? {
        guard let panes = try? tmux([
            "-S", socketPath, "list-panes", "-a", "-F", "#{pane_pid} #{pane_tty} #{pane_id}",
        ]), panes.status == 0 else { return self }
        let tty = session.terminal.tty.map { $0.hasPrefix("/dev/") ? $0 : "/dev/\($0)" }
        for line in String(decoding: panes.output, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 3, let processID = pid_t(fields[0]), processID > 1,
                  FocusPlanner.validTmuxPane(fields[2]) else { continue }
            if fields[1] == tty || isAgentBelow(processID) {
                return TmuxBinding(pane: fields[2], socketPath: socketPath)
            }
        }
        return nil
    }
}

package enum FocusPlanner {
    /// The apps that offer a way to select one session. Every other host is
    /// only raised. They are told apart by the running app's identifier:
    /// `TERM_PROGRAM` names Ghostty for any app that embeds its engine.
    private enum SelectiveHost: String {
        case cmux = "com.cmuxterm.app"
        case ghostty = "com.mitchellh.ghostty"
        case iTerm2 = "com.googlecode.iterm2"
        case terminal = "com.apple.Terminal"
        case orca = "com.stablyai.orca"

        init?(_ host: HostApplication?) {
            guard let identifier = host?.bundleIdentifier else { return nil }
            self.init(rawValue: identifier)
        }
    }

    /// A session tmux does not stand in front of. Identifiers are validated
    /// before anything runs, so a malformed one throws instead of planning.
    package static func plan(for session: AgentSession, in host: HostApplication?) throws -> FocusPlan {
        let herdr = try herdrAction(for: session)
        if isOrcaHosted(session, in: host) {
            // Herdr chooses the exact pane first; switching to its exact Orca
            // terminal then selects what contains it. Plan both targets up
            // front so missing or malformed Orca identity fails before the
            // Herdr command is allowed to run.
            let orca = try orcaAction(for: session)
            return FocusPlan(actions: [herdr, orca].compactMap { $0 }, reach: .tab)
        }
        // Herdr owns exact pane selection. Using the inherited PTY or cwd in
        // the host would select an inner Herdr endpoint as though it were an
        // outer terminal session.
        if let herdr { return FocusPlan(actions: [herdr], reach: .pane) }
        guard let script = try selectionScript(for: session, in: host) else {
            return FocusPlan(actions: [], reach: .app)
        }
        return FocusPlan(actions: [.appleScript(script)], reach: .tabInFront)
    }

    /// The pane to select when tmux stands between the session and its host.
    /// Herdr and Orca address the session themselves and come first.
    package static func tmuxBinding(for session: AgentSession, in host: HostApplication?) throws -> TmuxBinding? {
        guard let pane = session.terminal.tmuxPane,
              try herdrAction(for: session) == nil,
              !isOrcaHosted(session, in: host) else { return nil }
        guard validTmuxPane(pane) else { throw FocusError.invalidTmuxPane(pane) }
        guard let socket = session.terminal.tmuxSocketPath, validSocketPath(socket) else {
            throw FocusError.invalidTmuxBinding
        }
        return TmuxBinding(pane: pane, socketPath: socket)
    }

    /// What the session goes by in its host's windows. Herdr stands in front of
    /// a session it holds: neither its terminal nor its title is the one the
    /// host shows. Nil when there is nothing to look for.
    package static func names(of session: AgentSession, isUnbound: Bool) -> PaneNames? {
        guard session.terminal.herdrPaneID == nil, session.terminal.herdrSocketPath == nil else { return nil }
        // herdr-core tells the title of one exact pane, which is what its host
        // shows, but a shared service inherited the pane from another window.
        // Any other hint may be a guess.
        let herdrCore = isUnbound ? nil : HerdrCoreTerminalBinding(session.terminal)
        let title = herdrCore.flatMap { _ in session.terminal.windowTitleHint } ?? session.sessionTitle
        let owner = isUnbound ? nil : session.processIdentity.map {
            TerminalOwner(processID: session.pid, identity: $0, tty: nil)
        }
        guard owner != nil || title != nil else { return nil }
        return PaneNames(owner: owner, title: title, label: label(of: session), herdrCore: herdrCore)
    }

    /// The host shows the title of tmux's client, not of the session in it.
    package static func names(of client: TmuxClient, showing session: AgentSession) -> PaneNames {
        PaneNames(
            owner: TerminalOwner(processID: client.processID, identity: nil, tty: client.tty),
            title: nil, label: label(of: session)
        )
    }

    private static func label(of session: AgentSession) -> String {
        session.sessionTitle ?? session.terminal.windowTitleHint
            ?? URL(fileURLWithPath: session.cwd).lastPathComponent
    }

    /// After a restart iTerm2 gets its sessions back from iTermServer, which
    /// keeps their processes and is in no app. Its session ID, inherited by
    /// tmux, is then the only sign of it; the client's TTY settles which tab.
    package static func restoredHost(of session: AgentSession, in locator: HostLocator) -> HostApplication? {
        guard session.terminal.itermSessionID != nil else { return nil }
        return locator.runningApplication(SelectiveHost.iTerm2.rawValue)
    }

    /// The client's TTY is the one the host knows, so it selects the Terminal
    /// tab, iTerm2 session, or Ghostty terminal, whose `tty` arrived in 1.4.
    /// Other hosts can only be raised, except cmux: it knows no TTY, but the
    /// session may have inherited one of its surfaces. That is the tab the
    /// server was started in, so it is asked for and never taken as proof.
    package static func plan(
        for tmux: TmuxBinding,
        client: TmuxClient?,
        cmuxSurfaceID: String?,
        in host: HostApplication?
    ) -> FocusPlan {
        let selection: [FocusAction] = [
            .run(executable: "tmux", arguments: ["-S", tmux.socketPath, "select-window", "-t", tmux.pane]),
            .run(executable: "tmux", arguments: ["-S", tmux.socketPath, "select-pane", "-t", tmux.pane]),
        ]
        switch (SelectiveHost(host), client) {
        case let (.terminal, client?):
            return FocusPlan(actions: selection + [.appleScript(terminalScript(tty: client.tty))], reach: .tabInFront)
        case let (.iTerm2, client?):
            return FocusPlan(
                actions: selection + [.appleScript(iTermScript(property: "tty", value: client.tty))],
                reach: .tabInFront
            )
        case let (.ghostty, client?):
            return FocusPlan(
                actions: selection + [.appleScript(ghosttyScript(property: "tty", value: client.tty))],
                reach: .tabInFront
            )
        case (.cmux, _?):
            guard let cmuxSurfaceID, !cmuxSurfaceID.isEmpty else { fallthrough }
            return FocusPlan(actions: selection + [.appleScript(cmuxScript(surfaceID: cmuxSurfaceID))], reach: .pane)
        default:
            return FocusPlan(actions: selection, reach: .pane)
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
            throw FocusError.missingSelectionTarget
        }
        guard validLocalIdentifier(handle) else {
            throw FocusError.invalidOrcaHandle
        }
        return .run(
            executable: "orca",
            arguments: ["terminal", "switch", "--terminal", handle, "--json"]
        )
    }

    /// The handle addresses Orca whether or not its app was found, so with no
    /// host the environment's word is enough.
    private static func isOrcaHosted(_ session: AgentSession, in host: HostApplication?) -> Bool {
        guard host != nil else { return session.terminal.termProgram?.lowercased() == "orca" }
        return SelectiveHost(host) == .orca
    }

    /// The script that selects the session in its host, or nil when the host
    /// offers no way to.
    private static func selectionScript(for session: AgentSession, in host: HostApplication?) throws -> String? {
        let terminal = session.terminal
        switch SelectiveHost(host) {
        case .cmux:
            guard let surfaceID = terminal.cmuxSurfaceID, !surfaceID.isEmpty else {
                throw FocusError.missingSelectionTarget
            }
            return cmuxScript(surfaceID: surfaceID)
        case .ghostty:
            return ghosttyScript(for: session)
        case .iTerm2:
            if let identifier = terminal.itermSessionID.map(normalizedITermIdentifier), !identifier.isEmpty {
                return iTermScript(property: "unique ID", value: identifier)
            }
            guard let tty = terminal.tty else { throw FocusError.missingSelectionTarget }
            return iTermScript(property: "tty", value: tty)
        case .terminal:
            guard let tty = terminal.tty else { throw FocusError.missingSelectionTarget }
            return terminalScript(tty: tty)
        case .orca, nil:
            return nil
        }
    }

    /// `tell` launches an app that is not running, and a name can be another
    /// app's too, so every script goes by identifier and gives up first when
    /// its app has quit. AppleScript answers `running` without either
    /// launching the app or sending it anything.
    private static func script(asking host: SelectiveHost, _ statements: String) -> String {
        let app = "application id \"\(host.rawValue)\""
        return """
        if \(app) is not running then error "Moonglade does not launch an app that has quit"
        tell \(app)
        \(statements)
        end tell
        """
    }

    /// cmux exposes the same scripting vocabulary as Ghostty — a `terminal`
    /// class keyed by `id` plus a `focus` command — and its `CMUX_SURFACE_ID`
    /// equals that `id` exactly, so identity is always strong. There is no
    /// working-directory fallback: a stale surface is reported, never guessed at.
    private static func cmuxScript(surfaceID: String) -> String {
        let identifier = appleScriptString(surfaceID)
        return script(asking: .cmux, """
          set matches to every terminal whose id is "\(identifier)"
          if (count of matches) is not 1 then error "Moonglade could not uniquely identify the cmux terminal"
          focus item 1 of matches
          activate
        """)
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
        if let identifier = session.terminal.ghosttyTerminalID {
            // A surface ID is strong identity. If it disappeared, choosing a
            // different same-project tab would be worse than reporting that
            // the target is stale.
            return ghosttyScript(property: "id", value: identifier)
        }
        // Ghostty 1.3 exposes surface ID, title, and working directory but not
        // TTY/PID. Newer versions let the scanner use those fields to obtain
        // an exact ID; focus itself remains compatible with 1.3.
        return script(asking: .ghostty, """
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
        """)
    }

    private static func ghosttyScript(property: String, value: String) -> String {
        script(asking: .ghostty, """
          set matches to every terminal whose \(property) is "\(appleScriptString(value))"
          if (count of matches) is not 1 then error "Moonglade could not uniquely identify the Ghostty terminal"
          focus item 1 of matches
          activate
        """)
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

    private static func iTermScript(property: String, value: String) -> String {
        script(asking: .iTerm2, """
          set matchCount to 0
          set targetWindow to missing value
          set targetTab to missing value
          set targetSession to missing value
          repeat with aWindow in windows
            repeat with aTab in tabs of aWindow
              repeat with aSession in sessions of aTab
                if \(property) of aSession is "\(appleScriptString(value))" then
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
        """)
    }

    private static func terminalScript(tty: String) -> String {
        let normalizedTTY = tty.hasPrefix("/dev/") ? tty : "/dev/\(tty)"
        let value = appleScriptString(normalizedTTY)
        return script(asking: .terminal, """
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
        """)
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

/// The attached terminal of a tmux client.
package struct TmuxClient: Equatable {
    private static let format = "#{client_activity} #{client_pid} #{client_tty}"

    private let activity: UInt64
    package let processID: pid_t
    package let tty: String

    /// Of the clients attached to the pane's own session — the server may
    /// hold others, shown elsewhere — the most recently active one is the one
    /// the user is looking at. Nil when there is none or tmux does not answer.
    package static func latest(
        showing tmuxPane: TmuxBinding,
        tmux: ([String]) throws -> BoundedProcessResult
    ) -> TmuxClient? {
        guard let clients = try? tmux([
            "-S", tmuxPane.socketPath, "list-clients", "-t", tmuxPane.pane, "-F", format,
        ]),
              clients.status == 0 else { return nil }
        return String(decoding: clients.output, as: UTF8.self)
            .split(separator: "\n")
            .compactMap(TmuxClient.init)
            .max { $0.activity < $1.activity }
    }

    private init?(_ line: Substring) {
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

public enum FocusService {
    /// Selects the session in its app when the app offers a way to, and
    /// brings the app forward whether or not that worked. Given `windows`, it
    /// then looks for the session in the app that offered none. Throws when
    /// the user is left with nothing in front.
    public static func focus(
        _ session: AgentSession,
        in applications: any HostApplications,
        searching windows: ((HostApplication) -> any HostWindows)? = nil
    ) throws -> FocusOutcome {
        try focus(session, locator: HostLocator(applications: applications), search: windows.map { windows in
            { host, names in
                let names = names.current()
                let terminal = names.owner?.terminal.flatMap(TerminalWriter.init)
                // An agent that a desktop app runs has no terminal, and most
                // have no known title: there is nothing to look for.
                guard terminal != nil || names.title != nil else { return false }
                return try search(for: names, in: windows(host), write: terminal.map { terminal in { terminal.write($0, leaving: $1) } })
            }
        })
    }

    private static func search(
        for names: PaneNames, in windows: some HostWindows, write: ((String, Int) -> Bool)?
    ) throws -> Bool {
        try PaneSearch(windows).open(names, write: write) == .confirmed
    }

    package static func focus(
        _ session: AgentSession,
        locator: HostLocator,
        patience: TimeInterval = 1,
        isSharedService: (pid_t) -> Bool = SystemProcessScanner.isSharedService,
        run: ([FocusAction]) throws -> Void = { try FocusActionRunner.run($0) },
        tmux: ([String]) throws -> BoundedProcessResult = FocusActionRunner.tmux,
        search: ((HostApplication, PaneNames) throws -> Bool)? = nil
    ) throws -> FocusOutcome {
        // A session its integration reported from a shared service stays on
        // that process until the reaper binds it to its window. Until then the
        // tab and pane on record are those of the window that started it.
        let isUnbound = isSharedService(session.pid)
        let session = isUnbound
            ? session.replacingTerminal(session.terminal.withoutInheritedTab())
            : session
        var host = locator.host(of: session)
        var reach = FocusPlan.Reach.app
        var failure: (any Error)?
        var names: PaneNames?
        do {
            // A tmux server is a daemon with no app above it, so an app found
            // there means `TMUX_PANE` was only inherited: an editor opened
            // from a pane hands it to every agent it starts.
            if locator.host(above: session.pid) == nil,
               let inherited = try FocusPlanner.tmuxBinding(for: session, in: host) {
                let own = isUnbound ? nil : inherited.holding(
                    session, isAgentBelow: { locator.isProcess(session.pid, orBelow: $0) }, tmux: tmux
                )
                let binding = own ?? inherited
                // The server owns the session but has no window: the app is
                // the one its client runs in.
                let client = TmuxClient.latest(showing: binding, tmux: tmux)
                host = client.flatMap { locator.host(above: $0.processID) }
                    ?? host
                    ?? (client == nil ? nil : FocusPlanner.restoredHost(of: session, in: locator))
                guard own != nil else { throw FocusError.missingSelectionTarget }
                let plan = FocusPlanner.plan(
                    for: binding, client: client, cmuxSurfaceID: session.terminal.cmuxSurfaceID, in: host
                )
                do {
                    try run(plan.actions)
                } catch {
                    // Only the host's script failed, so tmux shows the pane.
                    if let client, FocusError.isFromAppleScript(error) {
                        names = FocusPlanner.names(of: client, showing: session)
                    }
                    throw error
                }
                guard let client else { throw FocusError.tmuxHasNoClient }
                reach = plan.reach
                names = FocusPlanner.names(of: client, showing: session)
            } else {
                names = FocusPlanner.names(of: session, isUnbound: isUnbound)
                let plan = try FocusPlanner.plan(for: session, in: host)
                try run(plan.actions)
                // An Orca handle is inherited too, and nothing better names
                // the terminal: it is switched to, never taken as proof.
                reach = isUnbound && plan.reach == .tab ? .pane : plan.reach
            }
        } catch {
            failure = error
        }
        if reach == .tabInFront { return .selected }
        guard let host else {
            throw failure ?? (reach == .app ? FocusError.missingHost : FocusError.paneWithoutHost)
        }
        try locator.applications.raise(host, patience: patience)
        if reach == .tab { return .selected }
        if let search, let names {
            do {
                return try search(host, names) ? .selected : .raised(host, failure: nil)
            } catch {
                // A pane already selected inside the app is no failure, but
                // only the user can give back a permission.
                let isRefused = error as? FocusError == .accessibilityNotAllowed
                if reach == .app || isRefused { failure = failure ?? error }
            }
        }
        return .raised(host, failure: failure)
    }
}

/// Executes planned terminal actions — subprocess or AppleScript — for both
/// focusing and terminating sessions. Every action runs even after an
/// earlier one fails, so a dead tmux binding never blocks the terminal
/// action behind it; the first failure is still reported.
package enum FocusActionRunner {
    package static func run(_ actions: [FocusAction], timeout: TimeInterval = 10) throws {
        var firstError: Error?
        for action in actions {
            do {
                let resolvedExecutableURL: URL
                let arguments: [String]
                let environment: [String: String]
                switch action {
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
                let result: BoundedProcessResult
                do {
                    result = try BoundedProcessRunner.run(
                        executableURL: resolvedExecutableURL,
                        arguments: arguments,
                        environment: environment,
                        timeout: timeout
                    )
                } catch let error as POSIXError where error.code == .ETIMEDOUT {
                    // A script also waits here while macOS asks for the
                    // Automation permission, so name the step that stalled.
                    throw FocusError.commandTimedOut(resolvedExecutableURL.path)
                }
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

    package static func tmux(_ arguments: [String]) throws -> BoundedProcessResult {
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
