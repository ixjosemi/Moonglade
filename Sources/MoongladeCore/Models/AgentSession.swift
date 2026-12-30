import Foundation

public enum AgentSessionError: Error, Equatable, Sendable {
    case unsupportedSchemaVersion(Int)
}

public enum AgentTool: String, Codable, CaseIterable, Sendable {
    case antigravity
    case claude
    case codex
    case convoy
    case opencode
    case pi

    /// The command a person types to start the tool, which is what a
    /// terminal's default title and the process table show. Only
    /// Antigravity's differs from the raw value: its CLI is `agy`.
    public var commandName: String {
        self == .antigravity ? "agy" : rawValue
    }
}

public enum SessionStatus: String, Codable, Sendable {
    case working
    case needsAttention = "needs_attention"
    case idle
    case ended
}

public enum AttentionReason: String, Codable, Sendable {
    case permission
    case turnComplete = "turn_complete"
}

public enum SessionSource: String, Codable, Sendable {
    case reaper
}

/// A PID names a process only until the kernel recycles it. Pairing it with
/// the kernel's creation timestamp gives persisted sessions a stable process
/// generation to reconcile against.
public struct ProcessIdentity: Codable, Equatable, Hashable, Sendable {
    public let processID: Int32
    public let kernelStartTimeMicroseconds: UInt64

    public init(processID: Int32, kernelStartTimeMicroseconds: UInt64) {
        self.processID = processID
        self.kernelStartTimeMicroseconds = kernelStartTimeMicroseconds
    }

    enum CodingKeys: String, CodingKey {
        case processID = "pid"
        case kernelStartTimeMicroseconds = "kernel_start_time_us"
    }
}

public struct TerminalContext: Codable, Equatable, Sendable {
    public let termProgram: String?
    /// The bundle identifier macOS exports to everything an app starts
    /// (`__CFBundleIdentifier`). Inherited and untrusted, so it only names the
    /// host when no ancestor of the agent does.
    public let hostBundleIdentifier: String?
    /// Orca's stable terminal identity. It is meaningful only when the
    /// hosting terminal is Orca and is used instead of cwd or tmux guesses.
    public let orcaTerminalHandle: String?
    public let ghosttyTerminalID: String?
    /// True only when the scanner identified the surface; absent means a guess.
    public let ghosttyTerminalIdentified: Bool?
    /// cmux's own identity for the surface the session runs in. cmux also
    /// exports this value as the legacy `CMUX_PANEL_ID`; Moonglade reads only
    /// the canonical name.
    public let cmuxSurfaceID: String?
    /// Herdr's exact pane identity. It is meaningful only together with the
    /// socket path below; neither value is used as a fallback terminal hint.
    public let herdrPaneID: String?
    public let herdrSocketPath: String?
    /// herdr-core's address and socket for the terminal it keeps the pane in
    /// (`HC_TERMINAL_ID`, `HC_TERMINAL_SOCKET`). Mirador draws its panes but
    /// leaves them in herdr-core, so this is where the pane's title is read.
    /// Validated as one `HerdrCoreTerminalBinding` before any use.
    public let herdrCoreTerminalID: String?
    public let herdrCoreSocketPath: String?
    public let itermSessionID: String?
    public let tmuxPane: String?
    public let tmuxSocketPath: String?
    public let tty: String?
    public let windowTitleHint: String?

    public init(
        termProgram: String? = nil,
        hostBundleIdentifier: String? = nil,
        orcaTerminalHandle: String? = nil,
        ghosttyTerminalID: String? = nil,
        ghosttyTerminalIdentified: Bool? = nil,
        cmuxSurfaceID: String? = nil,
        herdrPaneID: String? = nil,
        herdrSocketPath: String? = nil,
        herdrCoreTerminalID: String? = nil,
        herdrCoreSocketPath: String? = nil,
        itermSessionID: String? = nil,
        tmuxPane: String? = nil,
        tmuxSocketPath: String? = nil,
        tty: String? = nil,
        windowTitleHint: String? = nil
    ) {
        self.termProgram = termProgram
        self.hostBundleIdentifier = hostBundleIdentifier
        self.orcaTerminalHandle = orcaTerminalHandle
        self.ghosttyTerminalID = ghosttyTerminalID
        self.ghosttyTerminalIdentified = ghosttyTerminalIdentified
        self.cmuxSurfaceID = cmuxSurfaceID
        self.herdrPaneID = herdrPaneID
        self.herdrSocketPath = herdrSocketPath
        self.herdrCoreTerminalID = herdrCoreTerminalID
        self.herdrCoreSocketPath = herdrCoreSocketPath
        self.itermSessionID = itermSessionID
        self.tmuxPane = tmuxPane
        self.tmuxSocketPath = tmuxSocketPath
        self.tty = tty
        self.windowTitleHint = windowTitleHint
    }

    enum CodingKeys: String, CodingKey {
        case termProgram = "term_program"
        case hostBundleIdentifier = "host_bundle_id"
        case orcaTerminalHandle = "orca_terminal_handle"
        case ghosttyTerminalID = "ghostty_terminal_id"
        case ghosttyTerminalIdentified = "ghostty_terminal_identified"
        case cmuxSurfaceID = "cmux_surface_id"
        case herdrPaneID = "herdr_pane_id"
        case herdrSocketPath = "herdr_socket_path"
        case herdrCoreTerminalID = "herdr_core_terminal_id"
        case herdrCoreSocketPath = "herdr_core_socket_path"
        case itermSessionID = "iterm_session_id"
        case tmuxPane = "tmux_pane"
        case tmuxSocketPath = "tmux_socket_path"
        case tty
        case windowTitleHint = "window_title_hint"
    }

    /// Applies identifiers exported by the current integration. The host app
    /// and Orca, Herdr and herdr-core identity are intentionally not carried
    /// forward here: the repository preserves a known target only when the
    /// lifecycle process matches.
    public func mergingEnvironment(_ environment: [String: String]) -> TerminalContext {
        func value(_ key: String) -> String? {
            guard let candidate = environment[key], !candidate.isEmpty else { return nil }
            return candidate
        }

        let capturedTermProgram = value("TERM_PROGRAM") ?? termProgram
        return TerminalContext(
            termProgram: capturedTermProgram,
            // A tmux server hands every pane the identifier of whatever
            // started it, whichever app its client is attached from.
            hostBundleIdentifier: value("TERM_PROGRAM")?.lowercased() == "tmux"
                ? nil
                : value("__CFBundleIdentifier"),
            orcaTerminalHandle: capturedTermProgram?.lowercased() == "orca"
                ? value("ORCA_TERMINAL_HANDLE")
                : nil,
            ghosttyTerminalID: ghosttyTerminalID,
            ghosttyTerminalIdentified: ghosttyTerminalIdentified,
            cmuxSurfaceID: value("CMUX_SURFACE_ID") ?? cmuxSurfaceID,
            herdrPaneID: value("HERDR_PANE_ID"),
            herdrSocketPath: value("HERDR_SOCKET_PATH"),
            herdrCoreTerminalID: value("HC_TERMINAL_ID"),
            herdrCoreSocketPath: value("HC_TERMINAL_SOCKET"),
            itermSessionID: value("ITERM_SESSION_ID") ?? itermSessionID,
            tmuxPane: value("TMUX_PANE") ?? tmuxPane,
            tmuxSocketPath: value("TMUX").flatMap { $0.split(separator: ",", omittingEmptySubsequences: false).first.map(String.init) } ?? tmuxSocketPath,
            tty: tty,
            windowTitleHint: windowTitleHint
        )
    }
}

public struct AgentSession: Codable, Identifiable, Equatable, Sendable {
    public let schemaVersion: Int
    public let tool: AgentTool
    public let sessionID: String
    public let pid: Int32
    public let processIdentity: ProcessIdentity?
    public let status: SessionStatus
    public let attentionReason: AttentionReason?
    /// The conversation whose question to the user is open — the session
    /// itself, or a subagent it runs. Apart from the reason because a
    /// permission prompt can come and go while the question waits. Nil when
    /// no question is open, and for tools whose integration cannot tell.
    public let askingConversationID: String?
    public let cwd: String
    public let startedAt: Date
    public let updatedAt: Date
    public let terminal: TerminalContext
    public let source: SessionSource?
    /// The pipeline step a convoy run is currently executing; nil for
    /// conversational tools, which have no notion of a step.
    public let currentStep: String?
    /// The name the agent gave this session, reported by its own integration.
    /// Unlike `terminal.windowTitleHint` it cannot point at the wrong pane, so
    /// it outranks the scraped tab title for display and for surface matching.
    /// Nil until the agent names the session, and for tools that never do.
    public let sessionTitle: String?
    /// The agent's own IDs of the subagents this session has running. IDs
    /// rather than a number, so an event seen twice, or the stop of something
    /// that never started, cannot move the count. Nil for none, and for tools
    /// that report none.
    public let runningSubagents: [String]?

    public var id: String { "\(tool.rawValue)-\(sessionID)" }
    /// A string operation, not a URL: `URL(fileURLWithPath:)` stats the
    /// path, and this runs per row on every render.
    public var projectName: String { (cwd as NSString).lastPathComponent }
    public var runningSubagentCount: Int { runningSubagents?.count ?? 0 }

    public func replacingTerminal(_ terminal: TerminalContext) -> AgentSession {
        AgentSession(
            schemaVersion: schemaVersion,
            tool: tool,
            sessionID: sessionID,
            pid: pid,
            processIdentity: processIdentity,
            status: status,
            attentionReason: attentionReason,
            askingConversationID: askingConversationID,
            cwd: cwd,
            startedAt: startedAt,
            updatedAt: updatedAt,
            terminal: terminal,
            source: source,
            currentStep: currentStep,
            sessionTitle: sessionTitle,
            runningSubagents: runningSubagents
        )
    }

    public func replacingProcess(_ process: DetectedAgentProcess) -> AgentSession {
        AgentSession(
            schemaVersion: schemaVersion,
            tool: tool,
            sessionID: sessionID,
            pid: process.processID,
            processIdentity: process.processIdentity,
            status: status,
            attentionReason: attentionReason,
            askingConversationID: askingConversationID,
            cwd: cwd,
            startedAt: startedAt,
            updatedAt: updatedAt,
            terminal: process.terminal,
            source: source,
            currentStep: currentStep,
            sessionTitle: sessionTitle,
            runningSubagents: runningSubagents
        )
    }

    func replacingProcessIdentity(_ processIdentity: ProcessIdentity) -> AgentSession {
        AgentSession(
            schemaVersion: schemaVersion,
            tool: tool,
            sessionID: sessionID,
            pid: pid,
            processIdentity: processIdentity,
            status: status,
            attentionReason: attentionReason,
            askingConversationID: askingConversationID,
            cwd: cwd,
            startedAt: startedAt,
            updatedAt: updatedAt,
            terminal: terminal,
            source: source,
            currentStep: currentStep,
            sessionTitle: sessionTitle,
            runningSubagents: runningSubagents
        )
    }

    func replacingRunningSubagents(_ runningSubagents: [String]?) -> AgentSession {
        AgentSession(
            schemaVersion: schemaVersion,
            tool: tool,
            sessionID: sessionID,
            pid: pid,
            processIdentity: processIdentity,
            status: status,
            attentionReason: attentionReason,
            askingConversationID: askingConversationID,
            cwd: cwd,
            startedAt: startedAt,
            updatedAt: updatedAt,
            terminal: terminal,
            source: source,
            currentStep: currentStep,
            sessionTitle: sessionTitle,
            runningSubagents: runningSubagents
        )
    }

    public init(
        schemaVersion: Int = 1,
        tool: AgentTool,
        sessionID: String,
        pid: Int32,
        processIdentity: ProcessIdentity? = nil,
        status: SessionStatus,
        attentionReason: AttentionReason? = nil,
        askingConversationID: String? = nil,
        cwd: String,
        startedAt: Date,
        updatedAt: Date,
        terminal: TerminalContext = TerminalContext(),
        source: SessionSource? = nil,
        currentStep: String? = nil,
        sessionTitle: String? = nil,
        runningSubagents: [String]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.tool = tool
        self.sessionID = sessionID
        self.pid = pid
        self.processIdentity = processIdentity?.processID == pid ? processIdentity : nil
        self.status = status
        self.attentionReason = attentionReason
        self.askingConversationID = askingConversationID
        self.cwd = cwd
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.terminal = terminal
        self.source = source
        self.currentStep = currentStep
        self.sessionTitle = sessionTitle
        self.runningSubagents = runningSubagents?.isEmpty == true ? nil : runningSubagents
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case tool
        case sessionID = "session_id"
        case pid
        case processIdentity = "process_identity"
        case status
        case attentionReason = "attention_reason"
        case askingConversationID = "asking_conversation_id"
        case cwd
        case startedAt = "started_at"
        case updatedAt = "updated_at"
        case terminal
        case source
        case currentStep = "current_step"
        case sessionTitle = "session_title"
        case runningSubagents = "running_subagents"
    }

    public static func decode(from data: Data) throws -> AgentSession {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let session = try decoder.decode(AgentSession.self, from: data)
        guard session.schemaVersion == 1 else {
            throw AgentSessionError.unsupportedSchemaVersion(session.schemaVersion)
        }
        return session
    }
}

extension TerminalContext {
    /// A shared process — Codex's daemon, OpenCode's service — reports the
    /// iTerm2 session or cmux surface of the window that started it, not of
    /// the one a session is in.
    func withoutInheritedTab() -> TerminalContext {
        TerminalContext(
            termProgram: termProgram,
            hostBundleIdentifier: hostBundleIdentifier,
            orcaTerminalHandle: orcaTerminalHandle,
            ghosttyTerminalID: ghosttyTerminalID,
            ghosttyTerminalIdentified: ghosttyTerminalIdentified,
            herdrPaneID: herdrPaneID,
            herdrSocketPath: herdrSocketPath,
            herdrCoreTerminalID: herdrCoreTerminalID,
            herdrCoreSocketPath: herdrCoreSocketPath,
            tmuxPane: tmuxPane,
            tmuxSocketPath: tmuxSocketPath,
            tty: tty,
            windowTitleHint: windowTitleHint
        )
    }

    func replacing(tty: String?, windowTitleHint: String?) -> TerminalContext {
        TerminalContext(
            termProgram: termProgram,
            hostBundleIdentifier: hostBundleIdentifier,
            orcaTerminalHandle: orcaTerminalHandle,
            ghosttyTerminalID: ghosttyTerminalID,
            cmuxSurfaceID: cmuxSurfaceID,
            herdrPaneID: herdrPaneID,
            herdrSocketPath: herdrSocketPath,
            herdrCoreTerminalID: herdrCoreTerminalID,
            herdrCoreSocketPath: herdrCoreSocketPath,
            itermSessionID: itermSessionID,
            tmuxPane: tmuxPane,
            tmuxSocketPath: tmuxSocketPath,
            tty: tty,
            windowTitleHint: windowTitleHint
        )
    }
}
