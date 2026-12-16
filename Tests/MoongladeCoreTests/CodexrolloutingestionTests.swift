import Darwin
import Foundation
import MoongladeCore

func codexIngestionTemporaryRoot() throws -> URL {
    guard let path = realpath(FileManager.default.temporaryDirectory.path, nil) else {
        throw TestFailure.expectation("temporary directory could not be resolved")
    }
    defer { free(path) }
    return URL(fileURLWithPath: String(cString: path), isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
}

private func codexMetadata(
    id: String = "019afb11-55a1-7000-8000-000000000001",
    timestamp: String = "2026-12-09T23:59:59.123Z",
    cwd: String = "/tmp/codex-rollout-project",
    extra: String = #", "source":"cli""#
) -> String {
    #"{"timestamp":"\#(timestamp)","type":"session_meta","payload":{"id":"\#(id)","timestamp":"\#(timestamp)","cwd":"\#(cwd)","originator":"codex_cli_rs","cli_version":"0.164.0"\#(extra)}}"#
}

private func codexEvent(_ type: String, timestamp: String = "2026-12-10T00:00:01.456Z") -> String {
    #"{"timestamp":"\#(timestamp)","type":"event_msg","payload":{"type":"\#(type)","turn_id":"019afb11-55a1-7000-8000-000000000002"}}"#
}

func testCodexRolloutAcceptsFractionalAndWholeSeconds() throws {
    for timestamp in ["2026-12-09T23:59:59.123Z", "2026-12-09T23:59:59Z"] {
        var parser = CodexRolloutParser(processID: 321)
        let session = try parser.consume(line: Data(codexMetadata(timestamp: timestamp).utf8))
            .unwrap(or: "valid rollout timestamp rejected: \(timestamp)")
        // Verify precision as well as acceptance; persistence rounds to seconds separately.
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let reference = formatter.date(from: "2026-12-09T23:59:59.123Z")!
        let fraction: TimeInterval = timestamp.contains(".123") ? 0 : -0.123
        try expect(abs(session.updatedAt.timeIntervalSince(reference) - fraction) < 0.00001,
                   equals: true, "rollout timestamp precision")
        try expect(session.startedAt, equals: session.updatedAt, "metadata start timestamp")
    }
}

func testCodexRolloutBindsOnlyFirstMetadata() throws {
    var parser = CodexRolloutParser(processID: 321)
    _ = parser.consume(line: Data(codexMetadata(timestamp: "2026-12-09T23:59:59Z").utf8))
    let copied = parser.consume(line: Data(codexMetadata(
        id: "copied-parent", timestamp: "2026-12-10T00:00:00Z"
    ).utf8))
    let event = parser.consume(line: Data(codexEvent("task_complete", timestamp: "2026-12-10T00:00:01Z").utf8))
    try expect(copied == nil, equals: true, "later metadata must not publish")
    try expect(event?.sessionID, equals: "019afb11-55a1-7000-8000-000000000001", "first identity wins")
}

func testCodexRolloutIgnoresSubagentsAndForkedHistory() throws {
    let sources = [
        #", "source":{"subagent":{"thread_spawn":{"parent_thread_id":"parent","depth":1}}}"#,
        #", "source":{"subagent":"review"}"#,
        #", "parent_thread_id":"parent""#,
    ]
    for source in sources {
        for includesParentMetadata in [false, true] {
            var parser = CodexRolloutParser(processID: 321)
            var lines = [codexMetadata(extra: source)]
            if includesParentMetadata {
                lines.append(codexMetadata(id: "parent"))
            }
            lines.append(codexEvent("task_complete"))
            try expect(lines.compactMap { parser.consume(line: Data($0.utf8)) }.isEmpty,
                       equals: true, "subagent rollout stays ignored, including copied history")
        }
    }
}

func testCodexRolloutUnknownSourceShapeStillBindsFirstMetadata() throws {
    // An unrecognised `source` must not drop the first record, or the
    // copied parent record behind it would become the file's identity.
    var parser = CodexRolloutParser(processID: 321)
    let first = parser.consume(line: Data(codexMetadata(
        timestamp: "2026-12-09T23:59:59Z", extra: #", "source":["future-shape"]"#
    ).utf8))
    _ = parser.consume(line: Data(codexMetadata(id: "copied-parent", timestamp: "2026-12-10T00:00:00Z").utf8))
    let event = parser.consume(line: Data(codexEvent("task_complete", timestamp: "2026-12-10T00:00:01Z").utf8))
    try expect(first?.sessionID, equals: "019afb11-55a1-7000-8000-000000000001", "unknown source binds")
    try expect(event?.sessionID, equals: "019afb11-55a1-7000-8000-000000000001", "copied parent ignored")
}

func testCodexRolloutAbortedTurnBecomesIdleWithoutCompletion() throws {
    var parser = CodexRolloutParser(processID: 321)
    _ = parser.consume(line: Data(codexMetadata(timestamp: "2026-12-09T23:59:59Z").utf8))
    _ = parser.consume(line: Data(codexEvent("task_started", timestamp: "2026-12-10T00:00:00Z").utf8))
    let aborted = try parser.consume(line: Data(codexEvent("turn_aborted", timestamp: "2026-12-10T00:00:01Z").utf8))
        .unwrap(or: "aborted turn was ignored")
    try expect(aborted.status, equals: .idle, "aborted turn status")
    try expect(aborted.attentionReason, equals: nil, "interrupt must not signal completion")
}

func testCodexRolloutRejectsInvalidIdentifierBytes() throws {
    for identifier in ["", String(repeating: "a", count: 129), String(repeating: "é", count: 65)] {
        var parser = CodexRolloutParser(processID: 321)
        let metadata = parser.consume(line: Data(codexMetadata(id: identifier, timestamp: "2026-12-09T23:59:59Z").utf8))
        let copied = parser.consume(line: Data(codexMetadata(timestamp: "2026-12-10T00:00:00Z").utf8))
        let event = parser.consume(line: Data(codexEvent("task_started", timestamp: "2026-12-10T00:00:01Z").utf8))
        try expect([metadata, copied, event].compactMap { $0 }.isEmpty,
                   equals: true, "invalid first identity rejects the rollout permanently")
    }
    var parser = CodexRolloutParser(processID: 321)
    try expect(parser.consume(line: Data(codexMetadata(
        id: String(repeating: "é", count: 64), timestamp: "2026-12-09T23:59:59Z"
    ).utf8)) != nil, equals: true, "128 UTF-8 bytes is accepted")
}

func testCodexRolloutPrefilterAllowsJSONWhitespace() throws {
    var parser = CodexRolloutParser(processID: 321)
    let metadata = codexMetadata(timestamp: "2026-12-09T23:59:59Z")
        .replacingOccurrences(of: #""type":"session_meta""#, with: "\"type\" \t: \"session_meta\"")
    try expect(parser.consume(line: Data(metadata.utf8)) != nil, equals: true, "spaced record discriminator")
    let response = #"{"timestamp":"2026-12-10T00:00:00Z","type":"response_item","payload":{"type":"message","content":[{"text":"session_meta and event_msg are prompt text"}]}}"#
    try expect(parser.consume(line: Data(response.utf8)) == nil, equals: true, "response content is ignored")
    try expect(parser.consume(line: Data(codexEvent("task_complete", timestamp: "2026-12-10T00:00:01Z").utf8))?.status,
               equals: .idle, "ignored records do not change parser identity")
}

private struct CodexIngestionFixture {
    let root: URL
    let sessions: URL
    let repository: StateRepository
    let watcher: CodexSessionsWatcher
    let timestamp: String

    init(
        ingestionWindow: TimeInterval? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        root = try codexIngestionTemporaryRoot()
        sessions = root.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        repository = StateRepository(directoryURL: root.appendingPathComponent("state", isDirectory: true))
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        timestamp = formatter.string(from: Date())
        let process = codexIngestionProcess()
        watcher = CodexSessionsWatcher(
            sessionsDirectoryURL: sessions, repository: repository, ingestionWindow: ingestionWindow,
            now: now, processResolver: { session in session.cwd == process.cwd ? process : nil }
        )
    }

    func write(_ lines: [String], path: String = "rollout.jsonl") throws -> URL {
        let url = sessions.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        return url
    }

    func append(_ data: Data, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    func scan() throws {
        var snapshot = try repository.loadSnapshot()
        try watcher.scan(snapshot: &snapshot)
    }
}

private func codexIngestionProcess(
    processID: Int32 = 321, cwd: String = "/tmp/codex-rollout-project"
) -> DetectedAgentProcess {
    DetectedAgentProcess(
        tool: .codex, processID: processID,
        processIdentity: ProcessIdentity(processID: processID, kernelStartTimeMicroseconds: 1),
        cwd: cwd, terminal: TerminalContext()
    )
}

/// A movable clock for the watcher's ingestion window.
private final class CodexIngestionClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ current: Date) { self.current = current }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func set(_ date: Date) {
        lock.lock()
        defer { lock.unlock() }
        current = date
    }
}

func testCodexWatcherKeepsActiveRolloutAcrossMidnightDirectory() throws {
    // A session started at 23:30 stays in that day's directory after
    // midnight; from 01:00 the directory's date is outside the one-hour
    // window, but the tracked rollout must keep being read.
    let calendar = Calendar.current
    let startedAt = try calendar.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 23, minute: 30))
        .unwrap(or: "start date")
    let afterMidnight = try calendar.date(from: DateComponents(year: 2026, month: 3, day: 11, hour: 1, minute: 30))
        .unwrap(or: "post-midnight date")
    let clock = CodexIngestionClock(startedAt)
    let fixture = try CodexIngestionFixture(ingestionWindow: 3600, now: { clock.now })
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let rollout = try fixture.write([codexMetadata(timestamp: formatter.string(from: startedAt))],
                                    path: "2026/03/10/rollout.jsonl")
    try FileManager.default.setAttributes([.modificationDate: startedAt], ofItemAtPath: rollout.path)
    try fixture.scan()
    try expect(try fixture.repository.loadSessions().first?.status, equals: .working, "session before midnight")

    clock.set(afterMidnight)
    try fixture.append(Data((codexEvent("turn_aborted", timestamp: formatter.string(from: afterMidnight)) + "\n").utf8),
                       to: rollout)
    try FileManager.default.setAttributes([.modificationDate: afterMidnight], ofItemAtPath: rollout.path)
    let untracked = try fixture.write([codexMetadata(id: "untracked-old-directory",
                                                     timestamp: formatter.string(from: afterMidnight))],
                                      path: "2026/03/01/rollout.jsonl")
    try FileManager.default.setAttributes([.modificationDate: afterMidnight], ofItemAtPath: untracked.path)
    try fixture.scan()
    let sessions = try fixture.repository.loadSessions()
    try expect(sessions.map(\.sessionID), equals: ["019afb11-55a1-7000-8000-000000000001"],
               "an untracked file in a directory older than the lookback stays skipped")
    try expect(sessions.first?.status, equals: .idle, "tracked rollout read after its day left the window")
}

func testCodexWatcherDiscoversPreMidnightRolloutOnColdLaunch() throws {
    // Moonglade launched at 01:30 has tracked nothing yet; a session started
    // at 23:30 the day before, still writing, sits in yesterday's directory.
    let calendar = Calendar.current
    let startedAt = try calendar.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 23, minute: 30))
        .unwrap(or: "start date")
    let launchedAt = try calendar.date(from: DateComponents(year: 2026, month: 3, day: 11, hour: 1, minute: 30))
        .unwrap(or: "launch date")
    let fixture = try CodexIngestionFixture(ingestionWindow: 3600, now: { launchedAt })
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let lastWrite = launchedAt.addingTimeInterval(-300)
    let rollout = try fixture.write([
        codexMetadata(timestamp: formatter.string(from: startedAt)),
        codexEvent("task_started", timestamp: formatter.string(from: lastWrite)),
    ], path: "2026/03/10/rollout.jsonl")
    try FileManager.default.setAttributes([.modificationDate: lastWrite], ofItemAtPath: rollout.path)
    try fixture.scan()
    try expect(try fixture.repository.loadSessions().first?.status, equals: .working,
               "a live rollout from yesterday's directory is picked up on a cold launch")
}

func testCodexWatcherIsolatesSaveFailuresAndRetriesLatestState() throws {
    let fixture = try CodexIngestionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let blockedID = "blocked-save"
    let processes = [codexIngestionProcess(), codexIngestionProcess(processID: 322, cwd: "/tmp/second-project")]
    let processesByCWD = Dictionary(uniqueKeysWithValues: processes.map { ($0.cwd, $0) })
    fixture.watcher.processResolver = { processesByCWD[$0.cwd] }
    _ = try fixture.write([
        codexMetadata(id: blockedID, timestamp: fixture.timestamp),
        codexEvent("task_complete", timestamp: fixture.timestamp),
    ], path: "a.jsonl")
    _ = try fixture.write([codexMetadata(id: "later-file", timestamp: fixture.timestamp,
                                        cwd: "/tmp/second-project")], path: "z.jsonl")
    var snapshot = try fixture.repository.loadSnapshot()
    let blockedDestination = fixture.repository.directoryURL.appendingPathComponent("codex-YmxvY2tlZC1zYXZl.json")
    try FileManager.default.createDirectory(at: blockedDestination, withIntermediateDirectories: true)
    try fixture.watcher.scan(snapshot: &snapshot)
    try expect(snapshot.sessions.map(\.sessionID), equals: ["later-file"], "later files survive a save failure")
    try FileManager.default.removeItem(at: blockedDestination)
    try fixture.watcher.scan(snapshot: &snapshot)
    let retried = try snapshot.sessions.first { $0.sessionID == blockedID }.unwrap(or: "failed save was not retried")
    try expect(retried.status, equals: .idle, "retry keeps the latest parsed transition")
}

func testCodexInvalidSaveDoesNotRemoveExistingCorrelation() throws {
    let fixture = try CodexIngestionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let valid = AgentSession(tool: .codex, sessionID: "valid", pid: 321, status: .working,
                             cwd: "/tmp/codex-rollout-project", startedAt: Date(), updatedAt: Date())
    try fixture.repository.save(valid)
    let invalid = AgentSession(tool: .codex, sessionID: String(repeating: "x", count: 129), pid: 321,
                               status: .working, cwd: valid.cwd, startedAt: Date(), updatedAt: Date())
    do {
        try fixture.repository.save(invalid)
        throw TestFailure.expectation("oversized identifier was saved")
    } catch StateRepositoryError.sessionIdentifierTooLong {
        // Validation must precede removal of the previous PID correlation.
    }
    try expect(try fixture.repository.loadSessions().map(\.sessionID), equals: ["valid"], "valid correlation survives")
}

func testCodexWatcherDropsOversizedUnterminatedLine() throws {
    let fixture = try CodexIngestionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let rollout = try fixture.write([codexMetadata(timestamp: fixture.timestamp)])
    try fixture.scan()
    try fixture.append(Data(repeating: 0x78, count: 1_048_576 + 65_536), to: rollout)
    try fixture.scan()
    // This JSON-looking suffix still belongs to the oversized physical line.
    try fixture.append(Data((codexEvent("task_complete", timestamp: fixture.timestamp) + "\n").utf8), to: rollout)
    try fixture.scan()
    try expect(try fixture.repository.loadSessions().first?.status, equals: .working, "oversized line suffix stays discarded")
    try fixture.append(Data((codexEvent("task_complete", timestamp: fixture.timestamp) + "\n").utf8), to: rollout)
    try fixture.scan()
    try expect(try fixture.repository.loadSessions().first?.status, equals: .idle, "valid line after oversized partial record")
}

func testCodexWatcherIgnoresSymlinkedRollout() throws {
    let fixture = try CodexIngestionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let outside = fixture.root.appendingPathComponent("outside.jsonl")
    try Data((codexMetadata(timestamp: fixture.timestamp) + "\n").utf8).write(to: outside)
    try FileManager.default.createSymbolicLink(at: fixture.sessions.appendingPathComponent("linked.jsonl"), withDestinationURL: outside)
    try fixture.scan()
    try expect(try fixture.repository.loadSessions().isEmpty, equals: true, "symlinked rollout is ignored")
}

func testCodexWatcherRereadsTruncatedFileFromZero() throws {
    let fixture = try CodexIngestionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    _ = try fixture.write([codexMetadata(id: "before-truncation", timestamp: fixture.timestamp),
                           codexEvent("task_complete", timestamp: fixture.timestamp)])
    try fixture.scan()
    _ = try fixture.write([codexMetadata(id: "after-truncation", timestamp: fixture.timestamp)])
    try fixture.scan()
    let session = try fixture.repository.loadSessions().first.unwrap(or: "truncated rollout was not reread")
    try expect(session.sessionID, equals: "after-truncation", "new metadata after truncation")
    try expect(session.status, equals: .working, "old parser state is discarded")
}

func testCodexWatcherRecoversRecreatedSessionsRoot() throws {
    let fixture = try CodexIngestionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try FileManager.default.removeItem(at: fixture.sessions)
    try fixture.scan()
    _ = try fixture.write([codexMetadata(timestamp: fixture.timestamp)], path: "2020/01/01/rollout.jsonl")
    try fixture.scan()
    try expect(try fixture.repository.loadSessions().first?.status, equals: .working, "recreated root is discovered on next scan")
}

func testCodexSchedulerPollsNestedRolloutsWithoutRootEventScans() throws {
    let fixture = try CodexIngestionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let processID = Int32(getpid())
    let process = DetectedAgentProcess(
        tool: .codex, processID: processID,
        processIdentity: SystemProcessScanner.processIdentity(of: processID),
        cwd: "/tmp/codex-rollout-project", terminal: TerminalContext()
    )
    let scanner = CountingProcessScanner([process])
    let scheduler = ObservationScheduler(
        repository: fixture.repository, processScanner: scanner,
        codexSessionsDirectoryURL: fixture.sessions,
        convoyRunsDirectoryURL: fixture.root.appendingPathComponent("convoy"),
        debounceInterval: 0.01
    )
    defer { scheduler.stop(); scheduler.waitUntilIdle() }
    scheduler.requestTick()
    try expect(scanner.scanned.wait(timeout: .now() + 2), equals: .success, "initial scan")
    scheduler.waitUntilIdle()
    let dayFormatter = DateFormatter()
    dayFormatter.dateFormat = "yyyy/MM/dd"
    let today = dayFormatter.string(from: Date())
    try FileManager.default.createDirectory(
        at: fixture.sessions.appendingPathComponent("2020"), withIntermediateDirectories: true
    )
    try expect(scanner.scanned.wait(timeout: .now() + 0.3), equals: .timedOut,
               "root directory metadata must not trigger an extra process scan")
    for sessionID in ["nested-rollout", "recreated-rollout"] {
        if sessionID == "recreated-rollout" {
            try FileManager.default.removeItem(at: fixture.sessions)
        }
        _ = try fixture.write([codexMetadata(id: sessionID, timestamp: fixture.timestamp)],
                              path: "\(today)/\(sessionID).jsonl")
        scheduler.requestHeartbeatTick()
        try expect(scanner.scanned.wait(timeout: .now() + 2), equals: .success, "heartbeat scan")
        scheduler.waitUntilIdle()
        try expect(try fixture.repository.loadSessions().contains { $0.sessionID == sessionID },
                   equals: true, "heartbeat discovers nested/recreated rollouts")
    }
    try expect(scanner.scanCount, equals: 3, "only requested ticks scan processes")
}
