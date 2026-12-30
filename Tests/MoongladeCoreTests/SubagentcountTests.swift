import Foundation

import MoongladeCore

// The subagents a session has running (#27): the count follows the agent's own
// events, and whatever they leave unproven leaves the count too.

private let sessionID = "delegating"
private let agentPID: Int32 = 4321

private func withSubagentTestRepository(_ body: (StateRepository) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(StateRepository(directoryURL: directory.appendingPathComponent("state", isDirectory: true)))
}

/// Runs one Claude hook. An `agent` is the subagent the event belongs to, or
/// one of Claude Code's own helpers when its `type` is empty.
private func claudeHook(
    _ event: String,
    agent: String? = nil,
    type: String = "Explore",
    extra: String = "",
    processID: Int32 = agentPID,
    at time: TimeInterval = 100,
    in repository: StateRepository
) throws {
    let agentFields = agent.map { #","agent_id":"\#($0)","agent_type":"\#(type)""# } ?? ""
    try ClaudeHookProcessor(repository: repository).process(
        event: event,
        payload: Data(#"{"session_id":"\#(sessionID)","cwd":"/tmp/project"\#(agentFields)\#(extra)}"#.utf8),
        environment: [:],
        processID: processID,
        now: Date(timeIntervalSince1970: time)
    )
}

private func onlySession(in repository: StateRepository) throws -> AgentSession {
    let sessions = try repository.loadSessions()
    try expect(sessions.count, equals: 1, "one row for the whole delegation")
    return sessions[0]
}

private func expectSubagents(_ expected: Int, in repository: StateRepository, _ message: String) throws {
    try expect(try onlySession(in: repository).runningSubagentCount, equals: expected, message)
}

func testStateDocumentCarriesRunningSubagentsOptionally() throws {
    let document = String(decoding: validStateJSON(sessionID: "root", status: "working"), as: UTF8.self)
    let counted = document.replacingOccurrences(
        of: #""schema_version": 1,"#,
        with: #""schema_version": 1, "running_subagents": ["a", "b"],"#
    )

    let session = try AgentSession.decode(from: Data(counted.utf8))
    let silent = try AgentSession.decode(from: Data(document.utf8))

    try expect(session.runningSubagentCount, equals: 2, "both subagents")
    try expect(silent.runningSubagentCount, equals: 0, "a document without the field")
    try expect(silent.status, equals: .working, "which decodes as before")
}

func testClaudeSubagentsCountFromTheirStartToTheirStop() throws {
    try withSubagentTestRepository { repository in
        try claudeHook("UserPromptSubmit", in: repository)
        try claudeHook("SubagentStart", agent: "worker", in: repository)
        try claudeHook("SubagentStart", agent: "tester", in: repository)
        try expectSubagents(2, in: repository, "two started")

        try claudeHook("SubagentStop", agent: "worker", in: repository)
        try expectSubagents(1, in: repository, "one left")
        try claudeHook("SubagentStart", agent: "worker", in: repository)
        try expectSubagents(2, in: repository, "a resumed subagent keeps its ID and counts again")

        try claudeHook("SubagentStop", agent: "worker", in: repository)
        try claudeHook("SubagentStop", agent: "tester", in: repository)
        try expectSubagents(0, in: repository, "none left")
        try expect(try onlySession(in: repository).runningSubagents, equals: nil, "an empty list is no list")
    }
}

func testClaudeSubagentEventsThatProveNothingLeaveTheCountAlone() throws {
    try withSubagentTestRepository { repository in
        try claudeHook("UserPromptSubmit", in: repository)
        try claudeHook("SubagentStart", agent: "worker", in: repository)

        try claudeHook("SubagentStart", agent: "worker", in: repository)
        try expectSubagents(1, in: repository, "a repeated start")
        try claudeHook("SubagentStop", agent: "prompt-suggestion", type: "", in: repository)
        try expectSubagents(1, in: repository, "the stop of one of Claude Code's own helpers")
        try claudeHook("SubagentStart", agent: "helper", type: "", in: repository)
        try claudeHook("PostToolUse", agent: "helper", type: "", in: repository)
        try expectSubagents(1, in: repository, "a helper is not a subagent")
        try claudeHook("SubagentStart", in: repository)
        try claudeHook("SubagentStart", agent: "", in: repository)
        try claudeHook("SubagentStart", agent: String(repeating: "a", count: 129), in: repository)
        try expectSubagents(1, in: repository, "a start that names nobody, or nothing that can be an ID")
    }
}

/// A subagent's start and stop say nothing about whether the main conversation
/// works, waits or is blocked, nor when it last did.
func testClaudeSubagentEventsChangeNothingButTheCount() throws {
    let states: [(event: String, extra: String, status: SessionStatus)] = [
        ("UserPromptSubmit", "", .working),
        ("Stop", "", .idle),
        ("Notification", #","notification_type":"permission_prompt""#, .needsAttention),
    ]
    for state in states {
        // An API error ends a subagent with StopFailure in place of SubagentStop.
        for end in ["SubagentStop", "StopFailure"] {
            try withSubagentTestRepository { repository in
                try claudeHook(state.event, extra: state.extra, at: 100, in: repository)
                let before = try onlySession(in: repository)

                try claudeHook("SubagentStart", agent: "worker", at: 200, in: repository)
                let during = try onlySession(in: repository)
                try claudeHook(end, agent: "worker", at: 300, in: repository)

                try expect(during.status, equals: state.status, "\(state.status) while the subagent runs")
                try expect(during.attentionReason, equals: before.attentionReason, "its reason")
                try expect(during.updatedAt, equals: before.updatedAt, "its last activity")
                try expect(during.runningSubagentCount, equals: 1, "the count")
                try expect(try onlySession(in: repository), equals: before, "\(end) while \(state.status) leaves the document as it was")
            }
        }
    }
}

func testClaudeSubagentStartCreatesNoSession() throws {
    try withSubagentTestRepository { repository in
        try claudeHook("SubagentStart", agent: "worker", in: repository)
        try expect(try repository.loadSessions(), equals: [], "a subagent is not a session")
    }
}

/// Claude Code starts several subagents at once and runs their hooks as
/// parallel processes.
func testClaudeSubagentsStartedTogetherAreAllCounted() throws {
    try withSubagentTestRepository { repository in
        try claudeHook("UserPromptSubmit", in: repository)
        let failures = TestCounter()
        DispatchQueue.concurrentPerform(iterations: 16) { index in
            do {
                try claudeHook("SubagentStart", agent: "worker-\(index)", in: repository)
            } catch {
                failures.increment()
            }
        }
        try expect(failures.read(), equals: 0, "every hook ran")
        try expectSubagents(16, in: repository, "no start overwrote another")
    }
}

/// A hook reads the state directory before it takes the lock. What a subagent
/// did in between must survive the document that hook then writes.
func testAClaudeHookKeepsASubagentStartedWhileItRan() throws {
    try withSubagentTestRepository { repository in
        try claudeHook("UserPromptSubmit", in: repository)
        let gate = TestOnceGate()
        let slow = StateRepository(
            directoryURL: repository.directoryURL,
            stateChangeNotifier: .standard,
            materializationObserver: {
                guard gate.consume() else { return }
                try? claudeHook("SubagentStart", agent: "worker", in: repository)
            }
        )

        try claudeHook("PostToolUse", at: 200, in: slow)

        try expectSubagents(1, in: repository, "the subagent started in between")
        try expect(try onlySession(in: repository).updatedAt, equals: Date(timeIntervalSince1970: 200), "and the hook's write")
    }
}

/// Hooks can reach the lock out of order. The later event keeps its status, but
/// the earlier one still knows about its subagent.
func testAnOvertakenClaudeHookStillReportsItsSubagent() throws {
    try withSubagentTestRepository { repository in
        try claudeHook("Notification", extra: #","notification_type":"permission_prompt""#, at: 200, in: repository)

        try claudeHook("PostToolUse", agent: "worker", at: 100, in: repository)

        let session = try onlySession(in: repository)
        try expect(session.status, equals: .needsAttention, "the later event's status")
        try expect(session.updatedAt, equals: Date(timeIntervalSince1970: 200), "and time")
        try expect(session.runningSubagentCount, equals: 1, "the earlier event's subagent")

        try claudeHook("StopFailure", agent: "worker", at: 150, in: repository)
        try expectSubagents(0, in: repository, "and its end")
    }
}

/// `Stop` lists what the session still has in flight. A subagent missing from
/// it ended without saying so: cancelled, or its hook was lost.
func testClaudeStopKeepsOnlySubagentsStillInFlight() throws {
    try withSubagentTestRepository { repository in
        try claudeHook("UserPromptSubmit", in: repository)
        for agent in ["background", "cancelled", "queued", "teammate"] {
            try claudeHook("SubagentStart", agent: agent, in: repository)
        }

        try claudeHook("Stop", extra: #"""
        ,"background_tasks":[
            {"id":"background","type":"subagent","status":"running","description":"d","agent_type":"Explore"},
            {"id":"unseen","type":"subagent","status":"running","description":"d","agent_type":"web-fetch"},
            {"id":"queued","type":"subagent","status":"pending","description":"d","agent_type":"Explore"},
            {"id":"teammate","type":"teammate","status":"running","description":"d"},
            {"id":"build","type":"shell","status":"running","description":"d","command":"make"}
        ]
        """#, at: 200, in: repository)

        let session = try onlySession(in: repository)
        try expect(session.runningSubagents, equals: ["background"], "only the subagent at work: a teammate is listed while idle too")
        try expect(session.status, equals: .idle, "a session at its prompt still reads as waiting")
    }
}

/// Older versions of Claude Code send no list, and one that cannot be read
/// proves nothing. The turn ends either way.
func testClaudeStopWithoutAReadableListDropsTheCount() throws {
    for extra in ["", #","background_tasks":"none""#, #","background_tasks":[{"id":7}]"#] {
        try withSubagentTestRepository { repository in
            try claudeHook("UserPromptSubmit", in: repository)
            try claudeHook("SubagentStart", agent: "worker", in: repository)

            try claudeHook("Stop", extra: extra, at: 200, in: repository)

            let session = try onlySession(in: repository)
            try expect(session.runningSubagentCount, equals: 0, "no proof, no count: \(extra)")
            try expect(session.status, equals: .idle, "the turn ended: \(extra)")
        }
    }
}

/// The built-in web-fetch subagent runs the user's tool hooks, but reports its
/// start and end only to hooks from managed settings, so nothing would ever take
/// it out of the count again.
func testClaudeWebFetchSubagentsAreNotCounted() throws {
    for event in ["PostToolUse", "PostToolUseFailure"] {
        try withSubagentTestRepository { repository in
            try claudeHook("Stop", in: repository)
            for page in 1...6 {
                try claudeHook(event, agent: "page-\(page)", type: "web-fetch", at: 200, in: repository)
            }
            try expectSubagents(0, in: repository, "\(event) of six pages")
            try expect(try onlySession(in: repository).status, equals: .working, "\(event) still says the session works")

            try claudeHook(event, agent: "worker", type: "web-fetcher", at: 300, in: repository)
            try expectSubagents(1, in: repository, "a subagent of the user's own with a similar name")
        }
    }
}

/// A foreground subagent of a background one is in no list, so the main
/// conversation's Stop drops it. Its next tool call proves it runs.
func testAClaudeSubagentsToolCallProvesItRuns() throws {
    for event in ["PostToolUse", "PostToolUseFailure"] {
        try withSubagentTestRepository { repository in
            try claudeHook("UserPromptSubmit", in: repository)
            try claudeHook("SubagentStart", agent: "nested", in: repository)
            try claudeHook("Stop", extra: #","background_tasks":[]"#, at: 200, in: repository)
            try expectSubagents(0, in: repository, "in no list")

            try claudeHook(event, agent: "nested", at: 300, in: repository)
            try expectSubagents(1, in: repository, "\(event) proves it runs")
        }
    }
}

/// An API error ends a subagent with StopFailure in place of SubagentStop.
func testAClaudeSubagentsAPIErrorEndsOnlyThatSubagent() throws {
    try withSubagentTestRepository { repository in
        try claudeHook("UserPromptSubmit", in: repository)
        try claudeHook("SubagentStart", agent: "failing", in: repository)
        try claudeHook("SubagentStart", agent: "other", in: repository)

        try claudeHook("StopFailure", agent: "failing", at: 200, in: repository)
        try expect(try onlySession(in: repository).runningSubagents, equals: ["other"], "only the one that failed")

        try claudeHook("StopFailure", at: 300, in: repository)
        try expectSubagents(1, in: repository, "the main conversation's own error ends no subagent")
        try claudeHook("UserPromptSubmit", at: 400, in: repository)
        try expectSubagents(1, in: repository, "nor does a prompt, which a subagent reporting back also sends")
    }
}

/// Claude Code sends the idle nudge only when no background agent runs.
func testClaudeIdlePromptDropsTheCount() throws {
    try withSubagentTestRepository { repository in
        try claudeHook("UserPromptSubmit", in: repository)
        try claudeHook("SubagentStart", agent: "interrupted", in: repository)

        try claudeHook("Notification", extra: #","notification_type":"idle_prompt""#, at: 200, in: repository)

        try expectSubagents(0, in: repository, "nothing runs behind an idle prompt")
    }
}

/// Subagents die with the process that ran them.
func testAResumedClaudeSessionStartsWithoutSubagents() throws {
    try withSubagentTestRepository { repository in
        try claudeHook("UserPromptSubmit", in: repository)
        try claudeHook("SubagentStart", agent: "worker", in: repository)

        try claudeHook("SessionStart", processID: 9876, at: 200, in: repository)
        try expectSubagents(0, in: repository, "the session goes on in another process")
        try claudeHook("SubagentStart", agent: "late", in: repository)
        try claudeHook("PostToolUse", agent: "late", at: 150, in: repository)
        try expectSubagents(0, in: repository, "a late hook of the process that left")
    }
    try withSubagentTestRepository { repository in
        let recycled = ProcessInfo.processInfo.processIdentifier
        try repository.save(AgentSession(
            tool: .claude,
            sessionID: sessionID,
            pid: recycled,
            processIdentity: ProcessIdentity(processID: recycled, kernelStartTimeMicroseconds: 1),
            status: .working,
            cwd: "/tmp/project",
            startedAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 100),
            runningSubagents: ["worker"]
        ))
        try claudeHook("SessionStart", processID: recycled, at: 200, in: repository)
        try expectSubagents(0, in: repository, "nor does a recycled PID inherit them")
    }
}

func testRunningSubagentsAreBounded() throws {
    try withSubagentTestRepository { repository in
        try claudeHook("UserPromptSubmit", in: repository)
        for index in 0..<(SubagentChange.maximumRunning + 1) {
            try claudeHook("SubagentStart", agent: "worker-\(index)", in: repository)
        }
        let running = try onlySession(in: repository).runningSubagents
        try expect(running?.count, equals: SubagentChange.maximumRunning, "the list stops growing")
        try expect(running?.first, equals: "worker-1", "at the cost of the oldest")
    }
}

/// OpenCode's documents record its background service, and the reaper rebinds
/// them to the window that shows the session. When the service goes away its
/// subagents go too, whatever the window still shows.
func testReboundSessionLosesItsSubagentsWithTheServiceThatRanThem() throws {
    let service = Process()
    service.executableURL = URL(fileURLWithPath: "/bin/sleep")
    service.arguments = ["30"]
    try service.run()
    defer { if service.isRunning { service.terminate() } }
    let window = DetectedAgentProcess(
        tool: .opencode,
        processID: getpid(),
        cwd: "/tmp/oc-project",
        terminal: TerminalContext(tty: "/dev/ttys001")
    )
    func subagents(updatedAt: Date, afterRebinding body: () throws -> Void = {}) throws -> Int {
        var count = 0
        try withSubagentTestRepository { repository in
            try repository.save(AgentSession(
                tool: .opencode, sessionID: "manager", pid: service.processIdentifier, status: .working,
                cwd: "/tmp/oc-project", startedAt: updatedAt, updatedAt: updatedAt,
                runningSubagents: ["worker", "tester"]
            ))
            _ = try ReaperService(repository: repository).reap(detected: [window])
            try body()
            let session = try onlySession(in: repository)
            try expect(session.pid, equals: getpid(), "the session belongs to its window")
            count = session.runningSubagentCount
        }
        return count
    }

    try expect(try subagents(updatedAt: Date()), equals: 2, "the service runs them")
    try expect(
        try subagents(updatedAt: Date(timeIntervalSinceNow: -3_600)),
        equals: 0,
        "a service younger than the document never ran them"
    )
    try expect(
        try subagents(updatedAt: Date()) {
            service.terminate()
            service.waitUntilExit()
        },
        equals: 0,
        "the service ended and took them along"
    )
}

func testSubagentCountReadsInTheSingularAndThePlural() throws {
    try expect(SubagentCountFormatter.string(for: 1), equals: "1 subagent", "one")
    try expect(SubagentCountFormatter.string(for: 2), equals: "2 subagents", "several")
}

func testSessionRowLabelMentionsRunningSubagents() throws {
    func label(_ subagents: Int, requests: Int = 0) -> String {
        SessionAccessibility.rowLabel(
            tool: .claude, title: "my-repo", status: .waiting, elapsed: "5m",
            runningSubagents: subagents,
            pendingPermissionRequests: requests
        )
    }
    try expect(label(0), equals: "Claude Code, my-repo, waiting, 5m", "none")
    try expect(label(1), equals: "Claude Code, my-repo, waiting, 5m, 1 subagent running", "one")
    try expect(
        label(2, requests: 1),
        equals: "Claude Code, my-repo, waiting, 5m, 2 subagents running, 1 permission request pending",
        "what waits for an answer is said last"
    )
}

func testDemoSubagentsVariantIsSeparateFromTheCaptureDemo() throws {
    let capture = ["MOONGLADE_DEMO": "1"]
    let subagents = ["MOONGLADE_DEMO": "subagents"]
    try expect(DemoWorkspace.showsSubagents(in: capture), equals: false, "the published captures' demo is unchanged")
    try expect(DemoWorkspace.showsSubagents(in: subagents), equals: true, "the variant shows them")
    try expect(DemoWorkspace.isEnabled(in: subagents), equals: true, "and is still a demo")

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    func counts(showsSubagents: Bool) throws -> [Int] {
        let workspace = DemoWorkspace(rootURL: root.appendingPathComponent("\(showsSubagents)"))
        try workspace.seed(now: Date(), showsSubagents: showsSubagents)
        return try StateRepository(directoryURL: workspace.stateDirectoryURL).loadSessions()
            .map(\.runningSubagentCount).filter { $0 > 0 }.sorted()
    }
    try expect(try counts(showsSubagents: false), equals: [], "the default demo delegates nothing")
    try expect(try counts(showsSubagents: true), equals: [1, 2], "one row of each wording")
}
