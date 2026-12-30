import Foundation
import MoongladeCore

// MARK: - Hosts

/// The running apps of a test. Nothing real is ever asked for or raised:
/// each call is recorded, and `comesForward` decides what it achieved.
final class FakeHostApplications: HostApplications, @unchecked Sendable {
    enum Call: Equatable {
        case reopen(pid_t)
        case activate(pid_t)
    }

    private let lock = NSLock()
    private var running: [HostApplication]
    private var frontmost: pid_t?
    private var recorded: [Call] = []
    private let comesForward: @Sendable (Call) -> Bool

    init(_ running: [HostApplication], comesForward: @escaping @Sendable (Call) -> Bool = { _ in true }) {
        self.running = running
        self.comesForward = comesForward
    }

    var calls: [Call] { lock.withLock { recorded } }

    func quit(_ host: HostApplication) { lock.withLock { running.removeAll { $0 == host } } }

    func runningApplications() -> [HostApplication] { lock.withLock { running } }

    func frontmostProcessID() -> pid_t? { lock.withLock { frontmost } }

    func reopen(_ host: HostApplication) { record(.reopen(host.processID), of: host) }

    func activate(_ host: HostApplication) { record(.activate(host.processID), of: host) }

    private func record(_ call: Call, of host: HostApplication) {
        lock.withLock {
            recorded.append(call)
            if comesForward(call) { frontmost = host.processID }
        }
    }
}

func hostApp(
    _ name: String, _ bundleIdentifier: String?, pid: pid_t, at path: String? = nil, isAccessory: Bool = false
) -> HostApplication {
    HostApplication(
        processID: pid,
        bundleIdentifier: bundleIdentifier,
        bundleURL: URL(fileURLWithPath: path ?? "/Applications/\(name).app", isDirectory: true),
        name: name,
        isAccessory: isAccessory
    )
}

let ghosttyHost = hostApp("Ghostty", "com.mitchellh.ghostty", pid: 901)
let cmuxHost = hostApp("cmux", "com.cmuxterm.app", pid: 902)
let iTermHost = hostApp("iTerm2", "com.googlecode.iterm2", pid: 903, at: "/Applications/iTerm.app")
let terminalHost = hostApp("Terminal", "com.apple.Terminal", pid: 904, at: "/System/Applications/Utilities/Terminal.app")
let orcaHost = hostApp("Orca", "com.stablyai.orca", pid: 905)
/// Goatty and an editor: apps no adapter knows, so they are only raised.
let goattyHost = hostApp("Goatty", "xyz.goatty.mac", pid: 906)
let editorHost = hostApp("Never Heard Of It", "test.unknown.host", pid: 907)

/// A locator over a made-up process tree: each entry is an ancestor and the
/// path the kernel reports for it, nearest first.
func hostLocator(
    _ applications: FakeHostApplications,
    above tree: [(pid: pid_t, path: String)] = [],
    of processID: pid_t = 42,
    bundleIdentifiers: [String: String] = [:]
) -> HostLocator {
    HostLocator(
        applications: applications,
        ancestors: { $0 == processID ? tree.map(\.pid) : [] },
        executablePath: { pid in tree.first { $0.pid == pid }?.path },
        bundleIdentifier: { bundleIdentifiers[$0.path] }
    )
}

func hostedSession(_ terminal: TerminalContext = TerminalContext(), pid: Int32 = 42) -> AgentSession {
    AgentSession(
        tool: .claude,
        sessionID: "hosted",
        pid: pid,
        status: .working,
        cwd: "/tmp/hosted-project",
        startedAt: Date(timeIntervalSince1970: 1_000),
        updatedAt: Date(timeIntervalSince1970: 1_000),
        terminal: terminal
    )
}

func testAnUnknownAppIsFoundAmongTheAncestors() throws {
    let unknown = hostApp("Never Heard Of It", "test.unknown.host", pid: 900)
    let other = hostApp("Other", "test.other", pid: 901)
    let locator = hostLocator(FakeHostApplications([other, unknown]), above: [
        (43, "/bin/zsh"),
        (44, "/usr/bin/login"),
        (900, "/Applications/Never Heard Of It.app/Contents/MacOS/host"),
    ])

    try expect(locator.host(of: hostedSession()), equals: unknown, "an app no list names is the host")
}

func testAHostIsFoundThroughRealAncestors() throws {
    let agent = try spawnFakeAgent(named: "claude", underFakeTerminalApp: "Unknown.app")
    defer { agent.tearDown() }
    let scanner = SystemProcessScanner(ghosttyTerminalSource: { nil })
    var match: DetectedAgentProcess?
    let deadline = Date().addingTimeInterval(2)
    repeat {
        match = try scanner.basicActiveProcesses().first { $0.cwd == agent.expectedWorkingDirectory }
        if match == nil { usleep(50_000) }
    } while match == nil && Date() < deadline
    let process = try match.unwrap(or: "agent under Unknown.app was not detected")
    defer { kill(process.processID, SIGTERM) }
    let host = hostApp("Unknown", "test.unknown", pid: agent.process.processIdentifier)
    let agentItself = hostApp("claude", "com.anthropic.claude-code", pid: process.processID)

    try expect(
        HostLocator(applications: FakeHostApplications([agentItself, host]))
            .host(of: hostedSession(pid: process.processID)),
        equals: host,
        "the kernel's own process tree leads to the app, starting above the agent"
    )
}

func testANestedHelperResolvesToTheOutermostApp() throws {
    let chat = hostApp("ChatGPT", "com.openai.chat", pid: 900)
    let locator = hostLocator(FakeHostApplications([chat]), above: [
        (43, "/Applications/ChatGPT.app/Contents/Helpers/Codex Helper.app/Contents/MacOS/Codex Helper"),
    ])

    try expect(locator.host(of: hostedSession()), equals: chat, "a helper app belongs to the app around it")
}

func testTheAgentsOwnBundleIsNotItsHost() throws {
    // Claude for Desktop runs Claude Code from a claude.app of its own, which
    // can start a further claude from that same bundle.
    let desktop = hostApp("Claude", "com.anthropic.claudefordesktop", pid: 900)
    let agentBundle = "/Users/tester/Library/Application Support/Claude/claude-code/claude.app"
    let locator = hostLocator(
        FakeHostApplications([desktop]),
        above: [
            (43, agentBundle + "/Contents/MacOS/claude"),
            (44, "/Applications/Claude.app/Contents/Helpers/disclaimer"),
        ],
        bundleIdentifiers: [agentBundle: "com.anthropic.claude-code"]
    )

    try expect(locator.host(of: hostedSession()), equals: desktop, "the agent's bundle is no running app")
}

func testAWindowlessCopyLeadsToTheAppWithItsIdentifier() throws {
    // Orca's daemon runs from a copy of the app that is not a regular one.
    let orca = hostApp("Orca", "com.stablyai.orca", pid: 900)
    let copy = "/Users/tester/Library/Application Support/orca/daemon/Orca.app"
    let locator = hostLocator(
        FakeHostApplications([orca]),
        above: [(43, "/bin/zsh"), (44, copy + "/Contents/MacOS/Orca")],
        bundleIdentifiers: [copy: "com.stablyai.orca"]
    )

    try expect(locator.host(of: hostedSession()), equals: orca, "the copy's identifier names the app with windows")
}

func testABackgroundServerLeadsToTheAppThatOwnsIt() throws {
    // A terminal can keep its panes in a background app of its own, under
    // launchd, so nothing but that app's identifier leads to its windows.
    let server = "/Users/tester/Library/Application Support/app/Pane Server.app"
    func host(ofServer identifier: String, among running: [HostApplication]) -> HostApplication? {
        hostLocator(
            FakeHostApplications(running),
            above: [(43, "/bin/zsh"), (44, server + "/Contents/MacOS/Pane Server")],
            bundleIdentifiers: [server: identifier]
        ).host(of: hostedSession(TerminalContext(hostBundleIdentifier: "test.recorded")))
    }
    let app = hostApp("Panes", "com.example.panes", pid: 900)
    let recorded = hostApp("Recorded", "test.recorded", pid: 901)

    try expect(host(ofServer: "com.example.panes.server", among: [recorded, app]), equals: app, "its owner is the host")
    let vendor = hostApp("Vendor", "com.example", pid: 902)
    try expect(host(ofServer: "com.example.panes.server", among: [vendor]), equals: nil, "a vendor owns nothing")
    try expect(
        host(ofServer: "com.example.panesx", among: [app]), equals: nil,
        "a longer name is another app, not a part of this one"
    )
    let beta = hostApp("Panes Beta", "com.example.panes.beta", pid: 903)
    try expect(host(ofServer: "com.example.panes.beta.server", among: [app, beta]), equals: beta, "the longest owner wins")
    let copy = hostApp("Panes", "com.example.panes", pid: 904)
    try expect(host(ofServer: "com.example.panes.server", among: [app, copy]), equals: nil, "copies stay ambiguous")
    try expect(
        host(ofServer: "com.example.other.server", among: [recorded, app]), equals: recorded,
        "the recorded app answers once the walk found nothing"
    )
}

func testATerminalHiddenFromTheDockIsStillAHost() throws {
    let hidden = hostApp("Ghostty", "com.mitchellh.ghostty", pid: 900, isAccessory: true)
    let applications = FakeHostApplications([hidden])
    let executable = "/Applications/Ghostty.app/Contents/MacOS/ghostty"

    for tree in [[(900, executable)], [(43, executable)]] as [[(pid: pid_t, path: String)]] {
        try expect(
            hostLocator(applications, above: tree).host(of: hostedSession()), equals: hidden,
            "an app without a Dock icon still has windows"
        )
    }
    let recorded = hostedSession(TerminalContext(hostBundleIdentifier: "com.mitchellh.ghostty"))
    try expect(hostLocator(applications).host(of: recorded), equals: hidden, "recorded behind a server")
}

func testAnAppInTheDockOutranksOneHiddenFromIt() throws {
    let copy = "/Users/tester/Library/Application Support/orca/daemon/Orca.app"
    let orca = hostApp("Orca", "com.stablyai.orca", pid: 900)
    let daemon = hostApp("Orca", "com.stablyai.orca", pid: 901, at: copy, isAccessory: true)
    let server = hostApp("Panes Server", "com.stablyai.orca.server", pid: 902, isAccessory: true)
    let menuBar = hostApp("Launcher", "test.launcher", pid: 903, isAccessory: true)
    let applications = FakeHostApplications([daemon, server, menuBar, orca])
    let trees: [(String, [(pid: pid_t, path: String)])] = [
        ("its windowless copy", [(901, copy + "/Contents/MacOS/Orca")]),
        ("its server", [(902, "/Applications/Panes Server.app/Contents/MacOS/Panes Server")]),
        ("a closer ancestor", [
            (903, "/Applications/Launcher.app/Contents/MacOS/Launcher"),
            (900, "/Applications/Orca.app/Contents/MacOS/Orca"),
        ]),
    ]
    for (name, tree) in trees {
        let locator = hostLocator(applications, above: tree, bundleIdentifiers: [
            copy: "com.stablyai.orca", "/Applications/Panes Server.app": "com.stablyai.orca.server",
        ])
        try expect(locator.host(of: hostedSession()), equals: orca, "\(name) never wins while the app runs")
    }
    let recorded = hostedSession(TerminalContext(hostBundleIdentifier: "com.stablyai.orca"))
    try expect(hostLocator(applications).host(of: recorded), equals: orca, "a hidden copy is not a second app")

    let hiddenOwner = hostApp("Panes", "com.example.panes", pid: 904, isAccessory: true)
    let unowned = hostLocator(
        FakeHostApplications([hiddenOwner]),
        above: [(43, "/Applications/Panes Server.app/Contents/MacOS/Panes Server")],
        bundleIdentifiers: ["/Applications/Panes Server.app": "com.example.panes.server"]
    )
    try expect(unowned.host(of: hostedSession()), equals: nil, "a name alone never leads to a hidden app")
}

func testAnAmbiguousAncestorKeepsTheWalkGoing() throws {
    let first = hostApp("Editor", "test.editor", pid: 900)
    let second = hostApp("Editor", "test.editor", pid: 901)
    let helper = "/Applications/Editor.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"
    let applications = FakeHostApplications([first, second])

    try expect(
        hostLocator(applications, above: [(43, helper), (901, "/Applications/Editor.app/Contents/MacOS/Editor")])
            .host(of: hostedSession()),
        equals: second,
        "the copy that is itself an ancestor is the host"
    )
    try expect(
        hostLocator(applications, above: [(43, helper)]).host(of: hostedSession()),
        equals: nil,
        "nothing tells the copies apart, so neither is guessed"
    )
}

func testTheRecordedHostAnswersOnlyWhenNoAncestorDoes() throws {
    let goatty = hostApp("Goatty", "xyz.goatty.mac", pid: 900)
    let ghostty = hostApp("Ghostty", "com.mitchellh.ghostty", pid: 901)
    let applications = FakeHostApplications([goatty, ghostty])
    let recorded = hostedSession(TerminalContext(hostBundleIdentifier: "xyz.goatty.mac"))

    try expect(
        hostLocator(applications, above: [(43, "/bin/zsh"), (44, "/opt/homebrew/bin/herdr-core")]).host(of: recorded),
        equals: goatty,
        "a session behind a server is found by the identifier its integration recorded"
    )
    try expect(
        hostLocator(applications, above: [(901, "/Applications/Ghostty.app/Contents/MacOS/ghostty")]).host(of: recorded),
        equals: ghostty,
        "an inherited identifier never outranks a real ancestor"
    )
    try expect(
        hostLocator(FakeHostApplications([ghostty])).host(of: recorded), equals: nil,
        "an app that is not running is not a host"
    )
    let copies = FakeHostApplications([goatty, hostApp("Goatty", "xyz.goatty.mac", pid: 902)])
    try expect(hostLocator(copies).host(of: recorded), equals: nil, "an identifier cannot choose between copies")
}

func testAMalformedRecordedHostIsNeverUsed() throws {
    let malformed = [
        "", "com.example app", "com.example\n", "com.example/../x", "com.exämple", "com.example\"",
        String(repeating: "a", count: 256),
    ]
    for identifier in malformed {
        let locator = hostLocator(FakeHostApplications([hostApp("Impostor", identifier, pid: 900)]))
        try expect(
            locator.host(of: hostedSession(TerminalContext(hostBundleIdentifier: identifier))), equals: nil,
            "not a bundle identifier: \(identifier.debugDescription)"
        )
    }
}

// MARK: - Raising

func testTheOnlyCopyIsReopenedSoMinimizedWindowsComeBack() throws {
    let host = hostApp("Editor", "test.editor", pid: 900)
    let applications = FakeHostApplications([host, hostApp("Other", "test.other", pid: 901)])

    try applications.raise(host, patience: 0.05)

    try expect(applications.calls, equals: [.reopen(900)], "one reopen, as a click in the Dock")
}

func testASecondCopyIsActivatedByItsProcess() throws {
    let first = hostApp("Editor", "test.editor", pid: 900)
    let second = hostApp("Editor", "test.editor", pid: 901)
    let applications = FakeHostApplications([first, second])

    try applications.raise(second, patience: 0.05)

    try expect(applications.calls, equals: [.activate(901)], "only activation addresses one exact process")
}

func testAnAppHiddenFromTheDockIsRaised() throws {
    let hidden = hostApp("Editor", "test.editor", pid: 900, isAccessory: true)
    let applications = FakeHostApplications([hidden])
    try applications.raise(hidden, patience: 0.05)
    try expect(applications.calls, equals: [.reopen(900)], "reopened like any other")

    let shown = hostApp("Editor", "test.editor", pid: 900)
    let joining = FakeHostApplications([shown])
    try joining.raise(hidden, patience: 0.05)
    try expect(joining.calls, equals: [.reopen(900)], "one that enters the Dock meanwhile has not quit")
}

func testAHiddenCopyIsNotASecondCopy() throws {
    let host = hostApp("Orca", "com.stablyai.orca", pid: 900)
    let daemon = hostApp("Orca", "com.stablyai.orca", pid: 901, at: "/tmp/daemon/Orca.app", isAccessory: true)

    let applications = FakeHostApplications([daemon, host])
    try applications.raise(host, patience: 0.05)
    try expect(applications.calls, equals: [.reopen(900)], "its minimized windows still come back")

    let ambiguous = FakeHostApplications([daemon, host])
    try ambiguous.raise(daemon, patience: 0.05)
    try expect(ambiguous.calls, equals: [.activate(901)], "reopening the hidden one could open the other")
}

func testRaisingTriesTheOtherCallOnceAndThenFailsHonestly() throws {
    let host = hostApp("Editor", "test.editor", pid: 900)
    let stubborn = FakeHostApplications([host]) { $0 == .activate(900) }
    try stubborn.raise(host, patience: 0.05)
    try expect(stubborn.calls, equals: [.reopen(900), .activate(900)], "the other call gets one try")

    let refusing = FakeHostApplications([host]) { _ in false }
    do {
        try refusing.raise(host, patience: 0.05)
        throw TestFailure.expectation("an app that never came forward was reported as raised")
    } catch let error as FocusError {
        try expect(error, equals: .hostNotRaised("Editor"), "the frontmost app decides, not the calls")
    }
    try expect(refusing.calls.count, equals: 2, "no endless retries")
}

func testAnAppThatQuitIsNeverLaunched() throws {
    let host = hostApp("Editor", "test.editor", pid: 900)
    let applications = FakeHostApplications([host])
    applications.quit(host)

    do {
        try applications.raise(host, patience: 0.05)
        throw TestFailure.expectation("an app that quit was reported as raised")
    } catch let error as FocusError {
        try expect(error, equals: .hostNotRaised("Editor"), "an app that quit cannot be raised")
    }
    try expect(applications.calls, equals: [], "reopening it would have launched it")
}

// MARK: - Focusing

/// What one click did: how it ended, the commands it ran and the apps it asked
/// to come forward. Nothing here reaches a shell, AppleScript or a real app.
private struct Click {
    let ending: String
    let actions: [FocusAction]
    let calls: [FakeHostApplications.Call]
    /// What tmux was asked before anything was selected.
    let queries: [[String]]

    var script: String? {
        guard case let .appleScript(script)? = actions.last else { return nil }
        return script
    }
}

/// `ancestors` maps a process to the app it runs in; tmux's clients are lines
/// of `activity pid tty` and its panes of `pid tty id`. It answers neither
/// when `clients` is nil.
private func click(
    _ terminal: TerminalContext,
    ancestors: [pid_t: HostApplication] = [:],
    running: [HostApplication] = [],
    clients: String? = nil,
    panes: String = "42 /dev/ttys007 %7",
    failing failure: FocusError? = nil,
    onSharedService: Bool = false,
    comesForward: Bool = true
) -> Click {
    let applications = FakeHostApplications(Array(ancestors.values) + running) { _ in comesForward }
    let locator = HostLocator(
        applications: applications,
        ancestors: { ancestors[$0].map { [$0.processID] } ?? [] },
        executablePath: { _ in nil },
        bundleIdentifier: { _ in nil }
    )
    var actions: [FocusAction] = []
    var queries: [[String]] = []
    let ending: String
    do {
        let outcome = try FocusService.focus(
            hostedSession(terminal),
            locator: locator,
            patience: 0.01,
            isSharedService: { _ in onSharedService },
            run: { planned in
                actions += planned
                if let failure, !planned.isEmpty { throw failure }
            },
            tmux: { query in
                queries.append(query)
                let answer = query.contains("list-panes") ? panes : clients ?? ""
                return BoundedProcessResult(status: clients == nil ? 1 : 0, output: Data(answer.utf8))
            }
        )
        switch outcome {
        case .selected: ending = "selected"
        case let .raised(host, nil): ending = "raised \(host.name)"
        case let .raised(host, failure?): ending = "raised \(host.name) after \(failure)"
        }
    } catch {
        ending = "failed: \(error)"
    }
    return Click(ending: ending, actions: actions, calls: applications.calls, queries: queries)
}

private let tmuxTerminal = TerminalContext(
    termProgram: "tmux", tmuxPane: "%7", tmuxSocketPath: "/tmp/tmux-work/default", tty: "/dev/ttys007"
)
private let tmuxSelection: [FocusAction] = [
    .run(executable: "tmux", arguments: ["-S", "/tmp/tmux-work/default", "select-window", "-t", "%7"]),
    .run(executable: "tmux", arguments: ["-S", "/tmp/tmux-work/default", "select-pane", "-t", "%7"]),
]
private let herdrSelection = FocusAction.run(
    executable: "herdr", arguments: ["agent", "focus", "pane-17"], environment: ["HERDR_SOCKET_PATH": "/tmp/herdr.sock"]
)
private let orcaSwitch = FocusAction.run(
    executable: "orca", arguments: ["terminal", "switch", "--terminal", "orca-1", "--json"]
)

func testAnUnknownAppIsRaisedAndTheMenuCloses() throws {
    for host in [editorHost, goattyHost] {
        let result = click(TerminalContext(termProgram: "ghostty", tty: "/dev/ttys004"), ancestors: [42: host])
        try expect(result.ending, equals: "raised \(host.name)", "any app can be a host")
        try expect(result.actions, equals: [], "it is asked nothing it does not offer")
        try expect(result.calls, equals: [.reopen(host.processID)], "it is brought forward once")
    }
}

func testAppsWithAnExactAdapterSelectTheSession() throws {
    let cases: [(HostApplication, TerminalContext, String)] = [
        (ghosttyHost, TerminalContext(ghosttyTerminalID: "surface-1"), #"whose id is "surface-1""#),
        (ghosttyHost, TerminalContext(), #"whose working directory is "/tmp/hosted-project""#),
        (cmuxHost, TerminalContext(cmuxSurfaceID: "surface-2"), #"whose id is "surface-2""#),
        (iTermHost, TerminalContext(itermSessionID: "w0t0p0:GUID"), #"unique ID of aSession is "GUID""#),
        (iTermHost, TerminalContext(tty: "/dev/ttys004"), #"tty of aSession is "/dev/ttys004""#),
        (terminalHost, TerminalContext(tty: "ttys004"), #"(tty of aTab) is "/dev/ttys004""#),
    ]
    for (host, terminal, target) in cases {
        let result = click(terminal, ancestors: [42: host])
        try expect(result.ending, equals: "selected", "\(host.name) selects \(target)")
        try expect(result.actions.count, equals: 1, "\(host.name) needs one script")
        try expect(result.script.map { asksOnly(host, in: $0) }, equals: true, "\(host.name) is asked, never launched")
        try expect(result.script?.contains(target), equals: true, "\(host.name) is asked for \(target)")
        try expect(result.calls, equals: [], "\(host.name)'s script already brings it forward")
    }
}

/// `tell` launches an app that has quit, and a name can be another app's.
private func asksOnly(_ host: HostApplication, in script: String) -> Bool {
    let app = "application id \"\(host.bundleIdentifier ?? "")\""
    return script.hasPrefix("if \(app) is not running then error ")
        && script.contains("\ntell \(app)\n")
        && !script.contains("application \"")
}

func testTheRunningAppOutranksTermProgram() throws {
    let result = click(
        TerminalContext(termProgram: "ghostty", cmuxSurfaceID: "inherited", tty: "/dev/ttys004"),
        ancestors: [42: terminalHost]
    )
    try expect(result.ending, equals: "selected", "the app the session runs in decides")
    try expect(result.script.map { asksOnly(terminalHost, in: $0) }, equals: true, "not what it inherited")
}

func testAnExactFailureStillRaisesTheAppAndSaysSo() throws {
    let failed = FocusError.commandFailed("/usr/bin/osascript", 1)
    let script = click(TerminalContext(ghosttyTerminalID: "gone"), ancestors: [42: ghosttyHost], failing: failed)
    try expect(script.ending, equals: "raised Ghostty after \(failed)", "a stale surface")
    try expect(script.calls, equals: [.reopen(ghosttyHost.processID)], "the app still comes forward")

    for (host, terminal) in [
        (cmuxHost, TerminalContext()), (iTermHost, TerminalContext(itermSessionID: "w0t0p0:")),
        (terminalHost, TerminalContext()),
    ] {
        let result = click(terminal, ancestors: [42: host])
        try expect(
            result.ending, equals: "raised \(host.name) after \(FocusError.missingSelectionTarget)",
            "\(host.name) could have selected it"
        )
        try expect(result.actions, equals: [], "\(host.name) is never asked for a guess")
    }
}

func testASessionWithNoAppIsAnError() throws {
    for terminal in [TerminalContext(), TerminalContext(termProgram: "ghostty", ghosttyTerminalID: "surface-1")] {
        let result = click(terminal, running: [ghosttyHost])
        try expect(result.ending, equals: "failed: \(FocusError.missingHost)", "TERM_PROGRAM names no running app")
        try expect(result.actions, equals: [], "nothing is guessed")
        try expect(result.calls, equals: [], "nothing is raised")
    }
}

func testAnAppThatStaysBehindIsAnError() throws {
    let result = click(TerminalContext(), ancestors: [42: editorHost], comesForward: false)
    try expect(result.ending, equals: "failed: \(FocusError.hostNotRaised(editorHost.name))", "never a silent success")
}

func testTmuxSelectsTheTabOfItsMostRecentClient() throws {
    let clients = "100 501 /dev/ttys001\n300 502 /dev/ttys002\n200 503 /dev/ttys003\n"
    for (host, target) in [
        (terminalHost, #"(tty of aTab) is "/dev/ttys002""#), (iTermHost, #"tty of aSession is "/dev/ttys002""#),
        (ghosttyHost, #"terminal whose tty is "/dev/ttys002""#),
    ] {
        let result = click(tmuxTerminal, ancestors: [501: goattyHost, 502: host, 503: editorHost], clients: clients)
        try expect(result.ending, equals: "selected", "\(host.name) shows the client")
        try expect(Array(result.actions.dropLast()), equals: tmuxSelection, "the pane is selected on its own server")
        try expect(result.script?.contains(target), equals: true, "the client's TTY is the one \(host.name) knows")
        try expect(result.script.map { asksOnly(host, in: $0) }, equals: true, "\(host.name) is asked, never launched")
    }
}

func testTmuxCountsOnlyTheClientsOfThePanesSession() throws {
    let result = click(tmuxTerminal, ancestors: [502: terminalHost], clients: "300 502 /dev/ttys002")
    try expect(
        result.queries.last.map { Array($0.prefix(5)) },
        equals: ["-S", "/tmp/tmux-work/default", "list-clients", "-t", "%7"],
        "a server can hold several sessions, each in a tab of its own"
    )
}

func testTmuxSelectsThePaneTheAgentIsInNotTheOneItInherited() throws {
    // A daemon every window shares reports the pane of the one that started
    // it, here %7.
    let clients = "300 502 /dev/ttys002"
    let starter = "300 /dev/ttys007 %7\n"
    for (tty, own) in [
        ("/dev/ttys012", "301 /dev/ttys012 %9"), ("ttys012", "301 /dev/ttys012 %9"),
        (nil, "42 /dev/ttys012 %9"), ("/dev/ttys020", "42 /dev/ttys012 %9"),
    ] as [(String?, String)] {
        let session = TerminalContext(
            termProgram: "tmux", tmuxPane: "%7", tmuxSocketPath: "/tmp/tmux-work/default", tty: tty
        )
        let result = click(session, ancestors: [502: terminalHost], clients: clients, panes: starter + own)
        try expect(result.ending, equals: "selected", "found by its TTY or by the process above it")
        try expect(
            Array(result.actions.dropLast()),
            equals: ["select-window", "select-pane"].map {
                .run(executable: "tmux", arguments: ["-S", "/tmp/tmux-work/default", $0, "-t", "%9"])
            },
            "the agent's own pane"
        )
        try expect(result.queries.last?.contains("%9"), equals: true, "and the clients of that pane's session")
    }

    let elsewhere = click(
        TerminalContext(
            termProgram: "tmux", tmuxPane: "%7", tmuxSocketPath: "/tmp/tmux-work/default", tty: "/dev/ttys012"
        ),
        ancestors: [502: terminalHost], clients: clients, panes: starter
    )
    try expect(
        elsewhere.ending, equals: "raised Terminal after \(FocusError.missingSelectionTarget)", "it is in none of the panes"
    )
    try expect(elsewhere.actions, equals: [], "so another session's is left alone")
}

func testASessionStillOnASharedServiceNeverSelectsTheTabThatStartedIt() throws {
    // Until the reaper binds it to its window, the process on record is the
    // service, which runs below the window that started it.
    let failure = FocusError.missingSelectionTarget
    let inTmux = click(
        tmuxTerminal, ancestors: [502: terminalHost], clients: "300 502 /dev/ttys002", onSharedService: true
    )
    try expect(inTmux.ending, equals: "raised Terminal after \(failure)", "the service's pane is not the session's")
    try expect(inTmux.actions, equals: [], "and is left alone")

    for (host, terminal) in [
        (iTermHost, TerminalContext(itermSessionID: "w0t0p0:STARTER")), (cmuxHost, TerminalContext(cmuxSurfaceID: "starter")),
    ] {
        let result = click(terminal, ancestors: [42: host], onSharedService: true)
        try expect(result.ending, equals: "raised \(host.name) after \(failure)", "nor is its tab in \(host.name)")
        try expect(result.actions, equals: [], "\(host.name) is not asked for it")
    }
    let inOrca = click(
        TerminalContext(termProgram: "Orca", orcaTerminalHandle: "orca-1"), ancestors: [42: orcaHost], onSharedService: true
    )
    try expect(inOrca.actions, equals: [orcaSwitch], "Orca has nothing better, and one window is the usual case")
    try expect(inOrca.ending, equals: "raised Orca", "but an inherited handle does not prove which terminal")

    let titled = click(TerminalContext(), ancestors: [42: ghosttyHost], onSharedService: true)
    try expect(titled.ending, equals: "selected", "Ghostty finds the session by its own title and directory")
}

func testTmuxFindsITermBehindItsOwnServer() throws {
    // iTerm2 restores its sessions after a restart, and their processes then
    // belong to iTermServer, which is in no app.
    let clients = "300 502 /dev/ttys002"
    let restored = TerminalContext(
        termProgram: "tmux", itermSessionID: "w0t0p0:GUID", tmuxPane: "%7", tmuxSocketPath: "/tmp/tmux-work/default"
    )
    let result = click(restored, running: [iTermHost], clients: clients)
    try expect(result.ending, equals: "selected", "iTerm2 is asked for the client's TTY")
    try expect(result.script?.contains(#"tty of aSession is "/dev/ttys002""#), equals: true, "not for an inherited ID")
    try expect(click(restored, clients: clients).ending, equals: "failed: \(FocusError.paneWithoutHost)", "iTerm2 is closed")
    try expect(
        click(tmuxTerminal, running: [iTermHost], clients: clients).ending,
        equals: "failed: \(FocusError.paneWithoutHost)", "nothing says that this client is in iTerm2"
    )
}

func testTmuxRaisesAClientsAppThatHasNoTabsToSelect() throws {
    for host in [cmuxHost, goattyHost, editorHost] {
        let result = click(tmuxTerminal, ancestors: [502: host], clients: "300 502 /dev/ttys002")
        try expect(result.ending, equals: "raised \(host.name)", "\(host.name) cannot be asked for a TTY")
        try expect(result.actions, equals: tmuxSelection, "\(host.name) is not searched for a guess")
    }
    let recorded = TerminalContext(
        hostBundleIdentifier: "xyz.goatty.mac", tmuxPane: "%7", tmuxSocketPath: "/tmp/tmux-work/default"
    )
    try expect(
        click(recorded, running: [goattyHost], clients: "300 502 /dev/ttys002").ending, equals: "raised Goatty",
        "the recorded app answers for a client behind a server of its own"
    )
}

func testTmuxInCmuxAsksForTheTabItsServerCameFrom() throws {
    let terminal = TerminalContext(
        termProgram: "tmux", cmuxSurfaceID: "surface-2", tmuxPane: "%7", tmuxSocketPath: "/tmp/tmux-work/default"
    )
    let clients = "300 502 /dev/ttys002"
    let result = click(terminal, ancestors: [502: cmuxHost], clients: clients)
    try expect(result.ending, equals: "raised cmux", "an inherited surface does not prove which tab is attached")
    try expect(Array(result.actions.dropLast()), equals: tmuxSelection, "the pane is selected first")
    try expect(result.script?.contains(#"whose id is "surface-2""#), equals: true, "then the only tab anything names")
    try expect(result.calls, equals: [.reopen(cmuxHost.processID)], "the app in front is checked")

    let failed = FocusError.commandFailed("/usr/bin/osascript", 1)
    let stale = click(terminal, ancestors: [502: cmuxHost], clients: clients, failing: failed)
    try expect(stale.ending, equals: "raised cmux after \(failed)", "a surface that is gone is reported")

    for (host, attached) in [(goattyHost, clients), (cmuxHost, "")] {
        let elsewhere = click(terminal, ancestors: [502: host], clients: attached)
        try expect(elsewhere.actions, equals: tmuxSelection, "cmux is asked only while it shows a client")
    }
}

func testTmuxWithNobodyAttachedNeverPassesForSuccess() throws {
    for clients in [nil, ""] {
        let alone = click(tmuxTerminal, clients: clients)
        try expect(alone.ending, equals: "failed: \(FocusError.tmuxHasNoClient)", "no window shows the session")
        try expect(alone.actions, equals: tmuxSelection, "its pane is still selected for the next client")
    }
    let recorded = TerminalContext(
        hostBundleIdentifier: "xyz.goatty.mac", tmuxPane: "%7", tmuxSocketPath: "/tmp/tmux-work/default"
    )
    try expect(
        click(recorded, running: [goattyHost], clients: "").ending,
        equals: "raised Goatty after \(FocusError.tmuxHasNoClient)",
        "the app comes forward without claiming to show the session"
    )
    let unseen = click(tmuxTerminal, clients: "300 502 /dev/ttys002")
    try expect(unseen.ending, equals: "failed: \(FocusError.paneWithoutHost)", "a client in no known app")
}

func testTmuxIgnoresMalformedClients() throws {
    for clients in [
        "x 502 /dev/ttys002", "300 1 /dev/ttys002", "300 502 /dev/ttys002\" activate", "300 502 ttys002",
    ] {
        let result = click(tmuxTerminal, ancestors: [502: terminalHost, 1: terminalHost], clients: clients)
        try expect(result.ending, equals: "failed: \(FocusError.tmuxHasNoClient)", "not a client: \(clients)")
    }
}

func testAnInheritedTmuxPaneNeverMovesTmux() throws {
    let result = click(tmuxTerminal, ancestors: [42: editorHost, 502: terminalHost], clients: "300 502 /dev/ttys002")
    try expect(result.ending, equals: "raised \(editorHost.name)", "the agent runs in the editor, not in tmux")
    try expect(result.actions, equals: [], "the pane the editor was opened from is left alone")
}

func testHerdrSelectsItsPaneAndRaisesWhateverShowsIt() throws {
    let terminal = TerminalContext(
        herdrPaneID: "pane-17", herdrSocketPath: "/tmp/herdr.sock", itermSessionID: "w0t0p0:GUID", tty: "/dev/ttys-inner"
    )
    for host in [ghosttyHost, cmuxHost, iTermHost, terminalHost, goattyHost, editorHost] {
        let result = click(terminal, ancestors: [42: host])
        try expect(result.ending, equals: "raised \(host.name)", "Herdr over \(host.name)")
        try expect(result.actions, equals: [herdrSelection], "\(host.name) is not searched for Herdr's inner PTY")
    }
    let alone = click(terminal)
    try expect(alone.ending, equals: "failed: \(FocusError.paneWithoutHost)", "Herdr with no app found")
    try expect(alone.actions, equals: [herdrSelection], "its pane is still selected")

    let failed = FocusError.commandFailed("/opt/homebrew/bin/herdr", 1)
    try expect(
        click(terminal, ancestors: [42: ghosttyHost], failing: failed).ending, equals: "raised Ghostty after \(failed)",
        "a pane Herdr lost is reported"
    )
}

func testOrcaSwitchesItsTerminalAndComesForward() throws {
    let terminal = TerminalContext(termProgram: "Orca", orcaTerminalHandle: "orca-1", tmuxPane: "%7")
    let result = click(terminal, ancestors: [42: orcaHost])
    try expect(result.ending, equals: "selected", "the handle is exact")
    try expect(result.actions, equals: [orcaSwitch], "tmux never stands in for it")
    try expect(result.calls, equals: [.reopen(orcaHost.processID)], "its CLI switches without coming forward")

    let herdr = TerminalContext(
        termProgram: "Orca", orcaTerminalHandle: "orca-1", herdrPaneID: "pane-17", herdrSocketPath: "/tmp/herdr.sock"
    )
    let nested = click(herdr, ancestors: [42: orcaHost])
    try expect(nested.ending, equals: "selected", "Herdr inside Orca")
    try expect(nested.actions, equals: [herdrSelection, orcaSwitch], "the pane first, then what contains it")

    let hidden = click(terminal)
    try expect(hidden.ending, equals: "failed: \(FocusError.paneWithoutHost)", "Orca itself was not found")
    try expect(hidden.actions, equals: [orcaSwitch], "the handle still addresses it")

    let missing = click(TerminalContext(termProgram: "Orca", tmuxPane: "%7"), ancestors: [42: orcaHost])
    try expect(missing.ending, equals: "raised Orca after \(FocusError.missingSelectionTarget)", "no handle")
    try expect(missing.actions, equals: [], "a missing handle selects no other terminal")

    let failed = FocusError.commandFailed("/usr/local/bin/orca", 1)
    let stale = click(terminal, ancestors: [42: orcaHost], failing: failed)
    try expect(stale.ending, equals: "raised Orca after \(failed)", "a stale handle is reported")
    try expect(stale.actions, equals: [orcaSwitch], "a stale handle selects no other terminal")
}

func testAMalformedIdentifierRunsNothing() throws {
    let malformed = [
        TerminalContext(tmuxPane: "%7; kill-server", tmuxSocketPath: "/tmp/tmux-work/default"),
        TerminalContext(tmuxPane: "%7", tmuxSocketPath: "relative"),
        TerminalContext(herdrPaneID: "-pane", herdrSocketPath: "/tmp/herdr.sock"),
        TerminalContext(
            termProgram: "Orca", orcaTerminalHandle: "-orca", herdrPaneID: "pane-17", herdrSocketPath: "/tmp/herdr.sock"
        ),
    ]
    for terminal in malformed {
        let result = click(terminal, clients: "300 502 /dev/ttys002")
        try expect(result.actions, equals: [], "nothing runs for \(terminal)")
        try expect(result.ending.hasPrefix("failed: invalid"), equals: true, "it is reported: \(result.ending)")
    }
}

func testACommandThatHangsIsNamed() throws {
    do {
        try FocusActionRunner.run([.run(executable: "/bin/sleep", arguments: ["5"])], timeout: 0.2)
        throw TestFailure.expectation("a hung command passed for a finished one")
    } catch let error as FocusError {
        try expect(error, equals: .commandTimedOut("/bin/sleep"), "the message depends on which step stalled")
    }
}
