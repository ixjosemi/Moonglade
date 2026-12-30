import Foundation

public enum ClaudeHookError: Error, Equatable, Sendable {
    case unsupportedEvent(String)
    case unsupportedNotification(String?)
    case invalidWorkingDirectory
}

public struct ClaudeHookProcessor: Sendable {
    private struct Payload: Decodable {
        let sessionID: String
        let cwd: String
        let notificationType: String?
        let agentID: String?
        let agentType: String?

        enum CodingKeys: String, CodingKey {
            case sessionID = "session_id"
            case cwd
            case notificationType = "notification_type"
            case agentID = "agent_id"
            case agentType = "agent_type"
        }
    }

    /// What `Stop` lists as in flight. Decoded apart from `Payload`: an entry
    /// Moonglade cannot read must not cost the session its status.
    private struct BackgroundWork: Decodable {
        struct Task: Decodable {
            let id: String
            let type: String
            let status: String
        }
        let tasks: [Task]

        enum CodingKeys: String, CodingKey {
            case tasks = "background_tasks"
        }
    }

    private let repository: StateRepository

    public init(repository: StateRepository) {
        self.repository = repository
    }

    public func process(
        event: String,
        payload: Data,
        environment: [String: String],
        processID: Int32,
        now: Date = Date()
    ) throws {
        let input = try JSONDecoder().decode(Payload.self, from: payload)
        guard let cwd = normalizedAbsolutePath(input.cwd) else {
            throw ClaudeHookError.invalidWorkingDirectory
        }
        let subagentChange = subagentChange(for: event, input: input, payload: payload)
        // An API error ends a subagent with StopFailure in place of
        // SubagentStop. Neither says anything about the main conversation.
        let isSubagentFailure = event == "StopFailure" && input.agentID != nil
        if event == "SubagentStart" || event == "SubagentStop" || isSubagentFailure {
            try repository.changeSubagents(
                ofSession: input.sessionID,
                tool: .claude,
                processID: processID,
                by: subagentChange
            )
            return
        }
        var snapshot = try repository.loadLifecycleSnapshot()
        let existing = snapshot.lifecycleSessions.first {
            $0.tool == .claude && $0.sessionID == input.sessionID
        }
        if event == "SessionEnd" {
            try endSession(
                existing ?? endedSession(input.sessionID, processID: processID, cwd: cwd, now: now),
                processID: processID,
                updating: &snapshot
            )
            return
        }
        let state = try state(for: event, input: input, existing: existing)
        let session = AgentSession(
            tool: .claude,
            sessionID: input.sessionID,
            pid: processID,
            processIdentity: SystemProcessScanner.processIdentity(of: processID),
            status: state.status,
            attentionReason: state.reason,
            cwd: cwd,
            startedAt: existing?.startedAt ?? now,
            updatedAt: now,
            terminal: terminalContext(
                existing: existing,
                cwd: input.cwd,
                environment: environment,
                processID: processID
            )
        )
        try repository.save(session, changingSubagents: subagentChange, updating: &snapshot)
    }

    /// Claude Code does not report every end: a cancelled subagent may leave no
    /// event, and a hook can be lost. So `Stop`, which lists what is still in
    /// flight, and the idle nudge, sent only when no background agent runs,
    /// drop whoever they do not vouch for. The list leaves out a subagent that
    /// another subagent waits for; its next tool call brings it back. A prompt
    /// or an API error carries no such list and drops nobody: subagents work in
    /// the background by default, and go on through both.
    private func subagentChange(for event: String, input: Payload, payload: Data) -> SubagentChange {
        switch event {
        case "SubagentStart", "PostToolUse", "PostToolUseFailure":
            // An empty type is one of Claude Code's own helpers, not a subagent
            // anyone started. The built-in web-fetch subagent runs these tool
            // hooks, but its SubagentStop reaches only hooks from managed
            // settings, so it would never leave the count.
            guard let agentID = input.agentID,
                  let agentType = input.agentType, !agentType.isEmpty, agentType != "web-fetch" else {
                return .none
            }
            return .running(agentID)
        case "SubagentStop", "StopFailure":
            return input.agentID.map(SubagentChange.ended) ?? .none
        case "Stop":
            // The list holds other kinds of work too, among them a teammate for
            // as long as it exists, at work or not.
            let work = try? JSONDecoder().decode(BackgroundWork.self, from: payload)
            let subagents = work?.tasks.filter { $0.type == "subagent" && $0.status == "running" } ?? []
            return .onlyAmong(Set(subagents.map(\.id)))
        case "Notification" where input.notificationType == "idle_prompt":
            return .onlyAmong([])
        default:
            return .none
        }
    }

    /// Retires the document here rather than leave an ended one for the
    /// app's reaper, which may not be running to delete it. Removal only
    /// deletes the document it is handed as read, so it is passed the one on
    /// disk; without one, the overlay is still retired. A late hook from this
    /// same exiting process can rewrite the document after the snapshot was
    /// read; that rewrite is still this process's session, so it is removed
    /// once more. A rewrite by another process, a resume, is kept.
    private func endSession(
        _ session: AgentSession,
        processID: Int32,
        updating snapshot: inout StateSnapshot
    ) throws {
        guard try !repository.remove(session, updating: &snapshot),
              let rewritten = snapshot.lifecycleSessions.first(where: { $0.id == session.id }),
              rewritten.pid == processID else {
            return
        }
        try repository.remove(rewritten, updating: &snapshot)
    }

    private func endedSession(_ sessionID: String, processID: Int32, cwd: String, now: Date) -> AgentSession {
        AgentSession(
            tool: .claude,
            sessionID: sessionID,
            pid: processID,
            status: .ended,
            cwd: cwd,
            startedAt: now,
            updatedAt: now
        )
    }

    private func state(
        for event: String,
        input: Payload,
        existing: AgentSession?
    ) throws -> (status: SessionStatus, reason: AttentionReason?) {
        let notificationType = input.notificationType
        switch event {
        case "SessionStart":
            // Fires on launch but also mid-conversation (resume, /clear,
            // /compact, auto-compaction), so it carries no signal about
            // activity: keep whatever status the session already has, and
            // treat a brand-new session as sitting idle at the prompt. A
            // resume over an ended document that was never reaped is back at
            // the prompt too, and must not hand the reaper an ended session.
            guard let existing, existing.status != .ended else { return (.idle, nil) }
            return (existing.status, existing.attentionReason)
        case "Notification" where notificationType == "permission_prompt":
            return (.needsAttention, .permission)
        case "Notification" where notificationType == "idle_prompt":
            // Claude Code nudges "still waiting for your input" a minute
            // after the turn ends. The row already shows amber for exactly
            // that; escalating to red (and chiming) would drown the real
            // needs-you signal, so the nudge carries no status change —
            // except over a turn still marked working. An interrupted turn
            // fires no Stop, and this nudge is the only later sign that the
            // agent is back at the prompt.
            guard let existing, existing.status != .working else { return (.idle, nil) }
            return (existing.status, existing.attentionReason)
        case "Notification":
            throw ClaudeHookError.unsupportedNotification(notificationType)
        case "UserPromptSubmit":
            return (.working, nil)
        case "PostToolUseFailure" where input.agentID != nil && existing?.status == .needsAttention:
            // A subagent's failed call says nothing about the prompt the main
            // conversation may be stopped at.
            return (.needsAttention, existing?.attentionReason)
        case "PostToolUse", "PostToolUseFailure":
            // Answering a permission prompt (or an AskUserQuestion, which
            // Claude Code notifies about the same way) arrives as a tool
            // result, not a typed prompt — UserPromptSubmit never fires for
            // it. The tool call it was blocking cannot complete until the
            // user responds, so its completion is the resume signal, and a
            // call that failed had to be allowed to run just the same.
            return (.working, nil)
        case "Stop", "StopFailure":
            // StopFailure replaces Stop when the turn ends on an API error.
            return (.idle, nil)
        default:
            throw ClaudeHookError.unsupportedEvent(event)
        }
    }

    private func terminalContext(
        existing: AgentSession?,
        cwd: String,
        environment: [String: String],
        processID: Int32
    ) -> TerminalContext {
        let context = (existing?.terminal ?? TerminalContext()).mergingEnvironment(environment)
        return context.replacing(
            // The hook's parent is the agent, so its controlling terminal is
            // the session's; keep the recorded one when it cannot be read.
            tty: SystemProcessScanner.controllingTTY(of: processID) ?? context.tty,
            windowTitleHint: existing == nil
                ? "\(URL(fileURLWithPath: cwd).lastPathComponent) — claude"
                : context.windowTitleHint
        )
    }
}

private extension TerminalContext {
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
