import Foundation

public enum AntigravityEventError: Error, Equatable, Sendable {
    case unsupportedEvent(String)
    case invalidWorkingDirectory
}

/// Turns what Antigravity's CLI reports into session state. Two channels feed
/// it. The status line command receives the TUI's state whenever it changes,
/// and is the only place a pending permission prompt shows up. Hooks carry
/// what the status line cannot tell apart — a question blocks the turn without
/// raising any flag — and keep a session tracked when another command owns the
/// single status line slot.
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

    /// Decoded apart from the rest: a list this build cannot read must not
    /// cost the session its status.
    private struct SubagentsPayload: Decodable {
        struct Subagent: Decodable {
            let status: String?
        }

        let subagents: [Subagent]?
        /// The list keeps those that finished.
        var hasActive: Bool { subagents?.contains { $0.status != "completed" } ?? false }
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

    private struct State {
        var status = SessionStatus.idle
        /// Why the agent waits on the user, when that is not a question.
        var reason: AttentionReason?
        /// The conversation that waits for an answer: the session's own, or a
        /// subagent's. A permission prompt ends when the status line drops its
        /// flag, a question when the one that asked goes on, so an open
        /// question outlasts any prompt that comes up meanwhile.
        var asker: String?
    }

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

    private let repository: StateRepository

    public init(repository: StateRepository) {
        self.repository = repository
    }

    /// The CLI may run both scripts at once, so each report reads, decides and
    /// saves under one hold of the state lock, and is dated once it has it: a
    /// document is not replaced by an older one.
    public func processStatusLine(
        payload: Data,
        environment: [String: String],
        processID: Int32,
        now: @autoclosure () -> Date = Date()
    ) throws {
        let input = try JSONDecoder().decode(StatusLinePayload.self, from: payload)
        guard let cwd = normalizedAbsolutePath(input.cwd) else {
            throw AntigravityEventError.invalidWorkingDirectory
        }
        let subagents = try? JSONDecoder().decode(SubagentsPayload.self, from: payload)
        let conversationID = input.conversationID ?? ""
        try repository.withLifecycleSnapshot { snapshot in
            let existing = session(conversationID, in: snapshot)
            let reporter = reporter(processID: processID, environment: environment, existing: existing)
            try releaseConversations(leftFor: conversationID, by: reporter, updating: &snapshot)
            // Empty until the first prompt; until then the process fallback row
            // speaks for an agent that has no conversation to name.
            guard !conversationID.isEmpty else { return }
            let report = Report(
                conversationID: conversationID,
                state: statusLineState(input, hasActiveSubagent: subagents?.hasActive ?? false, existing: existing),
                cwd: cwd,
                title: sessionTitle(input.conversationTitle) ?? existing?.sessionTitle
            )
            try save(report, over: existing, from: reporter, now: now(), updating: &snapshot)
        }
    }

    public func processHook(
        event: String,
        payload: Data,
        environment: [String: String],
        processID: Int32,
        now: @autoclosure () -> Date = Date()
    ) throws {
        let input = try JSONDecoder().decode(HookPayload.self, from: payload)
        guard let sessionID = sessionID(of: input) else { return }
        try repository.withLifecycleSnapshot { snapshot in
            let existing = session(sessionID, in: snapshot)
            guard let state = try hookState(for: event, input, sessionID: sessionID, existing: existing) else {
                return
            }
            let reporter = reporter(processID: processID, environment: environment, existing: existing)
            let report = Report(
                conversationID: sessionID,
                state: state,
                cwd: try hookWorkingDirectory(input, existing: existing),
                title: existing?.sessionTitle
            )
            try save(report, over: existing, from: reporter, now: now(), updating: &snapshot)
        }
    }

    /// The status line speaks for the conversation on screen, so what it
    /// raised for another one of the same CLI is no longer its to clear. A
    /// plan left unapproved there is let go: the user moved on from it. An
    /// approval still blocks its turn, which Agent View goes on running and
    /// asks about, so it stays, without the reason that ties it to the flag:
    /// that conversation's next hook says it goes on. Neither is activity, so
    /// the document keeps its timestamp and the conversation on screen stays
    /// the fresher of the two.
    private func releaseConversations(
        leftFor conversationID: String,
        by reporter: Reporter,
        updating snapshot: inout StateSnapshot
    ) throws {
        let left = snapshot.lifecycleSessions.filter {
            $0.tool == .antigravity && $0.pid == reporter.processID && $0.sessionID != conversationID
                && $0.status == .needsAttention && $0.attentionReason != nil
        }
        for session in left {
            let stillWaits = session.attentionReason == .permission || session.askingConversationID != nil
            let report = Report(
                conversationID: session.sessionID,
                state: State(status: stillWaits ? .needsAttention : .idle, asker: session.askingConversationID),
                cwd: session.cwd,
                title: session.sessionTitle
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

    /// The session a hook speaks for, if any. The global hooks file is shared
    /// with the Antigravity app and IDE, whose conversations have no terminal
    /// to show. A subagent runs as a conversation of its own that names the
    /// one at the root; a hook that names no root speaks for itself.
    private func sessionID(of input: HookPayload) -> String? {
        guard !input.conversationID.isEmpty,
              let transcriptPath = input.transcriptPath,
              (transcriptPath as NSString).pathComponents.contains(Self.commandLineDataDirectory) else {
            return nil
        }
        guard let rootConversationID = input.rootConversationID, !rootConversationID.isEmpty else {
            return input.conversationID
        }
        return rootConversationID
    }

    private func state(of session: AgentSession?) -> State {
        guard let session else { return State() }
        return State(status: session.status, reason: session.attentionReason, asker: session.askingConversationID)
    }

    private func statusLineState(
        _ input: StatusLinePayload,
        hasActiveSubagent: Bool,
        existing: AgentSession?
    ) -> State {
        // A state this build does not know says nothing either way.
        var state = state(of: existing)
        switch input.agentState {
        case "working", "tool_use":
            // An agent asking a question reports tool_use like one running
            // any other tool, and the status line reruns for every token
            // count and terminal resize while the question is open.
            state = State(status: .working, asker: state.asker)
        case "reviewing":
            // The turn ended on a plan the user has to approve before the
            // agent carries it out.
            state = State(status: .needsAttention, reason: .turnComplete, asker: subagentAsker(in: existing))
        case "idle", "error", "initializing", "authenticating":
            // Idle also ends an interrupted turn and a dismissed question.
            // The Hooks page lists USER_CANCELED among Stop's reasons, but
            // Esc fired no hook in 1.5.32 and 1.6.0.
            state = State(asker: subagentAsker(in: existing))
        default:
            break
        }
        // The same goes for a subagent stopped with its question open.
        if state.asker != existing?.sessionID, !hasActiveSubagent {
            state.asker = nil
        }
        if input.toolConfirmationPending == true {
            state.status = .needsAttention
            state.reason = .permission
        } else if state.asker != nil {
            state.status = .needsAttention
        }
        return state
    }

    private func subagentAsker(in session: AgentSession?) -> String? {
        session?.askingConversationID == session?.sessionID ? nil : session?.askingConversationID
    }

    /// Nil for a hook that says nothing about the session: a subagent neither
    /// begins nor ends its parent's turn, and matters only while it asks.
    private func hookState(
        for event: String,
        _ input: HookPayload,
        sessionID: String,
        existing: AgentSession?
    ) throws -> State? {
        let isSubagent = input.conversationID != sessionID
        var state = state(of: existing)
        switch event {
        case "PreToolUse" where input.toolCall?.name == Self.questionTool:
            state.asker = input.conversationID
            state.status = .needsAttention
            return state
        case "PreInvocation", "Stop":
            // The model is about to be called, or the turn ended: whoever
            // that is has its answer, or no longer waits for one.
            if state.asker == input.conversationID {
                state.asker = nil
            } else if isSubagent {
                return nil
            }
            // What the status line raised is its to clear: a permission
            // prompt of a subagent's stays open while its parent keeps calling
            // the model. Only a plan is settled by its own conversation going on.
            if state.reason == .permission && event == "PreInvocation" || state.reason != nil && isSubagent {
                return state
            }
            let resumed: SessionStatus = event == "Stop" ? .idle : .working
            return State(status: state.asker == nil ? resumed : .needsAttention, asker: state.asker)
        default:
            throw AntigravityEventError.unsupportedEvent(event)
        }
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
           existing.askingConversationID == report.state.asker,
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
            askingConversationID: report.state.asker,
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
