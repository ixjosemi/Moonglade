import Foundation

import MoongladeCore

// Antigravity's CLI reports through two channels: the status line command,
// which sees the TUI's state, and three hooks. Both carry more than Moonglade
// may keep, and the hooks file is shared with surfaces Moonglade does not
// track, so most of what follows is about what must be ignored.

private struct AntigravityFixture {
    let directory: URL
    let repository: StateRepository
    let processor: AntigravityEventProcessor

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        repository = StateRepository(directoryURL: directory)
        processor = AntigravityEventProcessor(repository: repository)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
    }

    func statusLine(
        _ state: String,
        conversation: String = "conversation",
        _ extra: [String: Any] = [:],
        at seconds: TimeInterval = 100,
        processID: Int32 = 4321
    ) throws {
        let fields: [String: Any] = [
            "cwd": "/tmp/project",
            "conversation_id": conversation,
            "agent_state": state,
            "email": "someone@example.com",
            "plan_tier": "Pro",
            "quota": ["gemini-weekly": ["remaining_fraction": 0.5]],
        ]
        try processor.processStatusLine(
            payload: try JSONSerialization.data(withJSONObject: fields.merging(extra) { $1 }),
            environment: [:],
            processID: processID,
            now: Date(timeIntervalSince1970: seconds)
        )
    }

    func hook(
        _ event: String,
        conversation: String = "conversation",
        _ extra: [String: Any] = [:],
        at seconds: TimeInterval = 100,
        environment: [String: String] = [:],
        processID: Int32 = 4321
    ) throws {
        let fields: [String: Any] = [
            "conversationId": conversation,
            "rootConversationId": conversation,
            "hookEventName": event,
            "cwd": "/tmp/project",
            "transcriptPath": antigravityTranscriptPath(surface: "antigravity-cli", conversation: conversation),
            "lastUserInput": "a prompt nobody else should read",
        ]
        try processor.processHook(
            event: event,
            payload: try JSONSerialization.data(withJSONObject: fields.merging(extra) { $1 }),
            environment: environment,
            processID: processID,
            now: Date(timeIntervalSince1970: seconds)
        )
    }

    func sessions() throws -> [AgentSession] {
        try repository.loadSessions()
    }

    func session() throws -> AgentSession {
        try sessions().first.unwrap(or: "no session was saved")
    }

    func documents() throws -> String {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .map { try String(contentsOf: $0, encoding: .utf8) }
            .joined()
    }
}

/// A process that reads as `agy`, whose script prints the PID of the process
/// a report would come from.
private struct FakeAntigravityCLI {
    let reportedProcessID: Int32
    var processID: Int32 { process.processIdentifier }
    private let process = Process()
    private let directory: URL

    init(script: String, serverScript: String = "") throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moonglade-agy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A symlink keeps the shell a valid platform binary while argv[0]
        // carries the agent's name, the way spawnFakeAgent does for /bin/sleep.
        let agent = directory.appendingPathComponent("agy")
        try FileManager.default.createSymbolicLink(at: agent, withDestinationURL: URL(fileURLWithPath: "/bin/bash"))
        // Run as `agy server`, the shell reads its script from that name.
        try Data(serverScript.utf8).write(to: directory.appendingPathComponent("server"))
        process.executableURL = agent
        process.currentDirectoryURL = directory
        process.arguments = ["-c", script, agent.path]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let reported = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        reportedProcessID = try Int32(reported.trimmingCharacters(in: .whitespacesAndNewlines))
            .unwrap(or: "the fake CLI started no child: \(reported)")
    }

    func terminate() {
        kill(reportedProcessID, SIGTERM)
        process.terminate()
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: directory)
    }
}

private func antigravityTranscriptPath(surface: String, conversation: String) -> String {
    "/Users/someone/.gemini/\(surface)/brain/\(conversation)/.system_generated/logs/transcript_full.jsonl"
}

private let askQuestion: [String: Any] = ["toolCall": ["id": "call-1", "name": "ask_question", "args": ["questions": []]]]

func testAntigravityStatusLineTracksAWorkingConversation() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }

    try fixture.statusLine("working", ["conversation_title": "  Fix the reaper  "])

    let session = try fixture.session()
    try expect(session.tool, equals: .antigravity, "tool")
    try expect(session.sessionID, equals: "conversation", "the conversation names the session")
    try expect(session.status, equals: .working, "status")
    try expect(session.cwd, equals: "/tmp/project", "working directory")
    try expect(session.pid, equals: 4321, "the CLI's process")
    try expect(session.sessionTitle, equals: "Fix the reaper", "the conversation title, trimmed")
    try expect(session.startedAt, equals: Date(timeIntervalSince1970: 100), "started at")
}

/// The CLI has no conversation until the first prompt, and reports an empty
/// identifier until then.
func testAntigravityStatusLineWithoutAConversationIsIgnored() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }

    try fixture.statusLine("idle", conversation: "")
    try fixture.statusLine("initializing", ["conversation_id": NSNull()])

    try expect(try fixture.sessions().count, equals: 0, "no document before the first prompt")
}

/// No hook fires for a permission prompt; the status line's flag is the only
/// sign of one, and its absence the only sign it was answered.
func testAntigravityPermissionPromptFollowsTheStatusLineFlag() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }
    try fixture.statusLine("working")

    try fixture.statusLine("tool_use", ["tool_confirmation_pending": true], at: 200)
    let waiting = try fixture.session()
    try expect(waiting.status, equals: .needsAttention, "a pending confirmation needs the user")
    try expect(waiting.attentionReason, equals: .permission, "reason")

    try fixture.statusLine("tool_use", at: 300)
    let resumed = try fixture.session()
    try expect(resumed.status, equals: .working, "the approved tool runs")
    try expect(resumed.attentionReason, equals: nil, "no attention once answered")
}

/// Esc fired no Stop hook in 1.5.32 and 1.6.0: the idle state was the only
/// sign that the turn had ended.
func testAntigravityIdleStatusLineSettlesAnInterruptedTurn() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }
    try fixture.hook("PreInvocation")
    try expect(try fixture.session().status, equals: .working, "the turn is running")

    try fixture.statusLine("idle", at: 200)

    try expect(try fixture.session().status, equals: .idle, "an interrupted turn is back at the prompt")
}

func testAntigravityHooksFollowATurn() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }

    try fixture.hook("PreInvocation")
    let working = try fixture.session()
    try expect(working.status, equals: .working, "a model call means the turn is running")
    try expect(working.cwd, equals: "/tmp/project", "working directory")

    try fixture.hook("Stop", ["terminationReason": "NO_TOOL_CALL", "fullyIdle": true], at: 200)
    let idle = try fixture.session()
    try expect(idle.status, equals: .idle, "Stop ends the turn")
    try expect(idle.startedAt, equals: Date(timeIntervalSince1970: 100), "the session keeps its start")
}

/// A question raises no flag on the status line, which goes on reporting
/// tool_use for as long as it is open.
func testAntigravityQuestionStaysOpenUntilItIsAnswered() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }
    try fixture.statusLine("working")

    try fixture.hook("PreToolUse", askQuestion, at: 200)
    try fixture.statusLine("tool_use", at: 300)
    try fixture.statusLine("working", at: 400)
    try expect(try fixture.session().status, equals: .needsAttention, "an open question needs the user")

    try fixture.hook("PreInvocation", at: 500)
    try expect(try fixture.session().status, equals: .working, "the answer goes back to the model")
}

func testAntigravityDismissedQuestionSettlesOnIdle() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }
    try fixture.hook("PreToolUse", askQuestion)

    try fixture.statusLine("idle", at: 200)

    let session = try fixture.session()
    try expect(session.status, equals: .idle, "a dismissed question leaves the agent at the prompt")
}

/// A subagent's approval keeps the flag up while its parent goes on calling
/// the model; the parent's hook must not take the prompt down.
func testAntigravityModelCallDoesNotAnswerAPermissionPrompt() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }
    try fixture.statusLine("tool_use", ["tool_confirmation_pending": true])

    try fixture.hook("PreInvocation", at: 200)

    let session = try fixture.session()
    try expect(session.status, equals: .needsAttention, "the prompt is still open")
    try expect(session.attentionReason, equals: .permission, "reason")
}

/// An approval a background subagent asks for goes up and down on its own
/// while the agent's question waits for the user underneath.
func testAntigravityQuestionOutlastsASubagentsApproval() throws {
    for approvalComesFirst in [false, true] {
        let fixture = try AntigravityFixture()
        defer { fixture.cleanUp() }
        try fixture.statusLine("working")
        let approval = { (at: TimeInterval) in try fixture.statusLine("tool_use", ["tool_confirmation_pending": true], at: at) }
        if approvalComesFirst { try approval(200) }
        try fixture.hook("PreToolUse", askQuestion, at: 300)
        try approval(400)
        try expect(try fixture.session().attentionReason, equals: .permission, "the approval is on screen")

        try fixture.statusLine("tool_use", at: 500)
        let asking = try fixture.session()
        try expect(asking.status, equals: .needsAttention, "the question still waits, approval first: \(approvalComesFirst)")
        try expect(asking.attentionReason, equals: nil, "and is no permission prompt")

        try fixture.hook("PreInvocation", at: 600)
        try expect(try fixture.session().status, equals: .working, "the answer goes back to the model")
    }
}

/// A subagent's question waits for the same user in the same window, whatever
/// its parent does meanwhile. Only the subagent goes on once it is answered.
func testAntigravitySubagentQuestionNeedsAttentionUntilItIsAnswered() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }
    let running: [String: Any] = ["subagents": [["name": "a", "status": "completed"], ["name": "b", "status": "running"]]]
    let ofParent = ["rootConversationId": "conversation"]
    try fixture.statusLine("working", running)

    try fixture.hook("PreToolUse", conversation: "subagent", askQuestion.merging(ofParent) { $1 }, at: 200)

    func expectAsking(_ context: String) throws {
        let sessions = try fixture.sessions()
        try expect(sessions.map(\.sessionID), equals: ["conversation"], "\(context): the parent's row speaks for it")
        try expect(sessions.first?.status, equals: .needsAttention, "\(context): the question still waits")
    }
    try expectAsking("asked")
    try fixture.statusLine("tool_use", running, at: 300)
    try expectAsking("its parent runs a tool")
    try fixture.hook("PreInvocation", at: 400)
    try expectAsking("its parent calls the model")
    try fixture.hook("PreInvocation", conversation: "another", ofParent, at: 500)
    try fixture.hook("Stop", conversation: "another", ofParent, at: 500)
    try expectAsking("another subagent goes on")
    try fixture.hook("Stop", at: 600)
    try fixture.statusLine("idle", running, at: 700)
    try expectAsking("its parent's turn ended")

    try fixture.hook("PreInvocation", conversation: "subagent", ofParent, at: 800)
    try expect(try fixture.session().status, equals: .working, "the answer goes back to the subagent")
}

/// A subagent stopped with its question open may fire no hook.
func testAntigravitySubagentQuestionEndsWithTheSubagent() throws {
    let question = askQuestion.merging(["rootConversationId": "conversation"]) { $1 }
    for subagents in [[["status": "completed"]], []] as [[[String: Any]]] {
        for (state, status) in [("working", SessionStatus.working), ("idle", .idle)] {
            let fixture = try AntigravityFixture()
            defer { fixture.cleanUp() }
            try fixture.hook("PreToolUse", conversation: "subagent", question)
            try expect(try fixture.session().sessionID, equals: "conversation", "the parent's document is started")

            try fixture.statusLine(state, ["subagents": subagents], at: 200)

            try expect(try fixture.session().status, equals: status, "\(state): nobody is asking any more")
        }
    }
}

/// The list of subagents is one more thing an unknown version may change, and
/// says nothing about the agent's own state.
func testAntigravitySubagentsItCannotReadDoNotCostTheStatus() throws {
    for unreadable in ["many", 3, [1], [["status": 7]], NSNull()] as [Any] {
        let fixture = try AntigravityFixture()
        defer { fixture.cleanUp() }

        try fixture.statusLine("working", ["subagents": unreadable])

        try expect(try fixture.session().status, equals: .working, "subagents: \(unreadable)")
    }
}

/// The CLI runs both scripts at once when a turn that just got its title asks
/// a question. A report that decided on what it read before the other one
/// saved would undo it, and one dated before it waited would be dropped.
func testAntigravityQuestionSurvivesAStatusLineReportItOverlaps() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }
    try fixture.statusLine("working")
    let payload = { (fields: [String: Any]) in try JSONSerialization.data(withJSONObject: fields) }
    let question = try payload(askQuestion.merging([
        "conversationId": "conversation",
        "cwd": "/tmp/project",
        "transcriptPath": antigravityTranscriptPath(surface: "antigravity-cli", conversation: "conversation"),
    ]) { $1 })
    let titled = try payload([
        "conversation_id": "conversation", "conversation_title": "A title", "agent_state": "tool_use", "cwd": "/tmp/project",
    ])

    let hook = fixture.processor
    let asked = DispatchGroup()
    let gate = TestOnceGate()
    let repository = StateRepository(directoryURL: fixture.directory, stateChangeNotifier: .standard, materializationObserver: {
        guard gate.consume() else { return }
        asked.enter()
        Thread.detachNewThread {
            try? hook.processHook(event: "PreToolUse", payload: question, environment: [:], processID: 4321)
            asked.leave()
        }
        // Past the next whole second, the precision documents are dated in.
        _ = asked.wait(timeout: .now() + 1.1)
    })
    try AntigravityEventProcessor(repository: repository)
        .processStatusLine(payload: titled, environment: [:], processID: 4321)
    try expect(asked.wait(timeout: .now() + 10), equals: .success, "the hook finishes")

    let session = try fixture.session()
    try expect(session.status, equals: .needsAttention, "the question is open")
    try expect(session.sessionTitle, equals: "A title", "and the title was not lost to it")
}

/// A subagent is a conversation of its own. Tracked, it would add a row and
/// its Stop would end the turn its parent is still running.
func testAntigravitySubagentHooksAreIgnored() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }
    try fixture.hook("PreInvocation")

    try fixture.hook("PreInvocation", conversation: "subagent", ["rootConversationId": "conversation"], at: 200)
    try fixture.hook("Stop", conversation: "subagent", ["rootConversationId": "conversation"], at: 300)

    let sessions = try fixture.sessions()
    try expect(sessions.map(\.sessionID), equals: ["conversation"], "only the top-level conversation has a row")
    try expect(sessions.first?.status, equals: .working, "the parent's turn is still running")
}

/// The Antigravity app and IDE read the same hooks file, and have no
/// terminal to show a session in.
func testAntigravityHooksFromOtherSurfacesAreIgnored() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }

    for surface in ["antigravity", "antigravity-ide"] {
        try fixture.hook("PreInvocation", [
            "transcriptPath": antigravityTranscriptPath(surface: surface, conversation: "conversation"),
        ])
    }
    try fixture.hook("PreInvocation", ["transcriptPath": NSNull()])

    try expect(try fixture.sessions().count, equals: 0, "only the CLI's conversations are tracked")
}

/// The status line payload carries the account's email address, plan and
/// quota; a hook carries the prompt. None of it belongs in a state document.
func testAntigravityDocumentsKeepNothingPrivate() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }

    try fixture.statusLine("working", ["conversation_title": "Fix the reaper"])
    try fixture.hook("PreToolUse", askQuestion, at: 200)

    let documents = try fixture.documents()
    try expect(documents.contains("Fix the reaper"), equals: true, "the document was written: \(documents)")
    for secret in ["someone@example.com", "Pro", "gemini-weekly", "nobody else should read", "questions"] {
        try expect(documents.contains(secret), equals: false, "\(secret) is not stored")
    }
}

/// The status line reruns for every token count and terminal resize. A
/// document that already says the same must keep its activity timestamp.
func testAntigravityUnchangedStatusLineDoesNotRewriteTheDocument() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }
    try fixture.statusLine("working", ["conversation_title": "Fix the reaper"])

    try fixture.statusLine("tool_use", ["conversation_title": "Fix the reaper"], at: 200)
    try expect(
        try fixture.session().updatedAt,
        equals: Date(timeIntervalSince1970: 100),
        "an unchanged report is not a new activity"
    )

    try fixture.statusLine("tool_use", at: 300)
    let untitled = try fixture.session()
    try expect(untitled.sessionTitle, equals: "Fix the reaper", "a report without a title keeps the known one")
    try expect(untitled.updatedAt, equals: Date(timeIntervalSince1970: 100), "and still changes nothing")

    try fixture.statusLine("idle", at: 400)
    try expect(try fixture.session().updatedAt, equals: Date(timeIntervalSince1970: 400), "a change is written")
}

/// The CLI may grow states this build has never seen; one of those says
/// nothing about whether the agent is working.
func testAntigravityUnknownAgentStateKeepsTheCurrentStatus() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }
    try fixture.statusLine("working")

    try fixture.statusLine("dreaming", at: 200)
    try expect(try fixture.session().status, equals: .working, "an unknown state changes nothing")

    try fixture.statusLine("dreaming", conversation: "other", at: 300)
    let other = try fixture.sessions().first { $0.sessionID == "other" }.unwrap(or: "no session for the new conversation")
    try expect(other.status, equals: .idle, "a new conversation in an unknown state starts idle")
}

/// In plan mode the turn ends on a plan that waits for the user's review.
/// Like a permission prompt, only the status line shows it.
func testAntigravityPlanAwaitingReviewNeedsAttention() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }
    try fixture.statusLine("working")
    try fixture.hook("Stop", at: 200)

    try fixture.statusLine("reviewing", at: 300)
    let waiting = try fixture.session()
    try expect(waiting.status, equals: .needsAttention, "a plan to review needs the user")
    try expect(waiting.attentionReason, equals: .turnComplete, "the turn is over, unlike under a permission prompt")

    try fixture.hook("PreInvocation", at: 400)
    try expect(try fixture.session().status, equals: .working, "the reviewed plan is carried out")
}

private let waysOfWaiting: [(name: String, start: (AntigravityFixture, String, Int32) throws -> Void)] = [
    ("approval", { try $0.statusLine("tool_use", conversation: $1, ["tool_confirmation_pending": true], processID: $2) }),
    ("plan", { try $0.statusLine("reviewing", conversation: $1, processID: $2) }),
    ("question", { try $0.hook("PreToolUse", conversation: $1, askQuestion, processID: $2) }),
]

/// One CLI is one row, and the conversation on screen has it. Whatever waits
/// in one the user has left stops asking until they are back.
func testAntigravityConversationLeftBehindStopsAskingForAttention() throws {
    for (name, wait) in waysOfWaiting {
        for successor in ["next", ""] {
            let fixture = try AntigravityFixture()
            defer { fixture.cleanUp() }
            try wait(fixture, "left behind", 4321)
            try wait(fixture, "another window", 8765)

            try fixture.statusLine("working", conversation: successor, at: 200)

            let sessions = try fixture.sessions()
            func session(_ conversation: String) -> AgentSession? { sessions.first { $0.sessionID == conversation } }
            try expect(session("left behind")?.status, equals: .idle, "\(name): nobody is looking at it")
            try expect(
                session("left behind")?.updatedAt,
                equals: Date(timeIntervalSince1970: 100),
                "\(name): which is no activity: the conversation on screen stays the fresher"
            )
            try expect(session("another window")?.status, equals: .needsAttention, "\(name): another CLI still waits")
        }
    }
}

/// The reaper keeps one session per process, and one that waits over one that
/// does not: were the conversation left behind still waiting, the row of the
/// one the user works in would go on every pass.
func testAntigravityConversationOnScreenKeepsItsRow() throws {
    for (name, wait) in waysOfWaiting {
        let fixture = try AntigravityFixture()
        defer { fixture.cleanUp() }
        let processID = getpid()
        let window = DetectedAgentProcess(
            tool: .antigravity, processID: processID,
            processIdentity: SystemProcessScanner.processIdentity(of: processID),
            cwd: "/tmp/project", terminal: TerminalContext(tty: "/dev/ttys001")
        )
        let reaper = ReaperService(repository: fixture.repository, now: { Date(timeIntervalSince1970: 300) })
        try wait(fixture, "left behind", processID)
        _ = try reaper.reap(detected: [window])
        try expect(try fixture.session().status, equals: .needsAttention, "\(name): it waits while it is on screen")

        try fixture.statusLine("working", conversation: "on screen", at: 200, processID: processID)
        for _ in 1...2 { _ = try reaper.reap(detected: [window]) }

        let sessions = try fixture.sessions()
        try expect(sessions.map(\.sessionID), equals: ["on screen"], "\(name): the row is the one the user works in")
        try expect(sessions.first?.status, equals: .working, "\(name): with its own status")
    }
}

/// The status line raises an approval or a plan again by itself. It cannot
/// tell a question, so a look at another conversation must not lose one.
/// Holds until the reaper's next pass, which keeps one document per process.
func testAntigravityQuestionIsBackWithItsConversation() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }
    try fixture.hook("PreToolUse", askQuestion)
    try fixture.statusLine("idle", conversation: "looked at", at: 200)

    try fixture.statusLine("tool_use", at: 300)

    let asking = try fixture.sessions().first { $0.sessionID == "conversation" }
    try expect(asking?.status, equals: .needsAttention, "the question is on screen again")
}

func testAntigravityStatesWithoutATurnAreIdle() throws {
    for state in ["idle", "error", "initializing", "authenticating"] {
        let fixture = try AntigravityFixture()
        defer { fixture.cleanUp() }
        try fixture.statusLine("working")

        try fixture.statusLine(state, at: 200)
        try expect(try fixture.session().status, equals: .idle, "\(state) is not a turn in progress")
    }
}

/// The CLI names the root conversation in every hook since 1.5.22; a hook
/// without one speaks for its own conversation.
func testAntigravityHookWithoutARootConversationIsTracked() throws {
    for root in [NSNull() as Any, ""] {
        let fixture = try AntigravityFixture()
        defer { fixture.cleanUp() }

        try fixture.hook("PreInvocation", ["rootConversationId": root])
        try expect(try fixture.session().status, equals: .working, "root \(root) is a conversation of its own")
    }
}

/// A status line shared with the user's own command runs Moonglade's script
/// inside a pipeline, where the script's parent is the shell the CLI started
/// for that command, gone milliseconds later, rather than the CLI. A
/// document naming that shell would be reaped as a dead session.
func testAntigravityReportFromInsideAPipelineNamesTheCLIProcess() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }
    // The shell under it names itself once it runs, so the process read
    // back is never a fork that still carries the CLI's image.
    let cli = try FakeAntigravityCLI(script: "/bin/sh -c 'echo $$; exec /bin/sleep 30' & wait")
    defer { cli.terminate() }

    try fixture.statusLine("working", processID: cli.reportedProcessID)
    try expect(try fixture.session().pid, equals: cli.processID, "status line: the CLI above the reporting process")

    try fixture.hook("PreToolUse", askQuestion, at: 200, processID: cli.reportedProcessID)
    try expect(try fixture.session().pid, equals: cli.processID, "hook: the CLI above the reporting process")
}

/// With the shared server on, hooks run in the server rather than in the
/// window that shows the conversation. The window that started the server is
/// its parent, and its terminal is in the server's environment, but neither
/// says anything about the conversation.
func testAntigravityHookFromTheSharedServerKeepsTheWindowOnRecord() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }
    let starter = try FakeAntigravityCLI(
        script: "\"$0\" server & wait",
        serverScript: "/bin/sh -c 'echo $$; exec /bin/sleep 30' & wait"
    )
    defer { starter.terminate() }
    let window = try FakeAntigravityCLI(script: "/bin/sh -c 'echo $$; exec /bin/sleep 30' & wait")
    defer { window.terminate() }
    let starterTerminal = [
        "TMUX_PANE": "%7", "TERM_PROGRAM": "iTerm.app", "__CFBundleIdentifier": "com.googlecode.iterm2",
    ]

    try fixture.hook("PreInvocation", environment: starterTerminal, processID: starter.reportedProcessID)
    let unplaced = try fixture.session()
    try expect(unplaced.pid, equals: starter.reportedProcessID, "with no window on record, none is claimed")
    try expect(unplaced.terminal.tmuxPane, equals: nil, "nor is the pane of the window that started the server")
    try expect(unplaced.terminal.hostBundleIdentifier, equals: nil, "or the app it runs in")

    try fixture.statusLine("working", ["conversation_title": "Fix the reaper"], at: 200, processID: window.reportedProcessID)
    try expect(try fixture.session().pid, equals: window.processID, "the status line names the window")
    // A report that changes nothing is not written, so the window's turn ends
    // and starts again.
    for (event, seconds) in [("Stop", 240.0), ("PreInvocation", 250.0)] {
        try fixture.hook(
            event, at: seconds,
            environment: ["__CFBundleIdentifier": "com.mitchellh.ghostty"], processID: window.reportedProcessID
        )
    }

    try fixture.hook("Stop", at: 300, environment: starterTerminal, processID: starter.reportedProcessID)
    let session = try fixture.session()
    try expect(session.status, equals: .idle, "the hook still moves the status")
    try expect(session.pid, equals: window.processID, "the window stays on record")
    try expect(session.terminal.tmuxPane, equals: nil, "without the pane of the one that started the server")
    try expect(session.terminal.termProgram, equals: nil, "or its terminal app")
    try expect(session.terminal.hostBundleIdentifier, equals: "com.mitchellh.ghostty", "the window's own app is kept")
}

func testKillNeverEndsAntigravitysSharedServer() throws {
    // Until the reaper binds it to its window, a document holds the PID and
    // the valid identity of the server every window shares.
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }
    let starter = try FakeAntigravityCLI(script: "\"$0\" server & wait", serverScript: "echo $$; /bin/sleep 30 & wait")
    defer { starter.terminate() }
    let server = starter.reportedProcessID
    try fixture.hook("PreInvocation", processID: server)
    let session = try fixture.session()
    try expect(session.pid, equals: server, "the server is on record")
    let identity = try SystemProcessScanner.processIdentity(of: server).unwrap(or: "the server is not running")

    do {
        try TerminationService.terminate(session, gracePeriod: 0.2)
        throw TestFailure.expectation("the shared server was killed with one session")
    } catch let error as TerminationError {
        try expect(error, equals: .signalFailed(pid: server, underlyingErrno: EPERM), "refused before any signal")
    }
    try expect(SystemProcessScanner.processIdentity(of: server), equals: identity, "the server is still running")
}

/// Selecting a row returns to the pane these name, and Kill refuses a process
/// it cannot tell from a later one with the same PID.
func testAntigravityHookRecordsTheTerminalAndProcessOfTheCLI() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let agy = directory.appendingPathComponent("agy")
    try FileManager.default.createSymbolicLink(at: agy, withDestinationURL: URL(fileURLWithPath: "/bin/bash"))
    let cli = try startProcessUnderPseudoTerminal(agy.path, reportingTo: directory)
    defer {
        kill(cli.processID, SIGTERM)
        cli.host.terminate()
    }

    try fixture.hook(
        "PreInvocation",
        environment: ["TERM_PROGRAM": "tmux", "TMUX": "/tmp/tmux-501/default,1,0", "TMUX_PANE": "%7"],
        processID: cli.processID
    )

    let session = try fixture.session()
    try expect(session.terminal.termProgram, equals: "tmux", "terminal app")
    try expect(session.terminal.tmuxPane, equals: "%7", "pane")
    try expect(session.terminal.tmuxSocketPath, equals: "/tmp/tmux-501/default", "tmux server")
    try expect(session.terminal.tty, equals: cli.tty, "the CLI's controlling terminal")
    let identity = try SystemProcessScanner.processIdentity(of: cli.processID).unwrap(or: "the CLI is not running")
    try expect(session.processIdentity, equals: identity, "the CLI's process, by PID and start time")
}

/// The status line names the directory the CLI runs in, which is the one the
/// process scanner sees; a hook's working directory must not replace it.
func testAntigravityHookKeepsTheRecordedWorkingDirectory() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }
    try fixture.statusLine("idle")

    try fixture.hook("PreInvocation", ["cwd": "/tmp/project/packages/api"], at: 200)

    try expect(try fixture.session().cwd, equals: "/tmp/project", "the recorded directory is kept")
}

func testAntigravityHookWithoutAWorkspaceUsesItsFirstWorkspacePath() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }

    try fixture.hook("PreInvocation", ["cwd": "", "workspacePaths": ["/tmp/workspace", "/tmp/other"]])

    try expect(try fixture.session().cwd, equals: "/tmp/workspace", "the first workspace stands in")
}

func testAntigravityPayloadsAreTreatedAsUntrustedInput() throws {
    let fixture = try AntigravityFixture()
    defer { fixture.cleanUp() }

    do {
        try fixture.statusLine("working", ["cwd": "relative/path"])
        throw TestFailure.expectation("a relative working directory was accepted")
    } catch let error as AntigravityEventError {
        try expect(error, equals: .invalidWorkingDirectory, "status line working directory")
    }
    do {
        try fixture.hook("PreInvocation", ["cwd": "", "workspacePaths": []])
        throw TestFailure.expectation("a hook without any directory was accepted")
    } catch let error as AntigravityEventError {
        try expect(error, equals: .invalidWorkingDirectory, "hook working directory")
    }
    for event in ["PostToolUse", "SessionStart", "../../etc/passwd"] {
        do {
            try fixture.hook(event)
            throw TestFailure.expectation("\(event) was accepted")
        } catch let error as AntigravityEventError {
            try expect(error, equals: .unsupportedEvent(event), "unsupported event")
        }
    }
    do {
        try fixture.hook("PreToolUse", ["toolCall": ["name": "run_command"]])
        throw TestFailure.expectation("a tool that is not a question was accepted")
    } catch let error as AntigravityEventError {
        try expect(error, equals: .unsupportedEvent("PreToolUse"), "only a question is tracked")
    }
    for malformed in ["", "[]", #"{"cwd":"/tmp/project","conversation_id":7}"#, #"{"conversation_id":"c"}"#] {
        do {
            try fixture.processor.processStatusLine(payload: Data(malformed.utf8), environment: [:], processID: 4321)
            throw TestFailure.expectation("malformed status line payload was accepted: \(malformed)")
        } catch is DecodingError {}
    }
    try expect(try fixture.sessions().count, equals: 0, "nothing rejected left a document behind")

    for runaway in [String(repeating: "t", count: 5_000), "t" + String(repeating: "\u{301}", count: 5_000)] {
        try fixture.statusLine("idle", ["conversation_title": runaway])
        try expect(try fixture.session().sessionTitle?.unicodeScalars.count, equals: 512, "a runaway title is cut")
    }
}

/// Antigravity reads a hook's stdout as its decision, strictly: an unknown key
/// voids the answer. `{}` lets a model call or a stop go ahead, but before
/// 1.5.30 it denied a tool call, which would have refused every question.
func testAntigravityHookWrapperDecidesNothing() throws {
    let answers = [("PreInvocation", "{}"), ("PreToolUse", #"{"decision":"allow"}"#), ("Stop", "{}")]
    for (event, answer) in answers {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let status = try runHookWrapper(
            try BundledResources.antigravityHookScriptURL,
            arguments: [event],
            standardInput: Data(#"{"conversationId":"abc"}"#.utf8),
            in: directory
        )

        try expect(status, equals: 0, "\(event): wrapper exit status")
        try expect(
            try capturedHookFile("args", in: directory),
            equals: "hook antigravity \(event) --pid \(getpid())",
            "the wrapper passes the event and the CLI's PID"
        )
        try expect(try capturedHookFile("payload", in: directory), equals: #"{"conversationId":"abc"}"#, "\(event): payload")
        try expect(try capturedHookFile("stdout", in: directory), equals: answer, "\(event): answer")
    }
}

/// Antigravity draws whatever the status line command prints.
func testAntigravityStatusLineWrapperPrintsNothing() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let status = try runHookWrapper(
        try BundledResources.antigravityStatusLineScriptURL,
        arguments: [],
        standardInput: Data(#"{"agent_state":"idle"}"#.utf8),
        in: directory
    )

    try expect(status, equals: 0, "wrapper exit status")
    try expect(
        try capturedHookFile("args", in: directory),
        equals: "hook antigravity-statusline --pid \(getpid())",
        "the wrapper passes the CLI's PID"
    )
    try expect(try capturedHookFile("payload", in: directory), equals: #"{"agent_state":"idle"}"#, "payload")
    try expect(try capturedHookFile("stdout", in: directory), equals: "", "nothing is drawn in the status line")
}

/// The captures are taken with `MOONGLADE_DEMO=1`, whose rows stay as published.
func testDemoAntigravityVariantAddsARowToTheCaptureDemo() throws {
    let variant = ["MOONGLADE_DEMO": "antigravity"]
    try expect(DemoWorkspace.isEnabled(in: variant), equals: true, "the variant is a demo")
    try expect(DemoWorkspace.showsAntigravity(in: variant), equals: true, "and asks for the row")
    try expect(DemoWorkspace.showsAntigravity(in: ["MOONGLADE_DEMO": "1"]), equals: false, "the capture demo does not")
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let workspace = DemoWorkspace(rootURL: root)
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    let captured = try workspace.seed(now: now).map(\.tool)
    try expect(captured.contains(.antigravity), equals: false, "the capture demo's rows are unchanged")
    try expect(try workspace.seed(now: now, showsAntigravity: true).map(\.tool), equals: captured + [.antigravity], "one row more")
}

func testCLIParsesAntigravityHookCommands() throws {
    try expect(
        try CLICommand.parse(arguments: ["hook", "antigravity", "Stop", "--pid", "12"]),
        equals: .antigravityHook(event: "Stop", processID: 12),
        "hook command"
    )
    try expect(
        try CLICommand.parse(arguments: ["hook", "antigravity-statusline", "--pid", "12"]),
        equals: .antigravityStatusLine(processID: 12),
        "status line command"
    )
    for invalid in [["hook", "antigravity", "--pid", "12"], ["hook", "antigravity-statusline", "--pid", "twelve"]] {
        do {
            _ = try CLICommand.parse(arguments: invalid)
            throw TestFailure.expectation("\(invalid) was accepted")
        } catch is CLIError {}
    }
}

/// The CLI installs as `agy`, and Homebrew's wrapper runs it from a binary
/// named `antigravity`. Its shared server hosts conversations for every
/// window and is none itself.
func testAgentToolClassifiesTheAntigravityCLIButNotItsSharedServer() throws {
    let installed = SystemProcessScanner.agentTool(of: ProcessCommand(
        executablePath: "/Users/someone/.local/bin/agy",
        leadingArguments: ["agy", "--model", "gemini"]
    ))
    try expect(installed?.tool, equals: .antigravity, "agy is Antigravity's CLI")
    let brewed = SystemProcessScanner.agentTool(of: ProcessCommand(
        executablePath: "/opt/homebrew/Caskroom/antigravity-cli/1.6.0/antigravity",
        leadingArguments: ["/opt/homebrew/Caskroom/antigravity-cli/1.6.0/antigravity"]
    ))
    try expect(brewed?.tool, equals: .antigravity, "Homebrew's binary is the same CLI")
    let server = SystemProcessScanner.agentTool(of: ProcessCommand(
        executablePath: "/Users/someone/.local/bin/agy",
        leadingArguments: ["/Users/someone/.local/bin/agy", "--log-file=/tmp/cli-server.log", "server", "run"]
    ))
    try expect(server == nil, equals: true, "the shared server is not a session")
}

/// Antigravity leaves the terminal title alone, so Ghostty shows the command
/// the user typed: `agy`, not the tool's name.
func testGhosttyMatcherReadsAgyAsTheAntigravityCommand() throws {
    let process = DetectedAgentProcess(
        tool: .antigravity, processID: 301, cwd: "/tmp/safety-project",
        terminal: TerminalContext(termProgram: "ghostty"), elapsedSeconds: 10
    )

    let match = GhosttySessionMatcher.match(processes: [process], terminals: [
        GhosttyTerminal(id: "editor", name: "nvim notes.md", cwd: process.cwd),
        GhosttyTerminal(id: "agent", name: "agy --model gemini", cwd: process.cwd),
    ])

    try expect(match.processes.first?.terminal.ghosttyTerminalID, equals: "agent", "the pane running agy is the agent's")
    try expect(match.identifiedTerminalIDs.values.contains("agent"), equals: true, "a title naming the command is identity")
}
