import Foundation

import MoongladeCore

private func makeClaudeHookStateDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func claudeHookPayload(_ sessionID: String, extra: String = "") -> Data {
    Data(#"{"session_id":"\#(sessionID)","cwd":"/tmp/project"\#(extra)}"#.utf8)
}

/// Claude Code fires no Stop when the user interrupts a turn; the idle_prompt
/// nudge a minute later is the only signal that the agent is back at the
/// prompt, so it must settle a turn that is still marked working.
func testClaudeIdlePromptSettlesAnInterruptedTurn() throws {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory)
    let processor = ClaudeHookProcessor(repository: repository)
    try processor.process(
        event: "UserPromptSubmit",
        payload: claudeHookPayload("interrupted"),
        environment: [:],
        processID: 4321,
        now: Date(timeIntervalSince1970: 100)
    )

    try processor.process(
        event: "Notification",
        payload: claudeHookPayload("interrupted", extra: #","notification_type":"idle_prompt""#),
        environment: [:],
        processID: 4321,
        now: Date(timeIntervalSince1970: 200)
    )

    let session = try repository.loadSessions().first.unwrap(or: "session was not saved")
    try expect(session.status, equals: .idle, "idle nudge settles an interrupted turn")
    try expect(session.attentionReason, equals: nil, "interrupted turn carries no attention")
}

/// A turn that ends on an API error fires StopFailure instead of Stop.
func testClaudeStopFailureSettlesTheTurn() throws {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory)
    let processor = ClaudeHookProcessor(repository: repository)
    try processor.process(
        event: "UserPromptSubmit",
        payload: claudeHookPayload("api-error"),
        environment: [:],
        processID: 4321,
        now: Date(timeIntervalSince1970: 100)
    )

    try processor.process(
        event: "StopFailure",
        payload: claudeHookPayload("api-error", extra: #","error":"rate_limit""#),
        environment: [:],
        processID: 4321,
        now: Date(timeIntervalSince1970: 200)
    )

    let session = try repository.loadSessions().first.unwrap(or: "session was not saved")
    try expect(session.status, equals: .idle, "an API error ends the turn")
    try expect(session.attentionReason, equals: nil, "StopFailure carries no attention")
}

func testClaudeSettingsRegisterStopFailure() throws {
    let merged = try ClaudeSettingsMerger.merge(
        settingsData: Data("{}".utf8),
        hookCommand: "/tmp/claude-hook.sh"
    )
    let root = try JSONSerialization.jsonObject(with: merged) as? [String: Any]
    let groups = (root?["hooks"] as? [String: Any])?["StopFailure"] as? [[String: Any]]
    let commands = groups?.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
        .compactMap { $0["command"] as? String }
    try expect(commands, equals: ["'/tmp/claude-hook.sh' 'StopFailure'"], "StopFailure hook command")
    try expect(groups?.first?["matcher"] == nil, equals: true, "every API error type is matched")
}

/// Resuming a session whose ended document has not been reaped yet must not
/// carry "ended" forward: the reaper deletes ended documents at once.
func testClaudeSessionStartRevivesAnEndedSession() throws {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory)
    try repository.save(AgentSession(
        tool: .claude,
        sessionID: "resumed",
        pid: 4242,
        status: .ended,
        cwd: "/tmp/project",
        startedAt: Date(timeIntervalSince1970: 100),
        updatedAt: Date(timeIntervalSince1970: 100)
    ))

    try ClaudeHookProcessor(repository: repository).process(
        event: "SessionStart",
        payload: claudeHookPayload("resumed"),
        environment: [:],
        processID: 4343,
        now: Date(timeIntervalSince1970: 200)
    )

    let session = try repository.loadSessions().first.unwrap(or: "session was not saved")
    try expect(session.status, equals: .idle, "a resumed session sits at the prompt")
}

/// SessionEnd retires the document itself instead of leaving an ended one
/// for the app's reaper, which may not be running.
func testClaudeSessionEndRemovesTheDocument() throws {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory)
    let processor = ClaudeHookProcessor(repository: repository)
    try processor.process(
        event: "SessionStart",
        payload: claudeHookPayload("leaving"),
        environment: [:],
        processID: 4321,
        now: Date(timeIntervalSince1970: 100)
    )

    try processor.process(
        event: "SessionEnd",
        payload: claudeHookPayload("leaving"),
        environment: [:],
        processID: 4321,
        now: Date(timeIntervalSince1970: 200)
    )

    let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        .filter { $0.hasSuffix(".json") }
    try expect(remaining, equals: [], "SessionEnd leaves no lifecycle document")
}

/// The snapshot SessionEnd decides from is read before the lock. A late
/// Stop from the same exiting process can rewrite the document in between;
/// that rewrite is still this process's session, so it goes too.
func testClaudeSessionEndRemovesADocumentItsOwnProcessRewrote() throws {
    let documents = try claudeSessionEndAfterRewrite(by: "Stop", processID: 4321)

    try expect(documents, equals: [], "SessionEnd removes the exiting process's rewrite")
}

/// A rewrite by another process — the session resumed elsewhere — is not
/// the exiting process's to remove.
func testClaudeSessionEndKeepsADocumentAnotherProcessRewrote() throws {
    let documents = try claudeSessionEndAfterRewrite(by: "SessionStart", processID: 9876)

    try expect(documents.count, equals: 1, "SessionEnd keeps the resumed session's document")
}

/// Ends session 4321 after a hook from `processID` rewrote its document
/// between SessionEnd's snapshot and its removal; returns what is left.
private func claudeSessionEndAfterRewrite(by event: String, processID: Int32) throws -> [String] {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let writer = StateRepository(directoryURL: directory)
    try ClaudeHookProcessor(repository: writer).process(
        event: "UserPromptSubmit",
        payload: claudeHookPayload("leaving"),
        environment: [:],
        processID: 4321,
        now: Date(timeIntervalSince1970: 100)
    )
    let rewriteGate = TestOnceGate()
    let reader = StateRepository(
        directoryURL: directory,
        stateChangeNotifier: .standard,
        materializationObserver: {
            guard rewriteGate.consume() else { return }
            try? ClaudeHookProcessor(repository: writer).process(
                event: event,
                payload: claudeHookPayload("leaving"),
                environment: [:],
                processID: processID,
                now: Date(timeIntervalSince1970: 150)
            )
        }
    )

    try ClaudeHookProcessor(repository: reader).process(
        event: "SessionEnd",
        payload: claudeHookPayload("leaving"),
        environment: [:],
        processID: 4321,
        now: Date(timeIntervalSince1970: 200)
    )

    return try FileManager.default.contentsOfDirectory(atPath: directory.path)
        .filter { $0.hasSuffix(".json") }
}

/// Session IDs are unique per tool, not across tools: another tool's document
/// with the same ID is not this Claude session's history.
func testClaudeHookIgnoresAnotherToolsSessionWithTheSameID() throws {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory)
    try repository.save(AgentSession(
        tool: .codex,
        sessionID: "shared-id",
        pid: 4242,
        status: .working,
        cwd: "/tmp/project",
        startedAt: Date(timeIntervalSince1970: 100),
        updatedAt: Date(timeIntervalSince1970: 100)
    ))

    try ClaudeHookProcessor(repository: repository).process(
        event: "SessionStart",
        payload: claudeHookPayload("shared-id"),
        environment: [:],
        processID: 4343,
        now: Date(timeIntervalSince1970: 200)
    )

    let claude = try repository.loadSessions().first { $0.tool == .claude }
        .unwrap(or: "Claude session was not saved")
    try expect(claude.status, equals: .idle, "a new Claude session starts idle")
    try expect(claude.startedAt, equals: Date(timeIntervalSince1970: 200), "Claude start time is its own")
}

/// PostToolUse runs on every tool call inside the agent's turn, so a hook
/// reads the state directory once rather than once to look up and again to save.
func testClaudeHookDecodesTheStateDirectoryOnce() throws {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory)
    for index in 0..<3 {
        try repository.save(AgentSession(
            tool: .claude,
            sessionID: "other-\(index)",
            pid: 4000 + Int32(index),
            status: .idle,
            cwd: "/tmp/project",
            startedAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 100)
        ))
    }
    StateRepository.documentsDecodedForTesting = 0

    try ClaudeHookProcessor(repository: repository).process(
        event: "PostToolUse",
        payload: claudeHookPayload("busy"),
        environment: [:],
        processID: 4321,
        now: Date(timeIntervalSince1970: 200)
    )

    try expect(StateRepository.documentsDecodedForTesting, equals: 3, "each document is decoded once")
}

/// Codex's notify hook runs at the end of every turn and, like the Claude
/// hook, finds its session in the same pass that it saves through.
func testCodexNotifyDecodesTheStateDirectoryOnce() throws {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory)
    for index in 0..<3 {
        try repository.save(AgentSession(
            tool: .codex,
            sessionID: "other-\(index)",
            pid: 4000 + Int32(index),
            status: .idle,
            cwd: "/tmp/project",
            startedAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 100)
        ))
    }
    StateRepository.documentsDecodedForTesting = 0

    try CodexNotifyProcessor(repository: repository).process(
        payload: Data(#"{"type":"agent-turn-complete","thread-id":"turn","cwd":"/tmp/project"}"#.utf8),
        processID: 4321,
        now: Date(timeIntervalSince1970: 200)
    )

    try expect(StateRepository.documentsDecodedForTesting, equals: 3, "each document is decoded once")
}

/// The hook's parent is the agent itself, so its controlling terminal comes
/// straight from the kernel rather than from a variable the wrapper exports.
/// The agent stands in as a child under its own pty: the test runner often
/// has no terminal, and a nil-to-nil comparison would prove nothing.
func testClaudeHookReadsTheControllingTTYOfTheAgentProcess() throws {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let agent = try startProcessUnderPseudoTerminal(reportingTo: directory)
    defer {
        kill(agent.processID, SIGTERM)
        agent.host.terminate()
    }
    let repository = StateRepository(directoryURL: directory.appendingPathComponent("state"))

    try ClaudeHookProcessor(repository: repository).process(
        event: "SessionStart",
        payload: claudeHookPayload("tty"),
        environment: [:],
        processID: agent.processID,
        now: Date(timeIntervalSince1970: 100)
    )

    let session = try repository.loadSessions().first.unwrap(or: "session was not saved")
    try expect(session.terminal.tty, equals: agent.tty, "TTY is the agent process's controlling terminal")
}

/// Runs a shell under `script`, which gives it a fresh pty as its
/// controlling terminal, and returns the shell's PID and that pty's path as
/// the shell itself reports them.
func startProcessUnderPseudoTerminal(
    _ shell: String = "/bin/sh",
    reportingTo directory: URL
) throws -> (host: Process, processID: Int32, tty: String) {
    let host = Process()
    host.executableURL = URL(fileURLWithPath: "/usr/bin/script")
    host.arguments = [
        "-q", "/dev/null", shell, "-c",
        #"cd "$0" && tty > tty && echo $$ > pid && : > ready && /bin/sleep 30; exit"#,
        directory.path,
    ]
    host.standardInput = FileHandle.nullDevice
    host.standardOutput = FileHandle.nullDevice
    host.standardError = FileHandle.nullDevice
    try host.run()
    let readyURL = directory.appendingPathComponent("ready")
    let deadline = Date().addingTimeInterval(5)
    while !FileManager.default.fileExists(atPath: readyURL.path), Date() < deadline {
        usleep(20_000)
    }
    guard FileManager.default.fileExists(atPath: readyURL.path) else {
        host.terminate()
        throw TestFailure.expectation("the process under a pty never reported its terminal")
    }
    let processID = try Int32(capturedHookFile("pid", in: directory).trimmingCharacters(in: .whitespacesAndNewlines))
        .unwrap(or: "the process under a pty reported no PID")
    let tty = try capturedHookFile("tty", in: directory).trimmingCharacters(in: .whitespacesAndNewlines)
    return (host, processID, tty)
}

func runHookWrapper(
    _ scriptURL: URL,
    arguments: [String],
    standardInput: Data,
    in directory: URL
) throws -> Int32 {
    let wrapperURL = directory.appendingPathComponent(scriptURL.lastPathComponent)
    try FileManager.default.copyItem(at: scriptURL, to: wrapperURL)
    let binaryURL = directory.appendingPathComponent("moonglade")
    try Data(
        """
        #!/bin/sh
        /usr/bin/printf '%s' "$*" > "$CAPTURE_DIR/args"
        /usr/bin/printf '%s' "${MOONGLADE_TTY-unset}" > "$CAPTURE_DIR/tty"
        /bin/cat > "$CAPTURE_DIR/payload"
        """.utf8
    ).write(to: binaryURL)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [wrapperURL.path] + arguments
    process.environment = ["PATH": "/usr/bin:/bin", "CAPTURE_DIR": directory.path]
    let input = Pipe()
    process.standardInput = input
    let outputURL = directory.appendingPathComponent("stdout")
    try Data().write(to: outputURL)
    process.standardOutput = try FileHandle(forWritingTo: outputURL)
    try process.run()
    input.fileHandleForWriting.write(standardInput)
    try input.fileHandleForWriting.close()
    process.waitUntilExit()
    return process.terminationStatus
}

func capturedHookFile(_ name: String, in directory: URL) throws -> String {
    try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
}

func testClaudeHookWrapperLeavesTheTTYToTheCLI() throws {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let status = try runHookWrapper(
        try BundledResources.claudeHookScriptURL,
        arguments: ["PostToolUse"],
        standardInput: Data(#"{"session_id":"abc"}"#.utf8),
        in: directory
    )

    try expect(status, equals: 0, "wrapper exit status")
    try expect(
        try capturedHookFile("args", in: directory),
        equals: "hook claude PostToolUse --pid \(getpid())",
        "the wrapper passes the agent's PID"
    )
    try expect(try capturedHookFile("tty", in: directory), equals: "unset", "no TTY variable is exported")
    try expect(try capturedHookFile("payload", in: directory), equals: #"{"session_id":"abc"}"#, "payload")
}

func testCodexNotifyWrapperForwardsItsArgumentAsStandardInput() throws {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let payload = #"{"type":"agent-turn-complete","thread-id":"t1"}"#

    let status = try runHookWrapper(
        try BundledResources.codexNotifyScriptURL,
        arguments: [payload],
        standardInput: Data(),
        in: directory
    )

    try expect(status, equals: 0, "wrapper exit status")
    try expect(
        try capturedHookFile("args", in: directory),
        equals: "hook codex-notify --pid \(getpid())",
        "the wrapper passes the agent's PID"
    )
    try expect(try capturedHookFile("payload", in: directory), equals: payload, "argv payload arrives on stdin")
}

/// A tool that fails fires PostToolUseFailure instead of PostToolUse, and it
/// could only fail after its permission prompt was answered.
func testClaudePostToolUseFailureClearsResolvedPermissionPrompt() throws {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory)
    let processor = ClaudeHookProcessor(repository: repository)
    try processor.process(
        event: "Notification",
        payload: claudeHookPayload("failed-tool", extra: #","notification_type":"permission_prompt""#),
        environment: [:],
        processID: 4321,
        now: Date(timeIntervalSince1970: 100)
    )

    try processor.process(
        event: "PostToolUseFailure",
        payload: claudeHookPayload("failed-tool", extra: #","tool_name":"Bash","error":"exit 1""#),
        environment: [:],
        processID: 4321,
        now: Date(timeIntervalSince1970: 200)
    )

    let session = try repository.loadSessions().first.unwrap(or: "session was not saved")
    try expect(session.status, equals: .working, "a failed tool call resumes work")
    try expect(session.attentionReason, equals: nil, "attention reason clears with the prompt")
}

/// The permission relay owns this event; as a lifecycle event it would write
/// state for a request that must never leave memory.
func testClaudePermissionRequestIsNotALifecycleEvent() throws {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory)

    do {
        try ClaudeHookProcessor(repository: repository).process(
            event: "PermissionRequest",
            payload: claudeHookPayload("asking", extra: #","tool_name":"Bash""#),
            environment: [:],
            processID: 4321
        )
        throw TestFailure.expectation("PermissionRequest was processed as a lifecycle event")
    } catch let error as ClaudeHookError {
        try expect(error, equals: .unsupportedEvent("PermissionRequest"), "error")
    }
    try expect(try repository.loadSessions().count, equals: 0, "nothing is stored")
}

/// Leaves a socket file with nobody listening. `sun_path` holds 104 bytes,
/// fewer than a temporary home takes, so it is bound beside it and moved.
func createTestSocketFile(at url: URL) throws {
    let shortURL = FileManager.default.temporaryDirectory
        .appendingPathComponent(String(UUID().uuidString.prefix(8)))
    let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { Darwin.close(descriptor) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let path = Array(shortURL.path.utf8)
    guard path.count < MemoryLayout.size(ofValue: address.sun_path) else {
        throw TestFailure.expectation("temporary directory is too long for a socket: \(shortURL.path)")
    }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard bound == 0, Darwin.rename(shortURL.path, url.path) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

private struct PermissionHookRun {
    let processID: Int32
    let status: Int32
    let output: String
}

/// Runs the real wrapper for PermissionRequest from `<directory>/bin`, as
/// installed, beside a stand-in CLI that records how it was started.
private func runPermissionHook(in directory: URL, installingCLI: Bool = true) throws -> PermissionHookRun {
    let binaryDirectory = directory.appendingPathComponent("bin")
    try FileManager.default.createDirectory(at: binaryDirectory, withIntermediateDirectories: true)
    let wrapperURL = binaryDirectory.appendingPathComponent("claude-hook.sh")
    try FileManager.default.copyItem(at: BundledResources.claudeHookScriptURL, to: wrapperURL)
    if installingCLI {
        let binaryURL = binaryDirectory.appendingPathComponent("moonglade")
        try Data(
            """
            #!/bin/sh
            /usr/bin/printf '%s' "$*" > "$CAPTURE_DIR/args"
            /usr/bin/printf '%s' "$$" > "$CAPTURE_DIR/pid"
            /bin/cat
            """.utf8
        ).write(to: binaryURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [wrapperURL.path, "PermissionRequest"]
    process.environment = ["PATH": "/usr/bin:/bin", "CAPTURE_DIR": directory.path]
    // A file rather than a pipe: a wrapper that leaves without reading would
    // turn the write into SIGPIPE for the whole runner.
    let payloadURL = directory.appendingPathComponent("payload")
    try Data("request".utf8).write(to: payloadURL)
    process.standardInput = try FileHandle(forReadingFrom: payloadURL)
    let output = Pipe()
    process.standardOutput = output
    try process.run()
    try waitForTestProcess(process)
    let printed = output.fileHandleForReading.readDataToEndOfFile()
    return PermissionHookRun(
        processID: process.processIdentifier,
        status: process.terminationStatus,
        output: String(decoding: printed, as: UTF8.self)
    )
}

func testClaudePermissionHookStartsNoCLIWithoutASocket() throws {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let run = try runPermissionHook(in: directory)

    try expect(run.status, equals: 0, "wrapper exit status")
    try expect(run.output, equals: "", "no decision is printed")
    try expect(
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("args").path),
        equals: false,
        "the CLI is not started"
    )
}

/// Leaving a large request in the pipe would break it under Claude.
func testClaudePermissionHookDrainsTheRequestItThrowsAway() throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [
        "-c",
        #"set -o pipefail; /usr/bin/head -c 300000 /dev/zero | /bin/sh "$0" PermissionRequest"#,
        try BundledResources.claudeHookScriptURL.path,
    ]
    try process.run()
    try waitForTestProcess(process)
    try expect(process.terminationStatus, equals: 0, "the writer is not cut off")
}

/// The CLI refuses a request past its bound, and has to read it all the same.
func testDiscardingTheRestOfTheInputReadsItAll() throws {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("large")
    try Data(repeating: 0x61, count: 2 * BoundedInput.maximumPayloadSize).write(to: url)
    let handle = try FileHandle(forReadingFrom: url)
    try expect((try? BoundedInput.read(from: handle)) == nil, equals: true, "past the bound")
    BoundedInput.discardRest(of: handle)
    try expect(try handle.offset(), equals: UInt64(2 * BoundedInput.maximumPayloadSize), "nothing is left")
}

/// Its own prompt is still waiting, whatever a subagent's call came to.
func testASubagentsFailedCallKeepsTheSessionBlocked() throws {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory.appendingPathComponent("state"))
    let processor = ClaudeHookProcessor(repository: repository)
    func send(_ event: String, _ extra: String = "") throws -> AgentSession? {
        try processor.process(
            event: event,
            payload: Data(#"{"session_id":"s","cwd":"/tmp"\#(extra)}"#.utf8),
            environment: [:],
            processID: getpid()
        )
        return try repository.loadSessions().first
    }
    _ = try send("Notification", #","notification_type":"permission_prompt""#)
    try expect(try send("PostToolUseFailure", #","agent_id":"a""#)?.status, equals: .needsAttention, "still blocked")
    try expect(try send("PostToolUseFailure")?.status, equals: .working, "its own call moves it on")
}

func testClaudePermissionHookIgnoresAFileThatIsNotASocket() throws {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try Data().write(to: directory.appendingPathComponent("permission.sock"))

    let run = try runPermissionHook(in: directory)

    try expect(run.status, equals: 0, "wrapper exit status")
    try expect(
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("args").path),
        equals: false,
        "the CLI is not started"
    )
}

func testClaudePermissionHookPassesTheDecisionThrough() throws {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try createTestSocketFile(at: directory.appendingPathComponent("permission.sock"))

    let run = try runPermissionHook(in: directory)

    try expect(run.status, equals: 0, "wrapper exit status")
    try expect(run.output, equals: "request", "the CLI reads the request and its stdout reaches Claude")
    try expect(
        try capturedHookFile("args", in: directory),
        equals: "hook claude-permission --pid \(getpid())",
        "the wrapper passes the agent's PID"
    )
}

/// Claude signals the process it started when the terminal prompt is refused,
/// so the CLI has to be that process rather than a child of it.
func testClaudePermissionHookBecomesTheCLI() throws {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try createTestSocketFile(at: directory.appendingPathComponent("permission.sock"))

    let run = try runPermissionHook(in: directory)

    try expect(try capturedHookFile("pid", in: directory), equals: "\(run.processID)", "the CLI replaces the shell")
}

func testClaudePermissionHookStaysSilentWithoutTheCLI() throws {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try createTestSocketFile(at: directory.appendingPathComponent("permission.sock"))

    let run = try runPermissionHook(in: directory, installingCLI: false)

    try expect(run.status, equals: 0, "wrapper exit status")
    try expect(run.output, equals: "", "no decision is printed")
}

/// A PostToolUse for a large Write carries the file content twice, which
/// passes 1 MiB; hook input stays bounded, just well above that.
func testHookInputAcceptsLargePayloadsWithinTheHookBound() throws {
    let directory = try makeClaudeHookStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try expect(BoundedInput.maximumHookPayloadSize, equals: 16 * 1_048_576, "the hook bound is 16 MiB")
    let largeURL = directory.appendingPathComponent("large")
    try Data(repeating: 0x61, count: 2 * BoundedInput.maximumPayloadSize).write(to: largeURL)
    let oversizedURL = directory.appendingPathComponent("oversized")
    try Data(repeating: 0x61, count: BoundedInput.maximumHookPayloadSize + 1).write(to: oversizedURL)

    let large = try FileHandle(forReadingFrom: largeURL)
    defer { try? large.close() }
    let accepted = try BoundedInput.readHookPayload(from: large)
    try expect(accepted.count, equals: 2 * BoundedInput.maximumPayloadSize, "a 2 MiB hook payload is read whole")

    let oversized = try FileHandle(forReadingFrom: oversizedURL)
    defer { try? oversized.close() }
    do {
        _ = try BoundedInput.readHookPayload(from: oversized)
        throw TestFailure.expectation("hook input over the bound was accepted")
    } catch let error as InputError {
        try expect(error, equals: .payloadTooLarge, "hook input error")
    }
}
