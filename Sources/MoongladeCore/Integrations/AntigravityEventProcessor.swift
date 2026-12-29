import Foundation

public enum AntigravityEventError: Error, Equatable, Sendable {
    case unsupportedEvent(String)
    case invalidWorkingDirectory
}

/// Turns what Antigravity's CLI reports into session state. Two channels feed
/// it. The status line command receives the TUI's state whenever it changes,
/// and is the only place a pending permission prompt or an interrupted turn
/// shows up. Hooks carry what the status line cannot tell apart — a question
/// blocks the turn without raising any flag — and keep a session tracked when
/// another command owns the single status line slot.
public struct AntigravityEventProcessor: Sendable {
    /// Only the fields read here are decoded: the payload also carries the
    /// account's email address, plan and quota, which never reach a document.
    private struct StatusLinePayload: Decodable {
        let conversationID: String?
        let conversationTitle: String?
        let agentState: String?
        let toolConfirmationPending: Bool?
        let cwd: String

        enum CodingKeys: String, CodingKey {
            case conversationID = "conversation_id"
            case conversationTitle = "conversation_title"
            case agentState = "agent_state"
            case toolConfirmationPending = "tool_confirmation_pending"
            case cwd
        }
    }

    /// The prompt and the tool arguments a hook receives are left undecoded.
    private struct HookPayload: Decodable {
        struct ToolCall: Decodable {
            let name: String?
        }

        let conversationID: String
        let rootConversationID: String?
        let transcriptPath: String?
        let cwd: String?
        let workspacePaths: [String]?
        let toolCall: ToolCall?

        enum CodingKeys: String, CodingKey {
            case conversationID = "conversationId"
            case rootConversationID = "rootConversationId"
            case transcriptPath
            case cwd
            case workspacePaths
            case toolCall
        }
    }

    private typealias State = (status: SessionStatus, reason: AttentionReason?)

    private struct Report {
        let conversationID: String
        let state: State
        let cwd: String
        let title: String?
    }

    private struct Reporter {
        let processID: Int32
        let environment: [String: String]
    }

    /// Each Antigravity surface keeps its transcripts in a data directory of
    /// its own; this is the CLI's.
    private static let commandLineDataDirectory = "antigravity-cli"
    private static let questionTool = "ask_question"
    private static let maximumTitleLength = 512
    /// A question carries no reason, which is what tells it from the
    /// permission prompt the status line raises: that one ends when the flag
    /// drops, a question only when a hook or an idle agent says so.
    private static let openQuestion: State = (.needsAttention, nil)

    private let repository: StateRepository

    public init(repository: StateRepository) {
        self.repository = repository
    }

    public func processStatusLine(
        payload: Data,
        environment: [String: String],
        processID: Int32,
        now: Date = Date()
    ) throws {
        let input = try JSONDecoder().decode(StatusLinePayload.self, from: payload)
        guard let cwd = normalizedAbsolutePath(input.cwd) else {
            throw AntigravityEventError.invalidWorkingDirectory
        }
        let conversationID = input.conversationID ?? ""
        var snapshot = try repository.loadLifecycleSnapshot()
        let existing = session(conversationID, in: snapshot)
        let reporter = reporter(processID: processID, environment: environment, existing: existing)
        try settleApprovals(leftBehindFor: conversationID, by: reporter, updating: &snapshot)
        // Empty until the first prompt; until then the process fallback row
        // speaks for an agent that has no conversation to name.
        guard !conversationID.isEmpty else { return }
        let report = Report(
            conversationID: conversationID,
            state: statusLineState(input, existing: existing),
            cwd: cwd,
            title: sessionTitle(input.conversationTitle) ?? existing?.sessionTitle
        )
        try save(report, over: existing, from: reporter, now: now, updating: &snapshot)
    }

    public func processHook(
        event: String,
        payload: Data,
        environment: [String: String],
        processID: Int32,
        now: Date = Date()
    ) throws {
        let input = try JSONDecoder().decode(HookPayload.self, from: payload)
        guard isTopLevelCommandLineConversation(input) else { return }
        var snapshot = try repository.loadLifecycleSnapshot()
        let existing = session(input.conversationID, in: snapshot)
        let reporter = reporter(processID: processID, environment: environment, existing: existing)
        let report = Report(
            conversationID: input.conversationID,
            state: try hookState(for: event, toolName: input.toolCall?.name, existing: existing),
            cwd: try hookWorkingDirectory(input, existing: existing),
            title: existing?.sessionTitle
        )
        try save(report, over: existing, from: reporter, now: now, updating: &snapshot)
    }

    /// The status line speaks for the conversation on screen, so an approval
    /// it raised for another one of the same CLI is nobody's to clear: the
    /// user moved on from it. The document keeps its timestamp, which leaves
    /// the conversation on screen the fresher of the two.
    private func settleApprovals(
        leftBehindFor conversationID: String,
        by reporter: Reporter,
        updating snapshot: inout StateSnapshot
    ) throws {
        let leftBehind = snapshot.lifecycleSessions.filter {
            $0.tool == .antigravity && $0.pid == reporter.processID && $0.sessionID != conversationID
                && awaitsPermission($0)
        }
        for session in leftBehind {
            let report = Report(
                conversationID: session.sessionID, state: (.idle, nil), cwd: session.cwd, title: session.sessionTitle
            )
            try save(report, over: session, from: reporter, now: session.updatedAt, updating: &snapshot)
        }
    }

    /// Both scripts report their parent. That is the CLI, except under a
    /// status line shared with another command: there the script runs inside
    /// that command's pipeline, and its parent is the shell the CLI started
    /// for it, gone before the reaper next looks. The nearest `agy` above the
    /// reported process is the session's either way.
    ///
    /// A hook can also come from the CLI's shared server, which is no window
    /// and carries the environment of whichever one started it. The document
    /// then keeps the process and terminal it has; without one, the server's
    /// PID marks it for the reaper to bind to its window.
    private func reporter(
        processID: Int32,
        environment: [String: String],
        existing: AgentSession?
    ) -> Reporter {
        guard let agent = SystemProcessScanner.nearestProcess(running: .antigravity, from: processID) else {
            return Reporter(processID: existing?.pid ?? processID, environment: [:])
        }
        return Reporter(processID: agent, environment: environment)
    }

    private func session(_ conversationID: String, in snapshot: StateSnapshot) -> AgentSession? {
        snapshot.lifecycleSessions.first { $0.tool == .antigravity && $0.sessionID == conversationID }
    }

    /// The global hooks file is shared with the Antigravity app and IDE,
    /// whose conversations have no terminal to show. A subagent runs as a
    /// conversation of its own, and would add a row and end its parent's
    /// turn. A hook that names no root speaks for its own conversation.
    private func isTopLevelCommandLineConversation(_ input: HookPayload) -> Bool {
        guard !input.conversationID.isEmpty,
              let transcriptPath = input.transcriptPath,
              (transcriptPath as NSString).pathComponents.contains(Self.commandLineDataDirectory) else {
            return false
        }
        guard let rootConversationID = input.rootConversationID, !rootConversationID.isEmpty else {
            return true
        }
        return rootConversationID == input.conversationID
    }

    private func statusLineState(_ input: StatusLinePayload, existing: AgentSession?) -> State {
        if input.toolConfirmationPending == true {
            return (.needsAttention, .permission)
        }
        switch input.agentState {
        case "reviewing":
            // The turn ended on a plan the user has to approve before the
            // agent carries it out: a permission the flag does not cover.
            return (.needsAttention, .permission)
        case "working", "tool_use":
            // An agent asking a question reports tool_use like one running
            // any other tool, and the status line reruns for every token
            // count and terminal resize while the question is open.
            return isAskingQuestion(existing) ? Self.openQuestion : (.working, nil)
        case "idle", "error", "initializing", "authenticating":
            // Idle is also the only sign of an interrupted turn or a
            // dismissed question: neither fires a hook.
            return (.idle, nil)
        default:
            // A state this build does not know says nothing either way.
            return existing.map { ($0.status, $0.attentionReason) } ?? (.idle, nil)
        }
    }

    private func hookState(for event: String, toolName: String?, existing: AgentSession?) throws -> State {
        switch event {
        case "PreInvocation":
            // The model is about to be called: a turn began, or a tool
            // result — an answered question included — is going back to it.
            // A permission prompt is the status line's to clear: one raised
            // by a subagent stays open while its parent keeps calling the model.
            return awaitsPermission(existing) ? (.needsAttention, .permission) : (.working, nil)
        case "PreToolUse" where toolName == Self.questionTool:
            return Self.openQuestion
        case "Stop":
            return (.idle, nil)
        default:
            throw AntigravityEventError.unsupportedEvent(event)
        }
    }

    private func awaitsPermission(_ session: AgentSession?) -> Bool {
        session?.status == .needsAttention && session?.attentionReason == .permission
    }

    private func isAskingQuestion(_ session: AgentSession?) -> Bool {
        session?.status == Self.openQuestion.status && session?.attentionReason == Self.openQuestion.reason
    }

    /// The status line reports the directory the CLI runs in, the one the
    /// process scanner sees, so a directory already recorded is kept. A hook
    /// names the agent's working directory instead, and leaves it empty for a
    /// conversation without a workspace.
    private func hookWorkingDirectory(_ input: HookPayload, existing: AgentSession?) throws -> String {
        if let existing {
            return existing.cwd
        }
        let reported = [input.cwd, input.workspacePaths?.first].compactMap { $0 }.first { !$0.isEmpty }
        guard let reported, let cwd = normalizedAbsolutePath(reported) else {
            throw AntigravityEventError.invalidWorkingDirectory
        }
        return cwd
    }

    private func sessionTitle(_ title: String?) -> String? {
        guard let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        // Scalars, not characters: one character can carry any number of marks.
        return String(String.UnicodeScalarView(trimmed.unicodeScalars.prefix(Self.maximumTitleLength)))
    }

    /// The status line reruns several times a second while the agent works,
    /// nearly always to say what the document already says. Leaving that
    /// document alone keeps its activity timestamp honest and spares every
    /// observer a wake-up.
    private func save(
        _ report: Report,
        over existing: AgentSession?,
        from reporter: Reporter,
        now: Date,
        updating snapshot: inout StateSnapshot
    ) throws {
        if let existing,
           existing.pid == reporter.processID,
           existing.status == report.state.status,
           existing.attentionReason == report.state.reason,
           existing.cwd == report.cwd,
           existing.sessionTitle == report.title {
            return
        }
        let session = AgentSession(
            tool: .antigravity,
            sessionID: report.conversationID,
            pid: reporter.processID,
            processIdentity: SystemProcessScanner.processIdentity(of: reporter.processID),
            status: report.state.status,
            attentionReason: report.state.reason,
            cwd: report.cwd,
            startedAt: existing?.startedAt ?? now,
            updatedAt: now,
            terminal: terminalContext(existing: existing, reporter: reporter),
            sessionTitle: report.title
        )
        try repository.save(session, updating: &snapshot)
    }

    private func terminalContext(existing: AgentSession?, reporter: Reporter) -> TerminalContext {
        let context = (existing?.terminal ?? TerminalContext()).mergingEnvironment(reporter.environment)
        // The CLI runs both commands itself, so its controlling terminal is
        // the session's; keep the recorded one when it cannot be read. It
        // leaves the terminal's title alone, so there is no title to hint
        // at: its pane is the one whose title still reads `agy`.
        return context.replacing(
            tty: SystemProcessScanner.controllingTTY(of: reporter.processID) ?? context.tty,
            windowTitleHint: context.windowTitleHint
        )
    }
}
