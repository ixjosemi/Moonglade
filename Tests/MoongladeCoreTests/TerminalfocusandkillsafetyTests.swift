import Foundation
import MoongladeCore

func testGitInspectorResolvesRelativePointersAtNearestRepository() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let parentGit = root.appendingPathComponent(".git")
    let child = root.appendingPathComponent("sub")
    let metadata = parentGit.appendingPathComponent("modules/sub")
    try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
    try Data("ref: refs/heads/parent\n".utf8).write(to: parentGit.appendingPathComponent("HEAD"))
    try Data("ref: refs/heads/child\n".utf8).write(to: metadata.appendingPathComponent("HEAD"))
    try Data("gitdir: ../.git/modules/sub\n".utf8).write(to: child.appendingPathComponent(".git"))
    try expect(GitWorkspaceInspector.branchName(forWorkingDirectory: child.path), equals: "child",
               "relative gitdir belongs to the .git file directory")
}

func testGitInspectorStopsAtInvalidNearestGitEntry() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let parentGit = root.appendingPathComponent(".git")
    let child = root.appendingPathComponent("sub")
    try FileManager.default.createDirectory(at: parentGit, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
    try Data("ref: refs/heads/parent\n".utf8).write(to: parentGit.appendingPathComponent("HEAD"))
    let childGit = child.appendingPathComponent(".git")
    try Data("invalid pointer\n".utf8).write(to: childGit)
    try expect(GitWorkspaceInspector.branchName(forWorkingDirectory: child.path), equals: nil,
               "unreadable repository metadata cannot borrow the parent branch")
    try FileManager.default.removeItem(at: childGit)
    try FileManager.default.createSymbolicLink(at: childGit, withDestinationURL: parentGit)
    try expect(GitWorkspaceInspector.branchName(forWorkingDirectory: child.path), equals: nil,
               "a symlinked .git is a repository boundary even when rejected")
}

func testGitInspectorValidatesDetachedHeadsAndRejectsReftableSentinel() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let git = root.appendingPathComponent(".git")
    try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
    let head = git.appendingPathComponent("HEAD")
    for invalid in ["ref: refs/heads/.invalid", "ref: refs/tags/v1", "garbage", String(repeating: "a", count: 39), String(repeating: "z", count: 40)] {
        try Data("\(invalid)\n".utf8).write(to: head)
        try expect(GitWorkspaceInspector.branchName(forWorkingDirectory: root.path), equals: nil,
                   "only branch refs and full commit hashes are displayable: \(invalid)")
    }
    for count in [40, 64] {
        try Data((String(repeating: "a", count: count) + "\n").utf8).write(to: head)
        try expect(GitWorkspaceInspector.branchName(forWorkingDirectory: root.path), equals: "aaaaaaa",
                   "SHA-1 and SHA-256 detached HEADs show a short hash")
    }
}

func testGitInspectorReadsGroupWritableDisplayMetadata() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let metadata = root.appendingPathComponent("metadata")
    let worktree = root.appendingPathComponent("worktree")
    try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
    let head = metadata.appendingPathComponent("HEAD")
    let pointer = worktree.appendingPathComponent(".git")
    try Data("ref: refs/heads/shared\n".utf8).write(to: head)
    try Data("gitdir: ../metadata\n".utf8).write(to: pointer)
    try FileManager.default.setAttributes([.posixPermissions: 0o664], ofItemAtPath: head.path)
    try FileManager.default.setAttributes([.posixPermissions: 0o664], ofItemAtPath: pointer.path)
    try expect(GitWorkspaceInspector.branchName(forWorkingDirectory: worktree.path), equals: "shared",
               "display-only git reads allow shared repository modes")
}

func testTerminalSafetyEscapesCombiningSequences() throws {
    try expect(FocusPlanner.appleScriptString("\\\u{0301}\"\u{0301}\n\u{0301}\r\u{0301}"),
               equals: "\\\\\u{0301}\\\"\u{0301} \u{0301} \u{0301}", "special bytes remain escaped before combining marks")
    for kind in ["orca", "herdr"] {
        let terminal = kind == "orca"
            ? TerminalContext(termProgram: "Orca", orcaTerminalHandle: "-\u{0301}handle")
            : TerminalContext(herdrPaneID: "-\u{0301}pane", herdrSocketPath: "/tmp/herdr.sock")
        let session = AgentSession(tool: .claude, sessionID: "combining", pid: 1, status: .working, cwd: "/tmp", startedAt: Date(), updatedAt: Date(), terminal: terminal)
        do {
            _ = try FocusPlanner.actions(for: session)
            throw TestFailure.expectation("option-like \(kind) identifier accepted")
        } catch is FocusError {}
    }
}

func testTerminalSafetyExecutableFixtures() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let target = directory.appendingPathComponent("mise")
    let shim = directory.appendingPathComponent("herdr")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: target)
    try FileManager.default.createSymbolicLink(at: shim, withDestinationURL: target)
    for mode in [0o777, 0o644, 0o775] {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: target.path)
        do {
            _ = try FocusActionRunner.executableURL(named: "herdr", in: [directory.path])
            throw TestFailure.expectation("unsafe executable mode \(mode) accepted")
        } catch is CocoaError {}
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
    try expect(FocusActionRunner.executableURL(named: "herdr", in: [directory.path]).path,
               equals: target.resolvingSymlinksInPath().path,
               "execute the target that was validated, not a link that can be swapped after")
    let miseShims = directory.appendingPathComponent(".local/share/mise/shims", isDirectory: true)
    try FileManager.default.createDirectory(at: miseShims, withIntermediateDirectories: true)
    let miseShim = miseShims.appendingPathComponent("herdr")
    try FileManager.default.createSymbolicLink(at: miseShim, withDestinationURL: target)
    try expect(FocusActionRunner.executableURL(named: "herdr", in: [miseShims.path]).path,
               equals: miseShim.path, "a mise shim runs by its own name, which mise dispatches on")
    try FileManager.default.removeItem(at: shim)
    try FileManager.default.createDirectory(at: shim, withIntermediateDirectories: true)
    do {
        _ = try FocusActionRunner.executableURL(named: "herdr", in: [directory.path])
        throw TestFailure.expectation("directory accepted as executable")
    } catch is CocoaError {}
}

func terminalSafetySession(_ terminalJSON: String, tool: String = "claude") throws -> AgentSession {
    try AgentSession.decode(from: Data("""
    {"schema_version":1,"tool":"\(tool)","session_id":"safety","pid":1,"status":"working","cwd":"/tmp/project","started_at":"2026-07-18T10:00:00Z","updated_at":"2026-07-18T10:00:00Z","terminal":\(terminalJSON)}
    """.utf8))
}

func testTerminalSafetyTmuxUnknownHostKeepsPaneActions() throws {
    let session = try terminalSafetySession(#"{"term_program":"tmux","tmux_pane":"%7","tmux_socket_path":"/tmp/tmux-work/default","tty":"/dev/ttys007"}"#)
    try expect(FocusPlanner.actions(for: session), equals: [
        .run(executable: "tmux", arguments: ["-S", "/tmp/tmux-work/default", "select-window", "-t", "%7"]),
        .run(executable: "tmux", arguments: ["-S", "/tmp/tmux-work/default", "select-pane", "-t", "%7"]),
        .focusTmuxHost(socketPath: "/tmp/tmux-work/default"),
    ], "TERM_PROGRAM=tmux selects the pane on its server, then resolves the host from its clients")
}

func testTerminalSafetyRequiresTmuxSocketAndTTY() throws {
    let unbound = try terminalSafetySession(#"{"term_program":"tmux","tmux_pane":"%7"}"#)
    do {
        _ = try FocusPlanner.actions(for: unbound)
        throw TestFailure.expectation("tmux focus without socket accepted")
    } catch is FocusError {}
    try expect(TerminationPlanner.closeActions(for: unbound), equals: [], "unbound tmux cannot close")
    let noTTY = try terminalSafetySession(#"{"tmux_pane":"%7","tmux_socket_path":"/tmp/tmux-work/default"}"#)
    try expect(TerminationPlanner.closeActions(for: noTTY), equals: [], "close requires tty evidence")
    for socket in ["relative", "/tmp/socket\n", "/tmp/\u{0001}"] {
        let terminalData = try JSONSerialization.data(withJSONObject: ["tmux_pane": "%7", "tmux_socket_path": socket])
        let session = try terminalSafetySession(String(decoding: terminalData, as: UTF8.self))
        do {
            _ = try FocusPlanner.actions(for: session)
            throw TestFailure.expectation("unsafe tmux socket accepted")
        } catch is FocusError {}
    }
}

func testTerminalSafetyCapturesTmuxServer() throws {
    let terminal = TerminalContext().mergingEnvironment(["TMUX": "/tmp/named socket,123,4", "TMUX_PANE": "%4"])
    let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(terminal)) as? [String: Any]
    try expect(encoded?["tmux_socket_path"] as? String, equals: "/tmp/named socket", "first TMUX field is the socket")
}

func testTerminalSafetyTmuxChecksTTYBeforeClosing() throws {
    var calls: [[String]] = []
    let socket = "/tmp/named server"
    try FocusActionRunner.closeTmuxPane(socketPath: socket, pane: "%7", tty: "ttys007") { arguments in
        calls.append(arguments)
        return BoundedProcessResult(status: 0, output: Data(arguments.contains("display-message") ? "/dev/ttys007\n".utf8 : "".utf8))
    }
    try expect(calls, equals: [
        ["-S", socket, "display-message", "-p", "-t", "%7", "#{pane_tty}"],
        ["-S", socket, "kill-pane", "-t", "%7"],
    ], "verify TTY on the same server before close")
    calls = []
    do {
        try FocusActionRunner.closeTmuxPane(socketPath: socket, pane: "%7", tty: "/dev/ttys007") { arguments in
            calls.append(arguments)
            return BoundedProcessResult(status: 0, output: Data("/dev/ttys099\n".utf8))
        }
        throw TestFailure.expectation("reused pane with different TTY closed")
    } catch let error as FocusError {
        try expect(error, equals: .tmuxPaneTTYChanged, "different TTY fails closed")
    }
    try expect(calls.count, equals: 1, "mismatch never issues kill-pane")
}

func testTerminalSafetyTmuxDisappearanceIsSuccess() throws {
    for disappearAtVerification in [true, false] {
        var calls: [[String]] = []
        try FocusActionRunner.closeTmuxPane(socketPath: "/tmp/socket", pane: "%7", tty: "/dev/ttys007") { arguments in
            calls.append(arguments)
            if arguments.contains("list-panes") {
                return BoundedProcessResult(status: 0, output: Data("%8\n".utf8))
            }
            if arguments.contains("display-message"), !disappearAtVerification {
                return BoundedProcessResult(status: 0, output: Data("/dev/ttys007\n".utf8))
            }
            return BoundedProcessResult(status: 1, output: Data())
        }
        try expect(calls.last?.contains("list-panes"), equals: true, "confirm the requested pane vanished")
        try expect(calls.allSatisfy { $0.prefix(2) == ["-S", "/tmp/socket"] }, equals: true, "every verification uses captured socket")
    }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let socket = directory.appendingPathComponent("server.sock")
    try Data().write(to: socket)
    do {
        try FocusActionRunner.closeTmuxPane(socketPath: socket.path, pane: "%7", tty: "/dev/ttys007") { arguments in
            BoundedProcessResult(status: arguments.contains("list-panes") ? 0 : 1, output: Data("%7\n".utf8))
        }
        throw TestFailure.expectation("live pane failure swallowed")
    } catch is FocusError {}
    try FileManager.default.removeItem(at: socket)
    try FocusActionRunner.closeTmuxPane(socketPath: socket.path, pane: "%7", tty: "/dev/ttys007") { _ in
        BoundedProcessResult(status: 1, output: Data())
    }
}

func testTerminalSafetyTmuxHostFollowsMostRecentClient() throws {
    let clients = "100 501 /dev/ttys001\n300 502 /dev/ttys002\n200 503 /dev/ttys003\n"
    var asked: [pid_t] = []
    let terminal = FocusPlanner.tmuxHostAction(clients: clients) { processID in
        asked.append(processID)
        return "Apple_Terminal"
    }
    try expect(asked, equals: [502], "only the most recently active client names the host")
    guard case let .appleScript(terminalScript)? = terminal else {
        throw TestFailure.expectation("Terminal host should select the client's tab")
    }
    try expect(terminalScript.contains("tell application \"Terminal\""), equals: true, "Terminal hosts are scripted")
    try expect(terminalScript.contains("(tty of aTab) is \"/dev/ttys002\""), equals: true, "the client's tty selects the tab")
    guard case let .appleScript(itermScript)? = FocusPlanner.tmuxHostAction(clients: clients, hostProgram: { _ in "iTerm.app" }) else {
        throw TestFailure.expectation("iTerm host should select the client's session")
    }
    try expect(itermScript.contains("tty of aSession is \"/dev/ttys002\""), equals: true, "the client's tty selects the iTerm session")
    guard case let .appleScript(ghosttyScript)? = FocusPlanner.tmuxHostAction(clients: clients, hostProgram: { _ in "ghostty" }) else {
        throw TestFailure.expectation("Ghostty host should be raised")
    }
    try expect(ghosttyScript.contains("tell application \"Ghostty\""), equals: true, "unscriptable-by-tty hosts are raised")
    try expect(ghosttyScript.contains("/dev/ttys"), equals: false, "a raised host is not searched by tty")
}

func testTerminalSafetyTmuxHostRejectsUnresolvableClients() throws {
    for clients in ["", "x 502 /dev/ttys002", "300 1 /dev/ttys002", "300 502 /dev/ttys002\" activate", "300 502 ttys002"] {
        try expect(
            FocusPlanner.tmuxHostAction(clients: clients, hostProgram: { _ in "Apple_Terminal" }), equals: nil,
            "malformed or untrusted client line yields no host: \(clients)"
        )
    }
    try expect(
        FocusPlanner.tmuxHostAction(clients: "300 502 /dev/ttys002", hostProgram: { _ in nil }), equals: nil,
        "a client whose host is unknown raises nothing"
    )
}

func testTerminalSafetyPluginsCaptureTmuxServer() throws {
    let environment = ["TERM_PROGRAM": "tmux", "TMUX_PANE": "%4", "TMUX": "/tmp/work-server,123,4"]
    for session in [try openCodeSessionWritten(environment: environment), try piSessionWritten(environment: environment)] {
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(session.terminal)) as? [String: Any]
        try expect(encoded?["tmux_socket_path"] as? String, equals: "/tmp/work-server", "plugin captures tmux socket")
    }
}

func testTerminalSafetyClaudeHookCapturesTmuxServer() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory, stateChangeNotifier: isolatedStateChangeNotifier())
    try ClaudeHookProcessor(repository: repository).process(
        event: "SessionStart",
        payload: Data(#"{"session_id":"claude-tmux","cwd":"/tmp/project"}"#.utf8),
        environment: ["TERM_PROGRAM": "tmux", "TMUX_PANE": "%7", "TMUX": "/private/tmp/tmux-501/work,123,0"],
        processID: 4321,
        now: Date(timeIntervalSince1970: 1_752_836_400)
    )
    let session = try repository.loadSessions().first.unwrap(or: "hook session was not saved")
    try expect(session.terminal.tmuxSocketPath, equals: "/private/tmp/tmux-501/work", "a new Claude session records its tmux server")
}

func testGhosttyAssignmentMemoryToleratesOneMiss() throws {
    let memory = GhosttyAssignmentMemory()
    memory.remember(["claude-100-1": "one"])
    memory.remember([:])
    try expect(memory.assignments(), equals: ["claude-100-1": "one"],
               "one incomplete scan preserves identified assignments")
    memory.remember([:])
    try expect(memory.assignments(), equals: [:], "a second miss expires the identified assignment")
    memory.remember(["claude-100-2": "two"])
    try expect(memory.assignments(), equals: ["claude-100-2": "two"], "a recycled pid uses a new generation key")
}

func testGhosttyQueryFailuresBackOffAndResetOnTopologyChange() throws {
    let counter = TestCounter()
    let cache = GhosttyTerminalQueryCache(timeToLive: 30, failureTimeToLive: 10) {
        counter.increment()
        return nil
    }
    let start = Date(timeIntervalSince1970: 1_000_000)
    var expectedCount = 0
    for elapsed in [0.0, 10, 30, 70, 150, 310, 610] {
        _ = cache.terminals(hostingProcessIDs: [100], processGenerationKeys: ["100:1"], now: start.addingTimeInterval(elapsed))
        expectedCount += 1
        try expect(counter.read(), equals: expectedCount, "backoff expires at the expected deadline")
        _ = cache.terminals(hostingProcessIDs: [100], processGenerationKeys: ["100:1"], now: start.addingTimeInterval(elapsed + 9))
        try expect(counter.read(), equals: expectedCount, "backoff suppresses retries inside the deadline")
        if elapsed == 10 {
            _ = cache.terminals(hostingProcessIDs: [100], processGenerationKeys: ["100:1"], now: start.addingTimeInterval(29))
            try expect(counter.read(), equals: expectedCount, "second failure doubles the cooldown")
        }
    }
    _ = cache.terminals(hostingProcessIDs: [100], processGenerationKeys: ["100:2"], now: start.addingTimeInterval(620))
    try expect(counter.read(), equals: expectedCount + 1, "topology change bypasses old backoff")
    _ = cache.terminals(hostingProcessIDs: [100], processGenerationKeys: ["100:2"], now: start.addingTimeInterval(630))
    try expect(counter.read(), equals: expectedCount + 2, "new topology restarts with initial cooldown")
}

func testGhosttyQuerySuccessResetsFailureBackoff() throws {
    let counter = TestCounter()
    let cache = GhosttyTerminalQueryCache(timeToLive: 0, failureTimeToLive: 10) {
        counter.increment()
        return counter.read() == 3 ? [] : nil
    }
    let start = Date(timeIntervalSince1970: 1_000_000)
    for elapsed in [0.0, 10, 30, 31, 41] {
        _ = cache.terminals(hostingProcessIDs: [100], now: start.addingTimeInterval(elapsed))
    }
    try expect(counter.read(), equals: 5, "a success resets consecutive failure cooldown to ten seconds")
}

func testGhosttyCachedTopologyChangeResetsFailureBackoff() throws {
    let counter = TestCounter()
    let cache = GhosttyTerminalQueryCache(timeToLive: 100, failureTimeToLive: 10) {
        counter.increment()
        return counter.read() == 1 ? [] : nil
    }
    let start = Date(timeIntervalSince1970: 1_000_000)
    _ = cache.terminals(hostingProcessIDs: [100], now: start)
    for elapsed in [1.0, 11, 31] {
        _ = cache.terminals(hostingProcessIDs: [200], now: start.addingTimeInterval(elapsed))
    }
    _ = cache.terminals(hostingProcessIDs: [100], now: start.addingTimeInterval(32))
    try expect(counter.read(), equals: 4, "returning to cached topology needs no query")
    _ = cache.terminals(hostingProcessIDs: [200], now: start.addingTimeInterval(33))
    try expect(counter.read(), equals: 5, "a topology change resets failures even when served from cache")
}

func testTerminalSafetyRejectsGuessedGhosttyClose() throws {
    for flag in ["", ",\"ghostty_terminal_identified\":false"] {
        let session = try terminalSafetySession("{\"term_program\":\"ghostty\",\"ghostty_terminal_id\":\"guess\"\(flag)}")
        try expect(TerminationPlanner.closeActions(for: session), equals: [], "a guess cannot close a surface")
    }
}

func testTerminalSafetyGhosttyFallbackStaysWithinDirectory() throws {
    let session = try terminalSafetySession(#"{"term_program":"ghostty"}"#)
    guard case let .appleScript(script) = try FocusPlanner.actions(for: session).last else {
        throw TestFailure.expectation("missing Ghostty script")
    }
    try expect(script.contains("every terminal whose name contains"), equals: false, "title lookup cannot widen to other directories")
    let shortProject = AgentSession(tool: .claude, sessionID: "short", pid: 1, status: .working, cwd: "/tmp/api", startedAt: Date(), updatedAt: Date(), terminal: TerminalContext(termProgram: "ghostty"))
    guard case let .appleScript(shortScript) = try FocusPlanner.actions(for: shortProject).last else {
        throw TestFailure.expectation("missing short project script")
    }
    try expect(shortScript.contains("name contains \"api\""), equals: false, "project hints have an eight character floor")
}

func testGhosttyMatcherRejectsToolSubstringsAndForeignCommands() throws {
    let examples: [(AgentTool, String)] = [
        (.claude, "nvim CLAUDE.md"),
        (.claude, "/usr/bin/nvim CLAUDE.md"),
        (.opencode, "nvim -c opencode"),
        (.pi, "tail -f api.log"),
        (.pi, "ping localhost"),
        (.pi, "pip install"),
    ]
    for (tool, title) in examples {
        let process = DetectedAgentProcess(
            tool: tool, processID: 45, cwd: "/tmp/safety-project",
            terminal: TerminalContext(termProgram: "ghostty"), elapsedSeconds: 10
        )
        for terminalDirectory in [process.cwd, "", "/tmp/elsewhere"] {
            let match = GhosttySessionMatcher.match(processes: [process], terminals: [
                GhosttyTerminal(id: "foreign", name: title + " /tmp/safety-project", cwd: terminalDirectory),
            ])
            try expect(match.processes.isEmpty, equals: true, "foreign command remains unclaimed: \(title)")
            try expect(match.identifiedTerminalIDs.isEmpty, equals: true, "foreign command is never identity")
        }
    }
    let process = DetectedAgentProcess(
        tool: .codex, processID: 46, cwd: "/tmp/safety-project",
        terminal: TerminalContext(termProgram: "ghostty"), elapsedSeconds: 10
    )
    let guess = GhosttySessionMatcher.match(processes: [process], terminals: [
        GhosttyTerminal(id: "guess", name: "Design codexes feature", cwd: process.cwd),
    ])
    try expect(guess.processes.first?.terminal.ghosttyTerminalID, equals: "guess", "unidentified title can remain a focus guess")
    try expect(guess.identifiedTerminalIDs.isEmpty, equals: true, "substring does not establish identity")
    try expect(guess.processes.first?.terminal.ghosttyTerminalIdentified, equals: false, "guess remains explicitly unverified")
}

func testGhosttyMatcherPrefersSignaturesAndRecognizesPiTitle() throws {
    let claude = DetectedAgentProcess(
        tool: .claude, processID: 47, cwd: "/tmp/safety-project",
        terminal: TerminalContext(termProgram: "ghostty"), elapsedSeconds: 10
    )
    let matched = GhosttySessionMatcher.match(processes: [claude], terminals: [
        GhosttyTerminal(id: "named", name: "project — claude", cwd: claude.cwd),
        GhosttyTerminal(id: "signature", name: "✳ Fix login", cwd: claude.cwd),
    ])
    try expect(matched.processes.first?.terminal.ghosttyTerminalID, equals: "signature", "tool decoration outranks name inference")
    try expect(matched.processes.first?.terminal.ghosttyTerminalIdentified, equals: true, "identified evidence is carried into terminal context")
    let pi = DetectedAgentProcess(
        tool: .pi, processID: 48, cwd: claude.cwd,
        terminal: TerminalContext(termProgram: "ghostty"), elapsedSeconds: 10
    )
    let piMatch = GhosttySessionMatcher.match(processes: [pi], terminals: [
        GhosttyTerminal(id: "pi", name: "π - /tmp/safety-project", cwd: pi.cwd),
    ])
    try expect(piMatch.identifiedTerminalIDs[GhosttySessionMatcher.assignmentKey(for: pi)], equals: "pi", "Pi's real title identifies its pane")
    let foreignSignature = GhosttySessionMatcher.match(processes: [claude], terminals: [
        GhosttyTerminal(id: "opencode", name: "🟡 | Fix claude", cwd: claude.cwd),
    ])
    try expect(foreignSignature.identifiedTerminalIDs.isEmpty, equals: true, "another agent's signature cannot identify Claude")
    try expect(foreignSignature.processes.isEmpty, equals: true, "another agent's signature excludes focus guessing")
}

func testGhosttyMatcherBoundsUntrustedWindowTitles() throws {
    let process = DetectedAgentProcess(
        tool: .claude, processID: 49, cwd: "/tmp/safety-project",
        terminal: TerminalContext(termProgram: "ghostty"), elapsedSeconds: 10
    )
    for title in [String(repeating: "a", count: 1_025), "unsafe\ncontrol", "unsafe\u{7f}control", "   "] {
        let match = GhosttySessionMatcher.match(processes: [process], terminals: [
            GhosttyTerminal(id: "exact", name: title, cwd: process.cwd, pid: process.processID),
        ])
        try expect(match.processes.first?.terminal.windowTitleHint, equals: nil, "unsafe Ghostty title is dropped")
        try expect(match.processes.first?.terminal.ghosttyTerminalID, equals: "exact", "dropping a title preserves process evidence")
    }
    let title = String(repeating: "é", count: 512)
    let match = GhosttySessionMatcher.match(processes: [process], terminals: [
        GhosttyTerminal(id: "exact", name: title, cwd: process.cwd, pid: process.processID),
    ])
    try expect(match.processes.first?.terminal.windowTitleHint, equals: title, "1,024-byte title is accepted")
}

func testTerminalSafetyEnrichmentClearsSuccessfulMissAndKeepsQueryFailure() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory, stateChangeNotifier: isolatedStateChangeNotifier())
    let identity = try SystemProcessScanner.processIdentity(of: getpid()).unwrap(or: "test identity missing")
    let session = AgentSession(tool: .claude, sessionID: "overlay-safety", pid: getpid(), processIdentity: identity,
                               status: .working, cwd: "/tmp/safety", startedAt: Date(), updatedAt: Date(), terminal: TerminalContext(termProgram: "ghostty"))
    try repository.save(session)
    func process(_ json: String) throws -> DetectedAgentProcess {
        DetectedAgentProcess(tool: .claude, processID: getpid(), processIdentity: identity, cwd: session.cwd,
                             terminal: try JSONDecoder().decode(TerminalContext.self, from: Data(json.utf8)))
    }
    let basic = try process(#"{"term_program":"ghostty"}"#)
    let identified = try process(#"{"term_program":"ghostty","ghostty_terminal_id":"exact","ghostty_terminal_identified":true,"window_title_hint":"✳ Fix safety"}"#)
    let reaper = ReaperService(repository: repository)
    try reaper.applyTerminalEnrichment(enriched: [identified])
    var current = try repository.loadSessions()[0]
    try expect(TerminationPlanner.closeActions(for: current).count, equals: 1, "identified overlay authorizes close")
    try reaper.applyTerminalEnrichment(enriched: [basic])
    current = try repository.loadSessions()[0]
    try expect(current.terminal.ghosttyTerminalID, equals: "exact", "query failure preserves previous target")
    let missing = try process(#"{"term_program":"ghostty","ghostty_terminal_identified":false}"#)
    try reaper.applyTerminalEnrichment(enriched: [missing])
    current = try repository.loadSessions()[0]
    try expect(current.terminal.ghosttyTerminalID, equals: nil, "successful miss clears stale overlay target")
    try expect(current.terminal.windowTitleHint, equals: nil, "successful miss clears stale pane title")
}

func testTerminalSafetyFallbackEnrichmentSurvivesBasicPass() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory, stateChangeNotifier: isolatedStateChangeNotifier())
    let identity = try SystemProcessScanner.processIdentity(of: getpid()).unwrap(or: "test identity missing")
    func process(_ json: String) throws -> DetectedAgentProcess {
        DetectedAgentProcess(tool: .claude, processID: getpid(), processIdentity: identity, cwd: "/tmp/safety",
                             terminal: try JSONDecoder().decode(TerminalContext.self, from: Data(json.utf8)))
    }
    let basic = try process(#"{"term_program":"ghostty","tty":"/dev/ttys001"}"#)
    let reaper = ReaperService(repository: repository)
    _ = try reaper.reap(detected: [basic])
    let guessed = try process(#"{"term_program":"ghostty","ghostty_terminal_id":"guess","ghostty_terminal_identified":false,"window_title_hint":"guessed title","tty":"/dev/ttys001"}"#)
    try reaper.applyTerminalEnrichment(enriched: [guessed])
    try expect(repository.loadSessions()[0].terminal.ghosttyTerminalID, equals: nil, "fallback rejects guessed ids")
    try expect(repository.loadSessions()[0].terminal.windowTitleHint, equals: nil, "fallback rejects guessed titles")
    let identified = try process(#"{"term_program":"ghostty","ghostty_terminal_id":"exact","ghostty_terminal_identified":true,"window_title_hint":"✳ Exact safety","tty":"/dev/ttys001"}"#)
    try reaper.applyTerminalEnrichment(enriched: [identified])
    let enriched = try repository.loadSessions()[0]
    try expect(enriched.terminal.ghosttyTerminalID, equals: "exact", "fallback receives exact surface")
    try expect(enriched.terminal.windowTitleHint, equals: "✳ Exact safety", "fallback receives exact title")
    _ = try reaper.reap(detected: [basic])
    try expect(repository.loadSessions()[0], equals: enriched, "basic pass neither clears enrichment nor rewrites timestamps")
}

func testTerminalSafetyInitialFallbackRejectsGhosttyGuess() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory, stateChangeNotifier: isolatedStateChangeNotifier())
    let identity = try SystemProcessScanner.processIdentity(of: getpid()).unwrap(or: "test identity missing")
    let terminal = try JSONDecoder().decode(TerminalContext.self, from: Data(#"{"term_program":"ghostty","ghostty_terminal_id":"guess","ghostty_terminal_identified":false,"window_title_hint":"guessed title","tty":"/dev/ttys001"}"#.utf8))
    let process = DetectedAgentProcess(tool: .claude, processID: getpid(), processIdentity: identity, cwd: "/tmp/safety", terminal: terminal)
    _ = try ReaperService(repository: repository).reap(detected: [process])
    try expect(repository.loadSessions()[0].terminal.ghosttyTerminalID, equals: nil, "initial fallback cannot publish guessed surface")
    try expect(repository.loadSessions()[0].terminal.windowTitleHint, equals: nil, "initial fallback cannot publish guessed title")
}

func testTerminalSafetyScannerSeparatesMissingSurfaceFromFailedQuery() throws {
    let process = DetectedAgentProcess(tool: .claude, processID: 45, cwd: "/tmp/safety", terminal: TerminalContext(termProgram: "ghostty", tty: "/dev/ttys001"))
    let success = SystemProcessScanner(ghosttyTerminalSource: { [] }).enrichTerminalContexts(in: [process])
    let failure = SystemProcessScanner(ghosttyTerminalSource: { nil }).enrichTerminalContexts(in: [process])
    try expect(success[0].terminal.ghosttyTerminalIdentified, equals: false, "successful miss revokes surface authority")
    try expect(failure[0].terminal.ghosttyTerminalIdentified, equals: nil, "failed query provides no new evidence")
    try expect(success[0].terminal.tty, equals: process.terminal.tty, "missing surface preserves basic metadata")
}


func testGhosttyMatcherAcceptsAgentsStartedThroughWrappers() throws {
    let process = DetectedAgentProcess(
        tool: .codex, processID: 50, cwd: "/tmp/safety-project",
        terminal: TerminalContext(termProgram: "ghostty"), elapsedSeconds: 10
    )
    for title in ["npx codex", "node /opt/homebrew/bin/codex"] {
        let match = GhosttySessionMatcher.match(processes: [process], terminals: [
            GhosttyTerminal(id: "editor", name: "vim notes.txt", cwd: process.cwd),
            GhosttyTerminal(id: "wrapper", name: title, cwd: process.cwd),
        ])
        try expect(match.processes.first?.terminal.ghosttyTerminalID, equals: "wrapper", "a wrapper running the tool is not foreign: \(title)")
        try expect(match.processes.first?.terminal.ghosttyTerminalIdentified, equals: true, "a wrapper naming the tool singles its pane out: \(title)")
    }
}

func testGhosttyMatcherIgnoresToolNameInsideFileNames() throws {
    let process = DetectedAgentProcess(
        tool: .claude, processID: 51, cwd: "/tmp/safety-project",
        terminal: TerminalContext(termProgram: "ghostty"), elapsedSeconds: 10
    )
    for title in ["CLAUDE.md (~/proj) - NVIM", "Notes on claude/settings"] {
        let match = GhosttySessionMatcher.match(processes: [process], terminals: [
            GhosttyTerminal(id: "editor", name: title, cwd: process.cwd),
        ])
        try expect(match.identifiedTerminalIDs.isEmpty, equals: true, "a file name is not the tool: \(title)")
        try expect(match.processes.first?.terminal.ghosttyTerminalIdentified, equals: false, "the pane stays a guess: \(title)")
    }
}

func testTerminalSafetyGhosttyFallbackSearchesAllTabsByExactSessionTitle() throws {
    let titled = try AgentSession.decode(from: Data("""
    {"schema_version":1,"tool":"claude","session_id":"safety","pid":1,"status":"working","cwd":"/tmp/safety-project","started_at":"2026-07-18T10:00:00Z","updated_at":"2026-07-18T10:00:00Z","session_title":"Fix login","terminal":{"term_program":"ghostty","window_title_hint":"safety-project — claude"}}
    """.utf8))
    guard case let .appleScript(script) = try FocusPlanner.actions(for: titled).last else {
        throw TestFailure.expectation("missing Ghostty script")
    }
    try expect(script.contains("if (count of matches) is 0 then set matches to every terminal whose name is \"Fix login\""), equals: true, "with no directory match every tab is searched by the exact session title")
    let untitled = try AgentSession.decode(from: Data("""
    {"schema_version":1,"tool":"claude","session_id":"safety","pid":1,"status":"working","cwd":"/tmp/safety-project","started_at":"2026-07-18T10:00:00Z","updated_at":"2026-07-18T10:00:00Z","terminal":{"term_program":"ghostty","window_title_hint":"safety-project — claude"}}
    """.utf8))
    guard case let .appleScript(untitledScript) = try FocusPlanner.actions(for: untitled).last else {
        throw TestFailure.expectation("missing untitled Ghostty script")
    }
    try expect(untitledScript.contains("is 0 then"), equals: false, "without a session title no tab outside the directory is searched")
    try expect(untitledScript.contains("every terminal whose name"), equals: false, "project names and synthesized hints never search every tab")
}
