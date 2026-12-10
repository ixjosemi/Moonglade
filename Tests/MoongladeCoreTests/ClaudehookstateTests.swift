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
