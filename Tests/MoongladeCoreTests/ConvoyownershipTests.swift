import Darwin
import Foundation
import MoongladeCore

func testConvoyDecodeRejectsInvalidIdentifiersAndNormalizesTargetDirectory() throws {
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
