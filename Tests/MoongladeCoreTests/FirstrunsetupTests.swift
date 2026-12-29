import CoreServices
import Foundation

import MoongladeCore

// The setup window: when it opens by itself, what it says about the agents
// and the terminals on this Mac, and that nothing it checks asks the user
// for anything until they press a button.

private func makeSetupTestDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("moonglade-setup-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func createFile(_ relativePath: String, in directory: URL, contents: String = "") throws {
    let url = directory.appendingPathComponent(relativePath)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(contents.utf8).write(to: url)
}

private func setPermissions(_ permissions: Int, of url: URL) throws {
    try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
}

// MARK: - First launch

func testOnlyANewInstallIsAFirstLaunch() throws {
    // What the directory holds when the app starts, by how it got there.
    let cases: [(name: String, files: [String], isFirst: Bool)] = [
        ("nothing yet", [], true),
        ("the installer wired the hooks before the app looked", ["bin/moonglade", "bin/claude-hook.sh"], true),
        ("a hook fired before the app looked", ["state/claude-abc.json", ".moonglade-state-write.lock"], true),
        ("an update from 0.6.0 or later", [".app.lock", "bin/moonglade", "state/claude-abc.json"], false),
        ("an update from 0.5.0 or earlier", ["state/.app.lock", "bin/moonglade"], false),
    ]
    for (name, files, isFirst) in cases {
        let directory = try makeSetupTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for file in files { try createFile(file, in: directory) }

        try expect(FirstLaunch.isFirst(moongladeDirectory: directory), equals: isFirst, name)
    }
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try expect(FirstLaunch.isFirst(moongladeDirectory: missing), equals: true, "no ~/.moonglade at all")
}

func testTheFirstLaunchIsOverOnceTheAppHoldsItsLock() throws {
    let directory = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try expect(FirstLaunch.isFirst(moongladeDirectory: directory), equals: true, "before the first launch")

    // Acquired and released, as by an app that ran and quit.
    _ = try SingleInstanceLock.acquire(at: SingleInstanceLock.applicationLockURL(inMoongladeDirectory: directory))
        .unwrap(or: "the lock is free")

    try expect(FirstLaunch.isFirst(moongladeDirectory: directory), equals: false, "every launch after it")
}

func testALinkInPlaceOfTheLockIsNotAFirstLaunch() throws {
    let directory = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createSymbolicLink(
        at: SingleInstanceLock.applicationLockURL(inMoongladeDirectory: directory),
        withDestinationURL: directory.appendingPathComponent("missing")
    )

    try expect(FirstLaunch.isFirst(moongladeDirectory: directory), equals: false, "the link itself is what counts")
}

func testALockThatCannotBeCheckedIsNotAFirstLaunch() throws {
    let directory = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try setPermissions(0o000, of: directory)
    defer { try? setPermissions(0o700, of: directory) }

    try expect(FirstLaunch.isFirst(moongladeDirectory: directory), equals: false, "only a clear absence counts")
}

// MARK: - Terminals

/// What a session in each terminal reports, which is all `FocusPlanner` has
/// to go by. kitty and Alacritty export no TERM_PROGRAM.
private func reportedContext(in app: TerminalApp) -> TerminalContext {
    let environment: [String: String] = switch app {
    case .ghostty: ["TERM_PROGRAM": "ghostty"]
    case .iTerm: ["TERM_PROGRAM": "iTerm.app", "ITERM_SESSION_ID": "w0t0p0:1B2C"]
    case .terminal: ["TERM_PROGRAM": "Apple_Terminal"]
    case .cmux: ["TERM_PROGRAM": "ghostty", "CMUX_SURFACE_ID": "surface-1"]
    case .goatty: ["TERM_PROGRAM": "ghostty", "__CFBundleIdentifier": app.bundleIdentifier]
    case .wezTerm: ["TERM_PROGRAM": "WezTerm"]
    case .warp: ["TERM_PROGRAM": "WarpTerminal"]
    case .alacritty, .kitty: [:]
    case .hyper: ["TERM_PROGRAM": "Hyper"]
    }
    return TerminalContext(tty: "/dev/ttys004").mergingEnvironment(environment)
}

private func session(in terminal: TerminalContext) -> AgentSession {
    AgentSession(
        tool: .claude, sessionID: "setup", pid: 1, status: .idle, cwd: "/tmp/project",
        startedAt: Date(timeIntervalSince1970: 1_000), updatedAt: Date(timeIntervalSince1970: 1_000),
        terminal: terminal
    )
}

private func plannedScript(for session: AgentSession) throws -> String {
    let actions = try FocusPlanner.actions(for: session)
    guard actions.count == 1, case let .appleScript(script) = actions[0] else {
        throw TestFailure.expectation("expected one script, planned \(actions)")
    }
    return script
}

func testEveryTerminalClaimsTheJumpFocusPlannerPlans() throws {
    for app in TerminalApp.allCases {
        let session = session(in: reportedContext(in: app))
        switch app.support {
        case .detectionOnly:
            do {
                let actions = try FocusPlanner.actions(for: session)
                throw TestFailure.expectation("\(app.name) can be jumped to: \(actions)")
            } catch let error as FocusError {
                try expect(error, equals: .missingTerminalTarget, "\(app.name) has nothing to jump with")
            }
        case .exactTab:
            let script = try plannedScript(for: session)
            try expect(script.contains("tell application \"\(app.name)\""), equals: true, "\(app.name) is the app controlled")
            try expect(script.contains("is not 1 then error"), equals: true, "\(app.name) selects one exact tab")
        case .appOnly:
            let script = try plannedScript(for: session)
            try expect(
                script,
                equals: "tell application id \"\(app.bundleIdentifier)\"\n  activate\nend tell",
                "\(app.name) is only raised"
            )
        }
    }
    try expect(
        TerminalApp.allCases.filter { $0.support == .detectionOnly },
        equals: [.wezTerm, .warp, .alacritty, .kitty, .hyper],
        "the terminals a jump cannot reach"
    )
    try expect(
        Set(TerminalApp.allCases.map(\.bundleIdentifier)).count,
        equals: TerminalApp.allCases.count,
        "each terminal is looked up by its own identifier"
    )
}

func testAutomationAccessReadsTheResultsAppleDocuments() throws {
    let cases: [(OSStatus, AutomationAccess)] = [
        (0, .granted),
        (-1744, .notRequested),
        (-1743, .denied),
        (-600, .notRunning),
        (-1712, .unknown(-1712)),
    ]
    for (status, access) in cases {
        try expect(AutomationAccess(status: status), equals: access, "status \(status)")
    }
}

// MARK: - Jump test

private func answer(_ output: String, status: Int32 = 0) -> BoundedProcessResult {
    BoundedProcessResult(status: status, output: Data(output.utf8))
}

func testTheJumpTestSendsTheFrontTabThroughFocusPlanner() throws {
    let cases: [(app: TerminalApp, identifier: String, target: String)] = [
        (.ghostty, "7A-11", "every terminal whose id is \"7A-11\""),
        (.cmux, "surface-9", "every terminal whose id is \"surface-9\""),
        (.iTerm, "1B2C-3D", "unique ID of aSession is \"1B2C-3D\""),
        (.terminal, "/dev/ttys012", "(tty of aTab) is \"/dev/ttys012\""),
    ]
    for (app, identifier, target) in cases {
        var asked: [String] = []
        var focused: [AgentSession] = []

        let outcome = JumpTest.run(
            in: app,
            query: { asked.append($0); return answer("id \(identifier)\n") },
            focus: { focused.append($0) }
        )

        try expect(outcome, equals: .reached, "\(app.name) outcome")
        try expect(asked.count, equals: 1, "\(app.name) is asked once")
        try expect(asked[0].hasPrefix("tell application \"\(app.name)\""), equals: true, "\(app.name) is the app asked")
        try expect(focused.count, equals: 1, "\(app.name) is focused once")
        let script = try plannedScript(for: focused[0])
        try expect(script.contains("tell application \"\(app.name)\""), equals: true, "\(app.name) is the app focused")
        try expect(script.contains(target), equals: true, "\(app.name) looks for that very tab: \(script)")
    }
}

func testTheJumpTestOnlyRaisesAnAppWithoutTabsToName() throws {
    var focused: [AgentSession] = []
    let outcome = JumpTest.run(
        in: .goatty,
        query: { _ in throw TestFailure.expectation("Goatty has no scripting dictionary to ask") },
        focus: { focused.append($0) }
    )
    try expect(outcome, equals: .reached, "outcome")
    try expect(try plannedScript(for: focused[0]).contains("xyz.goatty.mac"), equals: true, "Goatty is raised")
}

func testTheJumpTestTellsAMissingWindowFromAFailure() throws {
    let answers: [(BoundedProcessResult, JumpTest.Outcome, String)] = [
        (answer("no window\n"), .noWindow, "no window is open"),
        (answer("id \n"), .failed, "cmux with AppleScript off returns an empty id"),
        (answer(""), .failed, "nothing at all"),
        (answer("no window\n", status: 1), .failed, "a script that failed"),
    ]
    for (result, outcome, name) in answers {
        let actual = JumpTest.run(in: .cmux, query: { _ in result }, focus: { _ in
            throw TestFailure.expectation("\(name): there is nothing to focus")
        })
        try expect(actual, equals: outcome, name)
    }
    let refused = JumpTest.run(in: .ghostty, query: { _ in throw POSIXError(.ETIMEDOUT) }, focus: { _ in })
    try expect(refused, equals: .failed, "a terminal that never answers")
    let lost = JumpTest.run(in: .ghostty, query: { _ in answer("id 1\n") }, focus: { _ in
        throw FocusError.commandFailed("/usr/bin/osascript", 1)
    })
    try expect(lost, equals: .failed, "a jump that fails")
    let unsupported = JumpTest.run(in: .warp, query: { _ in answer("id 1\n") }, focus: { _ in })
    try expect(unsupported, equals: .failed, "a terminal a jump cannot reach never passes")
}

// MARK: - What installing can fix

private func makeSetupInstaller(home: URL) -> Installer {
    Installer(homeDirectoryURL: home, executableURL: Bundle.main.executableURL!)
}

func testTheDoctorKnowsWhatInstallingWouldFix() throws {
    let home = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    let doctor = InstallationDoctor(homeDirectoryURL: home)
    try expect(
        doctor.integrationChecks().filter { !$0.passed && $0.fixedByInstall }.map(\.title),
        equals: ["Claude Code hooks", "OpenCode plugin", "Codex notify", "Pi extension"],
        "on a Mac without any of it, installing fixes every integration"
    )
    try expect(
        doctor.installationChecks().filter { !$0.passed },
        equals: doctor.installationChecks().filter(\.fixedByInstall),
        "and everything of Moonglade's own"
    )
    try expect(
        doctor.installationChecks().filter(\.fixedByInstall).map(\.title),
        equals: ["hook binaries", "resource bundle", "state directory", "state directory write access"],
        "which is this"
    )

    try makeSetupInstaller(home: home).install()

    let installed = doctor.diagnose()
    try expect(installed.filter { !$0.passed }, equals: [], "and it does")
    try expect(installed.filter(\.fixedByInstall), equals: [], "a check that passes has nothing to fix")

    try setPermissions(0o777, of: home.appendingPathComponent(".moonglade/state"))
    try expect(
        doctor.diagnose().filter { !$0.passed }.map { [$0.title, "\($0.fixedByInstall)"] },
        equals: [["state directory write access", "true"]],
        "a state directory open to others"
    )
    try makeSetupInstaller(home: home).install()
    try expect(doctor.diagnose().filter { !$0.passed }, equals: [], "is made private again")

    try createFile(".claude/settings.json", in: home, contents: "{")
    try createFile(".codex/config.toml", in: home, contents: "notify = [\"/opt/othertool/bin/othertool\"]\n")
    try createFile(".pi/agent/extensions/moonglade.ts", in: home, contents: "// Moonglade-managed integration, older\n")
    let broken = doctor.integrationChecks().filter { !$0.passed }
    try expect(
        broken.map(\.title),
        equals: ["Claude Code hooks", "Codex notify", "Pi extension"],
        "broken settings, another tool's notify and an outdated extension fail"
    )
    try expect(broken.filter(\.fixedByInstall).map(\.title), equals: ["Pi extension"], "installing fixes only the last")
}

func testAnIntegrationFileOpenToOthersIsNamedWithItsFix() throws {
    let files = [
        ("OpenCode plugin", ".config/opencode/plugins/moonglade.js"),
        ("Pi extension", ".pi/agent/extensions/moonglade.ts"),
        ("Claude Code hooks", ".claude/settings.json"),
        ("Codex notify", ".codex/config.toml"),
    ]
    for (title, path) in files {
        let home = try makeSetupTestDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        try makeSetupInstaller(home: home).install()
        // What a checkout of someone's dotfiles leaves under umask 002.
        try setPermissions(0o664, of: home.appendingPathComponent(path))

        let failed = InstallationDoctor(homeDirectoryURL: home).diagnose().filter { !$0.passed }
        try expect(failed.map(\.title), equals: [title], "\(title) is what fails")
        try expect(failed[0].fixedByInstall, equals: false, "\(title): installing would be refused")
        try expect(
            failed[0].detail,
            equals: "~/\(path) is not a private regular file owned by you — run: chmod og-w ~/\(path)",
            "\(title) says what to run"
        )
        do {
            try makeSetupInstaller(home: home).preflight()
            throw TestFailure.expectation("\(title): the preflight accepted a file open to others")
        } catch let error as InstallationError {
            try expect(error.description.contains("/\(path): "), equals: true, "the refusal names the file: \(error)")
        }
    }
}

func testThePreflightRefusesWhatInstallRefusesAndWritesNothing() throws {
    let home = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    let installer = makeSetupInstaller(home: home)

    try installer.preflight()
    try expect(try FileManager.default.contentsOfDirectory(atPath: home.path), equals: [], "a passing preflight writes nothing")

    try createFile(".config/opencode/plugins/moonglade.js", in: home, contents: "// my own plugin\n")
    for (name, attempt) in [("preflight", { try installer.preflight() }), ("install", { try installer.install() })] as [(String, () throws -> Void)] {
        do {
            try attempt()
            throw TestFailure.expectation("\(name) accepted a plugin that is the user's own")
        } catch let error as InstallationError {
            try expect(
                error,
                equals: .existingIntegrationFile(home.appendingPathComponent(".config/opencode/plugins/moonglade.js").path),
                "\(name) names the file"
            )
        }
    }
    try expect(try FileManager.default.contentsOfDirectory(atPath: home.path), equals: [".config"], "nor does a refused one")
}

// MARK: - The window's state

/// A Mac that answers as the test says and records what it was asked.
private final class FakeMac: @unchecked Sendable {
    private let lock = NSLock()
    private var state = State()

    struct State {
        var checks = [DoctorCheck(title: "Claude Code hooks", passed: true, detail: "")]
        var installationChecks: [DoctorCheck] = []
        var refusal: Error?
        var installError: Error?
        var checksAfterInstall: [DoctorCheck] = []
        var installs = 0
        var installed: [TerminalApp] = [.ghostty]
        var access: [TerminalApp: AutomationAccess] = [.ghostty: .granted]
        var accessOnceAsked: AutomationAccess = .granted
        var dialogs: [TerminalApp] = []
        var probed: [TerminalApp] = []
        var jumps: [TerminalApp] = []
        var jumpOutcome: JumpTest.Outcome = .reached
        var isRunning = true
        var isInFront = true
        var whileAsking: (@Sendable () -> Void)?
        var whileChecking: (@Sendable () -> Void)?
    }

    subscript<Value>(_ property: WritableKeyPath<State, Value>) -> Value {
        get { lock.withLock { state[keyPath: property] } }
        set { lock.withLock { state[keyPath: property] = newValue } }
    }

    var system: SetupSystem {
        SetupSystem(
            checkInstallation: { self[\.installationChecks] },
            checkIntegrations: {
                let checks = self[\.checks]
                self[\.whileChecking]?()
                return checks
            },
            preflight: { if let refusal = self[\.refusal] { throw refusal } },
            install: {
                self[\.installs] += 1
                if let error = self[\.installError] { throw error }
                self[\.checks] = self[\.checksAfterInstall]
            },
            automationAccess: { app, askingUser in
                if askingUser {
                    self[\.dialogs].append(app)
                    self[\.whileAsking]?()
                    self[\.access][app] = self[\.accessOnceAsked]
                } else {
                    self[\.probed].append(app)
                }
                return self[\.access][app] ?? .notRequested
            },
            jump: { app in
                self[\.jumps].append(app)
                return self[\.jumpOutcome]
            },
            isInstalled: { self[\.installed].contains($0) },
            isRunning: { _ in self[\.isRunning] },
            isInFront: { _ in self[\.isInFront] }
        )
    }
}

private let missingHooks = DoctorCheck(
    title: "Claude Code hooks", passed: false, detail: "hooks missing", fixedByInstall: true
)
private let readyHooks = DoctorCheck(title: "Claude Code hooks", passed: true, detail: "registered")

func testLookingAtTheMacNeverAsksForAnything() throws {
    let mac = FakeMac()
    mac[\.checks] = [missingHooks]
    mac[\.installed] = [.iTerm, .terminal, .cmux, .goatty, .warp, .kitty]
    mac[\.access] = [.iTerm: .notRequested, .terminal: .notRunning, .cmux: .denied]

    let controller = try onMainActor { () -> SetupController in
        let controller = SetupController(system: mac.system)
        await controller.refresh()
        await controller.refresh()
        return controller
    }

    let rows = try onMainActor { controller.terminals }
    try expect(rows.map(\.app), equals: [.iTerm, .terminal, .cmux, .goatty], "only installed terminals a jump can reach get a row")
    try expect(rows.map(\.access), equals: [.notRequested, .notRunning, .denied, .notNeeded], "access by terminal")
    try expect(rows.map(\.action), equals: [.allowAccess, nil, .openAutomationSettings, .testJump], "one thing to do in each")
    try expect(
        try onMainActor { controller.detectionOnlyNote },
        equals: "Sessions in Warp and kitty are listed in the notch too, but Moonglade can't jump to them.",
        "the others share a line"
    )
    try expect(Set(mac[\.probed]), equals: [.iTerm, .terminal, .cmux], "macOS is asked only where a jump needs its permission")
    try expect(mac[\.dialogs], equals: [], "no dialog")
    try expect(mac[\.jumps], equals: [], "no jump")
    try expect(mac[\.installs], equals: 0, "nothing installed")
}

func testAllowingAccessAsksOnceAndShowsTheAnswer() throws {
    for (answer, action) in [(AutomationAccess.granted, SetupTerminal.Action.testJump), (.denied, .openAutomationSettings)] {
        let mac = FakeMac()
        mac[\.access] = [.ghostty: .notRequested]
        mac[\.accessOnceAsked] = answer

        let row = try onMainActor { () -> SetupTerminal? in
            let controller = SetupController(system: mac.system)
            await controller.refresh()
            await controller.requestAccess(to: .ghostty)
            // Answered already: pressing again has nothing to ask.
            await controller.requestAccess(to: .ghostty)
            return controller.terminal(.ghostty)
        }

        try expect(mac[\.dialogs], equals: [.ghostty], "one dialog")
        try expect(row?.access, equals: answer, "the answer shows")
        try expect(row?.action, equals: action, "and so does what comes next")
    }
}

func testAccessGrantedInSystemSettingsShowsOnTheNextLook() throws {
    let mac = FakeMac()
    mac[\.access] = [.ghostty: .denied]
    let actions = try onMainActor { () -> [SetupTerminal.Action?] in
        let controller = SetupController(system: mac.system)
        await controller.refresh()
        let denied = controller.terminal(.ghostty)?.action
        mac[\.access] = [.ghostty: .granted]
        await controller.refresh()
        return [denied, controller.terminal(.ghostty)?.action]
    }
    try expect(actions, equals: [.openAutomationSettings, .testJump], "denied, then granted")
}

func testALookDuringTheDialogLeavesItAlone() throws {
    let mac = FakeMac()
    mac[\.access] = [.ghostty: .notRequested]
    let answered = DispatchSemaphore(value: 0)
    mac[\.whileAsking] = { answered.wait() }

    let (during, probes, after) = try onMainActor { () -> (SetupTerminal?, Int, SetupTerminal?) in
        let controller = SetupController(system: mac.system)
        await controller.refresh()
        let probes = mac[\.probed].count
        let request = Task { await controller.requestAccess(to: .ghostty) }
        while mac[\.dialogs].isEmpty { await Task.yield() }
        await controller.refresh()
        let during = controller.terminal(.ghostty)
        let probesDuring = mac[\.probed].count - probes
        answered.signal()
        await request.value
        return (during, probesDuring, controller.terminal(.ghostty))
    }

    try expect(during?.activity, equals: .askingForAccess, "the row still waits for the answer")
    try expect(during?.action, equals: nil, "with nothing else to press")
    try expect(probes, equals: 0, "macOS is not asked twice at once")
    try expect(after?.access, equals: .granted, "the answer arrives")
}

func testAnOutdatedLookDoesNotReplaceAnAnswer() throws {
    let mac = FakeMac()
    mac[\.access] = [.ghostty: .notRequested]
    let row = try onMainActor { () -> SetupTerminal? in
        let controller = SetupController(system: mac.system)
        await controller.refresh()
        // A look that starts before the user allows access and ends after.
        let release = DispatchSemaphore(value: 0)
        let looking = TestCounter()
        mac[\.whileChecking] = { looking.increment(); release.wait() }
        let look = Task { await controller.refresh() }
        while looking.read() == 0 { await Task.yield() }
        await controller.requestAccess(to: .ghostty)
        mac[\.access] = [.ghostty: .notRequested]
        release.signal()
        await look.value
        return controller.terminal(.ghostty)
    }
    try expect(row?.access, equals: .granted, "the user's answer stands")
}

func testTheJumpTestReportsWhatHappened() throws {
    let cases: [(JumpTest.Outcome, isInFront: Bool, JumpTest.Outcome)] = [
        (.reached, true, .reached),
        (.reached, false, .notInFront),
        (.noWindow, false, .noWindow),
        (.failed, false, .failed),
    ]
    for (outcome, isInFront, expected) in cases {
        let mac = FakeMac()
        mac[\.jumpOutcome] = outcome
        mac[\.isInFront] = isInFront
        let (jumped, revoked) = try onMainActor { () -> (SetupTerminal?, SetupTerminal?) in
            let controller = SetupController(system: mac.system)
            await controller.refresh()
            await controller.testJump(to: .ghostty)
            await controller.refresh()
            let jumped = controller.terminal(.ghostty)
            mac[\.access] = [.ghostty: .denied]
            await controller.refresh()
            return (jumped, controller.terminal(.ghostty))
        }
        try expect(jumped?.jump, equals: expected, "\(outcome), in front: \(isInFront)")
        try expect(jumped?.action, equals: .testJump, "it can be tested again")
        try expect(revoked?.jump, equals: nil, "a result does not outlive the access it needed")
    }
}

func testARowSaysNoMoreThanIsTrue() throws {
    /// The status line of one terminal, after a jump test when it allows one.
    func status(_ app: TerminalApp, _ access: AutomationAccess, jump: JumpTest.Outcome? = nil) throws -> String {
        let mac = FakeMac()
        mac[\.installed] = [app]
        mac[\.access] = [app: access]
        if let jump { mac[\.jumpOutcome] = jump }
        return try onMainActor { () -> String? in
            let controller = SetupController(system: mac.system)
            await controller.refresh()
            if jump != nil { await controller.testJump(to: app) }
            return controller.terminal(app)?.status
        }.unwrap(or: "\(app.name) has a row")
    }
    let cases: [(actual: String, expected: String)] = [
        (try status(.terminal, .granted), "Allowed. Clicking a session selects its tab."),
        (try status(.terminal, .denied), "Turned off. Allow Terminal under Moonglade in Privacy & Security › Automation."),
        (try status(.terminal, .notRunning), "Not open. macOS can only tell while Terminal is running."),
        (try status(.terminal, .unknown(-1712)), "macOS could not tell whether jumps are allowed (error -1712)."),
        (
            try status(.iTerm, .granted, jump: .reached),
            "It works: Moonglade found the front tab by its identifier and brought it forward."
        ),
        (try status(.iTerm, .granted, jump: .noWindow), "iTerm2 has no window to jump to. Open one, then test again."),
        (
            try status(.ghostty, .granted, jump: .failed),
            "The jump failed. Ghostty must be 1.3 or later, with AppleScript turned on."
        ),
    ]
    for (actual, expected) in cases {
        try expect(actual, equals: expected, "status")
    }
}

func testRaisingAnAppNeedsNoPermissionAndSaysItsLimit() throws {
    let mac = FakeMac()
    mac[\.installed] = [.goatty]
    // What macOS answers about every event at once, which is not the question.
    mac[\.access] = [.goatty: .denied]
    let limit = "A jump can only bring Goatty forward, not select a pane."

    let rows = try onMainActor { () -> [SetupTerminal?] in
        let controller = SetupController(system: mac.system)
        await controller.refresh()
        var rows = [controller.terminal(.goatty)]
        await controller.requestAccess(to: .goatty)
        for outcome in [JumpTest.Outcome.reached, .failed] {
            mac[\.jumpOutcome] = outcome
            await controller.testJump(to: .goatty)
            await controller.refresh()
            rows.append(controller.terminal(.goatty))
        }
        mac[\.isRunning] = false
        await controller.refresh()
        rows.append(controller.terminal(.goatty))
        await controller.testJump(to: .goatty)
        return rows
    }

    try expect(rows.map(\.?.status), equals: [
        "Needs no permission. \(limit)",
        "It works: Moonglade brought Goatty forward. \(limit)",
        "The jump failed: Goatty did not answer as expected. \(limit)",
        "Not open. \(limit)",
    ], "the limit is there from the start")
    try expect(rows.map(\.?.action), equals: [.testJump, .testJump, .testJump, nil], "testable while it is open")
    try expect(mac[\.jumps], equals: [.goatty, .goatty], "a test never opens a closed app")
    try expect(mac[\.probed], equals: [], "macOS is not asked about a permission the jump does not use")
    try expect(mac[\.dialogs], equals: [], "and neither is the user")
}

func testAJumpIsNotTestedWithoutAccess() throws {
    let mac = FakeMac()
    for access in [AutomationAccess.notRequested, .denied, .notRunning, .unknown(-1)] {
        mac[\.access] = [.ghostty: access]
        try onMainActor {
            let controller = SetupController(system: mac.system)
            await controller.refresh()
            await controller.testJump(to: .ghostty)
        }
    }
    try expect(mac[\.jumps], equals: [], "testing would make macOS ask by itself")
}

func testSettingUpInstallsOnceAndLooksAgain() throws {
    let mac = FakeMac()
    mac[\.checks] = [missingHooks]
    mac[\.checksAfterInstall] = [readyHooks]
    mac[\.installationChecks] = [
        DoctorCheck(title: "hook binaries", passed: false, detail: "missing", fixedByInstall: true),
        DoctorCheck(title: "state directory", passed: true, detail: "exists"),
    ]
    let (before, offered, after, offeredAfter) = try onMainActor { () -> ([SetupIntegration]?, Bool, [SetupIntegration]?, Bool) in
        let controller = SetupController(system: mac.system)
        await controller.refresh()
        let before = (controller.integrations, controller.canSetUp)
        mac[\.installationChecks] = []
        await controller.setUpIntegrations()
        await controller.setUpIntegrations()
        return (before.0, before.1, controller.integrations, controller.canSetUp)
    }
    try expect(
        before?.map(\.title),
        equals: ["Hook binaries", "Claude Code hooks"],
        "Moonglade's own files appear only when something is wrong with them"
    )
    try expect(before?.map(\.state), equals: [.notSetUp, .notSetUp], "both can be installed")
    try expect(offered, equals: true, "setting up is offered")
    try expect(after?.map(\.state), equals: [.ready], "everything is ready afterwards")
    try expect(offeredAfter, equals: false, "and the offer goes")
    try expect(mac[\.installs], equals: 1, "installed once")
}

func testSettingUpIsNotOfferedWhenInstallWouldRefuse() throws {
    let mac = FakeMac()
    mac[\.checks] = [missingHooks]
    mac[\.refusal] = InstallationError.existingIntegrationFile("/h/.config/opencode/plugins/moonglade.js")
    let (offered, problem) = try onMainActor { () -> (Bool, String?) in
        let controller = SetupController(system: mac.system)
        await controller.refresh()
        await controller.setUpIntegrations()
        return (controller.canSetUp, controller.setUpProblem)
    }
    try expect(offered, equals: false, "no button that would only fail")
    try expect(mac[\.installs], equals: 0, "nothing installed")
    try expect(problem?.contains("/h/.config/opencode/plugins/moonglade.js"), equals: true, "the file is named: \(problem ?? "nil")")
}

func testAFailedSetUpSaysWhyAndCanBeTriedAgain() throws {
    let mac = FakeMac()
    mac[\.checks] = [missingHooks]
    mac[\.installError] = InstallationError.unsafeInstallationPath("/h/.moonglade/bin")
    let (problem, offered, resolved) = try onMainActor { () -> (String?, Bool, String?) in
        let controller = SetupController(system: mac.system)
        await controller.refresh()
        await controller.setUpIntegrations()
        await controller.refresh()
        let failed = (controller.setUpProblem, controller.canSetUp)
        // Wired from elsewhere, by the installer still running in a terminal.
        mac[\.checks] = [readyHooks]
        await controller.refresh()
        return (failed.0, failed.1, controller.setUpProblem)
    }
    try expect(problem?.contains("/h/.moonglade/bin"), equals: true, "the reason stays on screen: \(problem ?? "nil")")
    try expect(offered, equals: true, "it can be tried again")
    try expect(resolved, equals: nil, "a failure that no longer matters goes")
}

func testASystemErrorIsToldInWords() throws {
    let error = CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: "/h/.pi/agent/extensions/moonglade.ts"])
    let mac = FakeMac()
    mac[\.checks] = [missingHooks]
    mac[\.installError] = error
    let (failure, refusal) = try onMainActor { () -> (String?, String?) in
        let controller = SetupController(system: mac.system)
        await controller.refresh()
        await controller.setUpIntegrations()
        let failure = controller.setUpProblem
        mac[\.refusal] = error
        await controller.refresh()
        return (failure, controller.setUpProblem)
    }
    let words = error.localizedDescription
    try expect(words.hasSuffix("."), equals: true, "a whole sentence: \(words)")
    try expect(
        failure,
        equals: "Setting up stopped: \(words) What was already done stays in place, and Set Up can be pressed again.",
        "what went wrong, and where that leaves things"
    )
    try expect(refusal, equals: "Moonglade can't set these up yet: \(words)", "a refusal reads the same way")
}

func testAProblemOnlyTheUserCanFixIsExplainedInItsRow() throws {
    let mac = FakeMac()
    mac[\.checks] = [DoctorCheck(title: "Codex notify", passed: false, detail: "points notify at othertool")]
    let (rows, offered) = try onMainActor { () -> ([SetupIntegration]?, Bool) in
        let controller = SetupController(system: mac.system)
        await controller.refresh()
        return (controller.integrations, controller.canSetUp)
    }
    try expect(rows?.map(\.state), equals: [.needsUser("points notify at othertool")], "the doctor's advice")
    try expect(offered, equals: false, "installing cannot fix it")
}

/// `SetupSystem.live` over a temporary home and a made-up app bundle. Its
/// calls to other processes go to `outside`.
private func liveSystem(in root: URL, outside: FakeOutside = FakeOutside()) throws -> (system: SetupSystem, home: URL) {
    let home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let app = root.appendingPathComponent("Moonglade.app", isDirectory: true)
    try createFile("Contents/Info.plist", in: app, contents: """
    <plist version="1.0"><dict><key>CFBundleIdentifier</key><string>test.moonglade</string></dict></plist>
    """)
    try createFile("Contents/Resources/bin/moonglade", in: app, contents: "the bundled tool")

    let system = SetupSystem.live(
        bundle: try Bundle(url: app).unwrap(or: "the app is a bundle"),
        homeDirectoryURL: home,
        determine: outside.determine,
        query: outside.query,
        focus: outside.focus,
        isInstalled: { _ in false },
        isRunning: { _ in false },
        isInFront: { _ in false }
    )
    return (system, home)
}

/// Stands in for macOS and the terminals, and records what reaches them.
private final class FakeOutside: @unchecked Sendable {
    private let lock = NSLock()
    private var questions: [String] = []
    private var focused: [String?] = []
    private var focusError: Error?

    init(focusError: Error? = nil) {
        self.focusError = focusError
    }

    var asked: [String] { lock.withLock { questions } }
    var raised: [String?] { lock.withLock { focused } }

    var determine: AutomationAccess.Determination {
        { target, eventClass, eventID, askUser in
            var identifier = Data(count: target.map { AEGetDescDataSize($0) } ?? 0)
            let size = identifier.count
            _ = identifier.withUnsafeMutableBytes { AEGetDescData(target, $0.baseAddress, size) }
            let everyEvent = eventClass == typeWildCard && eventID == typeWildCard
            self.lock.withLock {
                self.questions.append(
                    "\(String(decoding: identifier, as: UTF8.self)), every event: \(everyEvent), asking the user: \(askUser)"
                )
            }
            return askUser ? OSStatus(errAEEventNotPermitted) : OSStatus(errAEEventWouldRequireUserConsent)
        }
    }

    var query: @Sendable (String) throws -> BoundedProcessResult {
        { _ in answer("id /dev/ttys012\n") }
    }

    var focus: @Sendable (AgentSession) throws -> Void {
        { session in
            self.lock.withLock { self.focused.append(session.terminal.tty) }
            if let error = self.focusError { throw error }
        }
    }
}

func testTheLiveSetupAsksTheUserOnlyWhenTold() throws {
    let root = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let outside = FakeOutside()
    let (system, _) = try liveSystem(in: root, outside: outside)

    try expect(system.automationAccess(.ghostty, false), equals: .notRequested, "looking")
    try expect(system.automationAccess(.iTerm, true), equals: .denied, "asking")

    try expect(outside.asked, equals: [
        "com.mitchellh.ghostty, every event: true, asking the user: false",
        "com.googlecode.iterm2, every event: true, asking the user: true",
    ], "the question reaches macOS unchanged")
}

func testTheLiveJumpTestReportsWhatTheTerminalDid() throws {
    for (error, outcome) in [(nil, .reached), (FocusError.commandFailed("/usr/bin/osascript", 1), .failed)] as [(Error?, JumpTest.Outcome)] {
        let root = try makeSetupTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = FakeOutside(focusError: error)
        let (system, _) = try liveSystem(in: root, outside: outside)

        try expect(system.jump(.terminal), equals: outcome, "the outcome is the terminal's")
        try expect(outside.raised, equals: ["/dev/ttys012"], "its front tab was focused")
    }
}

func testTheLiveSetupStopsWhereInstallingWould() throws {
    let root = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let (system, home) = try liveSystem(in: root)
    try createFile(".pi/agent/extensions/moonglade.ts", in: home, contents: "// my own extension\n")
    func state() throws -> (rows: [String], offered: Bool, problem: String?) {
        try onMainActor {
            let controller = SetupController(system: system)
            await controller.refresh()
            await controller.setUpIntegrations()
            let rows = (controller.integrations ?? []).map { "\($0.title): \($0.status)" }
            return (rows, controller.canSetUp, controller.setUpProblem)
        }
    }

    let refused = try state()
    try expect(refused.offered, equals: false, "someone else's file: no button that would only fail")
    try expect(refused.problem?.contains(".pi/agent/extensions/moonglade.ts exists and is not"), equals: true, "it is named")
    try expect(FileManager.default.fileExists(atPath: home.appendingPathComponent(".moonglade").path), equals: false, "nothing written")

    // Nothing to refuse, but the last step cannot write.
    let extensions = home.appendingPathComponent(".pi/agent/extensions")
    try FileManager.default.removeItem(at: extensions.appendingPathComponent("moonglade.ts"))
    try setPermissions(0o500, of: extensions)
    defer { try? setPermissions(0o700, of: extensions) }
    let halfway = try state()
    try expect(halfway.rows, equals: [
        "Claude Code hooks: Ready", "OpenCode plugin: Ready", "Codex notify: Ready", "Pi extension: Not set up",
    ], "the rows show how far it got")
    let problem = try halfway.problem.unwrap(or: "a failure is explained")
    try expect(problem.hasPrefix("Setting up stopped: "), equals: true, problem)
    try expect(problem.contains("What was already done stays in place"), equals: true, problem)
    try expect(problem.contains("Domain"), equals: false, "in words: \(problem)")
    try expect(halfway.offered, equals: true, "and can be tried again")
}

func testTheLiveSetupInstallsTheAppsOwnCommandLineTool() throws {
    let root = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let (system, home) = try liveSystem(in: root)

    try system.preflight()
    try system.install()

    try expect(
        try String(contentsOf: home.appendingPathComponent(".moonglade/bin/moonglade"), encoding: .utf8),
        equals: "the bundled tool",
        "the hooks run the tool the app ships"
    )
    try expect(system.checkIntegrations().filter { !$0.passed }, equals: [], "every integration is wired")
    try expect(system.checkInstallation().filter { !$0.passed }, equals: [], "over a complete installation")
}

// MARK: - Demo

func testOnlyTheSetupDemoOpensTheSetupWindow() throws {
    for (value, isEnabled, showsSetup) in [("1", true, false), ("permissions", true, false), ("setup", true, true), ("0", false, false)] {
        let environment = ["MOONGLADE_DEMO": value]
        try expect(DemoWorkspace.isEnabled(in: environment), equals: isEnabled, "\(value) is a demo")
        try expect(DemoWorkspace.showsSetup(in: environment), equals: showsSetup, "\(value) opens the setup window")
    }
    try expect(DemoWorkspace.showsPermissionRequests(in: ["MOONGLADE_DEMO": "setup"]), equals: false, "and nothing else changes")
}

func testTheSetupDemoShowsEveryStateAndAnswersInMemory() throws {
    let (rows, terminals, afterSetUp, allowed) = try onMainActor {
        () -> ([SetupIntegration], [SetupTerminal], [SetupIntegration], SetupTerminal?) in
        let controller = SetupController(system: DemoWorkspace.setupSystem())
        await controller.refresh()
        let before = (controller.integrations ?? [], controller.terminals)
        await controller.setUpIntegrations()
        await controller.requestAccess(to: .iTerm)
        return (before.0, before.1, controller.integrations ?? [], controller.terminal(.iTerm))
    }
    try expect(rows.contains { $0.state == .ready }, equals: true, "an agent that is ready")
    try expect(rows.contains { $0.state == .notSetUp }, equals: true, "one to set up")
    try expect(rows.contains { if case .needsUser = $0.state { true } else { false } }, equals: true, "one that needs the user")
    try expect(
        Set(terminals.map(\.action)),
        equals: [.testJump, .allowAccess, .openAutomationSettings, nil],
        "a terminal in each state"
    )
    try expect(afterSetUp.contains { $0.state == .notSetUp }, equals: false, "setting up works")
    try expect(allowed?.access, equals: .granted, "and so does allowing")
}
