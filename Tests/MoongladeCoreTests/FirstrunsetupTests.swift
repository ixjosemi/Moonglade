import Foundation

import MoongladeCore

// The setup window: when it opens by itself, which agents it offers, that it
// connects only the ones picked, and that its practice session never leaves
// memory.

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

// MARK: - Choosing agents

private func makeSetupInstaller(home: URL) -> Installer {
    Installer(homeDirectoryURL: home, executableURL: Bundle.main.executableURL!)
}

/// Every file under a home but Moonglade's own directory.
private func agentFiles(in home: URL) -> [String] {
    (FileManager.default.enumerator(atPath: home.path)?.allObjects as? [String] ?? [])
        .filter { path in
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: home.appendingPathComponent(path).path, isDirectory: &isDirectory)
            return !isDirectory.boolValue && !path.hasPrefix(".moonglade/")
        }
        .sorted()
}

func testInstallTouchesOnlyTheChosenAgents() throws {
    let files: [AgentIntegration: [String]] = [
        .claude: [".claude/settings.json"],
        .codex: [".codex/config.toml"],
        .opencode: [".config/opencode/plugins/moonglade.js"],
        .antigravity: [".gemini/antigravity-cli/settings.json", ".gemini/config/hooks.json"],
        .pi: [".pi/agent/extensions/moonglade.ts"],
    ]
    for agent in AgentIntegration.allCases {
        let home = try makeSetupTestDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let doctor = InstallationDoctor(homeDirectoryURL: home)

        try makeSetupInstaller(home: home).install([agent])

        try expect(agentFiles(in: home), equals: try files[agent].unwrap(or: "no files"), "\(agent.name) alone is written to")
        try expect(AgentIntegration.allCases.filter(doctor.isConnected), equals: [agent], "\(agent.name) alone is connected")
        try expect(doctor.connectedAgents(), equals: [agent], "and is the one an update refreshes")
        try expect(doctor.diagnose().filter { $0.outcome == .failed }, equals: [], "the others are not a fault")
        let others = files.filter { $0.key != agent }.flatMap(\.value)
        try expect(
            doctor.diagnose().filter { $0.outcome == .notConnected }.count,
            equals: others.count,
            "but the doctor names each of their files"
        )
    }
}

func testInstallWithoutASelectionConnectsEveryAgent() throws {
    let home = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    let doctor = InstallationDoctor(homeDirectoryURL: home)
    try expect(doctor.connectedAgents(), equals: [], "a new home has none")

    try makeSetupInstaller(home: home).install(doctor.connectedAgents())
    try expect(agentFiles(in: home), equals: [], "refreshing none writes to none")
    try expect(doctor.diagnose().filter { $0.outcome == .failed }, equals: [], "over a complete installation")

    try makeSetupInstaller(home: home).install()
    try expect(AgentIntegration.allCases.filter(doctor.isConnected), equals: AgentIntegration.allCases, "all of them")
}

func testAnotherAgentsProblemDoesNotBlockTheChosenOne() throws {
    let home = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    try createFile(".claude/settings.json", in: home, contents: "{")
    try createFile(".config/opencode/plugins/moonglade.js", in: home, contents: "// my own plugin\n")

    try makeSetupInstaller(home: home).install([.codex, .pi])

    let doctor = InstallationDoctor(homeDirectoryURL: home)
    try expect(AgentIntegration.allCases.filter(doctor.isConnected), equals: [.codex, .pi], "both are connected")
    try expect(
        try String(contentsOf: home.appendingPathComponent(".config/opencode/plugins/moonglade.js"), encoding: .utf8),
        equals: "// my own plugin\n",
        "the user's plugin is left alone"
    )
}

func testAnUpdateRefreshesWhatItCanAndConnectsNothingNew() throws {
    let home = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    let doctor = InstallationDoctor(homeDirectoryURL: home)
    let installer = makeSetupInstaller(home: home)
    try installer.install([.claude, .opencode])
    let hook = home.appendingPathComponent(".moonglade/bin/claude-hook.sh")
    try Data("#!/bin/sh\n# older\n".utf8).write(to: hook)
    try createFile(".config/opencode/plugins/moonglade.js", in: home, contents: "// Moonglade-managed integration, older\n")
    let settings = home.appendingPathComponent(".claude/settings.json")
    try (Data(contentsOf: settings) + Data(",".utf8)).write(to: settings)
    // Another tool's, in the way of an agent nobody picked.
    try createFile(".codex/config.toml", in: home, contents: "notify = [\"/opt/othertool/bin/othertool\"]\n")

    try expect(doctor.connectedAgents(), equals: [.claude, .opencode], "someone else's notify connects nothing")
    let (notices, failures) = try installer.refresh(doctor.connectedAgents())

    try expect(notices, equals: [], "nothing to say about Codex")
    try expect(failures.count, equals: 1, "one agent could not be refreshed: \(failures)")
    try expect(failures[0].hasPrefix("Claude: ") && failures[0].contains(".claude/settings.json"), equals: true, "it is named: \(failures)")
    try expect(doctor.isConnected(.opencode), equals: true, "the other one is up to date")
    try expect(try String(contentsOf: hook, encoding: .utf8).contains("# older"), equals: false, "and so are Moonglade's own files")
    try expect(doctor.diagnose().filter { $0.outcome == .failed }.map(\.title), equals: ["Claude Code hooks"], "only that is a fault")
}

func testTheDoctorsAdviceConnectsNoAgentTheUserLeftOut() throws {
    let home = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    let doctor = InstallationDoctor(homeDirectoryURL: home)
    try makeSetupInstaller(home: home).install([.claude])
    try FileManager.default.removeItem(at: home.appendingPathComponent(".moonglade/state"))
    try createFile(".pi/agent/extensions/moonglade.ts", in: home, contents: "// Moonglade-managed integration, older\n")

    let advice = doctor.diagnose().compactMap { check in
        check.detail.range(of: "moonglade install").map { String(check.detail[$0.lowerBound...]) }
    }
    try expect(advice, equals: [
        "moonglade install --connected", "moonglade install codex", "moonglade install opencode",
        "moonglade install antigravity", "moonglade install antigravity", "moonglade install pi",
    ], "each names what it is for")
}

/// Someone's own file can be broken, or open to others, without Moonglade ever
/// having been in it. That is no fault of an installation, and no agent for an
/// update to connect.
func testAFileThatCannotBeUsedIsAFaultOnlyOfAConnectedAgent() throws {
    let files: [(agent: AgentIntegration, title: String, path: String)] = [
        (.claude, "Claude Code hooks", ".claude/settings.json"),
        (.codex, "Codex notify", ".codex/config.toml"),
        (.opencode, "OpenCode plugin", ".config/opencode/plugins/moonglade.js"),
        (.antigravity, "Antigravity hooks", ".gemini/config/hooks.json"),
        (.antigravity, "Antigravity status line", ".gemini/antigravity-cli/settings.json"),
        (.pi, "Pi extension", ".pi/agent/extensions/moonglade.ts"),
    ]
    for (agent, title, path) in files {
        for isConnected in [false, true] {
            let home = try makeSetupTestDirectory()
            defer { try? FileManager.default.removeItem(at: home) }
            try makeSetupInstaller(home: home).install(isConnected ? [agent] : [])
            if !isConnected { try createFile(path, in: home, contents: "{}\n") }
            try setPermissions(0o666, of: home.appendingPathComponent(path))

            let doctor = InstallationDoctor(homeDirectoryURL: home)
            let check = try doctor.diagnose().first { $0.title == title }.unwrap(or: "no check for \(title)")
            let context = "\(title), \(isConnected ? "connected" : "left out")"
            try expect(check.outcome, equals: isConnected ? .failed : .notConnected, context)
            try expect(check.detail.contains("chmod og-w ~/\(path)"), equals: true, "\(context): says what to run: \(check.detail)")
            try expect(doctor.connectedAgents(), equals: isConnected ? [agent] : [], "\(context): what an update refreshes")
        }
    }

    let home = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    try makeSetupInstaller(home: home).install([])
    try createFile(".claude/settings.json", in: home, contents: "{ // mine\n}")
    try createFile(".gemini/config/hooks.json", in: home, contents: "{ // mine\n}")
    let doctor = InstallationDoctor(homeDirectoryURL: home)
    try expect(doctor.diagnose().filter { $0.outcome == .failed }, equals: [], "nor is a file that is not valid JSON")
    try expect(doctor.connectedAgents(), equals: [], "with nothing of Moonglade's in it")

    try setPermissions(0o200, of: home.appendingPathComponent(".claude/settings.json"))
    try expect(
        doctor.diagnose().filter { $0.outcome == .failed }.map(\.title),
        equals: ["Claude Code hooks"],
        "one that cannot even be searched may hold them"
    )
}

func testAFileMoongladeWasNeverInIsNoFault() throws {
    let home = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    try makeSetupInstaller(home: home).install([])
    try createFile(".config/opencode/plugins/moonglade.js", in: home, contents: "// my own plugin\n")
    try createFile(".pi/agent/extensions/moonglade.ts", in: home, contents: "// my own extension\n")
    let config = home.appendingPathComponent(".codex/config.toml")
    try createFile(".codex/config.toml", in: home)
    try Data([0x23, 0xFF, 0xFE, 0x0A]).write(to: config)

    let doctor = InstallationDoctor(homeDirectoryURL: home)
    let checks = doctor.diagnose()
    try expect(checks.filter { $0.outcome == .failed }, equals: [], "none of them is a fault")
    try expect(doctor.connectedAgents(), equals: [], "nor an agent to refresh")
    for (title, fix) in [
        ("OpenCode plugin", "move it away, then run: "),
        ("Pi extension", "move it away, then run: "),
        ("Codex notify", "is not valid UTF-8 — fix the file, then run: "),
    ] {
        let detail = try checks.first { $0.title == title }.unwrap(or: "no check for \(title)").detail
        try expect(detail.contains(fix), equals: true, "\(title): installing alone would be refused: \(detail)")
    }

    try (Data([0x23, 0xFF, 0x0A]) + Data("notify = [\"~/.moonglade/bin/codex-notify.sh\"]\n".utf8)).write(to: config)
    try expect(
        doctor.diagnose().filter { $0.outcome == .failed }.map(\.title), equals: ["Codex notify"],
        "one that names Moonglade's script is"
    )
    try expect(doctor.connectedAgents(), equals: [.codex], "and an update has to say so")
}

func testAntigravityStaysConnectedWhenNeitherOfItsFilesCanBeUsed() throws {
    let home = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    try makeSetupInstaller(home: home).install([.antigravity])
    for path in [".gemini/config/hooks.json", ".gemini/antigravity-cli/settings.json"] {
        try setPermissions(0o666, of: home.appendingPathComponent(path))
    }
    let doctor = InstallationDoctor(homeDirectoryURL: home)
    try expect(doctor.connectedAgents(), equals: [.antigravity], "an update still has to say what is wrong")
    try expect(
        doctor.diagnose().filter { $0.outcome == .failed }.map(\.title),
        equals: ["Antigravity hooks", "Antigravity status line"],
        "both are faults"
    )
}

/// Its hooks report the sessions. A status line of the user's own costs only
/// the permission prompts, and connecting again would not change that.
func testAntigravityIsConnectedBesideAStatusLineOfTheUsersOwn() throws {
    let home = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    let settings = ".gemini/antigravity-cli/settings.json"
    let doctor = InstallationDoctor(homeDirectoryURL: home)
    try createFile(settings, in: home, contents: #"{"statusLine":{"command":"~/mine.sh"}}"#)
    try expect(doctor.isConnected(.antigravity), equals: false, "without hooks it is not")

    try makeSetupInstaller(home: home).install([.antigravity])
    try expect(doctor.connection(of: .antigravity), equals: .partial, "with someone else's status line")
    try expect(
        doctor.diagnose().filter { $0.outcome == .failed }.map(\.title),
        equals: ["Antigravity status line"],
        "which the doctor still names"
    )

    try createFile(settings, in: home, contents: "{ // mine\n}")
    try expect(doctor.connection(of: .antigravity), equals: .partial, "with settings that cannot be read")

    let script = home.appendingPathComponent(".moonglade/bin/antigravity-statusline.sh").path
    try createFile(settings, in: home, contents: #"{"statusLine":{"command":"tee >(\#(script)) | ~/mine.sh"}}"#)
    try expect(doctor.connection(of: .antigravity), equals: .complete, "with one that also runs Moonglade's")

    try createFile(settings, in: home, contents: "{}")
    try expect(doctor.isConnected(.antigravity), equals: false, "a missing one is still to be added")
}

/// `moonglade install` says what it did, and its exit status whether an update
/// could not refresh an agent.
func testInstallReportsWhatItDid() throws {
    let home = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    let installer = makeSetupInstaller(home: home)

    let empty = try installer.run(.connected)
    try expect(empty.lines.count == 1 && empty.lines[0].contains("No agent is connected yet"), equals: true, "none to refresh: \(empty)")
    try expect(empty.hasFailures, equals: false, "which is no failure")
    try expect(agentFiles(in: home), equals: [], "and connects none")

    for selection in [InstallSelection.agents([.claude, .opencode]), .connected] {
        let report = try installer.run(selection)
        try expect(report.lines, equals: ["Moonglade hooks installed."], "\(selection): said plainly")
        try expect(report.hasFailures, equals: false, "\(selection): nothing is missing")
    }

    // A file left alone on purpose is said, and is no failure.
    try createFile(".codex/config.toml", in: home, contents: "notify = [\"/opt/othertool/bin/othertool\"]\n")
    let foreign = try installer.run(.agents([.codex]))
    try expect(foreign.lines.first, equals: "Moonglade hooks installed, except:", "not a full install")
    try expect(foreign.lines.count == 2 && foreign.lines[1].hasPrefix("- Codex was not wired"), equals: true, "with the reason: \(foreign)")
    try expect(foreign.hasFailures, equals: false, "left in place on purpose")

    let settings = home.appendingPathComponent(".claude/settings.json")
    try (Data(contentsOf: settings) + Data(",".utf8)).write(to: settings)
    let broken = try installer.run(.connected)
    try expect(broken.lines.count == 2 && broken.lines[1].hasPrefix("- Claude: "), equals: true, "the agent is named: \(broken)")
    try expect(broken.hasFailures, equals: true, "and an update has to say so")
}

/// Many who install Moonglade never run `agy`, so its files fail no update.
func testAnUpdateOnlyMentionsAnAntigravityFileItCannotChange() throws {
    let home = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    let installer = makeSetupInstaller(home: home)
    try installer.install([.antigravity])
    try createFile(".gemini/config/hooks.json", in: home, contents: "{ // mine\n}")

    let report = try installer.run(.connected)

    try expect(
        report.lines.count == 2 && report.lines[1].hasPrefix("- Antigravity hooks were not wired: "),
        equals: true,
        "the file is named: \(report)"
    )
    try expect(report.hasFailures, equals: false, "and the update went well")
}

/// Handing over Claude's plan limits is a setting of its own: it needs only
/// Moonglade's own files, and does not make Claude an agent the user picked.
func testConnectingTheClaudeStatusLineConnectsNoAgent() throws {
    let home = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    let installer = makeSetupInstaller(home: home)
    try installer.install([])

    try installer.connectClaudeStatusLine()

    try expect(try installer.isClaudeStatusLineConnected(), equals: true, "with no .claude directory before")
    let doctor = InstallationDoctor(homeDirectoryURL: home)
    try expect(doctor.connectedAgents(), equals: [], "an update adds no hooks because of it")
    try expect(doctor.diagnose().filter { $0.outcome == .failed }, equals: [], "and their absence is no fault")
    let hooks = try doctor.diagnose().first { $0.title == "Claude Code hooks" }.unwrap(or: "no check for Claude")
    try expect(
        hooks.detail.hasPrefix("not connected, no Moonglade hooks in ~/.claude/settings.json"),
        equals: true,
        "whose file does hold something of Moonglade's: \(hooks.detail)"
    )
}

func testARefusedInstallWritesNothing() throws {
    let home = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    try createFile(".config/opencode/plugins/moonglade.js", in: home, contents: "// my own plugin\n")
    do {
        try makeSetupInstaller(home: home).install([.claude, .opencode])
        throw TestFailure.expectation("replaced a plugin that is the user's own")
    } catch let error as InstallationError {
        try expect(
            error,
            equals: .existingIntegrationFile(home.appendingPathComponent(".config/opencode/plugins/moonglade.js").path),
            "the file is named"
        )
    }
    try expect(try FileManager.default.contentsOfDirectory(atPath: home.path), equals: [".config"], "nothing else is written")
}

func testAnAgentIsConnectedOnlyWhileItsHooksCanRun() throws {
    let home = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    let doctor = InstallationDoctor(homeDirectoryURL: home)
    try makeSetupInstaller(home: home).install([.claude])
    try FileManager.default.removeItem(at: home.appendingPathComponent(".moonglade/bin/claude-hook.sh"))
    try expect(doctor.isConnected(.claude), equals: false, "wired to a script that is gone")

    try makeSetupInstaller(home: home).install([.claude])
    try expect(doctor.isConnected(.claude), equals: true, "connecting again puts it back")

    // An older version's extension: ours, so an update refreshes it.
    try createFile(".pi/agent/extensions/moonglade.ts", in: home, contents: "// Moonglade-managed integration, older\n")
    try expect(doctor.isConnected(.pi), equals: false, "an outdated extension")
    try expect(doctor.connectedAgents(), equals: [.claude, .pi], "is still one to refresh")
}

func testTheCommandLineTakesASelectionOfAgents() throws {
    let cases: [([String], InstallSelection)] = [
        (["install"], .agents(AgentIntegration.allCases)),
        (["install", "claude", "pi"], .agents([.claude, .pi])),
        (["install", "antigravity"], .agents([.antigravity])),
        (["install", "--connected"], .connected),
    ]
    for (arguments, selection) in cases {
        try expect(try CLICommand.parse(arguments: arguments), equals: .install(selection), "\(arguments)")
    }
    for arguments in [["install", "convoy"], ["install", "claude", "--connected"], ["install", "Claude"]] {
        do {
            _ = try CLICommand.parse(arguments: arguments)
            throw TestFailure.expectation("\(arguments) was accepted")
        } catch is CLIError {}
    }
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
        try expect(
            failed[0].detail,
            equals: "~/\(path) is not a private regular file owned by you — run: chmod og-w ~/\(path)",
            "\(title) says what to run"
        )
        do {
            try makeSetupInstaller(home: home).install()
            throw TestFailure.expectation("\(title): installed over a file open to others")
        } catch let error as InstallationError {
            try expect(error.description.contains("/\(path): "), equals: true, "the refusal names the file: \(error)")
        }
    }
}

func testAnAgentIsInstalledWhenItLeavesTracesOfItsOwn() throws {
    // What a home holds, and the agents that prove to be installed by it.
    let cases: [(name: String, files: [String], installed: [AgentIntegration])] = [
        ("nothing", [], []),
        ("Claude Code has run", [".claude/projects/a.jsonl"], [.claude]),
        ("Codex has run", [".codex/config.toml", ".codex/auth.json"], [.codex]),
        ("OpenCode has run", [".local/share/opencode/auth.json"], [.opencode]),
        ("OpenCode is configured", [".config/opencode/opencode.json"], [.opencode]),
        ("Antigravity's CLI has run", [".gemini/antigravity-cli/history.jsonl"], [.antigravity]),
        ("only its app or IDE has", [".gemini/config/mcp_config.json"], []),
        ("Pi has run", [".pi/agent/settings.json"], [.pi]),
        ("only the Finder has been there", [".codex/.DS_Store"], []),
    ]
    for (name, files, installed) in cases {
        let home = try makeSetupTestDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        for file in files { try createFile(file, in: home) }
        let found = AgentIntegration.allCases.filter { $0.isInstalled(homeDirectoryURL: home, systemDirectories: []) }
        try expect(found, equals: installed, name)
    }
}

func testWhatMoongladeWritesDoesNotMakeAnAgentInstalled() throws {
    let home = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    try makeSetupInstaller(home: home).install()
    try createFile(".claude/settings.json.moonglade-backup", in: home)
    try createFile(".gemini/antigravity-cli/settings.json.moonglade-backup", in: home)

    let found = AgentIntegration.allCases.filter { $0.isInstalled(homeDirectoryURL: home, systemDirectories: []) }

    try expect(found, equals: [], "earlier versions connected every agent, installed or not")
}

func testAnAgentIsInstalledWhenItsCommandIsInAUsualPlace() throws {
    for directory in [".local/bin", ".opencode/bin", "homebrew/bin"] {
        let home = try makeSetupTestDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let systemDirectories = [home.appendingPathComponent("homebrew/bin").path]
        try createFile("\(directory)/pi", in: home)
        try expect(
            AgentIntegration.pi.isInstalled(homeDirectoryURL: home, systemDirectories: systemDirectories),
            equals: false,
            "\(directory): a file nobody can run"
        )
        try setPermissions(0o755, of: home.appendingPathComponent("\(directory)/pi"))
        try expect(
            AgentIntegration.pi.isInstalled(homeDirectoryURL: home, systemDirectories: systemDirectories),
            equals: true,
            "\(directory): the command"
        )
    }

    let home = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    try createFile(".local/bin/agy", in: home)
    try setPermissions(0o755, of: home.appendingPathComponent(".local/bin/agy"))
    let found = AgentIntegration.allCases.filter { $0.isInstalled(homeDirectoryURL: home, systemDirectories: []) }
    try expect(found, equals: [.antigravity], "whose command has a name of its own")
}

// MARK: - The window's steps

/// A Mac that answers as the test says and records what it was asked.
private final class FakeMac: @unchecked Sendable {
    private let lock = NSLock()
    private var state = State()

    struct State {
        var installed: Set<AgentIntegration> = [.claude, .codex]
        var connected: Set<AgentIntegration> = []
        var partial: Set<AgentIntegration> = []
        var problems: [AgentIntegration: String] = [:]
        var remarks: [AgentIntegration: String] = [:]
        var attempts: [AgentIntegration] = []
        var whileLooking: (@Sendable () -> Void)?
        var whileConnecting: (@Sendable () -> Void)?
    }

    subscript<Value>(_ property: WritableKeyPath<State, Value>) -> Value {
        get { lock.withLock { state[keyPath: property] } }
        set { lock.withLock { state[keyPath: property] = newValue } }
    }

    var system: SetupSystem {
        SetupSystem(
            isInstalled: { self[\.installed].contains($0) },
            connection: { agent in
                let isConnected = self[\.connected].contains(agent)
                if agent == .claude { self[\.whileLooking]?() }
                return !isConnected ? .absent : self[\.partial].contains(agent) ? .partial : .complete
            },
            connect: { agent in
                self[\.attempts].append(agent)
                self[\.whileConnecting]?()
                if let problem = self[\.problems][agent] { return .failed(problem) }
                self[\.connected].insert(agent)
                let remark = self[\.remarks][agent]
                if remark != nil { self[\.partial].insert(agent) }
                return .connected(remark: remark)
            }
        )
    }

    @MainActor
    func controller() -> SetupController {
        let controller = SetupController(system: system, pace: .zero, settle: .zero)
        controller.begin()
        return controller
    }
}

private extension SetupController {
    func state(of agent: AgentIntegration) -> SetupAgent.State? {
        agents.first { $0.agent == agent }?.state
    }

    var picked: [AgentIntegration] {
        agents.filter(\.isPicked).map(\.agent)
    }
}

func testLookingAtTheMacOffersTheInstalledAgentsAndChangesNothing() throws {
    let mac = FakeMac()
    mac[\.connected] = [.opencode]
    let shown = try onMainActor { () -> [String] in
        let controller = mac.controller()
        let before = controller.agents.count
        await controller.refresh()
        return ["\(before)"] + controller.agents.map { "\($0.agent.name): \($0.spokenState)" } + [controller.mainTitle]
    }
    try expect(shown, equals: [
        "0", "Claude: Picked", "Codex: Picked", "OpenCode: Connected", "Antigravity: Not installed",
        "Pi: Not installed", "Set up",
    ], "what the window shows")
    try expect(mac[\.attempts], equals: [], "nothing is connected by looking")
}

func testOnlyThePickedAgentsAreConnected() throws {
    let mac = FakeMac()
    mac[\.installed] = [.claude, .codex, .opencode]
    let (titles, note, step, reopened) = try onMainActor { () -> ([String], String?, SetupController.Step, String?) in
        let controller = mac.controller()
        await controller.refresh()
        await controller.advance()
        var titles = [controller.mainTitle]
        controller.toggle(.codex)
        controller.toggle(.pi)
        titles.append(controller.mainTitle)
        controller.toggle(.opencode)
        titles.append(controller.mainTitle)
        await controller.advance()
        let step = controller.step
        controller.goBack()
        titles.append(controller.mainTitle)
        // A connected agent stays: this window has no way to disconnect it.
        controller.toggle(.claude)
        titles.append(controller.mainTitle)
        let note = controller.note?.text
        controller.end()
        controller.begin()
        await controller.advance()
        return (titles, note, step, controller.note?.text)
    }
    try expect(titles, equals: [
        "Connect 3 agents", "Connect 2 agents", "Connect 1 agent", "Continue", "Continue",
    ], "the button says what it will do")
    try expect(mac[\.attempts], equals: [.claude], "only the one left picked")
    try expect(step, equals: .practice, "and the next step follows by itself")
    try expect(note, equals: "Connected. Restart any agent that was already open.", "what is left to do")
    try expect(reopened?.hasPrefix("Moonglade adds its hooks"), equals: true, "said once, not on every visit")
}

func testAnAgentThatFailsLeavesTheOthersConnectedAndAWayOn() throws {
    let mac = FakeMac()
    mac[\.problems] = [.claude: "Claude: the file is broken."]
    let (failed, retried, skipped) = try onMainActor { () -> ([String], [String], [String]) in
        @MainActor func seen(_ controller: SetupController) -> [String] {
            [
                "\(controller.step)", controller.mainTitle, controller.note?.text ?? "",
                "\(controller.note?.isProblem ?? false)", controller.picked.map(\.name).joined(separator: " "),
            ]
        }
        let controller = mac.controller()
        await controller.refresh()
        await controller.advance()
        await controller.advance()
        await controller.refresh()
        let failed = seen(controller)
        await controller.advance()
        let retried = seen(controller)
        controller.goOnWithoutFailed()
        controller.goBack()
        await controller.refresh()
        return (failed, retried, seen(controller))
    }
    let problem = ["agents", "Try again", "Claude: the file is broken.", "true", "Claude Codex"]
    try expect(failed, equals: problem, "the failure stays on screen, also after another look")
    try expect(retried, equals: problem, "trying again tells the same")
    try expect(mac[\.attempts], equals: [.claude, .codex, .claude], "Codex was connected, and only Claude is tried again")
    try expect(skipped, equals: [
        "agents", "Continue", "Connected. Restart any agent that was already open.", "false", "Codex",
    ], "going on leaves it out")
}

func testWhatConnectingLeftUndoneStaysOnScreen() throws {
    let mac = FakeMac()
    mac[\.installed] = [.claude, .antigravity]
    mac[\.remarks] = [.antigravity: "Antigravity: prompts are not seen."]
    let (seen, beside, reopened) = try onMainActor { () -> ([String], String?, String?) in
        let controller = mac.controller()
        await controller.refresh()
        await controller.advance()
        await controller.advance()
        await controller.refresh()
        let seen = [
            "\(controller.step)", controller.mainTitle, controller.note?.text ?? "",
            "\(controller.note?.isProblem ?? true)",
            controller.agents.first { $0.agent == .antigravity }?.spokenState ?? "",
        ]
        controller.end()

        mac[\.connected] = []
        mac[\.problems] = [.claude: "Claude: the file is broken."]
        controller.begin()
        await controller.refresh()
        await controller.advance()
        let reopened = controller.note?.text
        await controller.advance()
        return (seen, controller.note?.text, reopened)
    }
    try expect(seen, equals: [
        "agents", "Continue",
        "Connected. Restart any agent that was already open.\nAntigravity: prompts are not seen.", "false", "Connected",
    ], "the step waits for it to be read, on an agent that is connected")
    try expect(beside, equals: "Claude: the file is broken.\nAntigravity: prompts are not seen.", "also beside a failure")
    try expect(reopened?.contains("prompts"), equals: false, "said once, not on every visit")
}

func testWhatConnectingLeftUndoneGoesAwayOnceItIsDone() throws {
    let mac = FakeMac()
    mac[\.installed] = [.antigravity]
    mac[\.remarks] = [.antigravity: "Antigravity: prompts are not seen."]
    let notes = try onMainActor { () -> [String?] in
        let controller = mac.controller()
        var notes: [String?] = []
        await controller.refresh()
        await controller.advance()
        await controller.advance()
        notes.append(controller.note?.text)

        // Done by hand, with the window open.
        mac[\.partial] = []
        await controller.refresh()
        notes.append(controller.note?.text)

        // Taken away and connected again, to the same end.
        mac[\.connected] = []
        await controller.refresh()
        await controller.advance()
        notes.append(controller.note?.text)

        // And again, with nothing in the way this time.
        mac[\.connected] = []
        mac[\.partial] = []
        mac[\.remarks] = [:]
        await controller.refresh()
        await controller.advance()
        notes.append("\(controller.step)")
        controller.goBack()
        notes.append(controller.note?.text)

        // Or with something else in the way.
        mac[\.connected] = []
        mac[\.problems] = [.antigravity: "Antigravity: the file is broken."]
        await controller.refresh()
        await controller.advance()
        notes.append(controller.note?.text)
        return notes
    }
    let connected = "Connected. Restart any agent that was already open."
    try expect(notes, equals: [
        "\(connected)\nAntigravity: prompts are not seen.", connected,
        "\(connected)\nAntigravity: prompts are not seen.", "practice", connected,
        "Antigravity: the file is broken.",
    ], "only what is still so, and once")
}

func testAProblemSolvedElsewhereGoesAway() throws {
    let mac = FakeMac()
    mac[\.installed] = [.claude]
    mac[\.problems] = [.claude: "Claude: the file is broken."]
    let (state, problem) = try onMainActor { () -> (SetupAgent.State?, Bool?) in
        let controller = mac.controller()
        await controller.refresh()
        await controller.advance()
        await controller.advance()
        mac[\.connected] = [.claude]
        await controller.refresh()
        return (controller.state(of: .claude), controller.note?.isProblem)
    }
    try expect(state, equals: .connected, "connected from a terminal, say")
    try expect(problem, equals: false, "nothing left to explain")
}

func testLookingAheadConnectsNothing() throws {
    let mac = FakeMac()
    mac[\.installed] = [.claude]
    let steps = try onMainActor { () -> [SetupController.Step] in
        let controller = mac.controller()
        await controller.refresh()
        return (0..<3).map { _ in
            controller.goNext()
            return controller.step
        }
    }
    try expect(steps, equals: [.agents, .practice, .practice], "to the last step and no further")
    try expect(mac[\.attempts], equals: [], "only the main button connects")
}

func testAnOutdatedLookDoesNotReplaceAnAnswer() throws {
    let mac = FakeMac()
    mac[\.installed] = [.claude]
    let state = try onMainActor { () -> SetupAgent.State? in
        let controller = mac.controller()
        await controller.refresh()
        await controller.advance()
        // A look that starts before the agent is connected and ends after.
        let release = DispatchSemaphore(value: 0)
        let looking = TestCounter()
        mac[\.whileLooking] = { looking.increment(); release.wait() }
        let look = Task { await controller.refresh() }
        while looking.read() == 0 { await Task.yield() }
        await controller.advance()
        release.signal()
        await look.value
        return controller.state(of: .claude)
    }
    try expect(state, equals: .connected, "the result stands")
}

func testNothingMovesWhileConnectingNorAfterClosing() throws {
    let mac = FakeMac()
    mac[\.installed] = [.claude]
    let (during, after, shown) = try onMainActor { () -> ([String], [String], [Bool]) in
        let controller = mac.controller()
        var shown: [Bool] = []
        controller.showPractice = { shown.append($0 != nil) }
        await controller.refresh()
        await controller.advance()
        let release = DispatchSemaphore(value: 0)
        mac[\.whileConnecting] = { release.wait() }
        let connecting = Task { await controller.advance() }
        while mac[\.attempts].isEmpty { await Task.yield() }
        controller.goBack()
        controller.toggle(.claude)
        await controller.refresh()
        let during = ["\(controller.step)", controller.mainTitle, "\(controller.picked.count)"]
        controller.end()
        release.signal()
        await connecting.value
        return (during, ["\(controller.step)", "\(controller.state(of: .claude) == .connected)"], shown)
    }
    try expect(during, equals: ["agents", "Connecting…", "1"], "the step waits for the result")
    try expect(after, equals: ["notch", "true"], "closing keeps what was asked for and opens nothing")
    try expect(shown.contains(true), equals: false, "no practice session without a window")
}

func testThePracticeSessionFollowsTheLastStep() throws {
    let mac = FakeMac()
    let (shown, texts, light) = try onMainActor { () -> ([String], [String], [CGFloat]) in
        let controller = mac.controller()
        var shown: [String] = []
        controller.showPractice = { shown.append($0.map { "\($0.status)" } ?? "none") }
        var light = [controller.moonlight]
        controller.go(to: .agents)
        light.append(controller.moonlight)
        controller.practiceOpened()
        controller.go(to: .practice)
        light.append(controller.moonlight)
        var texts = [controller.heading, controller.mainTitle]
        controller.goBack()
        controller.go(to: .practice)
        controller.practiceOpened()
        controller.practiceOpened()
        light.append(controller.moonlight)
        // Done is done: there is no step to go back to.
        controller.goBack()
        controller.go(to: .notch)
        texts += [controller.heading, controller.mainTitle]
        controller.end()
        controller.begin()
        texts.append(controller.heading)
        return (shown, texts, light)
    }
    try expect(shown, equals: ["none", "needsAttention", "none", "needsAttention", "working", "none"], "in the notch only on that step")
    try expect(texts, equals: [
        "Try it: a session needs you", "Finish without trying", "You’re set", "Done", "Moonglade lives in your notch",
    ], "what the window says")
    try expect(light, equals: [0.13, 0.52, 0.9, 1], "the moon waxes to full")
}

func testAMacWithoutAgentsIsToldSo() throws {
    let mac = FakeMac()
    mac[\.installed] = []
    let (first, title, later) = try onMainActor { () -> (String, String, String) in
        let controller = mac.controller()
        await controller.refresh()
        await controller.advance()
        let first = (controller.explanation, controller.mainTitle)
        mac[\.installed] = [.pi]
        await controller.refresh()
        return (first.0, first.1, controller.mainTitle)
    }
    try expect(first.hasPrefix("None of these is on your Mac yet."), equals: true, first)
    try expect(title, equals: "Continue", "with nothing to connect")
    try expect(later, equals: "Connect 1 agent", "one installed meanwhile is offered")
}

func testTheMoonsShadeFollowsItsPhase() throws {
    // Points along the moon's equator, for a moon of radius 100.
    func isDark(_ x: CGFloat, lit: CGFloat) -> Bool {
        MoonPhase.shade(lit: lit, radius: 100).contains(CGPoint(x: x, y: 0))
    }
    try expect([-90, 0, 70, 80].map { isDark($0, lit: 0.13) }, equals: [true, true, true, false], "a crescent, lit on the right")
    try expect([-90, -5, 5, 90].map { isDark($0, lit: 0.5) }, equals: [true, true, false, false], "a half moon")
    try expect([-90, -70, 0, 90].map { isDark($0, lit: 0.9) }, equals: [true, false, false, false], "nearly full")
    try expect(MoonPhase.shade(lit: 0.13, radius: 100).contains(CGPoint(x: 90, y: 90)), equals: false, "never outside the disc")
}

// MARK: - The practice session

func testThePracticeSessionNeverLeavesMemory() throws {
    let root = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let repository = StateRepository(directoryURL: root.appendingPathComponent("state"))
    let real = AgentSession(
        tool: .codex, sessionID: "real", pid: getpid(), status: .working, cwd: "/tmp/project",
        startedAt: Date(), updatedAt: Date()
    )
    try repository.save(real)
    let names = root.appendingPathComponent("session-names.json")
    let store = StateStore(repository: repository, nameOverridesFileURL: names)
    var announced = 0
    store.onAttentionRaised = { _ in announced += 1 }
    try store.reload()

    let practice = try onMainActor { () -> AgentSession? in
        let controller = SetupController(system: DemoWorkspace.setupSystem())
        var shown: AgentSession?
        controller.showPractice = { shown = $0 }
        controller.go(to: .practice)
        return shown
    }.unwrap(or: "the last step shows one")
    var opened = 0
    store.showPractice(practice) { opened += 1 }
    try store.reload()

    try expect(store.listedSessions.map(\.id), equals: [practice.id, real.id], "the notch lists it")
    try expect(store.statusSummary, equals: SessionStatusSummary(sessions: [practice, real]), "and counts it")
    try expect(store.sessions.map(\.id), equals: [real.id], "everything else sees only the real one")
    try expect(announced, equals: 0, "no sound for a session that needs nobody")
    try expect(try repository.loadSessions().map(\.id), equals: [real.id], "it is not saved")
    try expect(FileManager.default.fileExists(atPath: names.path), equals: false, "nor named")

    try expect(store.openPractice(real), equals: false, "a real session goes to its terminal")
    try expect(opened, equals: 0, "and finishes no practice")
    try expect(store.openPractice(practice), equals: true, "the practice one is answered here")
    try expect(opened, equals: 1, "and says it was clicked")
    do {
        let outcome = try FocusService.focus(practice, in: FakeHostApplications([ghosttyHost, terminalHost]))
        throw TestFailure.expectation("it has an app to open: \(outcome)")
    } catch let error as FocusError {
        try expect(error, equals: .missingHost, "were it ever asked, focus has nowhere to go")
    }
    do {
        try TerminationService.terminate(practice)
        throw TestFailure.expectation("it was killed")
    } catch is TerminationError {}

    store.showPractice(nil)
    try expect(store.listedSessions.map(\.id), equals: [real.id], "it goes with the window")
    try expect(store.statusSummary, equals: SessionStatusSummary(sessions: [real]), "and so does its dot")
}

// MARK: - This Mac

/// `SetupSystem.live` over a temporary home and a made-up app bundle.
private func liveSystem(in root: URL) throws -> (system: SetupSystem, home: URL) {
    let home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let app = root.appendingPathComponent("Moonglade.app", isDirectory: true)
    try createFile("Contents/Info.plist", in: app, contents: """
    <plist version="1.0"><dict><key>CFBundleIdentifier</key><string>test.moonglade</string></dict></plist>
    """)
    try createFile("Contents/Resources/bin/moonglade", in: app, contents: "the bundled tool")
    let bundle = try Bundle(url: app).unwrap(or: "the app is a bundle")
    return (.live(bundle: bundle, homeDirectoryURL: home), home)
}

func testTheLiveSetupConnectsWithTheAppsOwnCommandLineTool() throws {
    let root = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let (system, home) = try liveSystem(in: root)
    try expect(system.connection(.pi), equals: .absent, "before")

    try expect(system.connect(.pi), equals: .connected(remark: nil), "nothing in the way")

    try expect(AgentIntegration.allCases.filter { system.connection($0) == .complete }, equals: [.pi], "connected, and only that one")
    try expect(
        try String(contentsOf: home.appendingPathComponent(".moonglade/bin/moonglade"), encoding: .utf8),
        equals: "the bundled tool",
        "the hooks run the tool the app ships"
    )
}

func testTheLiveSetupSaysWhatStandsInTheWay() throws {
    let root = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let (system, home) = try liveSystem(in: root)
    try createFile(".claude/settings.json", in: home, contents: "{")
    try createFile(".codex/config.toml", in: home, contents: "notify = [\"/opt/othertool/bin/othertool\"]\n")
    try createFile(".config/opencode/plugins/moonglade.js", in: home, contents: "// my own plugin\n")
    try createFile(".gemini/config/hooks.json", in: home, contents: "{ // mine\n}")
    try createFile(".gemini/antigravity-cli/settings.json", in: home, contents: "{ // mine\n}")
    let extensions = home.appendingPathComponent(".pi/agent/extensions")
    try FileManager.default.createDirectory(at: extensions, withIntermediateDirectories: true)
    try setPermissions(0o500, of: extensions)
    defer { try? setPermissions(0o700, of: extensions) }

    let expected: [(AgentIntegration, starts: String)] = [
        (.claude, "Claude: cannot update ~/.claude/settings.json: the file is not valid JSON"),
        (.codex, "Codex was not wired: ~/.codex/config.toml already sends notify to othertool"),
        (.opencode, "OpenCode: ~/.config/opencode/plugins/moonglade.js exists and is not managed by Moonglade"),
        (.antigravity, "Antigravity hooks were not wired: "),
        (.pi, "Pi: "),
    ]
    for (agent, starts) in expected {
        guard case let .failed(problem) = system.connect(agent) else {
            throw TestFailure.expectation("\(agent.name) has a problem")
        }
        try expect(problem.hasPrefix(starts), equals: true, problem)
        try expect(problem.hasSuffix("."), equals: true, "a whole sentence: \(problem)")
        try expect(problem.contains("Domain") || problem.contains(home.path), equals: false, "in words: \(problem)")
        try expect(system.connection(agent), equals: .absent, "\(agent.name) is not connected")
        if agent == .antigravity {
            try expect(problem.contains("\nThe Antigravity status line was not wired: "), equals: true, "both files: \(problem)")
        }
    }
}

func testTheLiveSetupConnectsAntigravityBesideTheUsersStatusLine() throws {
    let root = try makeSetupTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let (system, home) = try liveSystem(in: root)
    try createFile(".gemini/antigravity-cli/settings.json", in: home, contents: #"{"statusLine":{"command":"~/mine.sh"}}"#)

    guard case let .connected(remark?) = system.connect(.antigravity) else {
        throw TestFailure.expectation("connected, with something to say")
    }

    try expect(
        remark.hasPrefix("Antigravity permission prompts were not wired: ~/.gemini/antigravity-cli/settings.json already has"),
        equals: true,
        remark
    )
    try expect(remark.contains(home.path), equals: false, "in words: \(remark)")
    try expect(system.connection(.antigravity), equals: .partial, "and it is not offered again")
}

func testTheSetupPhotographIsTheLandingPagesOwn() throws {
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    try expect(
        try Data(contentsOf: repository.appendingPathComponent("Sources/MoongladeApp/Resources/hero-moonglade.webp")),
        equals: try Data(contentsOf: repository.appendingPathComponent("assets/hero-moonglade.webp")),
        "one photograph: copy assets/hero-moonglade.webp over the app's after changing it"
    )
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

func testTheSetupDemoShowsEveryTile() throws {
    let (before, failed, after) = try onMainActor { () -> ([String], [String], [String]) in
        let controller = SetupController(system: DemoWorkspace.setupSystem(), pace: .zero, settle: .zero)
        await controller.refresh()
        let before = controller.agents.map(\.spokenState)
        await controller.advance()
        await controller.advance()
        let failed = controller.agents.map(\.spokenState)
        await controller.advance()
        return (before, failed, controller.agents.map(\.spokenState))
    }
    try expect(before, equals: ["Picked", "Picked", "Connected", "Picked", "Not installed"], "at first")
    try expect(failed, equals: ["Connected", "Could not be connected", "Connected", "Connected", "Not installed"], "a failure to look at")
    try expect(after, equals: ["Connected", "Connected", "Connected", "Connected", "Not installed"], "and a way out of it")
}
