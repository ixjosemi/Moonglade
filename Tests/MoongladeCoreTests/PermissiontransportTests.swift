import Darwin
import Foundation

import MoongladeCore

private let agentProcessID: Int32 = 4_242

/// sun_path holds 104 bytes, which the usual temporary directory nearly fills.
private func withShortDirectory(_ body: (URL) throws -> Void) throws {
    let directory = URL(fileURLWithPath: "/tmp/mg-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
    )
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(directory)
}

private func bashPayload(_ command: String, session: String = "session", agentID: String? = nil) -> Data {
    let agent = agentID.map { #","agent_id":"\#($0)","agent_type":"Explore""# } ?? ""
    return Data(#"{"session_id":"\#(session)","cwd":"/tmp","hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"\#(command)"}\#(agent),"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"\#(command)"}],"behavior":"allow","destination":"localSettings"}]}"#.utf8)
}

private func claudeSession(_ sessionID: String = "session", pid: Int32 = agentProcessID) -> AgentSession {
    AgentSession(
        tool: .claude,
        sessionID: sessionID,
        pid: pid,
        status: .working,
        cwd: "/tmp",
        startedAt: Date(timeIntervalSince1970: 0),
        updatedAt: Date(timeIntervalSince1970: 0)
    )
}

/// The test process plays the hook, a child of a made-up agent.
private func processFacts(
    parent: pid_t = agentProcessID,
    hasTerminal: Bool = true,
    arguments: [String] = ["claude"]
) -> PermissionProcessFacts {
    PermissionProcessFacts(
        parentProcessID: { $0 == getpid() ? parent : nil },
        printsToTerminal: { _ in hasTerminal },
        arguments: { _ in arguments }
    )
}

/// The service in front of a real socket. Tests run on the main thread, which
/// is also where the service works, so waiting means running its loop.
@MainActor
private final class PermissionHarness {
    let socketURL: URL
    let coordinator = InteractionCoordinator()
    let service: PermissionPromptService
    var sessions = [claudeSession()]

    init(_ directory: URL, processes: PermissionProcessFacts = processFacts()) throws {
        socketURL = directory.appendingPathComponent("permission.sock")
        var currentSessions: () -> [AgentSession] = { [] }
        service = PermissionPromptService(
            socketURL: socketURL,
            coordinator: coordinator,
            processes: processes,
            admissionAttempts: 3,
            sessions: { currentSessions() }
        )
        currentSessions = { [weak self] in self?.sessions ?? [] }
        try service.start()
    }

    func waitForRequests(_ count: Int) throws {
        try waitUntil("\(count) pending requests") { coordinator.requests.count == count }
    }
}

private func waitUntil(_ what: String, _ condition: () -> Bool) throws {
    let deadline = ProcessInfo.processInfo.systemUptime + 5
    while !condition() {
        guard ProcessInfo.processInfo.systemUptime < deadline else {
            throw TestFailure.expectation("timed out waiting for \(what)")
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
}

private func withHarness(
    processes: PermissionProcessFacts = processFacts(),
    _ body: @MainActor (PermissionHarness) throws -> Void
) throws {
    try withShortDirectory { directory in
        try MainActor.assumeIsolated {
            let harness = try PermissionHarness(directory, processes: processes)
            defer { harness.service.stop() }
            try body(harness)
        }
    }
}

/// A hook waiting on another thread, as the CLI would in another process.
private final class WaitingHook: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: InteractionDecision??
    private var abandoned = false

    init(_ socketURL: URL, payload: Data, agent: Int32 = agentProcessID, timeout: TimeInterval = 20) {
        Thread.detachNewThread { [self] in
            let decision = PermissionSocketClient(socketURL: socketURL).decision(
                on: payload,
                agentProcessID: agent,
                timeout: timeout,
                isAbandoned: { self.lock.withLock { self.abandoned } }
            )
            lock.withLock { outcome = .some(decision) }
        }
    }

    func abandon() { lock.withLock { abandoned = true } }

    func result() throws -> InteractionDecision? {
        try waitUntil("the hook to end") { lock.withLock { outcome != nil } }
        return lock.withLock { outcome ?? nil }
    }
}

/// A client that speaks raw bytes, for what the real one never does.
private final class RawClient {
    let descriptor: Int32

    init(_ socketURL: URL) throws {
        descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(socketURL.path.utf8)) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        var enabled: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        guard connected == 0 else { throw TestFailure.expectation("connect() failed") }
    }

    deinit { close() }

    private var isOpen = true
    func close() {
        guard isOpen else { return }
        isOpen = false
        Darwin.close(descriptor)
    }

    func send(_ data: Data) {
        _ = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
    }

    /// Everything the server sends until it hangs up.
    func readToEnd() throws -> Data {
        _ = Darwin.fcntl(descriptor, F_SETFL, O_NONBLOCK)
        var received = Data()
        try waitUntil("the server to hang up") {
            var chunk = [UInt8](repeating: 0, count: 4_096)
            let count = Darwin.read(descriptor, &chunk, chunk.count)
            if count > 0 { received.append(contentsOf: chunk[..<count]) }
            return count == 0 || (count < 0 && errno != EAGAIN)
        }
        return received
    }
}

private func requestFrame(_ payload: Data) throws -> Data {
    try PermissionWire.frame(PermissionWire.Message.request(agentProcessID: agentProcessID, payload: payload))
}

private func rawFrame(_ json: String) -> Data {
    withUnsafeBytes(of: UInt32(json.utf8.count).bigEndian) { Data($0) } + Data(json.utf8)
}

// MARK: - Answers over the socket

func testAPermissionDecisionReachesTheHookThatAsked() throws {
    try withHarness { harness in
        for decision in [InteractionDecision.allowOnce, .deny, .suggestion(index: 0)] {
            let hook = WaitingHook(harness.socketURL, payload: bashPayload("ls"))
            try harness.waitForRequests(1)
            harness.coordinator.answer(harness.coordinator.requests[0].id, with: decision)
            try expect(try hook.result(), equals: decision, "the hook receives the decision")
        }
    }
}

func testSimultaneousPermissionRequestsEachGetTheirOwnAnswer() throws {
    try withHarness { harness in
        let first = WaitingHook(harness.socketURL, payload: bashPayload("first"))
        try harness.waitForRequests(1)
        let second = WaitingHook(harness.socketURL, payload: bashPayload("second"))
        try harness.waitForRequests(2)
        harness.coordinator.answer(harness.coordinator.requests[1].id, with: .allowOnce)
        try expect(try second.result(), equals: .allowOnce, "the second hook hears its own answer")
        try expect(harness.coordinator.requests.count, equals: 1, "the first request still waits")
        harness.coordinator.answer(harness.coordinator.requests[0].id, with: .deny)
        try expect(try first.result(), equals: .deny, "the first hook hears its own answer")
    }
}

func testALargePermissionRequestFitsTheWire() throws {
    try withHarness { harness in
        // Encodes to base64 slashes, which JSON would escape by default.
        let command = String(repeating: "?", count: PermissionWire.maximumPayloadBytes - 1_024)
        let payload = Data(#"{"session_id":"session","hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"\#(command)"}}"#.utf8)
        let hook = WaitingHook(harness.socketURL, payload: payload)
        try harness.waitForRequests(1)
        harness.coordinator.answer(harness.coordinator.requests[0].id, with: .deny)
        try expect(try hook.result(), equals: .deny, "a request at the payload bound is answered")
    }
}

// MARK: - Requests that end without a decision

func testAPermissionHookThatDiesTakesOnlyItsRequestAway() throws {
    try withHarness { harness in
        let survivor = WaitingHook(harness.socketURL, payload: bashPayload("survivor"))
        try harness.waitForRequests(1)
        let dying = try RawClient(harness.socketURL)
        dying.send(try requestFrame(bashPayload("dying")))
        try harness.waitForRequests(2)
        dying.close()
        try harness.waitForRequests(1)
        harness.coordinator.answer(harness.coordinator.requests[0].id, with: .deny)
        try expect(try survivor.result(), equals: .deny, "the other request is untouched")
    }
}

func testStoppingThePermissionServiceWithdrawsEverythingUndecided() throws {
    try withHarness { harness in
        let hooks = ["one", "two"].map { WaitingHook(harness.socketURL, payload: bashPayload($0)) }
        try harness.waitForRequests(2)
        harness.service.stop()
        for hook in hooks {
            try expect(try hook.result(), equals: nil, "stopping decides nothing")
        }
        try expect(harness.coordinator.requests.count, equals: 0, "nothing stays pending")
        try expect(harness.service.isListening, equals: false, "the service is stopped")
        try expect(
            FileManager.default.fileExists(atPath: harness.socketURL.path),
            equals: false,
            "the socket is gone"
        )
    }
}

/// The request was read, and its way to the main thread overtaken by the stop.
func testAPermissionRequestOvertakenByAStopIsNotShown() throws {
    try withHarness { harness in
        let hook = WaitingHook(harness.socketURL, payload: bashPayload("ls"))
        // Blocks the main thread, so what the socket queue sends here waits.
        Thread.sleep(forTimeInterval: 0.3)
        harness.service.stop()
        try expect(try hook.result(), equals: nil, "stopping decides nothing")
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        try expect(harness.coordinator.requests.count, equals: 0, "nothing is shown after the stop")
    }
}

func testThePermissionServiceCanStartAgain() throws {
    try withHarness { harness in
        try harness.service.start()
        harness.service.stop()
        harness.service.stop()
        try harness.service.start()
        let hook = WaitingHook(harness.socketURL, payload: bashPayload("ls"))
        try harness.waitForRequests(1)
        harness.coordinator.answer(harness.coordinator.requests[0].id, with: .allowOnce)
        try expect(try hook.result(), equals: .allowOnce, "a restarted service answers")
    }
}

func testAPermissionHookGivesUpAtItsDeadline() throws {
    try withHarness { harness in
        let hook = WaitingHook(harness.socketURL, payload: bashPayload("ls"), timeout: 0.3)
        try expect(try hook.result(), equals: nil, "the deadline decides nothing")
        try harness.waitForRequests(0)
    }
}

func testAnAbandonedPermissionHookLeaves() throws {
    try withHarness { harness in
        let hook = WaitingHook(harness.socketURL, payload: bashPayload("ls"))
        try harness.waitForRequests(1)
        hook.abandon()
        try expect(try hook.result(), equals: nil, "a hook without its agent decides nothing")
        try harness.waitForRequests(0)
    }
}

// MARK: - Withdrawals

func testAFinishedToolCallWithdrawsItsPermissionRequest() throws {
    try withHarness { harness in
        let hook = WaitingHook(harness.socketURL, payload: bashPayload("ls"))
        try harness.waitForRequests(1)
        let other = WaitingHook(harness.socketURL, payload: bashPayload("pwd"))
        try harness.waitForRequests(2)
        PermissionSocketClient(socketURL: harness.socketURL)
            .reportClaudeEvent("PostToolUse", payload: bashPayload("ls"), agentProcessID: agentProcessID)
        try expect(try hook.result(), equals: nil, "a call that ran needs no decision")
        try expect(harness.coordinator.requests.count, equals: 1, "the other call still waits")
        harness.coordinator.answer(harness.coordinator.requests[0].id, with: .deny)
        try expect(try other.result(), equals: .deny, "the other call is still answerable")
    }
}

func testAWithdrawalReachesAPermissionRequestStillArriving() throws {
    try withHarness { harness in
        harness.sessions = []
        let hook = WaitingHook(harness.socketURL, payload: bashPayload("ls"))
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        PermissionSocketClient(socketURL: harness.socketURL)
            .reportClaudeEvent("PostToolUse", payload: bashPayload("ls"), agentProcessID: agentProcessID)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        harness.sessions = [claudeSession()]
        try expect(try hook.result(), equals: nil, "a settled request is never offered")
        try expect(harness.coordinator.requests.count, equals: 0, "nothing reaches the panel")
    }
}

func testClaudeEventsMapToPermissionWithdrawals() throws {
    let call = ToolCallFingerprint(toolName: "Bash", toolInput: ["command": "ls"])
    let expected: [(String, InteractionWithdrawal.Scope?)] = [
        ("PostToolUse", .toolFinished(call)),
        ("PostToolUseFailure", .toolFinished(call)),
        ("Stop", .turnEnded),
        ("StopFailure", .turnEnded),
        ("UserPromptSubmit", .turnEnded),
        ("SessionEnd", .sessionEnded),
        ("SessionStart", nil),
        ("Notification", nil),
    ]
    for (event, scope) in expected {
        let withdrawal = PermissionSocketClient.withdrawal(
            forClaudeEvent: event,
            payload: bashPayload("ls"),
            agentProcessID: agentProcessID
        )
        try expect(withdrawal?.scope, equals: scope, "\(event) maps to its scope")
    }
}

func testASubagentsEventsKeepTheMainPermissionRequests() throws {
    let payload = bashPayload("ls", agentID: "agent-1")
    try expect(
        PermissionSocketClient.withdrawal(forClaudeEvent: "Stop", payload: payload, agentProcessID: agentProcessID),
        equals: nil,
        "a subagent's turn does not end the main one"
    )
    try expect(
        PermissionSocketClient.withdrawal(
            forClaudeEvent: "PostToolUse",
            payload: payload,
            agentProcessID: agentProcessID
        )?.agentID,
        equals: "agent-1",
        "a finished call names the subagent that made it"
    )
}

func testAPermissionWithdrawalCarriesNoToolContent() throws {
    let withdrawal = try PermissionSocketClient.withdrawal(
        forClaudeEvent: "PostToolUse",
        payload: Data(#"{"session_id":"s","tool_name":"mcp__a__b","tool_input":{"secret-name":"secret-value"}}"#.utf8),
        agentProcessID: agentProcessID
    ).unwrap(or: "no withdrawal")
    let frame = try PermissionWire.frame(PermissionWire.Message.withdrawal(withdrawal))
    try expect(
        String(decoding: frame, as: UTF8.self).contains("secret"),
        equals: false,
        "only digests cross the socket"
    )
}

func testAPermissionWithdrawalWithoutASocketIsNotEvenBuilt() throws {
    try withShortDirectory { directory in
        var wasBuilt = false
        func build() -> InteractionWithdrawal? {
            wasBuilt = true
            return nil
        }
        PermissionSocketClient(socketURL: directory.appendingPathComponent("permission.sock")).send(build())
        try expect(wasBuilt, equals: false, "an absent socket costs one lstat")

        // What a crash leaves behind: a socket nobody listens on.
        try createTestSocketFile(at: directory.appendingPathComponent("permission.sock"))
        PermissionSocketClient(socketURL: directory.appendingPathComponent("permission.sock")).send(build())
        try expect(wasBuilt, equals: false, "nor does a dead socket cost the parsing")
    }
}

// MARK: - Who may ask

private func expectRefusal(
    _ message: String,
    processes: PermissionProcessFacts = processFacts(),
    payload: Data = bashPayload("ls"),
    agent: Int32 = agentProcessID
) throws {
    try withHarness(processes: processes) { harness in
        let hook = WaitingHook(harness.socketURL, payload: payload, agent: agent)
        try expect(try hook.result(), equals: nil, message)
        try expect(harness.coordinator.requests.count, equals: 0, "\(message): nothing is shown")
    }
}

func testAPermissionRequestFromOutsideTheAgentIsRefused() throws {
    try expectRefusal("the hook must descend from the agent", processes: processFacts(parent: 777))
}

func testAPermissionRequestForAnotherAgentsSessionIsRefused() throws {
    try expectRefusal("the session must belong to the agent", processes: processFacts(parent: 777), agent: 777)
}

func testAPermissionRequestForAnUnknownSessionIsRefused() throws {
    try expectRefusal("the session must be on the panel", payload: bashPayload("ls", session: "elsewhere"))
}

func testAPermissionRequestWithoutATerminalIsRefused() throws {
    try expectRefusal("the agent must have a terminal", processes: processFacts(hasTerminal: false))
}

func testAPermissionRequestFromAPrintRunIsRefused() throws {
    for arguments in [
        ["claude", "-p", "hi"], ["claude", "--print"], ["node", "cli.js", "-cp"], [],
    ] {
        try expect(
            processFacts(arguments: arguments).canOfferPrompt(from: getpid(), of: agentProcessID),
            equals: false,
            "\(arguments) has no prompt to fall back on"
        )
    }
    try expect(
        processFacts(arguments: ["claude", "--permission-mode", "plan", "-c", "keep -p in mind"])
            .canOfferPrompt(from: getpid(), of: agentProcessID),
        equals: true,
        "an interactive run is offered"
    )
}

func testAPermissionHookMayRunBelowAShell() throws {
    let facts = PermissionProcessFacts(
        parentProcessID: { [10: 11, 11: 12, 12: 13, 13: 14][$0] },
        printsToTerminal: { _ in true },
        arguments: { _ in ["claude"] }
    )
    try expect(facts.canOfferPrompt(from: 10, of: 13), equals: true, "two shells in between are fine")
    try expect(facts.canOfferPrompt(from: 10, of: 14), equals: false, "a distant descendant is not a hook")
}

func testTheKernelAnswersPermissionProcessFacts() throws {
    try expect(
        SystemProcessScanner.arguments(of: getpid()).count,
        equals: CommandLine.arguments.count,
        "every argument of a process is read"
    )
}

/// A process that runs from a terminal but prints elsewhere is a
/// non-interactive Claude, whatever its flags say.
func testOnlyAProcessThatPrintsToItsTerminalCanShowAPrompt() throws {
    for (redirection, expected) in [("", true), (">/dev/null", false)] {
        let script = Process()
        script.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        script.arguments = ["-q", "/dev/null", "/bin/sh", "-c", "echo $$; exec sleep 5 \(redirection)"]
        // Left open: at the end of its input, script types a ^D of its own.
        script.standardInput = Pipe()
        let output = Pipe()
        script.standardOutput = output
        try script.run()
        defer { script.terminate() }
        let printed = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let processID = try pid_t(printed.filter(\.isNumber)).unwrap(or: "no process id in \(printed)")
        try waitUntil("the shell to become sleep") {
            SystemProcessScanner.arguments(of: processID).first == "sleep"
        }
        try expect(
            SystemProcessScanner.printsToControllingTerminal(processID),
            equals: expected,
            "sleep \(redirection)"
        )
    }
}

func testAPermissionRequestWaitsForAFreshSession() throws {
    try withHarness { harness in
        harness.sessions = []
        let hook = WaitingHook(harness.socketURL, payload: bashPayload("ls"))
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        harness.sessions = [claudeSession()]
        try harness.waitForRequests(1)
        harness.coordinator.answer(harness.coordinator.requests[0].id, with: .allowOnce)
        try expect(try hook.result(), equals: .allowOnce, "a session that just appeared is served")
    }
}

/// The second finds the session on the panel before the first looks again.
func testPermissionRequestsOfAFreshSessionKeepTheirOrder() throws {
    for _ in 0..<3 {
        try withHarness { harness in
            harness.sessions = []
            let first = WaitingHook(harness.socketURL, payload: bashPayload("first"))
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            harness.sessions = [claudeSession()]
            let second = WaitingHook(harness.socketURL, payload: bashPayload("second"))
            try harness.waitForRequests(2)
            try expect(harness.coordinator.requests.map(\.content.summary), equals: ["first", "second"], "oldest first")
            harness.coordinator.withdrawAll()
            _ = try (first.result(), second.result())
        }
    }
}

func testAFullPermissionQueueRefusesTheNextRequest() throws {
    try withHarness { harness in
        for index in 0..<InteractionCoordinator.maximumPendingRequests {
            harness.coordinator.add(pendingRequest("filler-\(index)")) { _ in }
        }
        let hook = WaitingHook(harness.socketURL, payload: bashPayload("ls"))
        try expect(try hook.result(), equals: nil, "a full queue decides nothing")
    }
}

// MARK: - Bytes the server does not accept

func testThePermissionServerHangsUpOnMalformedInput() throws {
    let inputs: [(String, Data)] = [
        ("an oversized frame", Data([0x7F, 0xFF, 0xFF, 0xFF])),
        ("an empty frame", Data([0, 0, 0, 0])),
        ("something other than JSON", rawFrame("nonsense")),
        ("another version", rawFrame(#"{"version":2,"body":{"withdrawal":{"_0":{"sessionID":"s","scope":{"turnEnded":{}}}}}}"#)),
        ("an unknown kind", rawFrame(#"{"version":1,"body":{"decide":{"id":"x"}}}"#)),
        ("bytes after the message", try requestFrame(bashPayload("ls")) + Data([0])),
    ]
    try withHarness { harness in
        for (label, input) in inputs {
            let client = try RawClient(harness.socketURL)
            client.send(input)
            try expect(try client.readToEnd(), equals: Data(), "\(label) is hung up on")
        }
        try expect(harness.coordinator.requests.count, equals: 0, "nothing malformed is shown")
    }
}

func testAStalledPermissionClientBlocksNobodyAndIsDropped() throws {
    try withHarness { harness in
        let stalled = try RawClient(harness.socketURL)
        stalled.send(Data([0, 0, 1]))
        let hook = WaitingHook(harness.socketURL, payload: bashPayload("ls"))
        try harness.waitForRequests(1)
        harness.coordinator.answer(harness.coordinator.requests[0].id, with: .allowOnce)
        try expect(try hook.result(), equals: .allowOnce, "another request is served meanwhile")
        try expect(try stalled.readToEnd(), equals: Data(), "the stalled client is dropped")
    }
}

func testThePermissionServerCapsItsConnections() throws {
    try withHarness { harness in
        let idle = try (0..<64).map { _ in try RawClient(harness.socketURL) }
        let extra = try RawClient(harness.socketURL)
        try expect(try extra.readToEnd(), equals: Data(), "a connection past the cap is closed")
        withExtendedLifetime(idle) {}
    }
}

// MARK: - What the hook does not accept

private func decision(fromServerSending bytes: Data) throws -> InteractionDecision? {
    var result: InteractionDecision?
    try withShortDirectory { directory in
        let socketURL = directory.appendingPathComponent("permission.sock")
        let listener = try unixSocket(at: socketURL.path, listening: true)
        defer { Darwin.close(listener) }
        let hook = WaitingHook(socketURL, payload: bashPayload("ls"))
        let accepted = Darwin.accept(listener, nil, nil)
        _ = bytes.withUnsafeBytes { Darwin.write(accepted, $0.baseAddress, $0.count) }
        Darwin.shutdown(accepted, SHUT_WR)
        result = try hook.result()
        Darwin.close(accepted)
    }
    return result
}

func testThePermissionHookOnlyAcceptsAWholeKnownAnswer() throws {
    let valid = try PermissionWire.frame(PermissionWire.Answer.allow)
    try expect(try decision(fromServerSending: valid), equals: .allowOnce, "the real answer is understood")
    let refused: [(String, Data)] = [
        ("a cut frame", valid.dropLast()),
        ("bytes after the answer", valid + Data([0])),
        ("another version", rawFrame(#"{"version":2,"body":{"allow":{}}}"#)),
        ("an unknown answer", rawFrame(#"{"version":1,"body":{"always":{}}}"#)),
        ("an oversized answer", Data([0, 1, 0, 0])),
    ]
    for (label, bytes) in refused {
        try expect(try decision(fromServerSending: bytes), equals: nil, "\(label) decides nothing")
    }
}

func testThePermissionHookPrintsNothingWithoutTheApp() throws {
    try withShortDirectory { directory in
        let missing = directory.appendingPathComponent("missing.sock")
        let regular = directory.appendingPathComponent("regular.sock")
        try Data().write(to: regular)
        let dead = directory.appendingPathComponent("dead.sock")
        Darwin.close(try unixSocket(at: dead.path, listening: true))
        for url in [missing, regular, dead] {
            try expect(
                PermissionSocketClient(socketURL: url).claudeResponse(
                    to: bashPayload("ls"),
                    agentProcessID: getppid()
                ),
                equals: nil,
                "\(url.lastPathComponent) yields no output"
            )
        }
    }
}

func testThePermissionHookRefusesALinkedSocket() throws {
    try withHarness { harness in
        let link = harness.socketURL.deletingLastPathComponent().appendingPathComponent("link.sock")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: harness.socketURL)
        let hook = WaitingHook(link, payload: bashPayload("ls"))
        try expect(try hook.result(), equals: nil, "a link is not followed")
    }
}

// MARK: - The socket file

func testThePermissionSocketIsPrivate() throws {
    try withHarness { harness in
        var metadata = stat()
        try expect(Darwin.lstat(harness.socketURL.path, &metadata), equals: 0, "the socket exists")
        try expect(metadata.st_mode & 0o777, equals: 0o600, "only this user reaches it")
    }
}

func testAStalePermissionSocketIsReplaced() throws {
    try withShortDirectory { directory in
        let socketURL = directory.appendingPathComponent("permission.sock")
        Darwin.close(try unixSocket(at: socketURL.path, listening: true))
        let server = try PermissionSocketServer(socketURL: socketURL) { _, _ in }
        server.stop()
        try expect(
            FileManager.default.fileExists(atPath: socketURL.path),
            equals: false,
            "the server owned the path it cleaned"
        )
    }
}

func testThePermissionServerLeavesOtherFilesAlone() throws {
    try withShortDirectory { directory in
        let socketURL = directory.appendingPathComponent("permission.sock")
        try Data("mine".utf8).write(to: socketURL)
        do {
            _ = try PermissionSocketServer(socketURL: socketURL) { _, _ in }
            throw TestFailure.expectation("a regular file was replaced")
        } catch let error as PermissionSocketError {
            try expect(error, equals: .pathOccupied, "the path is reported as taken")
        }
        try expect(try Data(contentsOf: socketURL), equals: Data("mine".utf8), "the file is intact")
    }
}

func testStoppingLeavesASocketThatReplacedOurs() throws {
    try withShortDirectory { directory in
        let socketURL = directory.appendingPathComponent("permission.sock")
        let server = try PermissionSocketServer(socketURL: socketURL) { _, _ in }
        try FileManager.default.removeItem(at: socketURL)
        let other = try unixSocket(at: socketURL.path, listening: true)
        defer { Darwin.close(other) }
        server.stop()
        try expect(FileManager.default.fileExists(atPath: socketURL.path), equals: true, "it is not ours to remove")
    }
}

func testAPermissionSocketPathThatDoesNotFitIsRefused() throws {
    let url = URL(fileURLWithPath: "/tmp/" + String(repeating: "a", count: 104))
    do {
        _ = try PermissionSocketServer(socketURL: url) { _, _ in }
        throw TestFailure.expectation("a path past sun_path was accepted")
    } catch let error as PermissionSocketError {
        try expect(error, equals: .pathTooLong, "the reason is specific")
    }
}

// MARK: - Coordinator

private func pendingRequest(
    _ command: String,
    session: String = "session",
    pid: Int32 = agentProcessID,
    agentID: String? = nil
) -> InteractionRequest {
    InteractionRequest(
        tool: .claude,
        sessionID: session,
        agentProcessID: pid,
        agentID: agentID,
        fingerprint: ToolCallFingerprint(toolName: "Bash", toolInput: ["command": command]),
        content: InteractionContent(
            toolName: "Bash",
            summary: command,
            sections: []
        ),
        choices: [
            InteractionChoice(decision: .deny, label: "Deny"),
            InteractionChoice(decision: .allowOnce, label: "Allow once"),
        ]
    )
}

/// Records what each request was told, and in which order.
@MainActor
private final class CoordinatorLog {
    let coordinator = InteractionCoordinator()
    private(set) var answers: [UUID: [InteractionDecision?]] = [:]

    func add(_ request: InteractionRequest) -> UUID {
        coordinator.add(request) { self.answers[request.id, default: []].append($0) }
        return request.id
    }
}

func testTheCoordinatorAnswersOnlyTheNamedRequest() throws {
    try MainActor.assumeIsolated {
        let log = CoordinatorLog()
        let first = log.add(pendingRequest("same"))
        let second = log.add(pendingRequest("same"))
        log.coordinator.answer(second, with: .allowOnce)
        log.coordinator.answer(second, with: .deny)
        try expect(log.answers[second], equals: [.allowOnce], "the first answer is the only one")
        try expect(log.answers[first] == nil, equals: true, "an identical request hears nothing")
        try expect(log.coordinator.requests.map(\.id), equals: [first], "only the answered one is gone")
    }
}

func testTheCoordinatorIgnoresADecisionItNeverOffered() throws {
    try MainActor.assumeIsolated {
        let log = CoordinatorLog()
        let id = log.add(pendingRequest("ls"))
        log.coordinator.answer(id, with: .suggestion(index: 0))
        try expect(log.answers.isEmpty, equals: true, "nothing is sent")
        try expect(log.coordinator.requests.count, equals: 1, "the request still waits")
    }
}

func testAFullCoordinatorRefusesWithoutAnswering() throws {
    try MainActor.assumeIsolated {
        let log = CoordinatorLog()
        for index in 0..<InteractionCoordinator.maximumPendingRequests { _ = log.add(pendingRequest("\(index)")) }
        let added = log.coordinator.add(pendingRequest("late")) { _ in log.coordinator.withdrawAll() }
        try expect(added, equals: false, "there is no room")
        try expect(
            log.coordinator.requests.count,
            equals: InteractionCoordinator.maximumPendingRequests,
            "the refused request's responder never ran"
        )
    }
}

func testCoordinatorWithdrawalsRespectTheirScope() throws {
    try MainActor.assumeIsolated {
        let call = ToolCallFingerprint(toolName: "Bash", toolInput: ["command": "ls"])
        let cases: [(String, InteractionWithdrawal, [String])] = [
            ("a finished call", .init(sessionID: "session", agentProcessID: agentProcessID, agentID: nil, scope: .toolFinished(call)), ["pwd", "sub", "other"]),
            ("a subagent's call", .init(sessionID: "session", agentProcessID: agentProcessID, agentID: "a", scope: .toolFinished(call)), ["ls", "pwd", "other"]),
            ("the end of a turn", .init(sessionID: "session", agentProcessID: agentProcessID, agentID: nil, scope: .turnEnded), ["sub", "other"]),
            ("the end of a session", .init(sessionID: "session", agentProcessID: agentProcessID, agentID: nil, scope: .sessionEnded), ["other"]),
            (
                "the same session ending in another process",
                .init(sessionID: "session", agentProcessID: 9_876, agentID: nil, scope: .sessionEnded),
                ["ls", "pwd", "sub", "other"]
            ),
        ]
        for (label, withdrawal, remaining) in cases {
            let log = CoordinatorLog()
            let names = [
                log.add(pendingRequest("ls")): "ls",
                log.add(pendingRequest("pwd")): "pwd",
                log.add(pendingRequest("ls", agentID: "a")): "sub",
                log.add(pendingRequest("ls", session: "other")): "other",
            ]
            log.coordinator.withdraw(withdrawal)
            try expect(log.coordinator.requests.compactMap { names[$0.id] }, equals: remaining, label)
            try expect(
                log.answers.values.allSatisfy { $0 == [nil] },
                equals: true,
                "\(label) decides nothing"
            )
        }
    }
}

func testTheCoordinatorDropsRequestsWithoutARow() throws {
    try MainActor.assumeIsolated {
        let log = CoordinatorLog()
        let kept = log.add(pendingRequest("ls"))
        let dropped = log.add(pendingRequest("ls", session: "gone"))
        log.coordinator.retain(sessions: [claudeSession()])
        try expect(log.coordinator.requests.map(\.id), equals: [kept], "only the row's request stays")
        try expect(log.answers[dropped], equals: [nil], "the other is released undecided")
    }
}

/// `claude --resume` in a second terminal keeps the session's identifier.
func testTheCoordinatorDropsRequestsOfASessionResumedElsewhere() throws {
    try MainActor.assumeIsolated {
        let log = CoordinatorLog()
        let stranded = log.add(pendingRequest("ls"))
        let current = log.add(pendingRequest("ls", pid: 9_876))
        log.coordinator.retain(sessions: [claudeSession(pid: 9_876)])
        try expect(log.coordinator.requests.map(\.id), equals: [current], "the row stands for one process")
        try expect(log.answers[stranded], equals: [nil], "the other terminal keeps its own prompt")
    }
}

// MARK: - Command line

func testClaudePermissionCommandParsing() throws {
    try expect(
        try CLICommand.parse(arguments: ["hook", "claude-permission", "--pid", "42"]),
        equals: .claudePermission(processID: 42),
        "the permission hook command"
    )
    for arguments in [
        ["hook", "claude-permission"], ["hook", "claude-permission", "--pid", "x"],
        ["hook", "claude-permission", "--pid", "42", "extra"],
    ] {
        do {
            _ = try CLICommand.parse(arguments: arguments)
            throw TestFailure.expectation("\(arguments) was accepted")
        } catch CLIError.invalidArguments {}
    }
}

/// The hook must leave quietly before Claude Code cancels it.
func testThePermissionAnswerDeadlinePrecedesTheHookTimeout() throws {
    try expect(
        PermissionSocketClient.answerTimeout < TimeInterval(ClaudeSettingsMerger.permissionRequestTimeout),
        equals: true,
        "the CLI gives up before the hook's own timeout"
    )
}

// MARK: - Recognising a finished call

/// Parallel edits of one file share the path, and only one of them ran.
func testAFinishedToolCallMatchesOnlyItsOwnRequest() throws {
    func call(_ input: [String: Any], tool: String = "mcp__a__b") -> ToolCallFingerprint {
        ToolCallFingerprint(toolName: tool, toolInput: input)
    }
    let edit: [String: Any] = ["old_string": "one", "new_string": "two"]
    try expect(call(edit), equals: call(edit.merging(["replace_all": false]) { $1 }), "a default spelled out")
    try expect(call(edit), equals: call(edit.merging(["limit": NSNull()]) { $1 }), "a field left empty")
    for (name, other) in [
        ("another value", call(["old_string": "three", "new_string": "two"])),
        ("another tool", call(edit, tool: "Write")),
        ("a field less", call(["old_string": "one"])),
        ("a field more", call(edit.merging(["write": "config"]) { $1 })),
        ("a default changed", call(edit.merging(["replace_all": true]) { $1 })),
        ("a zero, which is not false", call(edit.merging(["count": 0]) { $1 })),
    ] {
        try expect(call(edit) == other, equals: false, name)
    }
}

/// JSONSerialization raises on these instead of throwing.
func testAFingerprintSurvivesANonFiniteNumber() throws {
    let fingerprint = ToolCallFingerprint(toolName: "Tool", toolInput: ["n": Double.infinity])
    try expect(fingerprint.toolName, equals: "Tool", "the fingerprint is made")
}
