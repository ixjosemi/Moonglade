import Darwin
import Foundation

import MoongladeCore

// MARK: - Codex's background daemon (issue #73)

/// Fake Codex process trees for scanner tests. `codex` and the app hosting
/// it are symlinks to bash, so argv[0] names them as in a versioned install,
/// and bash reads `app-server` as a script in the project directory, which
/// makes the command line exactly Codex's own. Every tree runs in a session
/// without a terminal and waits on a pipe the test holds open.
private final class FakeCodexInstall {
    let rootDirectory: URL
    let projectPath: String
    private let input = Pipe()
    private var groups: [pid_t] = []

    /// How each tree is started. `$codex` is the fake executable; fd 3 is the
    /// pipe, because a shell gives its background jobs an empty input.
    enum Tree: String {
        /// The daemon as it is once the window that started it has closed:
        /// its parent is launchd.
        case orphanedDaemon = #""$codex" app-server --listen unix:// --managed-daemon <&3 >/dev/null & echo $!"#
        case window = #""$codex" <&3 >/dev/null & echo $!"#
        /// A window that started the daemon itself, inside a terminal app.
        case windowOwningTheDaemonInAnApp = #""$app" -c '"$codex" window <&3; :' & read -r pid < pids; echo $pid"#
        case appServerInAnApp = #""$app" -c '"$codex" app-server --listen stdio:// <&3 >/dev/null & echo $! > pids; wait' & read -r pid < pids; echo $pid"#
        /// The same app through the launcher npm installs, which a script
        /// runtime runs.
        case appServerBehindALauncherInAnApp = #""$app" -c '../bin/node npm/codex app-server; :' & read -r pid < pids; echo $pid"#
        /// Started by hand in a terminal no app owns, as in a tmux pane.
        case appServerInATerminal = #"/usr/bin/script -q /dev/null "$codex" app-server <&3 >/dev/null & echo $!"#
    }

    init() throws {
        let root = try codexIngestionTemporaryRoot()
        rootDirectory = root
        let project = root.appendingPathComponent("project", isDirectory: true)
        projectPath = project.path
        for (directory, name) in [("bin", "codex"), ("bin", "node"), ("Host.app/Contents/MacOS", "Host")] {
            let url = root.appendingPathComponent(directory, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(
                at: url.appendingPathComponent(name),
                withDestinationURL: URL(fileURLWithPath: "/bin/bash")
            )
        }
        let npm = project.appendingPathComponent("npm", isDirectory: true)
        try FileManager.default.createDirectory(at: npm, withIntermediateDirectories: true)
        try Data(#"""
        "$codex" app-server --listen stdio:// <&3 >/dev/null &
        echo $! > pids
        wait
        """#.utf8).write(to: npm.appendingPathComponent("codex"))
        try Data("read line\n".utf8).write(to: project.appendingPathComponent("app-server"))
        try Data(#"""
        "$codex" app-server --listen unix:// --managed-daemon <&3 >/dev/null &
        echo $! > pids
        read line
        """#.utf8).write(to: project.appendingPathComponent("window"))
        guard mkfifo(project.appendingPathComponent("pids").path, 0o600) == 0 else {
            throw TestFailure.expectation("could not create the PID pipe")
        }
    }

    /// Starts a tree and returns the PID of the process it is about, which a
    /// document would record.
    func launch(_ tree: Tree) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        let output = Pipe()
        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_adddup2(&fileActions, input.fileHandleForReading.fileDescriptor, 3)
        posix_spawn_file_actions_adddup2(&fileActions, output.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        let script = """
        cd '\(projectPath)' || exit 1
        export codex='\(rootDirectory.path)/bin/codex' app='\(rootDirectory.path)/Host.app/Contents/MacOS/Host'
        \(tree.rawValue)
        """
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/bash"), strdup("-c"), strdup(script), nil]
        defer { argv.forEach { free($0) } }
        var shell: pid_t = 0
        guard posix_spawn(&shell, "/bin/bash", &fileActions, &attributes, &argv, environ) == 0 else {
            throw TestFailure.expectation("could not start a fake Codex tree")
        }
        groups.append(shell)
        // The shell exits once it has reported, which leaves what it started
        // to launchd.
        var status: Int32 = 0
        waitpid(shell, &status, 0)
        let reported = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let processID = try pid_t(reported.trimmingCharacters(in: .whitespacesAndNewlines))
            .unwrap(or: "a fake Codex tree reported no PID")
        // A job is still the shell that forked it until it execs.
        for _ in 0..<100 where ["/bin/bash", "../bin/node"].contains(SystemProcessScanner.arguments(of: processID).first) {
            usleep(20_000)
        }
        return processID
    }

    /// What a real scan finds of these trees, once it finds `count` of them.
    func scan(expecting count: Int) throws -> [DetectedAgentProcess] {
        let scanner = SystemProcessScanner(ghosttyTerminalSource: { nil })
        var found: [DetectedAgentProcess] = []
        for _ in 0..<100 {
            found = try scanner.basicActiveProcesses().filter { $0.cwd == projectPath }
            if found.count == count { break }
            usleep(20_000)
        }
        return found
    }

    func tearDown() {
        for group in groups { kill(-group, SIGKILL) }
        try? input.fileHandleForWriting.close()
        try? FileManager.default.removeItem(at: rootDirectory)
    }
}

/// `process` as its terminal would show it: the fakes have none.
private func inATerminal(_ process: DetectedAgentProcess, cwd: String? = nil) -> DetectedAgentProcess {
    DetectedAgentProcess(
        tool: process.tool,
        processID: process.processID,
        processIdentity: process.processIdentity,
        cwd: cwd ?? process.cwd,
        terminal: TerminalContext(tty: "/dev/ttys001"),
        elapsedSeconds: process.elapsedSeconds
    )
}

/// What Codex's notify hook writes when a turn ends in the process `processID`.
private func notifyTurnComplete(
    from processID: pid_t,
    in install: FakeCodexInstall,
    now: Date = Date(),
    terminal: TerminalContext = TerminalContext()
) throws -> StateRepository {
    let repository = StateRepository(
        directoryURL: install.rootDirectory.appendingPathComponent("state", isDirectory: true)
    )
    try repository.save(AgentSession(
        tool: .codex, sessionID: "conversation", pid: processID,
        processIdentity: SystemProcessScanner.processIdentity(of: processID),
        status: .idle, attentionReason: .turnComplete,
        cwd: install.projectPath, startedAt: now, updatedAt: now, terminal: terminal
    ))
    return repository
}

func testAppServerIsRecognizedByItsSubcommand() throws {
    func isAppServer(_ arguments: [String], executable: String = "/usr/local/bin/codex") -> Bool {
        SystemProcessScanner.isCodexAppServer(ProcessCommand(
            executablePath: executable, leadingArguments: arguments
        ))
    }
    try expect(isAppServer(["codex", "app-server", "daemon", "pid-update-loop"]), equals: true, "the updater")
    try expect(isAppServer(["codex", "app-server", "--listen", "unix://"]), equals: true, "the server")
    try expect(
        isAppServer(["codex", "-c", "features.x=true", "app-server"]), equals: true,
        "an option's value is not the subcommand"
    )
    try expect(
        isAppServer(["node", "/usr/local/lib/node_modules/codex/bin/codex", "app-server"], executable: "/usr/local/bin/node"),
        equals: true, "a runtime launcher's script is not the subcommand"
    )
    try expect(isAppServer(["codex"]), equals: false, "a window")
    try expect(isAppServer(["codex", "exec", "app-server"]), equals: false, "a prompt after another subcommand")
    try expect(
        isAppServer(["opencode", "app-server"], executable: "/usr/local/bin/opencode"), equals: false,
        "another tool's argument"
    )
}

func testADaemonHostedCodexDocumentMovesToTheOpenWindow() throws {
    // The daemon runs in the directory of the window that started it, so
    // counted as an agent it would be a second session there.
    let install = try FakeCodexInstall()
    defer { install.tearDown() }
    let daemon = try install.launch(.orphanedDaemon)
    let window = try install.launch(.window)

    let scan = try install.scan(expecting: 1)

    try expect(scan.map(\.processID), equals: [window], "only the window is an agent")
    let repository = try notifyTurnComplete(from: daemon, in: install)

    let result = try ReaperService(repository: repository).reap(detected: scan.map { inATerminal($0) })

    try expect(result.createdSessionIDs, equals: [], "no idle row beside the conversation")
    let sessions = try repository.loadSessions()
    try expect(sessions.map(\.sessionID), equals: ["conversation"], "one row for one window")
    try expect(sessions.first?.pid, equals: window, "the conversation belongs to its window")
    try expect(
        sessions.first?.processIdentity, equals: SystemProcessScanner.processIdentity(of: window),
        "Kill targets the window, not the daemon every window shares"
    )
    try expect(sessions.first?.attentionReason, equals: .turnComplete, "what the hook reported survives")
}

func testADaemonsTabNeverStandsForTheWindowsOwn() throws {
    // The daemon keeps the environment of the window that started it, so the
    // tab its hook reports is that one's, whichever window the turn ended in.
    let install = try FakeCodexInstall()
    defer { install.tearDown() }
    let daemon = try install.launch(.orphanedDaemon)
    let window = try install.launch(.window)
    let scan = try install.scan(expecting: 1).map { inATerminal($0) }
    let now = Date()
    let inherited = TerminalContext(
        hostBundleIdentifier: "com.googlecode.iterm2", cmuxSurfaceID: "surface-of-another-window",
        herdrPaneID: "pane-1", herdrSocketPath: "/tmp/herdr.sock", itermSessionID: "w0t0p0:ANOTHER-WINDOW"
    )
    let repository = try notifyTurnComplete(from: daemon, in: install, now: now, terminal: inherited)
    _ = try ReaperService(repository: repository).reap(detected: scan)

    for write in ["the rebind", "the next turn"] {
        let session = try repository.loadSessions().first.unwrap(or: "no row after \(write)")
        try expect(session.pid, equals: window, "bound to the window after \(write)")
        try expect(session.terminal.itermSessionID, equals: nil, "no iTerm2 session of another window after \(write)")
        try expect(session.terminal.cmuxSurfaceID, equals: nil, "no cmux surface of another window after \(write)")
        try expect(session.terminal.tty, equals: "/dev/ttys001", "the window's own TTY selects its tab after \(write)")
        try expect(session.terminal.herdrPaneID, equals: "pane-1", "the Herdr binding stays after \(write)")
        try expect(session.terminal.hostBundleIdentifier, equals: "com.googlecode.iterm2", "and so does the host")
        _ = try notifyTurnComplete(from: daemon, in: install, now: now, terminal: inherited)
    }
}

func testKillNeverEndsTheDaemon() throws {
    // Until the reaper moves it, a document holds the daemon's own PID with a
    // valid identity, and every Codex window depends on that process.
    let install = try FakeCodexInstall()
    defer { install.tearDown() }
    let daemon = try install.launch(.orphanedDaemon)
    let conversation = try notifyTurnComplete(from: daemon, in: install).loadSessions().first
        .unwrap(or: "the hook's document was not saved")

    do {
        try TerminationService.terminate(conversation, gracePeriod: 0.2)
        throw TestFailure.expectation("the daemon was killed with its session")
    } catch let error as TerminationError {
        try expect(error, equals: .signalFailed(pid: daemon, underlyingErrno: EPERM), "refused before any signal")
    }
    try expect(
        SystemProcessScanner.processIdentity(of: daemon), equals: conversation.processIdentity,
        "the daemon is still running"
    )

    let window = try install.launch(.window)
    let inItsWindow = try notifyTurnComplete(from: window, in: install).loadSessions().first
        .unwrap(or: "the window's document was not saved")
    try TerminationService.terminate(inItsWindow, gracePeriod: 2)
    try expect(SystemProcessScanner.processIdentity(of: window), equals: nil, "a window can still be killed")
}

func testAConversationInAnAppKeepsItsRow() throws {
    // ChatGPT and the editor extensions run the app-server themselves, so
    // the PID notify reports is where the conversation really is.
    let install = try FakeCodexInstall()
    defer { install.tearDown() }
    let appServer = try install.launch(.appServerInAnApp)
    let scan = try install.scan(expecting: 1)
    try expect(scan.map(\.processID), equals: [appServer], "an app's own app-server is an agent")
    let repository = try notifyTurnComplete(from: appServer, in: install, now: Date().addingTimeInterval(-60))
    let reaper = ReaperService(repository: repository)

    for pass in 1...3 {
        let result = try reaper.reap(detected: scan)
        try expect(result.removedSessionIDs, equals: [], "pass \(pass): the conversation keeps its row")
        try expect(result.createdSessionIDs, equals: [], "pass \(pass): and gains no other")
    }
    try expect(try repository.loadSessions().map(\.pid), equals: [appServer], "still in its own process")
}

func testAnNpmLauncherIsNotTheWindowThatStartedAnAppServer() throws {
    // The launcher carries Codex's name but only passes on what started it,
    // which here is an app holding its own conversations.
    let install = try FakeCodexInstall()
    defer { install.tearDown() }
    let appServer = try install.launch(.appServerBehindALauncherInAnApp)

    let scan = try install.scan(expecting: 1)

    try expect(scan.map(\.processID), equals: [appServer], "the app's app-server is an agent, behind a launcher too")
}

func testADaemonIsNotAnAgentWhileTheWindowThatStartedItIsOpen() throws {
    // A Codex window starts the daemon as its own child, so until it closes
    // the terminal app it runs in is an ancestor of the daemon too.
    let install = try FakeCodexInstall()
    defer { install.tearDown() }
    let daemon = try install.launch(.windowOwningTheDaemonInAnApp)

    let scan = try install.scan(expecting: 1)

    try expect(scan.count, equals: 1, "only the window is an agent")
    try expect(scan.contains { $0.processID == daemon }, equals: false, "the daemon is not a conversation of the terminal's")
}

func testARolloutBindsToTheWindowBesideTheDaemon() throws {
    // The watcher binds a rollout only when one Codex process works in its
    // directory, and the daemon works in the directory it was started from.
    let install = try FakeCodexInstall()
    defer { install.tearDown() }
    _ = try install.launch(.orphanedDaemon)
    let window = try install.launch(.window)
    // The parser drops the /private that the kernel reports.
    let cwd = "/tmp/codex-daemon-project"
    let scan = try install.scan(expecting: 1).map { inATerminal($0, cwd: cwd) }
    let rollouts = install.rootDirectory.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: rollouts, withIntermediateDirectories: true)
    let timestamp = ISO8601DateFormatter().string(from: Date().addingTimeInterval(1))
    try Data("""
    {"timestamp":"\(timestamp)","type":"session_meta","payload":{"id":"conversation","timestamp":"\(timestamp)","cwd":"\(cwd)"}}

    """.utf8).write(to: rollouts.appendingPathComponent("rollout.jsonl"))
    let repository = StateRepository(
        directoryURL: install.rootDirectory.appendingPathComponent("state", isDirectory: true)
    )
    let scheduler = ObservationScheduler(
        repository: repository, processScanner: TestProcessScanner(scan),
        codexSessionsDirectoryURL: rollouts,
        convoyRunsDirectoryURL: install.rootDirectory.appendingPathComponent("convoy", isDirectory: true),
        debounceInterval: 0.01
    )
    defer { scheduler.stop(); scheduler.waitUntilIdle() }

    for _ in 0..<2 {
        scheduler.requestTick()
        scheduler.waitUntilIdle()
    }

    let sessions = try repository.loadSessions()
    try expect(sessions.map(\.sessionID), equals: ["conversation"], "the rollout's session is the window's row")
    try expect(sessions.first?.pid, equals: window, "bound to the window")
}

func testAnAppServerStartedByHandInATerminalIsStillAnAgent() throws {
    let install = try FakeCodexInstall()
    defer { install.tearDown() }
    _ = try install.launch(.appServerInATerminal)

    let scan = try install.scan(expecting: 1)

    try expect(scan.map(\.tool), equals: [.codex], "it is in a terminal the user can see")
    try expect(scan.first?.terminal.tty != nil, equals: true, "the terminal is its own")
}

func testADaemonHostedCodexDocumentGoesWithItsWindow() throws {
    let install = try FakeCodexInstall()
    defer { install.tearDown() }
    let daemon = try install.launch(.orphanedDaemon)
    let scan = try install.scan(expecting: 0)
    let repository = try notifyTurnComplete(from: daemon, in: install, now: Date().addingTimeInterval(-60))
    let reaper = ReaperService(repository: repository)

    let first = try reaper.reap(detected: scan)
    let second = try reaper.reap(detected: scan)

    try expect(SystemProcessScanner.processIdentity(of: daemon) != nil, equals: true, "the daemon is still running")
    try expect(first.removedSessionIDs, equals: [], "one miss is not evidence")
    try expect(second.removedSessionIDs, equals: ["conversation"], "the daemon does not keep a closed window's row")
}

// MARK: - Ghostty's Automation permission (issue #73)

func testGhosttyIsNotQueriedUntilAutomationIsGranted() throws {
    // The query is an Apple event, and an ungranted one makes macOS ask for
    // Automation with nobody having clicked anything.
    let granted = PermissionSwitch()
    let queries = TestCounter()
    let scanner = SystemProcessScanner(
        ghosttyTerminalSource: {
            queries.increment()
            return [GhosttyTerminal(id: "surface", name: "codex", cwd: "/tmp/permission")]
        },
        isGhosttyAutomationGranted: { granted.isOn }
    )
    let session = DetectedAgentProcess(
        tool: .codex, processID: 45, cwd: "/tmp/permission",
        terminal: TerminalContext(termProgram: "ghostty", tty: "/dev/ttys001")
    )

    try expect(
        scanner.enrichTerminalContexts(in: [session]), equals: [session],
        "an unavailable query is no evidence about the session's surface"
    )
    try expect(queries.read(), equals: 0, "nothing is sent to Ghostty")

    granted.turnOn()

    try expect(
        scanner.enrichTerminalContexts(in: [session]).first?.terminal.ghosttyTerminalID,
        equals: "surface", "the jump's grant is what lets the scan see surfaces"
    )
}

func testTheGhosttyQueryNeverLaunchesIt() throws {
    // Reading a property of an app that has quit launches it, with nobody
    // having clicked anything.
    let statements = SystemProcessScanner.ghosttyTerminalsScript.split(separator: "\n").prefix(2)
    try expect(statements.first, equals: #"const app = Application("com.mitchellh.ghostty");"#, "no other app has its identifier")
    try expect(statements.last?.hasPrefix("if (!app.running()) throw "), equals: true, "it gives up before asking anything")
}

func testGhosttyIsQueriedOnTheFirstScanAfterTheGrant() throws {
    // Failed queries back off for up to five minutes. A permission not given
    // yet is not a failure, so titles must not wait out a cooldown.
    let granted = PermissionSwitch()
    let queries = TestCounter()
    let cache = GhosttyTerminalQueryCache(
        timeToLive: 30, failureTimeToLive: 10, isAutomationGranted: { granted.isOn }
    ) {
        queries.increment()
        return []
    }
    let start = Date(timeIntervalSince1970: 1_000_000)
    for elapsed in stride(from: 0.0, to: 600, by: 5) {
        _ = cache.terminals(hostingProcessIDs: [100], now: start.addingTimeInterval(elapsed))
    }
    try expect(queries.read(), equals: 0, "no query without the permission")

    granted.turnOn()

    try expect(
        cache.terminals(hostingProcessIDs: [100], now: start.addingTimeInterval(600)), equals: [],
        "the next scan queries at once"
    )
}

private final class PermissionSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isOn: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func turnOn() {
        lock.lock()
        value = true
        lock.unlock()
    }
}
