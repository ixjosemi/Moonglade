import Darwin
import Foundation
import MoongladeCore

func testConvoyOwnershipProjectsEveryRunnerAndProducerRewrite() throws {
    let (state, runs) = try makeConvoyTestDirectories()
    defer { try? FileManager.default.removeItem(at: state.deletingLastPathComponent()) }
    let repository = StateRepository(directoryURL: state)
    let owned = AgentSession(
        tool: .claude, sessionID: "claude-phase", pid: Int32(getpid()),
        status: .working, cwd: "/tmp/project", startedAt: Date(), updatedAt: Date()
    )
    try repository.save(owned)
    try writeConvoyRunFixture(
        at: runs, runID: "claude-run", serverPid: Int32(getpid()),
        serverStartedAt: Date().addingTimeInterval(-30),
        phases: [("implement", "running", owned.sessionID)]
    )
    let watcher = ConvoyRunsWatcher(runsDirectoryURL: runs, repository: repository)
    try watcher.scan(detected: [detectedConvoyProcess()])
    try expect(try repository.loadSessions().map(\.sessionID), equals: ["claude-run"], "Claude phase is internal")

    var snapshot = try repository.loadSnapshot()
    try repository.save(owned, updating: &snapshot)
    try expect(snapshot.sessions.map(\.sessionID), equals: ["claude-run"], "snapshot upsert preserves projection")
    try expect(try repository.loadSnapshot().convoyOwnedSessions.map(\.sessionID), equals: ["claude-phase"], "owned Claude document keeps its process")
    try expect(try repository.loadLifecycleSessions().count, equals: 2, "native lifecycle remains available")
}

func testConvoyFinishedRunRetiresHiddenDocumentsAndLateWrites() throws {
    let (state, runs) = try makeConvoyTestDirectories()
    defer { try? FileManager.default.removeItem(at: state.deletingLastPathComponent()) }
    let repository = StateRepository(directoryURL: state)
    let session = AgentSession(
        tool: .claude, sessionID: "finished-phase", pid: Int32(getpid()),
        status: .ended, cwd: "/tmp/project", startedAt: Date(), updatedAt: Date()
    )
    try repository.save(session)
    var snapshot = try repository.loadSnapshot()
    _ = try repository.saveEnrichment(
        for: session,
        process: DetectedAgentProcess(
            tool: .claude, processID: Int32(getpid()),
            processIdentity: SystemProcessScanner.processIdentity(of: Int32(getpid())),
            cwd: session.cwd, terminal: TerminalContext(tty: "/dev/ttys001")
        ),
        terminal: TerminalContext(tty: "/dev/ttys001"), updating: &snapshot
    )
    try writeConvoyRunFixture(
        at: runs, runID: "finished-run", serverPid: 1, serverStartedAt: Date(),
        phases: [("implement", "completed", session.sessionID)], includeServer: false
    )
    let watcher = ConvoyRunsWatcher(runsDirectoryURL: runs, repository: repository)
    try watcher.scan(detected: [])
    try expect(try repository.loadLifecycleSessions().isEmpty, equals: true, "finished phase is retired")
    let remainingFiles = try FileManager.default.contentsOfDirectory(at: state, includingPropertiesForKeys: nil)
    try expect(remainingFiles.contains { $0.pathExtension == "overlay" }, equals: false, "overlay is retired too")
    try repository.save(session)
    try expect(try repository.loadSessions().isEmpty, equals: true, "late hook remains hidden")
    try watcher.scan(detected: [])
    try expect(try repository.loadLifecycleSessions().isEmpty, equals: true, "cached finished inventory cleans late hook")
    let orphanOverlay = state.appendingPathComponent(
        "enrichment-claude-\(try repository.encodedIdentifierForTesting(session.sessionID)).overlay"
    )
    try Data("{}".utf8).write(to: orphanOverlay)
    try watcher.scan(detected: [])
    try expect(FileManager.default.fileExists(atPath: orphanOverlay.path), equals: false, "finished ownership also retires an overlay whose producer removed the lifecycle")
}

func testConvoyOwnershipPruningKeepsEveryRunnersOverlay() throws {
    let (state, runs) = try makeConvoyTestDirectories()
    defer { try? FileManager.default.removeItem(at: state.deletingLastPathComponent()) }
    let repository = StateRepository(directoryURL: state)
    try repository.prepareDirectory()
    // The filename alone establishes ownership; overlay decoding is unrelated to orphan pruning.
    let overlay = state.appendingPathComponent("enrichment-claude-\(try repository.encodedIdentifierForTesting("active-phase")).overlay")
    try Data("{}".utf8).write(to: overlay)
    try writeConvoyRunFixture(
        at: runs, runID: "active-run", serverPid: 1, serverStartedAt: Date(),
        phases: [("implement", "running", "active-phase")]
    )
    try ConvoyRunsWatcher(runsDirectoryURL: runs, repository: repository).scan(detected: [])
    try repository.pruneOrphanedEnrichments(against: repository.loadSnapshot())
    try expect(FileManager.default.fileExists(atPath: overlay.path), equals: true, "hidden Claude overlay retains its owner")
}

func testConvoyFinishedOwnershipCacheSurvivesMoreThan64Runs() throws {
    let (state, runs) = try makeConvoyTestDirectories()
    defer { try? FileManager.default.removeItem(at: state.deletingLastPathComponent()) }
    var metadataURLs: [URL] = []
    for index in 0..<70 {
        let runID = "finished-\(index)"
        try writeConvoyRunFixture(
            at: runs, runID: runID, serverPid: 1, serverStartedAt: Date(),
            phases: [("implement", "completed", "phase-\(index)")], includeServer: false
        )
        metadataURLs.append(runs.appendingPathComponent(runID).appendingPathComponent("metadata.json"))
    }
    let counter = ConvoyMetadataParseCounter()
    let watcher = ConvoyRunsWatcher(
        runsDirectoryURL: runs, repository: StateRepository(directoryURL: state),
        metadataParseObserver: { counter.record($0) }
    )
    try watcher.scan(detected: [])
    watcher.invalidateOwnershipInventory()
    try watcher.scan(detected: [detectedConvoyProcess()])
    for metadataURL in metadataURLs {
        try expect(counter.count(for: metadataURL), equals: 1, "each unchanged historical run parses once")
    }
    try writeConvoyRunFixture(
        at: runs, runID: "finished-0", serverPid: 1, serverStartedAt: Date(),
        phases: [("implement", "completed", "replacement-phase")], includeServer: false
    )
    watcher.invalidateOwnershipInventory()
    try watcher.scan(detected: [])
    try expect(counter.count(for: metadataURLs[0]), equals: 2, "changed finished fingerprint reparses")
}

func testConvoyAbsentDirectoryDoesNotAcquireStateWriteLock() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let state = root.appendingPathComponent("state")
    let runs = root.appendingPathComponent("runs")
    let watcher = ConvoyRunsWatcher(runsDirectoryURL: runs, repository: StateRepository(directoryURL: state))
    for _ in 0..<2 { try watcher.scan(detected: []) }
    try expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(".moonglade-state-write.lock").path), equals: false, "absent inventory never locks state")
    try writeConvoyRunFixture(
        at: runs, runID: "new-run", serverPid: 1, serverStartedAt: Date(),
        phases: [("implement", "running", "new-phase")]
    )
    try watcher.scan(detected: [])
    try expect(FileManager.default.fileExists(atPath: state.appendingPathComponent("convoy-opencode-ownership.index").path), equals: true, "directory appearance invalidates absence")
}

func testConvoyCachedInventoryRepairsIndexCorruption() throws {
    let (state, runs) = try makeConvoyTestDirectories()
    defer { try? FileManager.default.removeItem(at: state.deletingLastPathComponent()) }
    let repository = StateRepository(directoryURL: state)
    try writeConvoyRunFixture(
        at: runs, runID: "repair-run", serverPid: 1, serverStartedAt: Date(),
        phases: [("implement", "running", "repair-phase")]
    )
    let watcher = ConvoyRunsWatcher(runsDirectoryURL: runs, repository: repository)
    try watcher.scan(detected: [])
    let index = state.appendingPathComponent("convoy-opencode-ownership.index")
    let original = try Data(contentsOf: index)
    try Data("truncated".utf8).write(to: index)
    try watcher.scan(detected: [])
    try expect(try Data(contentsOf: index), equals: original, "cached complete inventory repairs corruption")
    try FileManager.default.removeItem(at: index)
    try watcher.scan(detected: [])
    try expect(try Data(contentsOf: index), equals: original, "cached inventory repairs missing index")
}

func testConvoyPublicationRejectsInvalidIdentifiersAndNormalizesTargetDirectory() throws {
    let (state, runs) = try makeConvoyTestDirectories()
    defer { try? FileManager.default.removeItem(at: state.deletingLastPathComponent()) }
    let repository = StateRepository(directoryURL: state)
    let process = detectedConvoyProcess()
    for (runID, targetDir) in [(String(repeating: "é", count: 65), "/tmp/project"), ("relative-run", "relative/path")] {
        try writeConvoyRunFixture(
            at: runs, runID: runID, serverPid: process.processID,
            serverStartedAt: Date().addingTimeInterval(-10), targetDir: targetDir,
            phases: [("implement", "running", nil)]
        )
    }
    let watcher = ConvoyRunsWatcher(runsDirectoryURL: runs, repository: repository)
    try watcher.scan(detected: [process])
    try expect(try repository.loadSessions().isEmpty, equals: true, "invalid runs do not publish")
    try writeConvoyRunFixture(
        at: runs, runID: "normalized-run", serverPid: process.processID,
        serverStartedAt: Date().addingTimeInterval(-5), targetDir: "/tmp/project/../convoy-target/",
        phases: [("implement", "running", nil)]
    )
    try watcher.scan(detected: [process])
    try expect(try repository.loadSessions().first?.cwd, equals: "/tmp/convoy-target", "target directory is normalized")
}

func testConvoySaveFailureDoesNotAbortOtherRunsOrFinalGrace() throws {
    let (state, runs) = try makeConvoyTestDirectories()
    defer { try? FileManager.default.removeItem(at: state.deletingLastPathComponent()) }
    let repository = StateRepository(directoryURL: state)
    try repository.prepareDirectory()
    let blockedURL = state.appendingPathComponent("convoy-\(try repository.encodedIdentifierForTesting("blocked-run")).json")
    try FileManager.default.createDirectory(at: blockedURL, withIntermediateDirectories: true)
    let processes = ["blocked-run", "healthy-run"].enumerated().map { index, _ in
        DetectedAgentProcess(tool: .convoy, processID: Int32(500_000 + index), cwd: "/tmp/convoy-target", terminal: TerminalContext(), elapsedSeconds: 60)
    }
    for (runID, process) in zip(["blocked-run", "healthy-run"], processes) {
        try writeConvoyRunFixture(
            at: runs, runID: runID, serverPid: process.processID,
            serverStartedAt: Date().addingTimeInterval(-20), phases: [("implement", "running", nil)]
        )
    }
    let watcher = ConvoyRunsWatcher(runsDirectoryURL: runs, repository: repository)
    let result = try watcher.observe(detected: processes, isHeartbeat: false)
    try expect(result.preservingSessionIDs, equals: ["convoy-healthy-run"], "unsavable run does not prevent healthy run tracking")
    try expect(try repository.loadSessions().map(\.sessionID), equals: ["healthy-run"], "healthy run publishes")
    try FileManager.default.removeItem(at: blockedURL)
    _ = try watcher.observe(detected: processes, isHeartbeat: false)
    try FileManager.default.removeItem(at: blockedURL)
    try FileManager.default.createDirectory(at: blockedURL, withIntermediateDirectories: true)
    let final = try watcher.observe(detected: [], isHeartbeat: true)
    try expect(final.preservingSessionIDs.count, equals: 2, "a final-state save error does not abort grace updates")
    let expired = try watcher.observe(detected: [], isHeartbeat: true)
    try expect(expired.preservingSessionIDs.isEmpty, equals: true, "both runs expire grace")
}

func testConvoyReplacementStaysTrackedWhenSupersededRunCannotRetire() throws {
    let (state, runs) = try makeConvoyTestDirectories()
    defer { try? FileManager.default.removeItem(at: state.deletingLastPathComponent()) }
    let repository = StateRepository(directoryURL: state)
    let identity = ProcessIdentity(processID: 765_435, kernelStartTimeMicroseconds: 123_456_792)
    let process = DetectedAgentProcess(
        tool: .convoy, processID: 765_435, processIdentity: identity,
        cwd: "/tmp/convoy-target", terminal: TerminalContext(), elapsedSeconds: 120
    )
    try writeConvoyRunFixture(
        at: runs, runID: "first-run", serverPid: process.processID,
        serverStartedAt: Date().addingTimeInterval(-60), phases: [("implement", "running", nil)]
    )
    let watcher = ConvoyRunsWatcher(runsDirectoryURL: runs, repository: repository)
    _ = try watcher.observe(detected: [process], isHeartbeat: false)
    // A non-empty directory at the superseded run's overlay path makes its removal fail.
    let blockedOverlay = state.appendingPathComponent(
        "enrichment-convoy-\(try repository.encodedIdentifierForTesting("first-run")).overlay"
    )
    try FileManager.default.createDirectory(at: blockedOverlay, withIntermediateDirectories: true)
    try Data("x".utf8).write(to: blockedOverlay.appendingPathComponent("pin"))
    try writeConvoyRunFixture(
        at: runs, runID: "second-run", serverPid: process.processID,
        serverStartedAt: Date().addingTimeInterval(-30), phases: [("implement", "running", nil)]
    )

    let result = try watcher.observe(detected: [process], isHeartbeat: false)

    try expect(
        result.preservingSessionIDs.contains("convoy-second-run"),
        equals: true,
        "a persisted replacement stays tracked when retiring the superseded run fails"
    )
}

func testSchedulerHidesLiveClaudeConvoyPhaseFromReaperFallback() throws {
    let (state, runs) = try makeConvoyTestDirectories()
    defer { try? FileManager.default.removeItem(at: state.deletingLastPathComponent()) }
    let repository = StateRepository(directoryURL: state)
    let claudePid = Int32(getppid())
    let identity = SystemProcessScanner.processIdentity(of: claudePid)
    try repository.save(AgentSession(
        tool: .claude, sessionID: "claude-phase-uuid", pid: claudePid, processIdentity: identity,
        status: .working, cwd: "/tmp/convoy-target", startedAt: Date(), updatedAt: Date()
    ))
    try writeConvoyRunFixture(
        at: runs, runID: "20261210-101010-live", serverPid: Int32(getpid()),
        serverStartedAt: Date().addingTimeInterval(-30),
        phases: [("implement", "running", "claude-phase-uuid")]
    )
    // Convoy runs its phases inside the terminal it was launched from, so
    // the phase process carries the terminal evidence that admits a fallback.
    let claudeProcess = DetectedAgentProcess(
        tool: .claude, processID: claudePid, processIdentity: identity,
        cwd: "/tmp/convoy-target", terminal: TerminalContext(termProgram: "ghostty", tty: "/dev/ttys009"),
        elapsedSeconds: 60
    )
    let scheduler = ObservationScheduler(
        repository: repository,
        processScanner: TestProcessScanner([detectedConvoyProcess(), claudeProcess]),
        codexSessionsDirectoryURL: state.deletingLastPathComponent().appendingPathComponent("codex", isDirectory: true),
        convoyRunsDirectoryURL: runs,
        debounceInterval: 0.01
    )
    defer {
        scheduler.stop()
        scheduler.waitUntilIdle()
    }
    let completion = StartupCompletionProbe()
    scheduler.startWithInitialReconciliation { completion.record() }
    let deadline = Date().addingTimeInterval(2)
    while !completion.completionRan, Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    try expect(completion.completionRan, equals: true, "initial reconciliation completed")
    scheduler.waitUntilIdle()
    try expect(
        try repository.loadSessions().map { "\($0.tool.rawValue):\($0.sessionID)" },
        equals: ["convoy:20261210-101010-live"],
        "a live Claude phase shows only as its pipeline row"
    )
}

func testReaperCreatesNoFallbackForHiddenPhaseProcess() throws {
    let (state, runs) = try makeConvoyTestDirectories()
    defer { try? FileManager.default.removeItem(at: state.deletingLastPathComponent()) }
    let repository = StateRepository(directoryURL: state)
    let pid = Int32(getpid())
    let identity = SystemProcessScanner.processIdentity(of: pid)
    try repository.save(AgentSession(
        tool: .claude, sessionID: "hidden-phase", pid: pid, processIdentity: identity,
        status: .working, cwd: "/tmp/convoy-worktree", startedAt: Date(), updatedAt: Date()
    ))
    try writeConvoyRunFixture(
        at: runs, runID: "hidden-run", serverPid: 1, serverStartedAt: Date(),
        phases: [("implement", "running", "hidden-phase")]
    )
    try ConvoyRunsWatcher(runsDirectoryURL: runs, repository: repository).refreshOwnershipIndex()
    let phaseProcess = DetectedAgentProcess(
        tool: .claude, processID: pid, processIdentity: identity,
        cwd: "/tmp/convoy-worktree", terminal: TerminalContext(tty: "/dev/ttys009")
    )
    let unrelatedProcess = DetectedAgentProcess(
        tool: .codex, processID: pid, processIdentity: identity,
        cwd: "/tmp/convoy-worktree", terminal: TerminalContext(tty: "/dev/ttys009")
    )

    let result = try ReaperService(repository: repository).reap(detected: [phaseProcess, unrelatedProcess])

    try expect(result.createdSessionIDs, equals: ["reaper-\(pid)"], "only the unclaimed process gets a fallback")
    try expect(
        try repository.loadSessions().map(\.tool),
        equals: [.codex],
        "the hidden phase's process does not return as a fallback row"
    )
}

func testConvoyRejectedPublicationStillIndexesPhaseOwnership() throws {
    let (state, runs) = try makeConvoyTestDirectories()
    defer { try? FileManager.default.removeItem(at: state.deletingLastPathComponent()) }
    let repository = StateRepository(directoryURL: state)
    try repository.save(AgentSession(
        tool: .opencode, sessionID: "ses_phase", pid: Int32(getpid()),
        status: .working, cwd: "/tmp/x", startedAt: Date(), updatedAt: Date()
    ))
    try repository.mergeConvoyOwnedSessionIDs(["ses_stale"])
    try writeConvoyRunFixture(
        at: runs, runID: "relative-run", serverPid: 1, serverStartedAt: Date(),
        targetDir: "relative/dir", phases: [("implement", "running", "ses_phase")]
    )
    try writeConvoyRunFixture(
        at: runs, runID: String(repeating: "r", count: 129), serverPid: 1, serverStartedAt: Date(),
        phases: [("implement", "running", "ses_long_run_phase")]
    )
    try ConvoyRunsWatcher(runsDirectoryURL: runs, repository: repository).refreshOwnershipIndex()
    try expect(try repository.loadSessions().isEmpty, equals: true, "an unpublishable run still owns its phases")
    let index = try JSONSerialization.jsonObject(
        with: Data(contentsOf: state.appendingPathComponent("convoy-opencode-ownership.index"))
    ) as? [String: Any]
    try expect(
        index?["session_ids"] as? [String],
        equals: ["ses_long_run_phase", "ses_phase"],
        "a complete inventory prunes stale IDs despite unpublishable runs"
    )
}

func testConvoyAbsentDirectoryPerformsNoOwnershipIndexWork() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let state = root.appendingPathComponent("state")
    try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    // An index the merge would refuse proves the merge never ran.
    try Data("truncated".utf8).write(to: state.appendingPathComponent("convoy-opencode-ownership.index"))
    let watcher = ConvoyRunsWatcher(
        runsDirectoryURL: root.appendingPathComponent("runs"),
        repository: StateRepository(directoryURL: state)
    )
    for _ in 0..<2 {
        try expect(try watcher.refreshOwnershipIndex(), equals: false, "absent runs directory changes nothing")
    }
}

func testConvoyCachedInventoryWithUnchangedIndexTakesNoWriteLock() throws {
    let (state, runs) = try makeConvoyTestDirectories()
    defer { try? FileManager.default.removeItem(at: state.deletingLastPathComponent()) }
    try writeConvoyRunFixture(
        at: runs, runID: "steady-run", serverPid: 1, serverStartedAt: Date(),
        phases: [("implement", "running", "steady-phase")]
    )
    let watcher = ConvoyRunsWatcher(runsDirectoryURL: runs, repository: StateRepository(directoryURL: state))
    try expect(try watcher.refreshOwnershipIndex(), equals: true, "first inventory writes the index")
    let lockURL = state.deletingLastPathComponent().appendingPathComponent(".moonglade-state-write.lock")
    try FileManager.default.removeItem(at: lockURL)
    try expect(try watcher.refreshOwnershipIndex(), equals: false, "unchanged index is not rewritten")
    try expect(FileManager.default.fileExists(atPath: lockURL.path), equals: false, "unchanged index takes no write lock")
}

func testConvoyRetirementSkipsAnUnremovableEntry() throws {
    let (state, runs) = try makeConvoyTestDirectories()
    defer { try? FileManager.default.removeItem(at: state.deletingLastPathComponent()) }
    let repository = StateRepository(directoryURL: state)
    try repository.prepareDirectory()
    for sessionID in ["blocked-phase", "healthy-phase"] {
        try writeConvoyRunFixture(
            at: runs, runID: "run-\(sessionID)", serverPid: 1, serverStartedAt: Date(),
            phases: [("implement", "completed", sessionID)], includeServer: false
        )
    }
    try repository.save(AgentSession(
        tool: .claude, sessionID: "healthy-phase", pid: Int32(getpid()),
        status: .ended, cwd: "/tmp/project", startedAt: Date(), updatedAt: Date()
    ))
    try FileManager.default.createDirectory(
        at: state.appendingPathComponent("claude-\(try repository.encodedIdentifierForTesting("blocked-phase")).json"),
        withIntermediateDirectories: true
    )
    let watcher = ConvoyRunsWatcher(runsDirectoryURL: runs, repository: repository)
    try watcher.refreshOwnershipIndex()
    try expect(
        try repository.loadLifecycleSessions().map(\.sessionID).contains("healthy-phase"),
        equals: false,
        "one unremovable entry does not block retiring the others"
    )
}
