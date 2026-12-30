import Foundation
import MoongladeCore

// MARK: - The host app in state documents

private let hostEnvironment = [
    "TERM_PROGRAM": "ghostty",
    "__CFBundleIdentifier": "xyz.goatty.mac",
]

/// What a tmux pane inherits: tmux names itself in TERM_PROGRAM and passes on
/// the identifier of whatever app started its server.
private let tmuxEnvironment = hostEnvironment.merging(["TERM_PROGRAM": "tmux"]) { $1 }

private func withStateRepository(_ body: (StateRepository) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(StateRepository(directoryURL: directory, stateChangeNotifier: isolatedStateChangeNotifier()))
}

private func onlySession(in repository: StateRepository) throws -> AgentSession {
    try repository.loadSessions().first.unwrap(or: "the session disappeared")
}

func testTheHostAppIsRecordedWithoutChangingTheSchema() throws {
    let terminal = TerminalContext().mergingEnvironment(hostEnvironment)
    try expect(terminal.termProgram, equals: "ghostty", "TERM_PROGRAM stays what the environment says")
    try expect(terminal.hostBundleIdentifier, equals: "xyz.goatty.mac", "the app is told apart by its identifier")

    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let data = try encoder.encode(hostedSession(terminal))
    let document = String(decoding: data, as: UTF8.self)
    try expect(document.contains(#""host_bundle_id":"xyz.goatty.mac""#), equals: true, "schema key")
    try expect(try AgentSession.decode(from: data).terminal, equals: terminal, "the identifier round-trips")
    try expect(try AgentSession.decode(from: data).schemaVersion, equals: 1, "schema version")

    let old = try JSONDecoder().decode(TerminalContext.self, from: Data(#"{"term_program":"ghostty"}"#.utf8))
    try expect(old.hostBundleIdentifier, equals: nil, "older documents decode without a host")
}

func testTheHostAppIsNeverRecordedUnderTmux() throws {
    try expect(
        TerminalContext().mergingEnvironment(tmuxEnvironment).hostBundleIdentifier, equals: nil,
        "a tmux server passes on the identifier of whatever started it"
    )
    try expect(
        TerminalContext(hostBundleIdentifier: "xyz.goatty.mac").mergingEnvironment(["TERM_PROGRAM": "ghostty"])
            .hostBundleIdentifier,
        equals: nil,
        "an identifier the current environment does not carry is not kept"
    )
}

func testHooksRecordTheHostApp() throws {
    for (environment, expected) in [(hostEnvironment, "xyz.goatty.mac"), (tmuxEnvironment, nil)] as [([String: String], String?)] {
        try withStateRepository { repository in
            try ClaudeHookProcessor(repository: repository).process(
                event: "SessionStart",
                payload: Data(#"{"session_id":"hosted-claude","cwd":"/tmp/project"}"#.utf8),
                environment: environment,
                processID: Int32(getpid())
            )
            try expect(onlySession(in: repository).terminal.hostBundleIdentifier, equals: expected, "Claude hook")
        }
        try withStateRepository { repository in
            try CodexNotifyProcessor(repository: repository).process(
                payload: Data(#"{"type":"agent-turn-complete","thread-id":"hosted-codex","cwd":"/tmp/project"}"#.utf8),
                processID: Int32(getpid()),
                environment: environment
            )
            try expect(onlySession(in: repository).terminal.hostBundleIdentifier, equals: expected, "Codex notify")
        }
    }
}

func testPluginsRecordTheHostApp() throws {
    for (name, write) in [("OpenCode", openCodeSessionWritten), ("Pi", piSessionWritten)] {
        let hosted = try write(hostEnvironment).terminal
        try expect(hosted.termProgram, equals: "ghostty", "\(name) keeps TERM_PROGRAM as it is")
        try expect(hosted.hostBundleIdentifier, equals: "xyz.goatty.mac", "\(name) records the app")
        try expect(try write(tmuxEnvironment).terminal.hostBundleIdentifier, equals: nil, "\(name) under tmux")
        try expect(try write([:]).terminal.hostBundleIdentifier, equals: nil, "\(name) with no app")
    }
}

func testARolloutKeepsTheHostAppOfTheSameProcessOnly() throws {
    try withStateRepository { repository in
        let identity = try SystemProcessScanner.processIdentity(of: getpid()).unwrap(or: "no own identity")
        func rollout(_ identity: ProcessIdentity, at time: TimeInterval) -> AgentSession {
            AgentSession(
                tool: .codex, sessionID: "hosted-rollout", pid: identity.processID, processIdentity: identity,
                status: .working, cwd: "/tmp/project",
                startedAt: Date(timeIntervalSince1970: 1_000), updatedAt: Date(timeIntervalSince1970: time)
            )
        }
        try CodexNotifyProcessor(repository: repository).process(
            payload: Data(#"{"type":"agent-turn-complete","thread-id":"hosted-rollout","cwd":"/tmp/project"}"#.utf8),
            processID: identity.processID,
            environment: hostEnvironment.merging(["HERDR_PANE_ID": "pane-1", "HERDR_SOCKET_PATH": "/tmp/h.sock"]) { $1 },
            now: Date(timeIntervalSince1970: 1_000)
        )

        try repository.save(rollout(identity, at: 2_000))
        let kept = try onlySession(in: repository).terminal
        try expect(kept.hostBundleIdentifier, equals: "xyz.goatty.mac", "a rollout observes no environment")
        try expect(kept.herdrPaneID, equals: "pane-1", "beside the other identities it cannot observe")

        let recycled = ProcessIdentity(
            processID: identity.processID,
            kernelStartTimeMicroseconds: identity.kernelStartTimeMicroseconds + 1
        )
        try repository.save(rollout(recycled, at: 3_000))
        try expect(
            onlySession(in: repository).terminal.hostBundleIdentifier, equals: nil,
            "another process generation says nothing about its app until it reports one"
        )
    }
}

func testAnOrcaHandleKeptFromARolloutKeepsItsHostApp() throws {
    try withStateRepository { repository in
        let environment = [
            "TERM_PROGRAM": "Orca", "ORCA_TERMINAL_HANDLE": "orca-1", "__CFBundleIdentifier": "com.stablyai.orca",
        ]
        try CodexNotifyProcessor(repository: repository).process(
            payload: Data(#"{"type":"agent-turn-complete","thread-id":"hosted-orca","cwd":"/tmp/project"}"#.utf8),
            processID: getpid(), environment: environment, now: Date(timeIntervalSince1970: 1_000)
        )
        try repository.save(AgentSession(
            tool: .codex, sessionID: "hosted-orca", pid: getpid(),
            processIdentity: SystemProcessScanner.processIdentity(of: getpid()),
            status: .working, cwd: "/tmp/project",
            startedAt: Date(timeIntervalSince1970: 1_000), updatedAt: Date(timeIntervalSince1970: 2_000)
        ))

        let kept = try onlySession(in: repository).terminal
        try expect(kept.orcaTerminalHandle, equals: "orca-1", "Orca handle")
        try expect(kept.hostBundleIdentifier, equals: "com.stablyai.orca", "Orca's identifier")
    }
}

// MARK: - Rows

func testAProcessUnderAnUnknownAppGetsNoRowOfItsOwn() throws {
    let agent = try spawnFakeAgent(named: "codex", underFakeTerminalApp: "Unknown.app")
    defer { agent.tearDown() }
    let scanner = SystemProcessScanner(ghosttyTerminalSource: { nil })
    var match: DetectedAgentProcess?
    let deadline = Date().addingTimeInterval(2)
    repeat {
        match = try scanner.basicActiveProcesses().first { $0.cwd == agent.expectedWorkingDirectory }
        if match == nil { usleep(50_000) }
    } while match == nil && Date() < deadline
    let process = try match.unwrap(or: "agent under Unknown.app was not detected")
    defer { kill(process.processID, SIGTERM) }

    try withStateRepository { repository in
        // The TTY is the test runner's own; an app's helpers have none.
        let helper = DetectedAgentProcess(
            tool: process.tool, processID: process.processID, processIdentity: process.processIdentity,
            cwd: process.cwd, terminal: TerminalContext(termProgram: process.terminal.termProgram)
        )
        let result = try ReaperService(repository: repository).reap(detected: [helper])
        try expect(result.createdSessionIDs, equals: [], "being able to open its app makes no session of a helper")
    }
}

func testAHookSessionWithNoTerminalKeepsItsRowAndRaisesItsApp() throws {
    try withStateRepository { repository in
        try ClaudeHookProcessor(repository: repository).process(
            event: "SessionStart",
            payload: Data(#"{"session_id":"editor","cwd":"/tmp/project"}"#.utf8),
            environment: ["__CFBundleIdentifier": "test.unknown.host"],
            processID: getpid()
        )
        _ = try ReaperService(repository: repository).reap(detected: [DetectedAgentProcess(
            tool: .claude, processID: getpid(), processIdentity: SystemProcessScanner.processIdentity(of: getpid()),
            cwd: "/tmp/project", terminal: TerminalContext()
        )])
        let session = try onlySession(in: repository)
        try expect(session.sessionID, equals: "editor", "a hook is enough for a row")

        let applications = FakeHostApplications([editorHost])
        let helper = "/Applications/Never Heard Of It.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"
        let outcome = try FocusService.focus(
            session,
            locator: hostLocator(applications, above: [(43, helper)], of: getpid()),
            patience: 0.01,
            run: { try expect($0, equals: [], "an editor extension offers no terminal to select") }
        )
        guard case let .raised(host, nil) = outcome else {
            throw TestFailure.expectation("the editor was not raised: \(outcome)")
        }
        try expect(host, equals: editorHost, "the app around the extension")
        try expect(applications.calls, equals: [.reopen(editorHost.processID)], "it comes forward")
    }
}
