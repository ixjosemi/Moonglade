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
    try expect(try CLICommand.parse(arguments: ["install"]), equals: .install, "install")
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
            } catch let error as ClaudeSettingsError {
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
        } catch let error as ClaudeSettingsError {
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

    for unknown in [#"{"statusLine":null}"#, #"{"statusLine":{"type":"command"}}"#] {
        try writeFile(unknown, to: settings)
        try installer.install()
        try installer.uninstall()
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
