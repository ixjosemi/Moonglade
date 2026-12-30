import Foundation
import Darwin

import MoongladeCore

// Installer, uninstall and doctor: the configuration Moonglade writes into
// agent settings must survive a round trip byte for byte, refuse anything it
// cannot rewrite faithfully, and never write through a path that leaves home.

/// A temporary home inside its own root, so symlink targets can sit outside it.
private func makeInstallerTestHome() throws -> (root: URL, home: URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let home = root.appendingPathComponent("home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    return (root, home)
}

private func makeTestInstaller(home: URL) -> Installer {
    Installer(homeDirectoryURL: home, executableURL: Bundle.main.executableURL!)
}

private func writeFile(_ contents: String, to url: URL) throws {
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try Data(contents.utf8).write(to: url)
}

private func hookCommands(in settings: Data, event: String) throws -> [String] {
    let root = try JSONSerialization.jsonObject(with: settings) as? [String: Any]
    let hooks = root?["hooks"] as? [String: Any]
    let groups = hooks?[event] as? [[String: Any]] ?? []
    return groups.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
        .compactMap { $0["command"] as? String }
}

private func doctorCheck(_ title: String, home: URL) throws -> DoctorCheck {
    try InstallationDoctor(homeDirectoryURL: home).diagnose()
        .first { $0.title == title }
        .unwrap(or: "missing doctor check '\(title)'")
}

func testCLIPrintsUsageForHelpAndRejectsUnknownArguments() throws {
    for help in [["--help"], ["-h"], ["help"]] {
        try expect(try CLICommand.parse(arguments: help), equals: .help, "\(help) asks for help")
    }
    try expect(try CLICommand.parse(arguments: ["uninstall"]), equals: .uninstall, "uninstall")
    try expect(try CLICommand.parse(arguments: ["install"]), equals: .install(.agents(AgentIntegration.allCases)), "install")
    for invalid in [[], ["instal"], ["install", "--force"]] {
        do {
            _ = try CLICommand.parse(arguments: invalid)
            throw TestFailure.expectation("\(invalid) was accepted")
        } catch let error as CLIError {
            try expect("\(error)".contains("usage: moonglade"), equals: true, "error carries usage: \(error)")
        }
    }
    for command in ["install", "uninstall", "doctor", "debug"] {
        try expect(CLICommand.usage.contains(command), equals: true, "usage lists \(command)")
    }
}

func testExecutablePathIsResolvedThroughSymlinks() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = home.appendingPathComponent("real/moonglade")
    try writeFile("binary", to: binary)
    let link = home.appendingPathComponent("bin/moonglade")
    try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: binary)

    let resolved = try BundledResources.resolvedExecutableURL(atPath: link.path).unwrap(or: "unresolved")

    try expect(resolved.lastPathComponent, equals: "moonglade", "resolved name")
    try expect(resolved.deletingLastPathComponent().lastPathComponent, equals: "real", "a PATH symlink resolves to the binary")
    try expect(
        BundledResources.resolvedExecutableURL(atPath: home.appendingPathComponent("missing").path),
        equals: nil,
        "a missing executable does not resolve"
    )
}

func testClaudeSettingsRemovalKeepsUserHooksThatShareAGroup() throws {
    let hookCommand = "/tmp/claude-hook.sh"
    let installed = try ClaudeSettingsMerger.merge(settingsData: Data("{}".utf8), hookCommand: hookCommand)
    var root = try JSONSerialization.jsonObject(with: installed) as? [String: Any] ?? [:]
    var hooks = root["hooks"] as? [String: Any] ?? [:]
    var stopGroups = hooks["Stop"] as? [[String: Any]] ?? []
    var sharedHooks = stopGroups[0]["hooks"] as? [[String: Any]] ?? []
    sharedHooks.append(["type": "command", "command": "mine"])
    stopGroups[0]["hooks"] = sharedHooks
    hooks["Stop"] = stopGroups
    root["hooks"] = hooks

    let removed = try ClaudeSettingsMerger.remove(
        settingsData: try JSONSerialization.data(withJSONObject: root),
        hookCommand: hookCommand
    )

    try expect(try hookCommands(in: removed, event: "Stop"), equals: ["mine"], "the shared group keeps the user hook")
    try expect(try hookCommands(in: removed, event: "SessionStart"), equals: [], "groups emptied by removal are dropped")
}

func testClaudeSettingsRefuseDuplicateKeys() throws {
    let duplicated = [
        #"{"model":"sonnet","model":"opus"}"#,
        #"{"hooks":{"Stop":[]},"hooks":{"Stop":[]}}"#,
        #"{"hooks":{"Stop":[{"hooks":[],"matcher":"a","matcher":"b"}]}}"#,
        #"{"model":"sonnet","\u006dodel":"opus"}"#,
    ]
    for settings in duplicated {
        for operation in ["merge", "remove"] {
            do {
                if operation == "merge" {
                    _ = try ClaudeSettingsMerger.merge(settingsData: Data(settings.utf8), hookCommand: "/tmp/hook.sh")
                } else {
                    _ = try ClaudeSettingsMerger.remove(settingsData: Data(settings.utf8), hookCommand: "/tmp/hook.sh")
                }
                throw TestFailure.expectation("\(operation) accepted duplicate keys in \(settings)")
            } catch let error as SettingsFileError {
                let namesKey = ["model", "hooks", "matcher"].contains { error.reason.contains($0) }
                try expect(namesKey, equals: true, "reason names the key: \(error.reason)")
            }
        }
    }
    // The same key in different objects, or as a string value, is not a duplicate.
    _ = try ClaudeSettingsMerger.merge(
        settingsData: Data(#"{"env":{"env":"x"},"a":"a","b":["a","a"]}"#.utf8),
        hookCommand: "/tmp/hook.sh"
    )
}

func testClaudeSettingsExplainWhyTheyAreInvalid() throws {
    for (settings, fragment) in [("", "JSON"), ("{", "JSON"), ("[]", "object"), (#"{"hooks":[]}"#, "hooks")] {
        do {
            _ = try ClaudeSettingsMerger.merge(settingsData: Data(settings.utf8), hookCommand: "/tmp/hook.sh")
            throw TestFailure.expectation("merge accepted \(settings)")
        } catch let error as SettingsFileError {
            try expect(error.reason.contains(fragment), equals: true, "reason for '\(settings)': \(error.reason)")
        }
    }
}

func testClaudeSettingsQuoteAQuoteFollowedByACombiningMark() throws {
    let merged = try ClaudeSettingsMerger.merge(
        settingsData: Data("{}".utf8),
        hookCommand: "/Users/a'\u{301}b/claude-hook.sh"
    )
    try expect(
        try hookCommands(in: merged, event: "Stop").first,
        equals: "'/Users/a'\\''\u{301}b/claude-hook.sh' 'Stop'",
        "a quote that starts a grapheme cluster is still escaped"
    )
}

func testClaudeSettingsAreWrittenWithoutEscapedSlashes() throws {
    let merged = try ClaudeSettingsMerger.merge(
        settingsData: Data(#"{"statusLine":"~/.claude/statusline.sh"}"#.utf8),
        hookCommand: "/tmp/claude-hook.sh"
    )
    let text = String(decoding: merged, as: UTF8.self)
    try expect(text.contains("\\/"), equals: false, "slashes are not escaped: \(text)")
}

func testInstallRefusesDuplicateKeySettingsBeforeWritingAnything() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let settingsURL = home.appendingPathComponent(".claude/settings.json")
    let original = #"{"hooks":{},"hooks":{"Stop":[{"hooks":[{"type":"command","command":"mine"}]}]}}"#
    try writeFile(original, to: settingsURL)

    do {
        try makeTestInstaller(home: home).install()
        throw TestFailure.expectation("install accepted settings with a duplicate key")
    } catch let error as InstallationError {
        guard case let .invalidClaudeSettings(path, reason) = error else {
            throw TestFailure.expectation("unexpected error \(error)")
        }
        try expect(path, equals: settingsURL.path, "error names the settings file")
        try expect(reason.contains("hooks"), equals: true, "error names the duplicate key")
        try expect("\(error)".contains(settingsURL.path), equals: true, "description names the file")
    }
    try expect(String(decoding: try Data(contentsOf: settingsURL), as: UTF8.self), equals: original, "settings untouched")
    try expect(
        FileManager.default.fileExists(atPath: home.appendingPathComponent(".moonglade").path),
        equals: false,
        "nothing installed"
    )
}

func testInstallRefusesANonUTF8CodexConfigBeforeWritingAnything() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let configURL = home.appendingPathComponent(".codex/config.toml")
    try FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([0x6d, 0x3d, 0xff, 0xfe, 0x0a]).write(to: configURL)

    do {
        try makeTestInstaller(home: home).install()
        throw TestFailure.expectation("install accepted a non-UTF-8 Codex config")
    } catch let error as InstallationError {
        guard case let .invalidCodexConfig(path, _) = error else {
            throw TestFailure.expectation("unexpected error \(error)")
        }
        try expect(path, equals: configURL.path, "error names the Codex config")
    }
    for partial in [".claude/settings.json", ".config/opencode/plugins/moonglade.js", ".moonglade"] {
        try expect(
            FileManager.default.fileExists(atPath: home.appendingPathComponent(partial).path),
            equals: false,
            "\(partial) is not written by a refused install"
        )
    }
}

func testReinstallingLeavesUserFormattedConfigurationByteIdentical() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let installer = makeTestInstaller(home: home)
    try installer.install()
    let settingsURL = home.appendingPathComponent(".claude/settings.json")
    let configURL = home.appendingPathComponent(".codex/config.toml")
    // Claude Code rewrites its settings in its own style; a reinstall that
    // finds the hooks present must leave that style alone.
    let restyled = try JSONSerialization.data(
        withJSONObject: try JSONSerialization.jsonObject(with: try Data(contentsOf: settingsURL)),
        options: [.withoutEscapingSlashes]
    )
    try restyled.write(to: settingsURL)
    let configBefore = try Data(contentsOf: configURL)

    try installer.install()

    try expect(try Data(contentsOf: settingsURL), equals: restyled, "settings bytes after a no-op install")
    try expect(try Data(contentsOf: configURL), equals: configBefore, "Codex config bytes after a no-op install")
}

func testUninstallRemovesOnlyWhatInstallAdded() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let settingsURL = home.appendingPathComponent(".claude/settings.json")
    let configURL = home.appendingPathComponent(".codex/config.toml")
    let pluginURL = home.appendingPathComponent(".config/opencode/plugins/moonglade.js")
    let extensionURL = home.appendingPathComponent(".pi/agent/extensions/moonglade.ts")
    let userConfig = "model = \"gpt-5\"\n\n[profiles.fast]\nmodel = \"gpt-5-mini\"\n"
    try writeFile(#"{"theme":"dark","hooks":{"Stop":[{"hooks":[{"type":"command","command":"separate"}]}]}}"#, to: settingsURL)
    try writeFile(userConfig, to: configURL)
    let installer = makeTestInstaller(home: home)
    try installer.install()

    // The user adds a hook into the group Moonglade created, and replaces the
    // OpenCode plugin with one of their own.
    var settings = try JSONSerialization.jsonObject(with: try Data(contentsOf: settingsURL)) as? [String: Any] ?? [:]
    var hooks = settings["hooks"] as? [String: Any] ?? [:]
    var stopGroups = hooks["Stop"] as? [[String: Any]] ?? []
    let moongladeGroup = try stopGroups.firstIndex { group in
        (group["hooks"] as? [[String: Any]] ?? []).contains {
            ($0["command"] as? String)?.contains("claude-hook.sh") == true
        }
    }.unwrap(or: "Moonglade Stop group")
    stopGroups[moongladeGroup]["hooks"] = (stopGroups[moongladeGroup]["hooks"] as? [[String: Any]] ?? [])
        + [["type": "command", "command": "shared"]]
    hooks["Stop"] = stopGroups
    settings["hooks"] = hooks
    try JSONSerialization.data(withJSONObject: settings).write(to: settingsURL)
    let userPlugin = "export const Mine = async () => ({});\n"
    try Data(userPlugin.utf8).write(to: pluginURL)

    try installer.uninstall()

    let remaining = try Data(contentsOf: settingsURL)
    try expect(Set(try hookCommands(in: remaining, event: "Stop")), equals: ["separate", "shared"], "user Stop hooks survive")
    try expect(String(decoding: remaining, as: UTF8.self).contains("claude-hook.sh"), equals: false, "no Moonglade hook remains")
    let theme = (try JSONSerialization.jsonObject(with: remaining) as? [String: Any])?["theme"] as? String
    try expect(theme, equals: "dark", "unrelated settings survive")
    try expect(try String(contentsOf: configURL, encoding: .utf8), equals: userConfig, "Codex config returns to the user's bytes")
    try expect(try String(contentsOf: pluginURL, encoding: .utf8), equals: userPlugin, "an unmarked user plugin survives")
    try expect(FileManager.default.fileExists(atPath: extensionURL.path), equals: false, "the Pi extension is removed")
    try expect(
        FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude/settings.json.moonglade-backup").path),
        equals: true,
        "the settings backup is kept"
    )
    try expect(
        FileManager.default.fileExists(atPath: home.appendingPathComponent(".moonglade").path),
        equals: false,
        "~/.moonglade is gone"
    )
}

private func hookGroups(in settings: Data, event: String) throws -> [[String: Any]] {
    let root = try JSONSerialization.jsonObject(with: settings) as? [String: Any]
    return (root?["hooks"] as? [String: Any])?[event] as? [[String: Any]] ?? []
}

/// Settings from a release that predates the permission prompt hooks, with
/// the user's own hooks on both events.
private func settingsBeforePermissionPrompts(hookCommand: String) throws -> Data {
    let current = try ClaudeSettingsMerger.merge(settingsData: Data("{}".utf8), hookCommand: hookCommand)
    var root = try JSONSerialization.jsonObject(with: current) as? [String: Any] ?? [:]
    var hooks = root["hooks"] as? [String: Any] ?? [:]
    hooks["PermissionRequest"] = [
        ["matcher": "Bash", "hooks": [["type": "command", "command": "first", "timeout": 5]]],
        ["hooks": [["type": "command", "command": "second"]]],
    ]
    hooks["PostToolUseFailure"] = [["matcher": "Edit", "hooks": [["type": "command", "command": "mine"]]]]
    root["hooks"] = hooks
    return try JSONSerialization.data(withJSONObject: root)
}

func testClaudeSettingsGiveThePermissionRequestHookAnHour() throws {
    let merged = try ClaudeSettingsMerger.merge(settingsData: Data("{}".utf8), hookCommand: "/tmp/claude-hook.sh")

    let groups = try hookGroups(in: merged, event: "PermissionRequest")

    try expect(groups as NSArray, equals: [
        ["hooks": [["type": "command", "command": "'/tmp/claude-hook.sh' 'PermissionRequest'", "timeout": 3600]]],
    ] as NSArray, "one group, every tool, waiting an hour")
}

func testClaudeSettingsGiveOnlyThePermissionRequestHookATimeout() throws {
    let merged = try ClaudeSettingsMerger.merge(settingsData: Data("{}".utf8), hookCommand: "/tmp/claude-hook.sh")
    let root = try JSONSerialization.jsonObject(with: merged) as? [String: Any]
    let events = (root?["hooks"] as? [String: Any] ?? [:]).keys

    let timed = try events.filter { event in
        try hookGroups(in: merged, event: event)
            .flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
            .contains { $0["timeout"] != nil }
    }

    try expect(timed, equals: ["PermissionRequest"], "events with a timeout")
}

func testClaudeSettingsRegisterPostToolUseFailure() throws {
    let merged = try ClaudeSettingsMerger.merge(settingsData: Data("{}".utf8), hookCommand: "/tmp/claude-hook.sh")

    let groups = try hookGroups(in: merged, event: "PostToolUseFailure")

    try expect(groups as NSArray, equals: [
        ["hooks": [["type": "command", "command": "'/tmp/claude-hook.sh' 'PostToolUseFailure'"]]],
    ] as NSArray, "one group for every tool")
}

func testClaudeSettingsUpgradeAppendsOnlyTheMissingHooks() throws {
    let hookCommand = "/tmp/claude-hook.sh"
    let older = try settingsBeforePermissionPrompts(hookCommand: hookCommand)

    let upgraded = try ClaudeSettingsMerger.merge(settingsData: older, hookCommand: hookCommand)

    let root = try JSONSerialization.jsonObject(with: upgraded) as? [String: Any]
    for event in (root?["hooks"] as? [String: Any] ?? [:]).keys {
        let before = try hookGroups(in: older, event: event)
        let after = try hookGroups(in: upgraded, event: event)
        let added = ["PermissionRequest", "PostToolUseFailure"].contains(event) ? 1 : 0
        try expect(after.count, equals: before.count + added, "\(event) group count")
        try expect(Array(after.prefix(before.count)) as NSArray, equals: before as NSArray, "\(event) keeps what it had, in order")
    }
}

func testClaudeSettingsRemovalRestoresTheUsersPermissionHooks() throws {
    let hookCommand = "/tmp/claude-hook.sh"
    let older = try settingsBeforePermissionPrompts(hookCommand: hookCommand)
    let upgraded = try ClaudeSettingsMerger.merge(settingsData: older, hookCommand: hookCommand)

    let removed = try ClaudeSettingsMerger.remove(settingsData: upgraded, hookCommand: hookCommand)

    for event in ["PermissionRequest", "PostToolUseFailure"] {
        try expect(
            try hookGroups(in: removed, event: event) as NSArray,
            equals: try hookGroups(in: older, event: event) as NSArray,
            "\(event) returns to the user's groups"
        )
    }
}

func testReinstallingKeepsAnEditedPermissionTimeout() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let settingsURL = home.appendingPathComponent(".claude/settings.json")
    let installer = makeTestInstaller(home: home)
    try installer.install()
    let installed = try String(contentsOf: settingsURL, encoding: .utf8)
    let edited = installed.replacingOccurrences(of: "3600", with: "120")
    try expect(edited == installed, equals: false, "the timeout is there to edit")
    try Data(edited.utf8).write(to: settingsURL)

    try installer.install()

    try expect(try String(contentsOf: settingsURL, encoding: .utf8), equals: edited, "settings bytes")
}

func testDoctorReportsAnInstallThatPredatesThePermissionHooks() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    try makeTestInstaller(home: home).install()
    try expect(try doctorCheck("Claude Code hooks", home: home).passed, equals: true, "a current install passes")
    let script = home.appendingPathComponent(".moonglade/bin/claude-hook.sh").path
    try settingsBeforePermissionPrompts(hookCommand: script)
        .write(to: home.appendingPathComponent(".claude/settings.json"))

    let claude = try doctorCheck("Claude Code hooks", home: home)

    try expect(claude.passed, equals: false, "missing permission hooks fail the check: \(claude.detail)")
}

/// What 0.7.0 registered: everything but the subagent hooks.
func testReinstallingOverAnOlderInstallAddsTheSubagentHooks() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let settingsURL = home.appendingPathComponent(".claude/settings.json")
    let installer = makeTestInstaller(home: home)
    try installer.install()
    let current = try Data(contentsOf: settingsURL)
    var settings = try JSONSerialization.jsonObject(with: current) as? [String: Any] ?? [:]
    var hooks = settings["hooks"] as? [String: Any] ?? [:]
    hooks["SubagentStart"] = nil
    hooks["SubagentStop"] = [["matcher": "Explore", "hooks": [["type": "command", "command": "mine"]]]]
    try expect(hooks.count, equals: 10, "the nine hooks of 0.7.0 and one of the user's")
    settings["hooks"] = hooks
    try JSONSerialization.data(withJSONObject: settings).write(to: settingsURL)
    try expect(try doctorCheck("Claude Code hooks", home: home).passed, equals: false, "doctor asks for a reinstall")

    try installer.install()

    let upgraded = try Data(contentsOf: settingsURL)
    let script = home.appendingPathComponent(".moonglade/bin/claude-hook.sh").path
    try expect(try hookCommands(in: upgraded, event: "SubagentStart"), equals: ["'\(script)' 'SubagentStart'"], "added")
    try expect(
        try hookCommands(in: upgraded, event: "SubagentStop"),
        equals: ["mine", "'\(script)' 'SubagentStop'"],
        "added after the user's own"
    )
    try expect(try doctorCheck("Claude Code hooks", home: home).passed, equals: true, "doctor is satisfied")

    try installer.uninstall()
    let removed = try Data(contentsOf: settingsURL)
    try expect(try hookCommands(in: removed, event: "SubagentStart"), equals: [], "removed")
    try expect(try hookCommands(in: removed, event: "SubagentStop"), equals: ["mine"], "the user's own stays")
}

/// A crash can leave the permission socket behind, and it is neither a file
/// nor a directory.
func testUninstallRemovesALeftoverPermissionSocket() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let installer = makeTestInstaller(home: home)
    try installer.install()
    try createTestSocketFile(at: home.appendingPathComponent(".moonglade/permission.sock"))

    try installer.uninstall()

    try expect(
        FileManager.default.fileExists(atPath: home.appendingPathComponent(".moonglade").path),
        equals: false,
        "~/.moonglade is gone"
    )
}

func testUninstallRemovesTheClaudeUsageLimits() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let installer = makeTestInstaller(home: home)
    try installer.install()
    let moonglade = home.appendingPathComponent(".moonglade")
    try ClaudeUsageLimits(moongladeDirectoryURL: moonglade).startKeeping()
    try writeFile("{}", to: moonglade.appendingPathComponent("usage/claude.json"))

    try installer.uninstall()

    try expect(FileManager.default.fileExists(atPath: moonglade.path), equals: false, "~/.moonglade is gone")
}

func testConnectingTheClaudeStatusLineIsUndoneByUninstall() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let installer = makeTestInstaller(home: home)
    let settings = home.appendingPathComponent(".claude/settings.json")
    try writeFile(#"{"statusLine":{"command":"~/line.sh","type":"command"}}"#, to: settings)
    do {
        try installer.connectClaudeStatusLine()
        throw TestFailure.expectation("without the command line tool there is nothing to connect to")
    } catch InstallationError.integrationsNotInstalled {}

    try installer.install()
    try expect(installer.isClaudeStatusLineConnected(), equals: false, "installing does not take the status line")
    try installer.connectClaudeStatusLine()
    try expect(installer.isClaudeStatusLineConnected(), equals: true, "connected on request")
    let connected = try Data(contentsOf: settings)
    try installer.connectClaudeStatusLine()
    try expect(Data(contentsOf: settings), equals: connected, "connecting twice adds nothing")

    try installer.disconnectClaudeStatusLine()
    try expect(installer.isClaudeStatusLineConnected(), equals: false, "and disconnected")
    try installer.connectClaudeStatusLine()
    try installer.uninstall()
    let left = try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any]
    try expect((left?["statusLine"] as? [String: Any])?["command"] as? String, equals: "~/line.sh", "the user's own is back")
}

func testSettingsKnowWhetherClaudeStillReachesMoonglade() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let installer = makeTestInstaller(home: home)
    let settings = home.appendingPathComponent(".claude/settings.json")
    try installer.install()
    let own = #"{"statusLine":{"command":"date","type":"command"}}"#
    try writeFile(own, to: settings)
    let now = Date()
    func reports(hoursAgo: Double) -> [UsageLimitReport] {
        [UsageLimitReport(tool: .claude, observedAt: now.addingTimeInterval(-hoursAgo * 3_600), windows: [
            UsageLimitWindow(period: .week, usedPercentage: 40, resetsAt: now.addingTimeInterval(86_400)),
        ])]
    }
    let seen = try MainActor.assumeIsolated { () -> [ClaudeStatusLineController.Connection] in
        let controller = ClaudeStatusLineController(installer: installer)
        controller.limitsAreShown(true)
        var seen = [
            controller.connection(reports: [], now: now),
            controller.connection(reports: reports(hoursAgo: 1), now: now),
        ]
        controller.connect()
        seen += [controller.connection(reports: [], now: now), controller.connection(reports: reports(hoursAgo: 72), now: now)]
        // Something else took the status line, and the week's figures are
        // still there.
        try writeFile(own, to: settings)
        controller.refresh()
        seen.append(controller.connection(reports: reports(hoursAgo: 72), now: now))
        controller.connect()
        controller.limitsAreShown(false)
        return seen + [controller.connection(reports: nil, now: now)]
    }
    try expect(seen, equals: [.missing, .reporting, .waiting, .reporting, .missing, .missing],
               "nothing, the user's own script, connected, with figures, replaced, and off")
    let left = try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any]
    try expect((left?["statusLine"] as? [String: Any])?["command"] as? String, equals: "date", "off puts the user's own back")
}

func testAChangedClaudeStatusLineIsLeftToTheUser() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let installer = makeTestInstaller(home: home)
    let settings = home.appendingPathComponent(".claude/settings.json")
    try installer.install()
    try writeFile(#"{"statusLine":{"command":"date","type":"command"}}"#, to: settings)
    try installer.connectClaudeStatusLine()
    var object = try (JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any]).unwrap(or: "no settings")
    let command = try ((object["statusLine"] as? [String: Any])?["command"] as? String).unwrap(or: "no command")
    object["statusLine"] = ["type": "command", "command": command + " | head -1"]
    let edited = try JSONSerialization.data(withJSONObject: object)
    try edited.write(to: settings)
    do {
        try installer.disconnectClaudeStatusLine()
        throw TestFailure.expectation("a command that cannot be put back is said, not skipped")
    } catch InstallationError.invalidClaudeSettings {}
    try expect(Data(contentsOf: settings), equals: edited, "and is not touched")
    let notices = try installer.uninstall()
    try expect(notices.count, equals: 1, "uninstalling says so too: \(notices)")
    try expect(notices.first?.contains(".claude/settings.json") ?? false, equals: true, "and names the file: \(notices)")

    for unknown in [#"{"statusLine":null}"#, #"{"statusLine":{"type":"command"}}"#] {
        try writeFile(unknown, to: settings)
        try installer.install()
        try installer.disconnectClaudeStatusLine()
        try expect(installer.isClaudeStatusLineConnected(), equals: false, "nor is it an error to someone who never connected: \(unknown)")
        do {
            try installer.connectClaudeStatusLine()
            throw TestFailure.expectation("connecting replaced \(unknown)")
        } catch InstallationError.invalidClaudeSettings {}
        try expect(installer.uninstall(), equals: [], "nothing of Moonglade's is left: \(unknown)")
        try expect(FileManager.default.fileExists(atPath: home.appendingPathComponent(".moonglade").path), equals: false,
                   "a status line that is not understood does not stop an uninstall: \(unknown)")
    }
}

func testUninstallLeavesConfigurationWithoutMoongladeUntouched() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let settingsURL = home.appendingPathComponent(".claude/settings.json")
    let configURL = home.appendingPathComponent(".codex/config.toml")
    try writeFile("{ \"theme\": \"dark\" }\n", to: settingsURL)
    try writeFile("model = \"gpt-5\"\n", to: configURL)
    for url in [settingsURL, configURL] {
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    }

    try makeTestInstaller(home: home).uninstall()

    try expect(try String(contentsOf: settingsURL, encoding: .utf8), equals: "{ \"theme\": \"dark\" }\n", "settings bytes")
    try expect(try String(contentsOf: configURL, encoding: .utf8), equals: "model = \"gpt-5\"\n", "Codex config bytes")
    for url in [settingsURL, configURL] {
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        try expect(mode?.intValue, equals: 0o644, "\(url.lastPathComponent) is not rewritten")
    }
}

func testCodexNotifyInsideATableDoesNotBlockTheRootNotify() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let configURL = home.appendingPathComponent(".codex/config.toml")
    let userConfig = "model = \"gpt-5\"\n\n[mcp_servers.foo.env]\nnotify = \"1\"\n"
    try writeFile(userConfig, to: configURL)

    let notices = try makeTestInstaller(home: home).install()

    let config = try String(contentsOf: configURL, encoding: .utf8)
    try expect(config.hasPrefix("notify = ["), equals: true, "root notify is added: \(config)")
    try expect(config.hasSuffix(userConfig), equals: true, "user config preserved")
    try expect(notices, equals: [], "nothing was skipped")
    let codex = try doctorCheck("Codex notify", home: home)
    try expect(codex.passed, equals: true, "doctor reads the root notify: \(codex.detail)")
}

func testCodexNotifyBelowAMultiLineArrayIsStillInTheRootTable() throws {
    let config = "targets = [\n  [\"a\"],\n]\nnotify = [\"/opt/other\"]\n[table]\nnotify = 1\n"
    try expect(
        CodexConfigMerger.rootNotifyValue(in: config),
        equals: "[\"/opt/other\"]",
        "a line starting with [ inside a value is not a table header"
    )
    try expect(
        CodexConfigMerger.rootNotifyValue(in: "# notify = 1\n[t]\nnotify = [\"x\"]\n"),
        equals: nil,
        "comments and table keys are not the root notify"
    )
    try expect(
        CodexConfigMerger.rootNotifyValue(in: "s = \"\"\"\n[not.a.table]\n\"\"\"\nnotify = 2\n"),
        equals: "2",
        "a multi-line string does not end the root table"
    )
}

func testInstallSaysSoWhenItKeepsAForeignCodexNotify() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let configURL = home.appendingPathComponent(".codex/config.toml")
    let foreign = "notify = [\"/opt/othertool/bin/othertool\"]\n"
    try writeFile(foreign, to: configURL)

    let notices = try makeTestInstaller(home: home).install()

    try expect(try String(contentsOf: configURL, encoding: .utf8), equals: foreign, "a foreign notify is kept")
    try expect(notices.count, equals: 1, "one notice: \(notices)")
    try expect(notices.first?.contains("othertool") ?? false, equals: true, "the notice names the owner: \(notices)")
    try expect(notices.first?.contains("codex-notify.sh") ?? false, equals: true, "the notice names our script: \(notices)")

    try FileManager.default.removeItem(at: configURL)
    let installer = makeTestInstaller(home: home)
    try installer.install()
    try expect(try installer.install(), equals: [], "our own notify is not reported")
}

func testInstallRefusesSymlinksThatLeaveHome() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let outsideSettings = root.appendingPathComponent("outside/settings.json")
    let settingsLink = home.appendingPathComponent(".claude/settings.json")
    try writeFile("{}", to: outsideSettings)
    try FileManager.default.createDirectory(at: settingsLink.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: settingsLink, withDestinationURL: outsideSettings)

    do {
        try makeTestInstaller(home: home).install()
        throw TestFailure.expectation("install wrote through a settings link that leaves home")
    } catch let error as InstallationError {
        try expect(error, equals: .unsafeInstallationPath(settingsLink.path), "settings link refused")
    }
    try expect(String(decoding: try Data(contentsOf: outsideSettings), as: UTF8.self), equals: "{}", "outside file untouched")

    try FileManager.default.removeItem(at: settingsLink.deletingLastPathComponent())
    let outsidePlugins = root.appendingPathComponent("outside/plugins")
    let pluginsLink = home.appendingPathComponent(".config/opencode/plugins")
    try FileManager.default.createDirectory(at: outsidePlugins, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: pluginsLink.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: pluginsLink, withDestinationURL: outsidePlugins)

    do {
        try makeTestInstaller(home: home).install()
        throw TestFailure.expectation("install wrote through a plugins link that leaves home")
    } catch let error as InstallationError {
        try expect(error, equals: .unsafeInstallationPath(pluginsLink.path), "plugins link refused")
    }
    try expect(try FileManager.default.contentsOfDirectory(atPath: outsidePlugins.path), equals: [], "outside directory untouched")
}

func testInstallRefusesSymlinkedBinAndStateDirectories() throws {
    for name in ["bin", "state"] {
        let (root, home) = try makeInstallerTestHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let redirected = home.appendingPathComponent("redirected")
        let link = home.appendingPathComponent(".moonglade/\(name)")
        try FileManager.default.createDirectory(at: redirected, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: redirected)

        do {
            try makeTestInstaller(home: home).install()
            throw TestFailure.expectation("install followed a symlinked ~/.moonglade/\(name)")
        } catch let error as InstallationError {
            try expect(error, equals: .unsafeInstallationPath(link.path), "\(name) link refused")
        }
        try expect(try FileManager.default.contentsOfDirectory(atPath: redirected.path), equals: [], "\(name) target untouched")
    }
}

func testInstallationErrorsDescribeThePathAndTheFix() throws {
    let cases: [(InstallationError, String)] = [
        (.invalidClaudeSettings(path: "/h/.claude/settings.json", reason: "duplicate key \"hooks\""), "/h/.claude/settings.json"),
        (.invalidCodexConfig(path: "/h/.codex/config.toml", reason: "not valid UTF-8"), "/h/.codex/config.toml"),
        (.unsafeInstallationPath("/h/.moonglade/bin"), "/h/.moonglade/bin"),
        (.existingIntegrationFile("/h/.pi/agent/extensions/moonglade.ts"), "/h/.pi/agent/extensions/moonglade.ts"),
    ]
    for (error, path) in cases {
        let description = "\(error)"
        try expect(description.contains(path), equals: true, "description names the path: \(description)")
        try expect(description.hasPrefix("invalid") || description.hasPrefix("unsafe") || description.hasPrefix("existing"), equals: false, "description is prose: \(description)")
    }
    let missing = "\(ResourceError.bundleMissing(searched: ["/x"]))"
    try expect(
        missing.contains("/Applications/Moonglade.app/Contents/Resources/bin/moonglade install"),
        equals: true,
        "recovery points at the bundled CLI: \(missing)"
    )
}

func testDoctorDistinguishesInvalidSettingsFromMissingHooks() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    try makeTestInstaller(home: home).install()
    try Data("{".utf8).write(to: home.appendingPathComponent(".claude/settings.json"))

    let claude = try doctorCheck("Claude Code hooks", home: home)

    try expect(claude.passed, equals: false, "invalid settings fail")
    try expect(claude.detail.contains("not valid"), equals: true, "detail says the file is invalid: \(claude.detail)")
    try expect(claude.detail.contains("hooks missing"), equals: false, "detail does not claim hooks are missing")
}

func testDoctorReportsUnreadableStateDocuments() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    try makeTestInstaller(home: home).install()
    try expect(try doctorCheck("state documents", home: home).passed, equals: true, "an empty state directory is healthy")
    try Data("not json".utf8).write(to: home.appendingPathComponent(".moonglade/state/claude-broken.json"))

    let documents = try doctorCheck("state documents", home: home)

    try expect(documents.passed, equals: false, "an unreadable document fails")
    try expect(documents.detail.contains("claude-broken.json"), equals: true, "detail names the document: \(documents.detail)")
}

func testDoctorPointsRecoveryAtTheBundledCLI() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }

    let failing = InstallationDoctor(homeDirectoryURL: home).diagnose().filter { !$0.passed }

    try expect(failing.isEmpty, equals: false, "an empty home fails")
    for check in failing where check.detail.contains("moonglade install") {
        try expect(
            check.detail.contains("/Applications/Moonglade.app/Contents/Resources/bin/moonglade install"),
            equals: true,
            "\(check.title) names the bundled CLI: \(check.detail)"
        )
    }
}

func testInstallRefusesDanglingConfigLinksBeforeWritingAnything() throws {
    for relativePath in [".claude/settings.json", ".codex/config.toml"] {
        let (root, home) = try makeInstallerTestHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let link = home.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: home.appendingPathComponent("dotfiles/missing"))

        do {
            try makeTestInstaller(home: home).install()
            throw TestFailure.expectation("install followed a dangling \(relativePath) link")
        } catch let error as InstallationError {
            try expect(error, equals: .unsafeInstallationPath(link.path), "\(relativePath) link refused")
        }
        try expect(
            FileManager.default.fileExists(atPath: home.appendingPathComponent(".moonglade").path),
            equals: false,
            "a refused \(relativePath) leaves nothing installed"
        )
    }
}

func testCodexNotifyInsideARootMultiLineStringIsNotTheRootNotify() throws {
    for quote in ["\"\"\"", "'''"] {
        let config = "description = \(quote)\nnotify = 1\n\(quote)\nmodel = \"gpt-5\"\n"
        try expect(
            CodexConfigMerger.rootNotifyValue(in: config),
            equals: nil,
            "a notify line inside a \(quote) string is content, not a key"
        )
    }
    try expect(
        CodexConfigMerger.rootNotifyValue(in: "a = [\n  1,\n]\n  notify = [\"x\"]\n"),
        equals: "[\"x\"]",
        "an indented root key after a value is still found"
    )
}

func testCodexNotifyEscapesAQuoteACombiningMarkFollows() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let home = root.appendingPathComponent("a\"\u{301}b")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)

    try makeTestInstaller(home: home).install()

    let config = try String(contentsOf: home.appendingPathComponent(".codex/config.toml"), encoding: .utf8)
    try expect(
        config.contains("/a\\\"\u{301}b/"),
        equals: true,
        "the quote is escaped even though a combining mark fuses with it: \(config)"
    )
}

private func jsonObject(at url: URL) throws -> [String: Any] {
    try (JSONSerialization.jsonObject(with: try Data(contentsOf: url)) as? [String: Any]).unwrap(or: "\(url.path) is not a JSON object")
}

func testInstallWiresAntigravityHooksAndStatusLine() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }

    let notices = try makeTestInstaller(home: home).install()

    try expect(notices, equals: [], "nothing was skipped")
    let hookScript = home.appendingPathComponent(".moonglade/bin/antigravity-hook.sh").path
    let entry = try (jsonObject(at: home.appendingPathComponent(".gemini/config/hooks.json"))["moonglade"] as? [String: Any])
        .unwrap(or: "no moonglade hook entry")
    try expect(entry.keys.sorted(), equals: ["PreInvocation", "PreToolUse", "Stop"], "hooked events")
    let stop = (entry["Stop"] as? [[String: Any]])?.first
    try expect(stop?["command"] as? String, equals: "'\(hookScript)' 'Stop'", "the command is quoted for the shell")
    try expect(stop?["timeout"] as? Int, equals: 5, "a hook that hangs holds the agent up no longer than this")
    let question = (entry["PreToolUse"] as? [[String: Any]])?.first
    try expect(question?["matcher"] as? String, equals: "ask_question", "only the question tool is hooked")
    let statusLine = try (jsonObject(at: home.appendingPathComponent(".gemini/antigravity-cli/settings.json"))["statusLine"] as? [String: Any])
        .unwrap(or: "no statusLine")
    try expect(
        statusLine["command"] as? String,
        equals: "'\(home.appendingPathComponent(".moonglade/bin/antigravity-statusline.sh").path)'",
        "status line command"
    )
    try expect(statusLine["stack_with_default"] as? Bool, equals: true, "the built-in status line stays visible")
    for script in ["antigravity-hook.sh", "antigravity-statusline.sh"] {
        try expect(
            FileManager.default.isExecutableFile(atPath: home.appendingPathComponent(".moonglade/bin/\(script)").path),
            equals: true,
            "\(script) is installed executable"
        )
    }
    for title in ["Antigravity hooks", "Antigravity status line"] {
        let check = try doctorCheck(title, home: home)
        try expect(check.passed, equals: true, "\(title): \(check.detail)")
    }
}

/// The configuration still names a script that is gone, and Antigravity logs
/// that and goes on without it.
func testDoctorNamesAMissingAntigravityScript() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let installer = makeTestInstaller(home: home)
    for script in ["antigravity-hook.sh", "antigravity-statusline.sh"] {
        try installer.install()
        try FileManager.default.removeItem(at: home.appendingPathComponent(".moonglade/bin/\(script)"))

        let check = try doctorCheck("hook binaries", home: home)

        try expect(check.passed, equals: false, "\(script) is missing")
        try expect(check.detail.contains(script), equals: true, "and named: \(check.detail)")
    }
}

func testInstallKeepsOtherAntigravityHooksAndSettings() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let hooksURL = home.appendingPathComponent(".gemini/config/hooks.json")
    let settingsURL = home.appendingPathComponent(".gemini/antigravity-cli/settings.json")
    let userHooks = #"{"my-linter":{"PostToolUse":[{"matcher":"run_command","hooks":[{"command":"./lint.sh"}]}]}}"#
    let userSettings = #"{"colorScheme":"tokyo night","trustedWorkspaces":["/Users/someone/Development"]}"#
    try writeFile(userHooks, to: hooksURL)
    try writeFile(userSettings, to: settingsURL)
    let installer = makeTestInstaller(home: home)

    try installer.install()

    let hooks = try jsonObject(at: hooksURL)
    try expect(hooks.keys.sorted(), equals: ["moonglade", "my-linter"], "the user's hook stays beside ours")
    try expect(
        hooks["my-linter"] as? NSDictionary,
        equals: (try JSONSerialization.jsonObject(with: Data(userHooks.utf8)) as? [String: Any])?["my-linter"] as? NSDictionary,
        "the user's hook is unchanged"
    )
    let settings = try jsonObject(at: settingsURL)
    try expect(settings["colorScheme"] as? String, equals: "tokyo night", "unrelated settings survive")
    try expect(settings["trustedWorkspaces"] as? [String], equals: ["/Users/someone/Development"], "trusted workspaces survive")
    for (url, original) in [(hooksURL, userHooks), (settingsURL, userSettings)] {
        try expect(
            try String(contentsOf: url.appendingPathExtension("moonglade-backup"), encoding: .utf8),
            equals: original,
            "\(url.lastPathComponent) is backed up before its first rewrite"
        )
    }

    let installed = try [hooksURL, settingsURL].map { try Data(contentsOf: $0) }
    try expect(try installer.install(), equals: [], "a reinstall skips nothing")
    try expect(try [hooksURL, settingsURL].map { try Data(contentsOf: $0) }, equals: installed, "a reinstall rewrites nothing")
}

/// Antigravity runs a single status line command. Moonglade never takes one
/// it did not write, and says what that costs.
func testInstallSaysSoWhenAnotherStatusLineHoldsTheSlot() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let settingsURL = home.appendingPathComponent(".gemini/antigravity-cli/settings.json")
    let foreign = #"{"statusLine":{"type":"command","command":"~/.gemini/antigravity-cli/statusline.sh"}}"#
    try writeFile(foreign, to: settingsURL)
    let installer = makeTestInstaller(home: home)

    let notices = try installer.install()

    try expect(try String(contentsOf: settingsURL, encoding: .utf8), equals: foreign, "the user's status line is kept")
    try expect(notices.count, equals: 1, "one notice: \(notices)")
    try expect(notices.first?.contains(settingsURL.path) ?? false, equals: true, "the notice names the file: \(notices)")
    try expect(notices.first?.contains("antigravity-statusline.sh") ?? false, equals: true, "the notice names our script: \(notices)")
    let hooks = try doctorCheck("Antigravity hooks", home: home)
    try expect(hooks.passed, equals: true, "hooks are installed all the same: \(hooks.detail)")
    let unwired = try doctorCheck("Antigravity status line", home: home)
    try expect(unwired.passed, equals: false, "a status line that does not run ours must not pass")
    try expect(unwired.detail.contains("permission prompts"), equals: true, "the detail says what goes unseen: \(unwired.detail)")
    try expect(unwired.detail.contains("antigravity-statusline.sh"), equals: true, "the detail names our script: \(unwired.detail)")

    let script = home.appendingPathComponent(".moonglade/bin/antigravity-statusline.sh").path
    let chained = #"{"statusLine":{"command":"input=$(cat); echo $input | \#(script); echo $input | ~/statusline.sh"}}"#
    try writeFile(chained, to: settingsURL)
    try expect(try installer.install(), equals: [], "a status line that runs ours is not reported")
    try expect(try String(contentsOf: settingsURL, encoding: .utf8), equals: chained, "and is left as the user wrote it")
    let wired = try doctorCheck("Antigravity status line", home: home)
    try expect(wired.passed, equals: true, "a chained status line passes: \(wired.detail)")

    // The shell expands these, and the doctor itself prints the first.
    for spelling in ["~", "$HOME", "${HOME}", #"\"$HOME\""#, "printf ' # '; '\(home.path)'"] {
        let shared = #"{"statusLine":{"command":"tee /dev/null | \#(spelling)/.moonglade/bin/antigravity-statusline.sh"}}"#
        try writeFile(shared, to: settingsURL)
        try expect(try installer.install(), equals: [], "\(spelling): a status line that runs ours is not reported")
        let check = try doctorCheck("Antigravity status line", home: home)
        try expect(check.passed, equals: true, "\(spelling): \(check.detail)")
    }

    let left = try installer.uninstall()
    try expect(left.count, equals: 1, "the user's command still pipes to a script that is gone: \(left)")
    try expect(left.first?.contains(settingsURL.path) ?? false, equals: true, "so its file is named: \(left)")
}

/// The doctor's pass means that permission prompts are seen here, so a path
/// that this Mac's shell would not run must not earn it.
func testDoctorDoesNotTakeAMentionOfAnotherScriptForOurs() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let installer = makeTestInstaller(home: home)
    try installer.install()
    let settingsURL = home.appendingPathComponent(".gemini/antigravity-cli/settings.json")
    let script = ".moonglade/bin/antigravity-statusline.sh"
    let foreign: [Any] = [
        "/opt/tool/antigravity-statusline.sh",
        "tee /dev/null | /Users/someone-else/\(script)",
        "tee /dev/null | '/Volumes/backup\(home.path)/\(script)'",
        "tee /dev/null | ~/\(script).old",
        "~/statusline.sh # | ~/\(script)",
        "~/statusline.sh\n# ~/\(script)",
    ].map { ["command": $0] } + [false, "~/\(script)", ["type": "command"]]
    for statusLine in foreign {
        let settings = try JSONSerialization.data(withJSONObject: ["statusLine": statusLine])
        try settings.write(to: settingsURL)

        try expect(try installer.install().count, equals: 1, "\(statusLine): install says it left it in place")
        try expect(try Data(contentsOf: settingsURL), equals: settings, "\(statusLine): and did")
        let check = try doctorCheck("Antigravity status line", home: home)
        try expect(check.passed, equals: false, "\(statusLine): \(check.detail)")
    }
}

/// Dotfiles carry both files between Macs whose home directories differ. Each
/// Mac's hooks stand beside the other's, so installing or uninstalling on one
/// undoes nothing on the other. A hook whose script is not there is skipped.
func testMacsSharingAntigravityFilesLeaveEachOthersEntriesAlone() throws {
    let (firstRoot, first) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: firstRoot) }
    let (secondRoot, second) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: secondRoot) }
    let hooksPath = ".gemini/config/hooks.json"
    let settingsPath = ".gemini/antigravity-cli/settings.json"
    func contents(_ home: URL) throws -> [Data] {
        try [hooksPath, settingsPath].map { try Data(contentsOf: home.appendingPathComponent($0)) }
    }
    func sync(from source: URL, to destination: URL) throws {
        for (path, data) in zip([hooksPath, settingsPath], try contents(source)) {
            try data.write(to: destination.appendingPathComponent(path))
        }
    }
    let firstInstaller = makeTestInstaller(home: first)
    let secondInstaller = makeTestInstaller(home: second)
    try firstInstaller.install()
    try secondInstaller.install()

    try sync(from: first, to: second)
    try expect(try doctorCheck("Antigravity hooks", home: second).passed, equals: false, "the other Mac's script is not here")
    let notices = try secondInstaller.install()
    try expect(notices.count, equals: 1, "only the single status line is taken: \(notices)")
    try expect(notices.first?.contains(settingsPath) ?? false, equals: true, "and named: \(notices)")
    try expectWired(["Antigravity hooks"], home: second, "beside the other Mac's")

    try sync(from: second, to: first)
    try expectWired(["Antigravity hooks", "Antigravity status line"], home: first, "after the other Mac's install")
    let shared = try contents(first)
    try expect(try firstInstaller.install(), equals: [], "the first Mac has nothing to repair")
    try secondInstaller.install()
    try expect(try contents(first), equals: shared, "and rewrites nothing")
    try expect(try contents(second), equals: shared, "nor does the second")

    let left = try secondInstaller.uninstall()
    try expect(left.count, equals: 2, "both files still hold the other Mac's entries: \(left)")
    try expect(left.first?.contains(hooksPath) ?? false, equals: true, "the hooks file is named: \(left)")
    try expect(left.last?.contains(settingsPath) ?? false, equals: true, "and so is the settings file: \(left)")
    try sync(from: second, to: first)
    try expectWired(["Antigravity hooks", "Antigravity status line"], home: first, "after the other Mac's uninstall")
    let hooks = try String(contentsOf: first.appendingPathComponent(hooksPath), encoding: .utf8)
    try expect(hooks.contains(secondRoot.lastPathComponent), equals: false, "the second Mac's hooks are gone: \(hooks)")

    // What the README suggests for the one slot two Macs share.
    for (home, installer) in [(first, firstInstaller), (second, secondInstaller)] {
        try writeFile(
            #"{"statusLine":{"command":"~/.moonglade/bin/antigravity-statusline.sh","stack_with_default":true}}"#,
            to: home.appendingPathComponent(settingsPath)
        )
        try expect(try installer.install(), equals: [], "a path under ~ is right on either Mac")
        try expectWired(["Antigravity status line"], home: home, "under ~")
    }
}

/// `moonglade` is an entry its user may add handlers to, or may have had
/// before. Only the handlers Moonglade wrote are its own.
func testInstallAndUninstallKeepHandlersAddedToMoongladesAntigravityHook() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let hooksURL = home.appendingPathComponent(".gemini/config/hooks.json")
    let userEntry = """
        {"moonglade":{"PreToolUse":[{"matcher":"ask_question","hooks":[{"command":"./log.sh"}]}],\
        "SessionStart":[],"Stop":[{"command":"tee log | ~/.moonglade/bin/antigravity-hook.sh Stop"}]}}
        """
    try writeFile(userEntry, to: hooksURL)
    let installer = makeTestInstaller(home: home)

    try expect(try installer.install(), equals: [], "the user's handlers are no reason to refuse")
    var hooks = try jsonObject(at: hooksURL)
    var entry = try (hooks["moonglade"] as? [String: Any]).unwrap(or: "no moonglade entry")
    try expect((entry["Stop"] as? [Any])?.count, equals: 2, "ours goes beside theirs")
    try expect(try doctorCheck("Antigravity hooks", home: home).passed, equals: true, "and counts as registered")

    // Now into the group and the list Moonglade wrote.
    var groups = try (entry["PreToolUse"] as? [[String: Any]]).unwrap(or: "no PreToolUse groups")
    groups[1]["hooks"] = [["command": "./also.sh"]] + (groups[1]["hooks"] as? [[String: Any]] ?? [])
    entry["PreToolUse"] = groups
    entry["PreInvocation"] = [["command": "./first.sh"]]
    hooks["moonglade"] = entry
    try JSONSerialization.data(withJSONObject: hooks).write(to: hooksURL)
    try expect(try doctorCheck("Antigravity hooks", home: home).passed, equals: false, "a hook of ours is missing")
    try expect(try installer.install(), equals: [], "and is put back")
    let repaired = try Data(contentsOf: hooksURL)
    try expect(try doctorCheck("Antigravity hooks", home: home).passed, equals: true, "the entry is whole again")
    try expect(try installer.install(), equals: [], "a reinstall has nothing to do")
    try expect(try Data(contentsOf: hooksURL), equals: repaired, "and rewrites nothing")

    let left = try installer.uninstall()
    try expect(left.count, equals: 1, "one of them still runs a script that is gone: \(left)")
    try expect(left.first?.contains(hooksURL.path) ?? false, equals: true, "so its file is named: \(left)")
    let expected = """
        {"moonglade":{"PreInvocation":[{"command":"./first.sh"}],\
        "PreToolUse":[{"matcher":"ask_question","hooks":[{"command":"./log.sh"}]},\
        {"matcher":"ask_question","hooks":[{"command":"./also.sh"}]}],\
        "SessionStart":[],"Stop":[{"command":"tee log | ~/.moonglade/bin/antigravity-hook.sh Stop"}]}}
        """
    try expect(
        try jsonObject(at: hooksURL) as NSDictionary,
        equals: try JSONSerialization.jsonObject(with: Data(expected.utf8)) as? NSDictionary ?? [:],
        "every handler of the user's survives, where they put it"
    )
}

/// Antigravity lets its user switch either entry off in place. That is their
/// choice rather than a broken installation, but the doctor must not present
/// a silent integration as a working one.
func testInstallationDoctorSaysWhenAntigravityEntriesAreSwitchedOff() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    try makeTestInstaller(home: home).install()
    let entries = [
        ("Antigravity hooks", ".gemini/config/hooks.json", "moonglade"),
        ("Antigravity status line", ".gemini/antigravity-cli/settings.json", "statusLine"),
    ]
    for (title, file, key) in entries {
        try expect(try doctorCheck(title, home: home).detail.contains("switched off"), equals: false, "\(title) starts on")
        let url = home.appendingPathComponent(file)
        var contents = try jsonObject(at: url)
        var entry = try (contents[key] as? [String: Any]).unwrap(or: "no \(key) entry")
        entry["enabled"] = false
        contents[key] = entry
        try JSONSerialization.data(withJSONObject: contents).write(to: url)

        let check = try doctorCheck(title, home: home)
        try expect(check.passed, equals: true, "\(title): the installation is not broken")
        try expect(check.detail.contains("switched off"), equals: true, "\(title) says so: \(check.detail)")
    }
}

/// Moonglade's entry is the user's to tune: an update must not switch a
/// disabled hook back on, or put back a timeout they changed.
func testInstallKeepsEditsToMoongladesAntigravityHooks() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let installer = makeTestInstaller(home: home)
    try installer.install()
    let hooksURL = home.appendingPathComponent(".gemini/config/hooks.json")
    var hooks = try jsonObject(at: hooksURL)
    var entry = try (hooks["moonglade"] as? [String: Any]).unwrap(or: "no moonglade entry")
    entry["enabled"] = false
    entry["Stop"] = [["type": "command", "command": try hookCommand(in: entry, event: "Stop"), "timeout": 20]]
    hooks["moonglade"] = entry
    let edited = try JSONSerialization.data(withJSONObject: hooks, options: [.sortedKeys])
    try edited.write(to: hooksURL)

    try installer.install()
    try expect(try Data(contentsOf: hooksURL), equals: edited, "a tuned entry is left as the user wrote it")
    try expect(try doctorCheck("Antigravity hooks", home: home).passed, equals: true, "and still counts as registered")

    entry.removeValue(forKey: "Stop")
    hooks["moonglade"] = entry
    try JSONSerialization.data(withJSONObject: hooks).write(to: hooksURL)
    try expect(try doctorCheck("Antigravity hooks", home: home).passed, equals: false, "an entry missing a hook is reported")
    try installer.install()
    let repaired = try (jsonObject(at: hooksURL)["moonglade"] as? [String: Any]).unwrap(or: "no moonglade entry")
    try expect(try hookCommand(in: repaired, event: "Stop").hasSuffix("'Stop'"), equals: true, "the missing hook is restored")
    try expect(repaired["enabled"] as? Bool, equals: false, "without switching the entry back on")
}

private func hookCommand(in entry: [String: Any], event: String) throws -> String {
    try ((entry[event] as? [[String: Any]])?.first?["command"] as? String).unwrap(or: "no \(event) hook")
}

func testInstallationDoctorReportsAnAntigravityFileItCannotRead() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    try makeTestInstaller(home: home).install()
    try writeFile("{ // mine\n}", to: home.appendingPathComponent(".gemini/config/hooks.json"))

    let check = try doctorCheck("Antigravity hooks", home: home)
    try expect(check.passed, equals: false, "a file that is not plain JSON is reported")
    try expect(check.detail.contains("cannot be read as Antigravity configuration"), equals: true, "and says why: \(check.detail)")
}

/// What install wires for everyone, by the title of its doctor check.
private let integrationsBesideAntigravity = [
    "hook binaries", "Claude Code hooks", "OpenCode plugin", "Codex notify", "Pi extension",
]

private func expectWired(_ titles: [String], home: URL, _ context: String) throws {
    for title in titles {
        let check = try doctorCheck(title, home: home)
        try expect(check.passed, equals: true, "\(context): \(title): \(check.detail)")
    }
}

/// Many who install Moonglade never run `agy`. A file of its that cannot be
/// changed costs that file its entry, and no other agent theirs.
func testInstallSkipsAnAntigravityFileItCannotChangeAndWiresTheRest() throws {
    let hooks = (file: ".gemini/config/hooks.json", title: "Antigravity hooks")
    let settings = (file: ".gemini/antigravity-cli/settings.json", title: "Antigravity status line")
    let unchangeable = [
        (hooks, #"{"moonglade":[]}"#, "\"moonglade\" is not an object", 0o600),
        (hooks, #"{"moonglade":{"Stop":{"command":"./mine.sh"}}}"#, "\"moonglade.Stop\" is not a list", 0o600),
        (hooks, "", "not valid JSON", 0o600),
        (hooks, "{ // mine\n}", "not valid JSON", 0o600),
        (hooks, #"{"a":{},"a":{}}"#, "twice", 0o600),
        (hooks, "{}" + String(repeating: " ", count: 1_048_576), "maximum size", 0o600),
        (hooks, "{}", "not a private regular file", 0o666),
        (hooks, "{}", "ermission", 0o000),
        (settings, "[]", "not a JSON object", 0o600),
        (settings, #"{"a":1,"a":2}"#, "twice", 0o600),
    ]
    for (target, contents, reason, permissions) in unchangeable {
        let (root, home) = try makeInstallerTestHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileURL = home.appendingPathComponent(target.file)
        try writeFile(contents, to: fileURL)
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: fileURL.path)

        let notices = try makeTestInstaller(home: home).install()

        try expect(notices.count, equals: 1, "\(reason): one notice: \(notices)")
        let notice = notices.first ?? ""
        try expect(notice.contains(fileURL.path), equals: true, "the notice names the file: \(notice)")
        try expect(notice.contains(reason), equals: true, "and says why: \(notice)")
        try expect(try doctorCheck(target.title, home: home).passed, equals: false, "\(reason): the doctor reports it too")
        let other = target.title == hooks.title ? settings.title : hooks.title
        try expectWired(integrationsBesideAntigravity + [other], home: home, reason)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        try expect(try String(contentsOf: fileURL, encoding: .utf8), equals: contents, "\(reason): the file is untouched")
    }
}

/// A link out of the home directory is never written through, whichever part
/// of the path it is.
func testInstallNeverFollowsAnAntigravityLinkThatLeavesHome() throws {
    for (linked, skipped) in [(".gemini", 2), (".gemini/config", 1), (".gemini/antigravity-cli", 1)] {
        let (root, home) = try makeInstallerTestHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appendingPathComponent("outside")
        let link = home.appendingPathComponent(linked)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        let notices = try makeTestInstaller(home: home).install()

        try expect(notices.count, equals: skipped, "\(linked): one notice for each file behind the link: \(notices)")
        try expect(notices.allSatisfy { $0.contains(link.path) }, equals: true, "\(linked): each names the link: \(notices)")
        try expect(try FileManager.default.contentsOfDirectory(atPath: outside.path), equals: [], "\(linked): nothing written outside")
        try expectWired(integrationsBesideAntigravity, home: home, linked)
    }

    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let outside = root.appendingPathComponent("outside/hooks.json")
    let link = home.appendingPathComponent(".gemini/config/hooks.json")
    try writeFile("{}", to: outside)
    try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
    try expect(try makeTestInstaller(home: home).install().count, equals: 1, "a linked hooks file is skipped")
    try expect(try String(contentsOf: outside, encoding: .utf8), equals: "{}", "and the file behind it is untouched")
    try expectWired(integrationsBesideAntigravity, home: home, "linked hooks file")
}

func testInstallWiresTheRestWhenAntigravitysDirectoryIsReadOnly() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = home.appendingPathComponent(".gemini")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)

    let notices = try makeTestInstaller(home: home).install()

    try expect(notices.count, equals: 2, "one notice for each file: \(notices)")
    try expect(notices.contains { $0.contains("Error Domain") }, equals: false, "in words: \(notices)")
    try expectWired(integrationsBesideAntigravity, home: home, "read-only")
}

/// Uninstall must not leave the rest of Moonglade behind either.
func testUninstallRemovesTheRestAroundAnAntigravityFileItCannotChange() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let installer = makeTestInstaller(home: home)
    try installer.install()
    let hooksURL = home.appendingPathComponent(".gemini/config/hooks.json")
    try writeFile("not json", to: hooksURL)

    let notices = try installer.uninstall()

    try expect(notices.count, equals: 1, "one notice: \(notices)")
    try expect(notices.first?.contains(hooksURL.path) ?? false, equals: true, "the notice names the file: \(notices)")
    try expect(try String(contentsOf: hooksURL, encoding: .utf8), equals: "not json", "which is untouched")
    for removed in [".moonglade", ".pi/agent/extensions/moonglade.ts", ".config/opencode/plugins/moonglade.js"] {
        try expect(
            FileManager.default.fileExists(atPath: home.appendingPathComponent(removed).path),
            equals: false,
            "\(removed) is removed"
        )
    }
    for cleaned in [".claude/settings.json", ".codex/config.toml", ".gemini/antigravity-cli/settings.json"] {
        let contents = try String(contentsOf: home.appendingPathComponent(cleaned), encoding: .utf8)
        try expect(contents.contains(".moonglade"), equals: false, "\(cleaned) no longer mentions Moonglade: \(contents)")
    }
    try expect(try installer.uninstall().count, equals: 1, "and a second run says the same")
}

func testUninstallRemovesOnlyMoongladesAntigravityEntries() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let hooksURL = home.appendingPathComponent(".gemini/config/hooks.json")
    let settingsURL = home.appendingPathComponent(".gemini/antigravity-cli/settings.json")
    try writeFile(#"{"my-linter":{"Stop":[{"command":"./lint.sh"}]}}"#, to: hooksURL)
    try writeFile(#"{"colorScheme":"tokyo night"}"#, to: settingsURL)
    let installer = makeTestInstaller(home: home)
    try installer.install()

    try installer.uninstall()

    try expect(try jsonObject(at: hooksURL).keys.sorted(), equals: ["my-linter"], "only our hook entry is removed")
    try expect(try jsonObject(at: settingsURL).keys.sorted(), equals: ["colorScheme"], "only our status line is removed")

    let foreign = #"{"statusLine":{"command":"./mine.sh"}}"#
    let userNamed = #"{"moonglade":{"Stop":[{"command":"./mine.sh"}]}}"#
    try writeFile(foreign, to: settingsURL)
    try writeFile(userNamed, to: hooksURL)
    try installer.uninstall()
    try expect(try String(contentsOf: settingsURL, encoding: .utf8), equals: foreign, "another status line is not ours to remove")
    try expect(try String(contentsOf: hooksURL, encoding: .utf8), equals: userNamed, "nor is a hook that only shares our name")
}

/// Either file shows that Antigravity is connected, and the other one is then
/// missing something. With neither, it is an agent nobody picked.
func testInstallationDoctorReportsMissingAntigravityIntegration() throws {
    let hooksPath = ".gemini/config/hooks.json"
    let settingsPath = ".gemini/antigravity-cli/settings.json"
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let installer = makeTestInstaller(home: home)

    try installer.install()
    try writeFile("{}", to: home.appendingPathComponent(hooksPath))
    let hooks = try doctorCheck("Antigravity hooks", home: home)
    try expect(hooks.outcome, equals: .failed, "a hooks file without our entry must not pass")
    try expect(hooks.detail.contains("moonglade install antigravity"), equals: true, "the detail offers the install: \(hooks.detail)")

    try installer.install()
    try FileManager.default.removeItem(at: home.appendingPathComponent(settingsPath))
    let statusLine = try doctorCheck("Antigravity status line", home: home)
    try expect(statusLine.outcome, equals: .failed, "missing settings must not pass")
    try expect(statusLine.detail.contains("missing"), equals: true, "the detail says the file is missing: \(statusLine.detail)")

    try FileManager.default.removeItem(at: home.appendingPathComponent(hooksPath))
    for title in ["Antigravity hooks", "Antigravity status line"] {
        try expect(try doctorCheck(title, home: home).outcome, equals: .notConnected, "\(title): neither is there")
    }
}
