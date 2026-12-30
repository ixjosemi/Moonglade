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

    func regularApplications() -> [HostApplication] { lock.withLock { running } }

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

func hostApp(_ name: String, _ bundleIdentifier: String?, pid: pid_t, at path: String? = nil) -> HostApplication {
    HostApplication(
        processID: pid,
        bundleIdentifier: bundleIdentifier,
        bundleURL: URL(fileURLWithPath: path ?? "/Applications/\(name).app", isDirectory: true),
        name: name
    )
}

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
