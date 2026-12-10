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

/// Exit status of a child that tries the state lock once: 0 when it took
/// the lock, 1 when another process holds it. POSIX record locks are per
/// process, so only a foreign process can see whether this one holds it.
func stateLockProbe(at lockURL: URL) throws -> Int32 {
    let probe = Process()
    probe.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    probe.arguments = ["--try-state-lock", lockURL.path]
    try probe.run()
    probe.waitUntilExit()
    return probe.terminationStatus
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

func testASaveDoesNotDependOnTheConvoyOwnershipIndex() throws {
    let directory = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory)
    try repository.prepareDirectory()
    _ = try writeInvalidOwnershipIndex(in: directory)

    try repository.save(persistenceSession("hooked", status: .working))
    var fallback = persistenceSession("reaper-4100", status: .idle, pid: 4_100)
    fallback = AgentSession(
        tool: fallback.tool,
        sessionID: fallback.sessionID,
        pid: fallback.pid,
        status: fallback.status,
        cwd: fallback.cwd,
        startedAt: fallback.startedAt,
        updatedAt: fallback.updatedAt,
        source: .reaper
    )
    try repository.save(fallback)

    try expect(
        try repository.loadLifecycleSessions().map(\.sessionID).sorted(),
        equals: ["hooked", "reaper-4100"],
        "both saves landed beside a corrupt index"
    )
}

func testRemovingASessionKeepsADocumentRewrittenSinceTheSnapshot() throws {
    let directory = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory)
    try repository.save(persistenceSession("resumed", status: .idle, pid: 4_000))
    let stale = try repository.loadSessions().first.unwrap(or: "session was not saved")
    // The next invocation's SessionStart rewrites the document before the
    // reaper acts on what it read at the start of its tick.
    try repository.save(persistenceSession("resumed", status: .working, pid: 4_001, updatedAt: 2))

    let removedStale = try repository.remove(stale)

    try expect(removedStale, equals: false, "a removal that kept the document says so")
    try expect(
        try repository.loadSessions().map(\.pid),
        equals: [4_001],
        "the rewritten document survives a removal decided on the old one"
    )
    let removedCurrent = try repository.remove(
        try repository.loadSessions().first.unwrap(or: "document vanished")
    )
    try expect(removedCurrent, equals: true, "a removal that acted says so")
    try expect(try repository.loadSessions().isEmpty, equals: true, "an unchanged document is removed")
}

func testTheReaperKeepsAndTracksASessionResumedDuringItsTick() throws {
    let directory = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory)
    let pid = Int32(getpid())
    let terminal = TerminalContext(tty: "/dev/ttys001")
    let now = Date()
    try repository.save(AgentSession(
        tool: .claude,
        sessionID: "resumed",
        pid: pid,
        status: .ended,
        cwd: "/tmp/resumed",
        startedAt: now.addingTimeInterval(-120),
        updatedAt: now.addingTimeInterval(-60),
        terminal: terminal
    ))
    var snapshot = try repository.loadSnapshot()
    // SessionStart of the resumed process lands after the tick's snapshot
    // read the ended document, and before the reaper acts on it.
    try repository.save(AgentSession(
        tool: .claude,
        sessionID: "resumed",
        pid: pid,
        status: .working,
        cwd: "/tmp/resumed",
        startedAt: now,
        updatedAt: now,
        terminal: terminal
    ))
    let process = DetectedAgentProcess(
        tool: .claude,
        processID: pid,
        processIdentity: SystemProcessScanner.processIdentity(of: pid),
        cwd: "/tmp/resumed",
        terminal: terminal
    )

    let result = try ReaperService(repository: repository, now: { now }).reap(
        detected: [process],
        preservingSessionIDs: [],
        snapshot: &snapshot
    )

    try expect(result.removedSessionIDs, equals: [], "a kept document is not reported as reaped")
    try expect(result.createdSessionIDs, equals: [], "the resumed process needs no fallback")
    try expect(
        snapshot.sessions.map(\.status),
        equals: [.working],
        "the snapshot holds the rewritten row instead of dropping it"
    )
}

func testAnIncompleteLoadForgetsTheBaselineOfSessionsThatEnded() throws {
    let directory = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory)
    let asking = persistenceSession("asking", status: .needsAttention)
    try repository.save(asking)
    try Data("not-json".utf8).write(to: stateDocumentURL(in: directory, sessionID: "stuck"))
    let store = StateStore(repository: repository)
    try store.reload()
    var raised: [String] = []
    store.onAttentionRaised = { raised += $0.map(\.sessionID) }

    try repository.remove(asking)
    try store.reload()
    // Resumed under the same session ID, it asks again.
    try repository.save(persistenceSession("asking", status: .needsAttention, updatedAt: 2))
    try store.reload()

    try expect(raised, equals: ["asking"], "a session that ended is announced again beside a stuck document")
}

func enrichedPersistenceSession(
    in directory: URL,
    terminal: TerminalContext = TerminalContext(termProgram: "ghostty", tty: "/dev/ttys001")
) throws -> (StateRepository, AgentSession, DetectedAgentProcess) {
    let repository = StateRepository(directoryURL: directory)
    let pid = Int32(getpid())
    let session = persistenceSession("enriched", status: .working, pid: pid)
    try repository.save(session)
    let process = DetectedAgentProcess(
        tool: .claude,
        processID: pid,
        processIdentity: SystemProcessScanner.processIdentity(of: pid),
        cwd: session.cwd,
        terminal: terminal
    )
    var snapshot = try repository.loadSnapshot()
    _ = try repository.saveEnrichment(
        for: session,
        process: process,
        terminal: terminal,
        updating: &snapshot
    )
    return (repository, session, process)
}

func overlayURLs(in directory: URL) throws -> [URL] {
    try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "overlay" }
}

func testAReplacementDuringAnEnrichmentWriteDoesNotRetireTheOverlay() throws {
    let directory = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: directory) }
    let (writer, session, process) = try enrichedPersistenceSession(in: directory)
    var repository = writer
    let documentURL = try stateDocumentURL(in: directory, sessionID: session.sessionID)
    let documentData = try Data(contentsOf: documentURL)
    var snapshot = try repository.loadSnapshot()
    // Each gate replaces the lifecycle document under the first read that
    // follows, as a plugin's lock-free rename can.
    let reloadGate = TestOnceGate()
    repository.didReadDocumentForTesting = {
        guard reloadGate.consume() else { return }
        try? documentData.write(to: documentURL, options: .atomic)
    }

    let reloaded = try repository.reload(session, updating: &snapshot)

    try expect(reloaded?.sessionID, equals: session.sessionID, "a reload retries a replaced read")
    let enrichmentGate = TestOnceGate()
    repository.didReadDocumentForTesting = {
        guard enrichmentGate.consume() else { return }
        try? documentData.write(to: documentURL, options: .atomic)
    }
    let enriched = try repository.saveEnrichment(
        for: session,
        process: process,
        terminal: TerminalContext(termProgram: "ghostty", tty: "/dev/ttys002"),
        updating: &snapshot
    )
    try expect(enriched?.terminal.tty, equals: "/dev/ttys002", "the enrichment write retries a replaced read")
    try expect(try overlayURLs(in: directory).count, equals: 1, "the overlay survives a replaced read")
}

func testAnUnreadableLifecycleDocumentFailsAnEnrichmentWriteLoudly() throws {
    let directory = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: directory) }
    let (repository, session, process) = try enrichedPersistenceSession(in: directory)
    var snapshot = try repository.loadSnapshot()
    let documentURL = try stateDocumentURL(in: directory, sessionID: session.sessionID)
    try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: documentURL.path)

    var failure: Error?
    do {
        _ = try repository.saveEnrichment(
            for: session,
            process: process,
            terminal: TerminalContext(termProgram: "ghostty", tty: "/dev/ttys002"),
            updating: &snapshot
        )
    } catch {
        failure = error
    }

    try expect(failure == nil, equals: false, "an unreadable document is an error, not an absence")
    try expect(try overlayURLs(in: directory).count, equals: 1, "the overlay is kept")
}

func testAnOversizedWindowTitleIsTruncatedInsteadOfAbortingEnrichment() throws {
    let directory = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: directory) }
    let title = String(repeating: "é", count: 20_000)
    let (repository, _, _) = try enrichedPersistenceSession(
        in: directory,
        terminal: TerminalContext(termProgram: "ghostty", tty: "/dev/ttys001", windowTitleHint: title)
    )

    let hint = try (repository.loadSessions().first?.terminal.windowTitleHint)
        .unwrap(or: "the overlay was not written")
    try expect(hint.utf8.count, equals: 1_024, "the title is cut to its byte budget")
    try expect(title.hasPrefix(hint), equals: true, "the title is cut on a character boundary")
}

func testSecureFileReaderReportsAnOversizedFileAsTooLarge() throws {
    let directory = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: directory) }
    let fileURL = directory.appendingPathComponent("large.json")
    try Data(count: 64).write(to: fileURL)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)

    var failure: Error?
    do {
        _ = try SecureFileReader.read(at: fileURL, maximumSize: 32)
    } catch {
        failure = error
    }

    try expect(
        failure as? SecureFileReaderError,
        equals: .tooLarge,
        "an oversized private file is too large, not insecure"
    )
}

func testPruningSweepsStaleTemporaryFiles() throws {
    let directory = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory)
    try repository.prepareDirectory()
    let staleURL = directory.appendingPathComponent(".stale-writer.tmp")
    let freshURL = directory.appendingPathComponent(".fresh-writer.tmp")
    try Data("{}".utf8).write(to: staleURL)
    try Data("{}".utf8).write(to: freshURL)
    try FileManager.default.setAttributes(
        [.modificationDate: Date().addingTimeInterval(-120)],
        ofItemAtPath: staleURL.path
    )

    try repository.pruneOrphanedEnrichments(against: try repository.loadSnapshot())

    try expect(FileManager.default.fileExists(atPath: staleURL.path), equals: false, "a stale temporary is swept")
    try expect(FileManager.default.fileExists(atPath: freshURL.path), equals: true, "a write in flight is kept")
}

func testPruningWithNoOrphansDoesNotWaitForTheWriteLock() throws {
    let root = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let repository = StateRepository(directoryURL: root.appendingPathComponent("state"))
    try repository.save(persistenceSession("owned", status: .working))
    let holder = Process()
    holder.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    holder.arguments = ["--hold-state-lock", repository.writeLockURL.path, "1200"]
    let holderOutput = Pipe()
    holder.standardOutput = holderOutput
    try holder.run()
    defer {
        holder.terminate()
        holder.waitUntilExit()
    }
    _ = holderOutput.fileHandleForReading.readData(ofLength: 7)
    let defaultTimeout = StateRepository.writeLockAcquisitionTimeout
    StateRepository.writeLockAcquisitionTimeout = 0.2
    defer { StateRepository.writeLockAcquisitionTimeout = defaultTimeout }

    try repository.pruneOrphanedEnrichments(against: try repository.loadSnapshot())
}

func testANestedWriteLockStillHoldsTheFileLock() throws {
    let root = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let lockURL = root.appendingPathComponent(".moonglade-state-write.lock")
    let lock = StateDirectoryWriteLock.forLockFile(at: lockURL)
    var probeInside: Int32 = -1

    try lock.withLock {
        try lock.withLock {}
        probeInside = try stateLockProbe(at: lockURL)
    }

    try expect(probeInside, equals: 1, "the outer writer still holds the lock after a nested one")
    try expect(try stateLockProbe(at: lockURL), equals: 0, "the outermost writer releases it")
}

func testDirectoriesSharingALockFileShareTheInProcessWriteLock() throws {
    let root = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let first = StateRepository(directoryURL: root.appendingPathComponent("first"))
    let second = StateRepository(directoryURL: root.appendingPathComponent("second"))
    try expect(first.writeLockURL, equals: second.writeLockURL, "siblings share one lock file")
    let secondSaved = DispatchSemaphore(value: 0)
    var probeInside: Int32 = -1

    try StateDirectoryWriteLock.forLockFile(at: first.writeLockURL).withLock {
        DispatchQueue.global().async {
            try? second.save(persistenceSession("second", status: .working))
            secondSaved.signal()
        }
        usleep(200_000)
        probeInside = try stateLockProbe(at: first.writeLockURL)
    }
    secondSaved.wait()

    try expect(probeInside, equals: 1, "the sibling's writer waited instead of dropping the lock")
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
