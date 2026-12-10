import Darwin
import Foundation

import MoongladeCore

/// The name the repository itself gives a session's document. Documents
/// stored under any other name are not loaded, so tests that write state
/// files by hand go through here.
func stateDocumentURL(in directory: URL, sessionID: String, tool: AgentTool = .claude) throws -> URL {
    let encoded = try StateRepository(directoryURL: directory).encodedIdentifierForTesting(sessionID)
    return directory.appendingPathComponent("\(tool.rawValue)-\(encoded).json")
}

func temporaryStateRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

func persistenceSession(
    _ sessionID: String,
    status: SessionStatus,
    pid: Int32 = 4_000,
    updatedAt seconds: TimeInterval = 1
) -> AgentSession {
    AgentSession(
        tool: .claude,
        sessionID: sessionID,
        pid: pid,
        status: status,
        cwd: "/tmp/\(sessionID)",
        startedAt: Date(timeIntervalSince1970: 0),
        updatedAt: Date(timeIntervalSince1970: seconds)
    )
}

func testAPersistentlyUnreadableDocumentStillRaisesTransitionsForReadableSessions() throws {
    let directory = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory)
    try repository.save(persistenceSession("asks", status: .working))
    try repository.save(persistenceSession("finishes", status: .working))
    try Data("not-json".utf8).write(to: stateDocumentURL(in: directory, sessionID: "stuck"))
    let store = StateStore(repository: repository)
    try store.reload()
    var raised: [String] = []
    var completed: [String] = []
    store.onAttentionRaised = { raised += $0.map(\.sessionID) }
    store.onTurnCompleted = { completed += $0.map(\.sessionID) }

    try repository.save(persistenceSession("asks", status: .needsAttention, updatedAt: 2))
    try repository.save(persistenceSession("finishes", status: .idle, updatedAt: 2))
    try store.reload()

    try expect(raised, equals: ["asks"], "attention is raised beside a stuck document")
    try expect(completed, equals: ["finishes"], "turn completion is raised beside a stuck document")
}

func testAnIncompleteLoadKeepsTheBaselineOfSessionsItCouldNotRead() throws {
    let directory = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory)
    try repository.save(persistenceSession("blocked", status: .needsAttention))
    try repository.save(persistenceSession("fresh", status: .working))
    let store = StateStore(repository: repository)
    try store.reload()
    var raised: [String] = []
    store.onAttentionRaised = { raised += $0.map(\.sessionID) }
    let blockedURL = try stateDocumentURL(in: directory, sessionID: "blocked")
    let blockedData = try Data(contentsOf: blockedURL)

    try Data("not-json".utf8).write(to: blockedURL)
    try repository.save(persistenceSession("fresh", status: .needsAttention, updatedAt: 2))
    try store.reload()
    try expect(raised, equals: ["fresh"], "the readable session is announced")

    try blockedData.write(to: blockedURL)
    try store.reload()
    try expect(raised, equals: ["fresh"], "the unreadable session is not announced again once readable")
}

func testADocumentRemovedBetweenListingAndOpeningIsNotCountedAsSkipped() throws {
    let directory = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: directory) }
    let writer = StateRepository(directoryURL: directory)
    try writer.save(persistenceSession("first", status: .working))
    try writer.save(persistenceSession("second", status: .working))
    let laterURL = try [
        stateDocumentURL(in: directory, sessionID: "first"),
        stateDocumentURL(in: directory, sessionID: "second"),
    ].max { $0.lastPathComponent < $1.lastPathComponent }.unwrap(or: "no documents")
    let removalGate = TestOnceGate()
    var reader = StateRepository(directoryURL: directory)
    reader.didReadDocumentForTesting = {
        guard removalGate.consume() else { return }
        _ = Darwin.unlink(laterURL.path)
    }

    let snapshot = try reader.loadSnapshot()

    try expect(snapshot.sessions.count, equals: 1, "the remaining session loads")
    try expect(snapshot.skippedDocumentCount, equals: 0, "a vanished document is not a skipped one")
}

func testADocumentWhoseNameIsNotItsSessionsIsNotLoaded() throws {
    let directory = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory)
    try repository.save(persistenceSession("named", status: .working))
    // Newer than the canonical document, but stored under a name no writer
    // gives this session, so nothing could ever remove it.
    try validStateJSON(sessionID: "named", status: "needs_attention")
        .write(to: directory.appendingPathComponent("claude-Z.json"))
    let oversizedID = String(repeating: "x", count: 200)
    try validStateJSON(sessionID: oversizedID, status: "needs_attention")
        .write(to: directory.appendingPathComponent("claude-x.json"))

    let snapshot = try repository.loadSnapshot()

    try expect(snapshot.sessions.map(\.status), equals: [.working], "only the canonical document loads")
    try repository.pruneOrphanedEnrichments(against: snapshot)
}

func writeInvalidOwnershipIndex(in directory: URL) throws -> URL {
    let indexURL = directory.appendingPathComponent("convoy-opencode-ownership.index")
    try Data("not-json".utf8).write(to: indexURL)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: indexURL.path)
    return indexURL
}

func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 1) {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
}

func testAFailedBaselineReloadLeavesObservationArmedAndRetries() throws {
    let directory = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory)
    try repository.save(persistenceSession("survivor", status: .working))
    let indexURL = try writeInvalidOwnershipIndex(in: directory)
    let store = StateStore(repository: repository)

    try store.startObserving(pollInterval: 0.05, layers: .polling)
    defer { store.stopObserving() }
    try expect(store.sessions.isEmpty, equals: true, "the failed baseline shows nothing")
    try FileManager.default.removeItem(at: indexURL)
    waitUntil { !store.sessions.isEmpty }

    try expect(store.sessions.map(\.sessionID), equals: ["survivor"], "the next poll retries the baseline")
}

func testTheDirectoryWatcherIsRearmedWhenTheDirectoryReturns() throws {
    let root = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appendingPathComponent("state", isDirectory: true)
    let store = StateStore(repository: StateRepository(directoryURL: directory))
    try store.startObserving(pollInterval: nil, layers: .fileSystem)
    defer { store.stopObserving() }

    try FileManager.default.removeItem(at: directory)
    RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    // Stands in for the next poll or notification, which retries the watch.
    store.reloadRecordingError()
    try validStateJSON(sessionID: "returned", status: "working", pid: Int32(getpid()))
        .writeAtomically(to: stateDocumentURL(in: directory, sessionID: "returned"))
    waitUntil { !store.sessions.isEmpty }

    try expect(store.sessions.map(\.sessionID), equals: ["returned"], "file events resume in the new directory")
}
