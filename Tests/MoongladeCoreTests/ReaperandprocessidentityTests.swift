import Darwin
import Foundation

import MoongladeCore

// MARK: - OpenCode 2's background service (issue #25)

func testOpenCodeBackgroundServiceIsNotAnAgent() throws {
    // OpenCode 2 hosts every session in one background service. It owns no
    // terminal and outlives every window, so it is never a session of its own.
    try expect(
        SystemProcessScanner.agentTool(of: ProcessCommand(
            executablePath: "/Users/someone/.opencode/bin/opencode",
            leadingArguments: ["opencode", "serve", "--service"]
        ))?.tool,
        equals: nil,
        "the service a TUI starts is not an agent"
    )
    try expect(
        SystemProcessScanner.agentTool(of: ProcessCommand(
            executablePath: "/usr/local/bin/node",
            leadingArguments: ["node", "/usr/local/lib/node_modules/opencode/bin/opencode", "serve"]
        ))?.tool,
        equals: nil,
        "a runtime-launched service is not an agent either"
    )
    try expect(
        SystemProcessScanner.agentTool(of: ProcessCommand(
            executablePath: "/Users/someone/.opencode/bin/opencode",
            leadingArguments: ["opencode"]
        ))?.tool,
        equals: .opencode,
        "the TUI is still an agent"
    )
    try expect(
        SystemProcessScanner.agentTool(of: ProcessCommand(
            executablePath: "/Users/someone/.opencode/bin/opencode",
            leadingArguments: ["opencode", "run", "fix the build"]
        ))?.tool,
        equals: .opencode,
        "other subcommands are still agents"
    )
    try expect(
        SystemProcessScanner.agentTool(of: ProcessCommand(
            executablePath: "/Users/someone/.opencode/bin/opencode",
            leadingArguments: ["opencode", "run", "serve"]
        ))?.tool,
        equals: .opencode,
        "only the subcommand position names the service, not a later argument"
    )
    try expect(
        SystemProcessScanner.agentTool(of: ProcessCommand(
            executablePath: "/usr/local/bin/node",
            leadingArguments: ["node", "/usr/local/lib/node_modules/opencode/bin/opencode", "run", "serve"]
        ))?.tool,
        equals: .opencode,
        "a runtime-launched window's later arguments do not name the service either"
    )
}

/// Fake OpenCode processes for scanner tests: a symlink named `opencode` to
/// bash, so the kernel path is bash while argv[0] names the tool, as with a
/// versioned install. Each waits on a pipe the test holds open.
private struct FakeOpenCodeInstall {
    let rootDirectory: URL
    let executable: URL

    init() throws {
        rootDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moonglade-opencode-\(UUID().uuidString)", isDirectory: true)
        let binDirectory = rootDirectory.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDirectory, withIntermediateDirectories: true)
        executable = binDirectory.appendingPathComponent("opencode")
        try FileManager.default.createSymbolicLink(
            at: executable,
            withDestinationURL: URL(fileURLWithPath: "/bin/bash")
        )
    }

    /// Starts `opencode` in `project`; `asService` gives it the arguments of
    /// the background service the TUI launches, `opencode serve --service`.
    /// bash reads `serve` as a script in the project directory, so the
    /// command line is exactly the service's; without it, bash reads its
    /// commands from the pipe.
    func launch(in project: String, asService: Bool) throws -> Process {
        let directory = rootDirectory.appendingPathComponent(project, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("read line\n".utf8).write(to: directory.appendingPathComponent("serve"))
        let process = Process()
        process.executableURL = executable
        process.arguments = asService ? ["serve", "--service"] : []
        process.standardInput = Pipe()
        process.currentDirectoryURL = directory
        try process.run()
        return process
    }

    func workingDirectory(of project: String) throws -> String {
        let path = rootDirectory.appendingPathComponent(project, isDirectory: true).path
        guard let resolved = realpath(path, nil) else {
            throw TestFailure.expectation("could not canonicalize \(path)")
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    func tearDown(_ processes: [Process]) {
        for process in processes {
            process.terminate()
            process.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: rootDirectory)
    }
}

/// The scan of `processes` as a terminal would host them: the fakes run on
/// pipes, so each detected process is given a tty of its own.
private func scanAsTerminalHosted(_ processes: [Process]) throws -> [DetectedAgentProcess] {
    let processIDs = Set(processes.map(\.processIdentifier))
    return try SystemProcessScanner(ghosttyTerminalSource: { nil })
        .basicActiveProcesses()
        .filter { processIDs.contains($0.processID) }
        .map { process in
            DetectedAgentProcess(
                tool: process.tool,
                processID: process.processID,
                processIdentity: process.processIdentity,
                cwd: process.cwd,
                terminal: TerminalContext(tty: "/dev/ttys0\(process.processID % 100)"),
                elapsedSeconds: process.elapsedSeconds
            )
        }
}

func testDaemonHostedDocumentIsReboundToTheTUIWhenTheDaemonIsInTheScan() throws {
    // Issue #25: the plugin runs inside `opencode serve --service` and
    // records its PID. The daemon is in the process table, so it must not
    // be reported as an agent; the document then adopts the TUI instead of
    // sitting beside a `reaper-<pid>` fallback for it, and Kill targets the
    // TUI rather than the service every window shares.
    let install = try FakeOpenCodeInstall()
    var launched: [Process] = []
    defer { install.tearDown(launched) }
    let daemon = try install.launch(in: "project", asService: true)
    launched.append(daemon)
    let tui = try install.launch(in: "project", asService: false)
    launched.append(tui)

    let scan = try scanAsTerminalHosted(launched)

    try expect(scan.map(\.processID), equals: [tui.processIdentifier], "only the TUI is an agent")
    let directory = install.rootDirectory.appendingPathComponent("state", isDirectory: true)
    let repository = StateRepository(directoryURL: directory)
    try repository.save(AgentSession(
        tool: .opencode, sessionID: "window", pid: daemon.processIdentifier,
        status: .needsAttention, cwd: try install.workingDirectory(of: "project"),
        startedAt: Date(), updatedAt: Date()
    ))

    let result = try ReaperService(repository: repository).reap(detected: scan)

    try expect(result.createdSessionIDs, equals: [], "no fallback row beside the plugin's")
    try expect(result.removedSessionIDs, equals: [], "the plugin document survives")
    let session = try repository.loadSessions().first.unwrap(or: "plugin document disappeared")
    try expect(session.pid, equals: tui.processIdentifier, "Kill targets the TUI")
    try expect(
        session.processIdentity,
        equals: SystemProcessScanner.processIdentity(of: tui.processIdentifier),
        "the document carries the TUI's kernel identity, not the daemon's"
    )
    try expect(session.status, equals: .needsAttention, "the plugin's status survives the rebind")
}

private func daemonHostedDocument(
    _ sessionID: String,
    cwd: String,
    updatedAt: Date
) -> AgentSession {
    // pid 1 stands in for the daemon: alive, and never an agent in a scan.
    AgentSession(
        tool: .opencode, sessionID: sessionID, pid: 1, status: .working,
        cwd: cwd, startedAt: updatedAt, updatedAt: updatedAt
    )
}

private func temporaryStateRepository() -> (URL, StateRepository) {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    return (directory, StateRepository(directoryURL: directory))
}

func testDaemonHostedWindowsInDifferentDirectoriesKeepTheirOwnRows() throws {
    // Every window's document records the same daemon PID. Each must be
    // rebound to its own TUI rather than pruned as a duplicate of the other.
    let (directory, repository) = temporaryStateRepository()
    defer { try? FileManager.default.removeItem(at: directory) }
    let now = Date(timeIntervalSince1970: 10_000)
    try repository.save(daemonHostedDocument("window-a", cwd: "/tmp/oc-a", updatedAt: now.addingTimeInterval(-30)))
    try repository.save(daemonHostedDocument("window-b", cwd: "/tmp/oc-b", updatedAt: now.addingTimeInterval(-20)))
    let windowA = DetectedAgentProcess(
        tool: .opencode, processID: Int32(getpid()), cwd: "/tmp/oc-a",
        terminal: TerminalContext(tty: "/dev/ttys001")
    )
    let windowB = DetectedAgentProcess(
        tool: .opencode, processID: Int32(getppid()), cwd: "/tmp/oc-b",
        terminal: TerminalContext(tty: "/dev/ttys002")
    )

    let result = try ReaperService(repository: repository, now: { now }).reap(detected: [windowA, windowB])

    try expect(result.removedSessionIDs, equals: [], "neither window prunes the other")
    try expect(result.createdSessionIDs, equals: [], "no fallback beside a rebound document")
    let pids = Dictionary(uniqueKeysWithValues: try repository.loadSessions().map { ($0.sessionID, $0.pid) })
    try expect(pids["window-a"], equals: windowA.processID, "window A adopts its own TUI")
    try expect(pids["window-b"], equals: windowB.processID, "window B adopts its own TUI")
}

func testANewSessionInADaemonHostedWindowReplacesTheOneItShowedBefore() throws {
    // The window's earlier document was already rebound to its TUI. A new
    // session started there records the daemon PID again; its only possible
    // process is that TUI, so it joins it and the fresher document wins,
    // instead of lingering forever as a second row.
    let (directory, repository) = temporaryStateRepository()
    defer { try? FileManager.default.removeItem(at: directory) }
    let now = Date(timeIntervalSince1970: 10_000)
    let pid = Int32(getpid())
    try repository.save(AgentSession(
        tool: .opencode, sessionID: "earlier", pid: pid,
        processIdentity: SystemProcessScanner.processIdentity(of: pid),
        status: .idle, cwd: "/tmp/oc-window",
        startedAt: now.addingTimeInterval(-600), updatedAt: now.addingTimeInterval(-300)
    ))
    try repository.save(daemonHostedDocument("current", cwd: "/tmp/oc-window", updatedAt: now.addingTimeInterval(-30)))
    let window = DetectedAgentProcess(
        tool: .opencode, processID: pid,
        processIdentity: SystemProcessScanner.processIdentity(of: pid),
        cwd: "/tmp/oc-window", terminal: TerminalContext(tty: "/dev/ttys001")
    )

    let result = try ReaperService(repository: repository, now: { now }).reap(detected: [window])

    try expect(result.removedSessionIDs, equals: ["earlier"], "the superseded session is pruned")
    let sessions = try repository.loadSessions()
    try expect(sessions.map(\.sessionID), equals: ["current"], "one row for one window")
    try expect(sessions.first?.pid, equals: pid, "the current session adopts the TUI")
}

func testDaemonHostedSessionsOfOneWindowCollapseToTheFreshest() throws {
    // A subagent's child session records the daemon PID as well. With one
    // TUI in the directory both documents describe it, so they behave as if
    // the plugin ran inside the TUI: the freshest wins, and no fallback row
    // appears beside it.
    let (directory, repository) = temporaryStateRepository()
    defer { try? FileManager.default.removeItem(at: directory) }
    let now = Date(timeIntervalSince1970: 10_000)
    try repository.save(daemonHostedDocument("parent", cwd: "/tmp/oc-one", updatedAt: now.addingTimeInterval(-40)))
    try repository.save(daemonHostedDocument("child", cwd: "/tmp/oc-one", updatedAt: now.addingTimeInterval(-10)))
    let window = DetectedAgentProcess(
        tool: .opencode, processID: Int32(getpid()), cwd: "/tmp/oc-one",
        terminal: TerminalContext(tty: "/dev/ttys001")
    )

    let result = try ReaperService(repository: repository, now: { now }).reap(detected: [window])

    try expect(result.createdSessionIDs, equals: [], "no fallback beside the window's document")
    try expect(result.removedSessionIDs, equals: ["parent"], "the older document is superseded")
    let sessions = try repository.loadSessions()
    try expect(sessions.map(\.sessionID), equals: ["child"], "one row for one window")
    try expect(sessions.first?.pid, equals: Int32(getpid()), "the survivor adopts the TUI")
}

func testAWaitingSessionOutranksAFresherOneOnTheSameWindow() throws {
    // OpenCode keeps a session after its window closes. When the closed
    // window shared a directory with the open one and wrote last, its idle
    // document joins the open window's process; recency alone would then
    // delete the open window's document and the attention it is asking for.
    let (directory, repository) = temporaryStateRepository()
    defer { try? FileManager.default.removeItem(at: directory) }
    let now = Date(timeIntervalSince1970: 10_000)
    let pid = Int32(getpid())
    try repository.save(AgentSession(
        tool: .opencode, sessionID: "open-window", pid: pid,
        processIdentity: SystemProcessScanner.processIdentity(of: pid),
        status: .needsAttention, cwd: "/tmp/oc-closed",
        startedAt: now.addingTimeInterval(-600), updatedAt: now.addingTimeInterval(-120)
    ))
    try repository.save(AgentSession(
        tool: .opencode, sessionID: "closed-window", pid: 1, status: .idle, cwd: "/tmp/oc-closed",
        startedAt: now.addingTimeInterval(-300), updatedAt: now.addingTimeInterval(-30)
    ))
    let window = DetectedAgentProcess(
        tool: .opencode, processID: pid,
        processIdentity: SystemProcessScanner.processIdentity(of: pid),
        cwd: "/tmp/oc-closed", terminal: TerminalContext(tty: "/dev/ttys001")
    )

    let result = try ReaperService(repository: repository, now: { now }).reap(detected: [window])

    try expect(result.removedSessionIDs, equals: ["closed-window"], "the idle document yields")
    let sessions = try repository.loadSessions()
    try expect(sessions.map(\.sessionID), equals: ["open-window"], "the waiting window keeps its row")
    try expect(sessions.first?.status, equals: .needsAttention, "its attention survives")
}

/// One open OpenCode window beside the leftover of a closed one, both
/// daemon-hosted in one directory. Each pass the open window's plugin writes
/// again, as a live session does, then the reaper runs on the open window's
/// process alone.
private func reapOpenWindowBesideAClosedOnesLeftover(
    leftoverUpdatedAt: TimeInterval,
    openWindowUpdatedAt: TimeInterval,
    passes: Int
) throws -> [[AgentSession]] {
    let (directory, repository) = temporaryStateRepository()
    defer { try? FileManager.default.removeItem(at: directory) }
    let now = Date(timeIntervalSince1970: 10_000)
    let pid = Int32(getpid())
    try repository.save(AgentSession(
        tool: .opencode, sessionID: "closed-window", pid: 1, status: .needsAttention,
        cwd: "/tmp/oc-pair", startedAt: now.addingTimeInterval(-600),
        updatedAt: now.addingTimeInterval(leftoverUpdatedAt)
    ))
    let window = DetectedAgentProcess(
        tool: .opencode, processID: pid,
        processIdentity: SystemProcessScanner.processIdentity(of: pid),
        cwd: "/tmp/oc-pair", terminal: TerminalContext(tty: "/dev/ttys001")
    )
    var passesSeen: [[AgentSession]] = []
    for pass in 0..<passes {
        let passTime = now.addingTimeInterval(TimeInterval(pass * 10))
        try repository.save(daemonHostedDocument(
            "open-window", cwd: "/tmp/oc-pair",
            updatedAt: passTime.addingTimeInterval(pass == 0 ? openWindowUpdatedAt : -1)
        ))
        _ = try ReaperService(repository: repository, now: { passTime }).reap(detected: [window])
        passesSeen.append(try repository.loadSessions())
    }
    return passesSeen
}

func testAClosedWindowsWaitingLeftoverDoesNotDisplaceTheOpenWindow() throws {
    // OpenCode keeps a closed window's session. Its last write asked for
    // attention, and with its window gone its only candidate is the open
    // window's process. Attention must not let it take that process: the
    // open window's own document would be deleted on every pass, and the
    // leftover, bound, would never go stale and stay red forever.
    let passes = try reapOpenWindowBesideAClosedOnesLeftover(
        leftoverUpdatedAt: -20, openWindowUpdatedAt: -10, passes: 4
    )

    for (index, sessions) in passes.enumerated() {
        try expect(
            sessions.map(\.sessionID), equals: ["open-window"],
            "pass \(index + 1): the open window keeps its row and the leftover yields"
        )
        try expect(sessions.first?.pid, equals: Int32(getpid()), "pass \(index + 1): it adopts its TUI")
        try expect(sessions.first?.status, equals: .working, "pass \(index + 1): its own status shows")
    }
}

func testAFresherWaitingLeftoverLetsGoOnceTheOpenWindowWritesAgain() throws {
    // When the closed window wrote last, recency hands it the open window's
    // process for a pass — the two cannot be told apart. Its attention must
    // not keep it there once the open window's plugin writes again.
    let passes = try reapOpenWindowBesideAClosedOnesLeftover(
        leftoverUpdatedAt: -10, openWindowUpdatedAt: -20, passes: 4
    )

    for (index, sessions) in passes.enumerated().dropFirst() {
        try expect(
            sessions.map(\.sessionID), equals: ["open-window"],
            "pass \(index + 1): the open window's fresher write takes its row back"
        )
        try expect(sessions.first?.status, equals: .working, "pass \(index + 1): no leftover attention")
    }
}

func testSameDirectoryDaemonHostedWindowsDoNotPruneEachOther() throws {
    // Two windows in one directory with no terminal identity cannot be told
    // apart. Neither document may be rebound by guess, and sharing the
    // daemon PID must not make one prune the other. Unbound, they are
    // ordinary unbacked documents: once stale they are removed and the
    // windows fall back to their process rows (a documented limitation).
    let (directory, repository) = temporaryStateRepository()
    defer { try? FileManager.default.removeItem(at: directory) }
    let now = Date(timeIntervalSince1970: 10_000)
    try repository.save(daemonHostedDocument("window-a", cwd: "/tmp/oc-shared", updatedAt: now.addingTimeInterval(-2)))
    try repository.save(daemonHostedDocument("window-b", cwd: "/tmp/oc-shared", updatedAt: now.addingTimeInterval(-1)))
    let windows = [Int32(getpid()), Int32(getppid())].enumerated().map { index, pid in
        DetectedAgentProcess(
            tool: .opencode, processID: pid, cwd: "/tmp/oc-shared",
            terminal: TerminalContext(tty: "/dev/ttys00\(index)")
        )
    }

    let result = try ReaperService(repository: repository, now: { now }).reap(detected: windows)

    try expect(
        result.removedSessionIDs.filter { !$0.hasPrefix("reaper-") },
        equals: [],
        "a fresh document is not pruned by its sibling"
    )
    let documents = try repository.loadSessions().filter { $0.source != .reaper }
    try expect(documents.map(\.sessionID).sorted(), equals: ["window-a", "window-b"], "both documents remain")
    try expect(
        documents.allSatisfy { $0.pid == 1 && $0.processIdentity == nil },
        equals: true,
        "an unbound document never gains the identity Kill would need"
    )

    let later = now.addingTimeInterval(60)
    let staleReaper = ReaperService(repository: repository, now: { later })
    _ = try staleReaper.reap(detected: windows)
    let staleResult = try staleReaper.reap(detected: windows)

    try expect(
        staleResult.removedSessionIDs,
        equals: ["window-a", "window-b"],
        "stale unbound documents are removed after two misses, not rebound by guess"
    )
    try expect(
        try repository.loadSessions().map(\.sessionID).sorted(),
        equals: windows.map { "reaper-\($0.processID)" }.sorted(),
        "each window keeps its own fallback row"
    )
}

// MARK: - Process command cache and exec

func testCommandCacheRereadsAProcessThatExecs() throws {
    // exec keeps the pid and kernel start time but replaces the executable
    // and argv; the kernel renames the process, so the name is in the key.
    let cache = ProcessCommandCache()
    let identity = ProcessIdentity(processID: 4242, kernelStartTimeMicroseconds: 1)
    var reads = 0
    let scan = cache.beginScan()
    _ = cache.command(for: identity, executableName: "zsh", scanToken: scan) {
        reads += 1
        return ProcessCommand(executablePath: "/bin/zsh", leadingArguments: ["zsh"])
    }
    let afterExec = cache.command(for: identity, executableName: "claude", scanToken: scan) {
        reads += 1
        return ProcessCommand(executablePath: "/usr/local/bin/claude", leadingArguments: ["claude"])
    }
    try expect(reads, equals: 2, "an exec'd process is read again")
    try expect(afterExec.executablePath, equals: "/usr/local/bin/claude", "the post-exec command wins")
}

func testScannerDetectsAnAgentAShellExecsInto() throws {
    // `exec claude` in a shell the scanner has already seen keeps the pid
    // and start time. A cache keyed by those alone kept serving the shell's
    // command line, so the agent was never detected and its hook document
    // was reaped as stale.
    let rootDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("moonglade-exec-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootDirectory) }
    let agent = rootDirectory.appendingPathComponent("claude")
    try FileManager.default.createSymbolicLink(at: agent, withDestinationURL: URL(fileURLWithPath: "/bin/sleep"))
    let shell = Process()
    shell.executableURL = URL(fileURLWithPath: "/bin/bash")
    shell.arguments = ["-c", #"read line; exec "$0" 300"#, agent.path]
    let input = Pipe()
    shell.standardInput = input
    try shell.run()
    defer {
        shell.terminate()
        shell.waitUntilExit()
    }
    let scanner = SystemProcessScanner(ghosttyTerminalSource: { nil })
    let pid = shell.processIdentifier

    let beforeExec = try scanner.basicActiveProcesses().contains { $0.processID == pid }
    input.fileHandleForWriting.write(Data("go\n".utf8))
    var afterExec: DetectedAgentProcess?
    let deadline = Date().addingTimeInterval(3)
    repeat {
        afterExec = try scanner.basicActiveProcesses().first { $0.processID == pid }
        if afterExec == nil { usleep(50_000) }
    } while afterExec == nil && Date() < deadline

    try expect(beforeExec, equals: false, "the shell is not an agent")
    try expect(afterExec?.tool, equals: .claude, "the same pid is detected once it execs the agent")
}

func testCachedArgumentsAreBoundedByThePathLimit() throws {
    // Only basenames and short subcommands are ever classified, so a long
    // prompt passed on the command line must not be held for the life of
    // the process.
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.arguments = ["-c", "read line; :", String(repeating: "x", count: 100_000)]
    process.standardInput = Pipe()
    try process.run()
    defer {
        process.terminate()
        process.waitUntilExit()
    }

    let command = SystemProcessScanner.readCommand(ofProcess: process.processIdentifier)

    try expect(command.leadingArguments.first, equals: "/bin/bash", "argv[0] is read")
    try expect(command.leadingArguments.count, equals: 4, "the long argument is still read")
    try expect(
        command.leadingArguments.allSatisfy { $0.utf8.count <= Int(MAXPATHLEN) },
        equals: true,
        "no cached argument exceeds the path limit"
    )
}

// MARK: - Reaper

func testFallbackRowStartsWhenItsProcessStarted() throws {
    // An agent that has run for three hours when Moonglade starts must not
    // show "0m": the scan knows how long the process has been alive.
    let (directory, repository) = temporaryStateRepository()
    defer { try? FileManager.default.removeItem(at: directory) }
    let process = DetectedAgentProcess(
        tool: .claude, processID: Int32(getpid()), cwd: "/tmp/long-running",
        terminal: TerminalContext(tty: "/dev/ttys001"), elapsedSeconds: 3 * 3_600
    )

    _ = try ReaperService(repository: repository).reap(detected: [process])

    let session = try repository.loadSessions().first.unwrap(or: "fallback was not created")
    let expectedStart = Date().addingTimeInterval(-3 * 3_600)
    try expect(
        abs(session.startedAt.timeIntervalSince(expectedStart)) < 60,
        equals: true,
        "fallback started at \(session.startedAt), expected about \(expectedStart)"
    )
}

func testOneUnremovableSessionDoesNotStopTheReaperPass() throws {
    // A repository error on one document is that document's problem: it is
    // logged and retried next pass, and every other session still gets its
    // reconciliation.
    let (directory, repository) = temporaryStateRepository()
    defer { try? FileManager.default.removeItem(at: directory) }
    // Both PIDs exceed macOS's pid_max, so both processes are dead.
    try repository.save(AgentSession(
        tool: .pi, sessionID: "unremovable", pid: 999_999, status: .working,
        cwd: "/tmp/pi", startedAt: Date(), updatedAt: Date()
    ))
    try repository.save(AgentSession(
        tool: .claude, sessionID: "dead", pid: 999_998, status: .working,
        cwd: "/tmp/claude", startedAt: Date(), updatedAt: Date()
    ))
    // A non-empty directory where the pi session's overlay belongs cannot be
    // unlinked, so removing that session throws. Documents are reconciled in
    // descending file-name order, so it comes first.
    let overlay = directory.appendingPathComponent(
        "enrichment-pi-\(try repository.encodedIdentifierForTesting("unremovable")).overlay",
        isDirectory: true
    )
    try FileManager.default.createDirectory(at: overlay, withIntermediateDirectories: true)
    try Data().write(to: overlay.appendingPathComponent("blocker"))

    let result = try ReaperService(repository: repository).reap(detected: [])

    try expect(result.removedSessionIDs, equals: ["dead"], "the other dead session is still reaped")
    try expect(
        try repository.loadSessions().contains { $0.sessionID == "dead" },
        equals: false,
        "the dead session's document is gone"
    )
}

// MARK: - Observation cadence

/// Whether a native document quiet for six seconds survives two scheduler
/// ticks over `processes`. It does exactly when the reaper's stale interval
/// follows the idle cadence (30 s) rather than the active one (5 s).
private func quietNativeDocumentSurvivesTwoTicks(scanning processes: [DetectedAgentProcess]) throws -> Bool {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let repository = StateRepository(directoryURL: root.appendingPathComponent("state", isDirectory: true))
    try repository.save(AgentSession(
        tool: .claude, sessionID: "quiet-native", pid: Int32(getpid()), status: .needsAttention,
        cwd: "/tmp/quiet-native", startedAt: Date().addingTimeInterval(-120),
        updatedAt: Date().addingTimeInterval(-6)
    ))
    let scheduler = ObservationScheduler(
        repository: repository,
        processScanner: TestProcessScanner(processes),
        codexSessionsDirectoryURL: root.appendingPathComponent("codex", isDirectory: true),
        convoyRunsDirectoryURL: root.appendingPathComponent("convoy", isDirectory: true),
        heartbeatInterval: 3_600,
        debounceInterval: 0.01
    )
    for _ in 0..<2 {
        scheduler.requestTick()
        scheduler.waitUntilIdle()
    }
    return try repository.loadSessions().contains { $0.sessionID == "quiet-native" }
}

func testTheIdleStaleIntervalFollowsTheSchedulerCadence() throws {
    try expect(
        try quietNativeDocumentSurvivesTwoTicks(scanning: []),
        equals: true,
        "an empty scan relaxes the stale interval to the idle cadence"
    )
    try expect(
        try quietNativeDocumentSurvivesTwoTicks(scanning: [DetectedAgentProcess(
            tool: .codex, processID: Int32(getppid()), cwd: "/tmp/visible-codex",
            terminal: TerminalContext(tty: "/dev/ttys001")
        )]),
        equals: false,
        "a visible agent keeps the five-second stale interval"
    )
}

func testAgentsNobodyCanSeeDoNotHoldTheActiveCadence() throws {
    // Editor extension hosts run agent binaries on pipes. They never become
    // rows, so they must not keep the heartbeat at five seconds forever.
    try expect(
        try quietNativeDocumentSurvivesTwoTicks(scanning: [DetectedAgentProcess(
            tool: .codex, processID: Int32(getppid()), cwd: "/tmp/extension-host",
            terminal: TerminalContext()
        )]),
        equals: true,
        "a terminal-less agent with no document leaves the cadence idle"
    )
}

// MARK: - Bounded process runner

private func openDescriptors() -> Set<Int32> {
    Set((0..<Int32(getdtablesize())).filter { Darwin.fcntl($0, F_GETFD) != -1 })
}

private func descriptorsEventuallyClose(_ descriptors: Set<Int32>) -> Bool {
    let deadline = Date().addingTimeInterval(5)
    while !openDescriptors().intersection(descriptors).isEmpty, Date() < deadline {
        usleep(50_000)
    }
    return openDescriptors().intersection(descriptors).isEmpty
}

func testTheOutputReaderOwnsItsDescriptorUntilTheOrphanLetsGo() throws {
    // An orphan that inherited stdout keeps the reader parked after the run
    // returns. Closing the read end from under it would let the descriptor
    // number be recycled beneath a read still in flight, so the reader keeps
    // it open and closes it itself once the orphan exits.
    let before = openDescriptors()
    let result = try BoundedProcessRunner.run(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "echo ready; sleep 2 &"],
        timeout: 3
    )
    let held = openDescriptors().subtracting(before)

    try expect(String(decoding: result.output, as: UTF8.self), equals: "ready\n", "output is returned")
    try expect(held.isEmpty, equals: false, "the parked reader still owns the read end")
    try expect(descriptorsEventuallyClose(held), equals: true, "the reader closes it once the orphan exits")
}

func testALaunchFailureClosesBothEndsOfThePipe() throws {
    let before = openDescriptors()
    do {
        _ = try BoundedProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/nonexistent/moonglade-missing-tool"),
            arguments: [],
            timeout: 1
        )
        throw TestFailure.expectation("a missing executable was launched")
    } catch let failure as TestFailure {
        throw failure
    } catch {
        // The launch error itself is the expected outcome.
    }
    let deadline = Date().addingTimeInterval(2)
    while !openDescriptors().subtracting(before).isEmpty, Date() < deadline {
        usleep(20_000)
    }
    try expect(openDescriptors().subtracting(before), equals: [], "no pipe descriptor outlives a failed launch")
}
