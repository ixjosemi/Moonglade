import Foundation

public enum InstallationError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidClaudeSettings(path: String, reason: String)
    case invalidCodexConfig(path: String, reason: String)
    case unsafeInstallationPath(String)
    case existingIntegrationFile(String)
    case unreadableFile(path: String, reason: String)

    /// Surfaces in CLI output ("moonglade: <error>") and in the setup window,
    /// so each case names the file involved and what would let the install
    /// through.
    public var description: String {
        switch self {
        case let .invalidClaudeSettings(path, reason), let .invalidCodexConfig(path, reason):
            "cannot update \(path): \(reason) — fix the file, then try again"
        case let .unsafeInstallationPath(path):
            """
            refusing to use \(path): it must be a regular file or directory you own, \
            and only agent config paths may be symlinks, which must resolve inside your home directory
            """
        case let .existingIntegrationFile(path):
            "\(path) exists and is not managed by Moonglade — move it aside, then try again"
        case let .unreadableFile(path, reason):
            "cannot read \(path): \(reason)"
        }
    }
}

/// Why a Claude settings file cannot be rewritten without changing what it means.
public struct ClaudeSettingsError: Error, Equatable, Sendable, CustomStringConvertible {
    public let reason: String

    public var description: String { reason }
}

public enum ClaudeSettingsMerger {
    /// Seconds Claude Code waits for an answer from the panel; its default
    /// would give up after ten minutes. The CLI's own deadline, 3590 s in
    /// `PermissionSocket`, must stay below this so it leaves quietly first.
    public static let permissionRequestTimeout = 3600

    private static let events: [(name: String, matcher: String?)] = [
        ("SessionStart", nil),
        ("Notification", "permission_prompt|idle_prompt"),
        ("UserPromptSubmit", nil),
        ("PostToolUse", nil),
        ("PostToolUseFailure", nil),
        ("PermissionRequest", nil),
        ("Stop", nil),
        ("StopFailure", nil),
        ("SessionEnd", nil),
    ]

    public static func merge(settingsData: Data, hookCommand: String) throws -> Data {
        var root = try settingsRoot(settingsData)
        var allHooks = try hooksObject(in: root).hooks
        for event in events {
            var groups = try eventGroups(event.name, in: allHooks)
            let command = command(hookCommand: hookCommand, eventName: event.name)
            if !contains(command: command, in: groups) {
                groups.append(group(
                    command: command,
                    matcher: event.matcher,
                    timeout: event.name == "PermissionRequest" ? permissionRequestTimeout : nil
                ))
            }
            allHooks[event.name] = groups
        }
        root["hooks"] = allHooks
        return try serialized(root)
    }

    /// Removes Moonglade's hook entries and nothing else: a group the user or
    /// another tool also added hooks to keeps them, and only a group left
    /// with no hooks at all is dropped.
    public static func remove(settingsData: Data, hookCommand: String) throws -> Data {
        var root = try settingsRoot(settingsData)
        let (existingHooks, hooksWerePresent) = try hooksObject(in: root)
        var allHooks = existingHooks
        for event in events {
            let command = command(hookCommand: hookCommand, eventName: event.name)
            let remaining = try eventGroups(event.name, in: allHooks).compactMap { group in
                removing(command: command, from: group)
            }
            if remaining.isEmpty {
                allHooks.removeValue(forKey: event.name)
            } else {
                allHooks[event.name] = remaining
            }
        }
        if allHooks.isEmpty, !hooksWerePresent {
            root.removeValue(forKey: "hooks")
        } else {
            root["hooks"] = allHooks
        }
        return try serialized(root)
    }

    /// True when every lifecycle event already carries the Moonglade hook —
    /// the read-only counterpart of `merge`. Throws when the settings could
    /// not be merged, so a caller can tell a broken file from a missing hook.
    public static func isInstalled(settingsData: Data, hookCommand: String) throws -> Bool {
        let allHooks = try hooksObject(in: try settingsRoot(settingsData)).hooks
        return try events.allSatisfy { event in
            contains(
                command: command(hookCommand: hookCommand, eventName: event.name),
                in: try eventGroups(event.name, in: allHooks)
            )
        }
    }

    /// True when any lifecycle event carries the Moonglade hook — the
    /// read-only counterpart of `remove`.
    public static func containsAnyHook(settingsData: Data, hookCommand: String) throws -> Bool {
        let allHooks = try hooksObject(in: try settingsRoot(settingsData)).hooks
        return try events.contains { event in
            contains(
                command: command(hookCommand: hookCommand, eventName: event.name),
                in: try eventGroups(event.name, in: allHooks)
            )
        }
    }

    /// The settings object, refused when rewriting it would change its
    /// meaning. Foundation keeps the first of two duplicate keys while
    /// Claude Code, like `JSON.parse`, keeps the last, so re-serializing such
    /// a file would silently swap which value is in effect.
    private static func settingsRoot(_ settingsData: Data) throws -> [String: Any] {
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: settingsData)
        } catch {
            throw ClaudeSettingsError(reason: "the file is not valid JSON")
        }
        guard let root = parsed as? [String: Any] else {
            throw ClaudeSettingsError(reason: "the top level is not a JSON object")
        }
        if let key = try JSONDuplicateKeyScanner.firstDuplicateKey(in: settingsData) {
            throw ClaudeSettingsError(reason: "the key \"\(key)\" appears twice in one object")
        }
        return root
    }

    private static func serialized(_ root: [String: Any]) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
    }

    private static func hooksObject(in root: [String: Any]) throws -> (hooks: [String: Any], present: Bool) {
        guard let rawHooks = root["hooks"] else { return ([:], false) }
        guard let hooks = rawHooks as? [String: Any] else {
            throw ClaudeSettingsError(reason: "\"hooks\" is not an object")
        }
        return (hooks, true)
    }

    private static func eventGroups(
        _ eventName: String,
        in hooks: [String: Any]
    ) throws -> [[String: Any]] {
        guard let rawGroups = hooks[eventName] else { return [] }
        guard let groups = rawGroups as? [[String: Any]],
              groups.allSatisfy({ $0["hooks"] is [[String: Any]] }) else {
            throw ClaudeSettingsError(
                reason: "\"hooks.\(eventName)\" is not a list of groups that each hold a \"hooks\" list"
            )
        }
        return groups
    }

    /// Callers pass groups that `eventGroups` validated.
    private static func contains(command: String, in groups: [[String: Any]]) -> Bool {
        groups.contains { group in
            (group["hooks"] as? [[String: Any]] ?? []).contains { $0["command"] as? String == command }
        }
    }

    /// The group without the Moonglade entry, or nil when nothing else is left in it.
    private static func removing(command: String, from group: [String: Any]) -> [String: Any]? {
        let hooks = group["hooks"] as? [[String: Any]] ?? []
        let remaining = hooks.filter { $0["command"] as? String != command }
        guard remaining.count != hooks.count else { return group }
        guard !remaining.isEmpty else { return nil }
        var updated = group
        updated["hooks"] = remaining
        return updated
    }

    private static func group(command: String, matcher: String?, timeout: Int?) -> [String: Any] {
        var hook: [String: Any] = ["type": "command", "command": command]
        if let timeout {
            hook["timeout"] = timeout
        }
        var group: [String: Any] = ["hooks": [hook]]
        if let matcher {
            group["matcher"] = matcher
        }
        return group
    }

    private static func command(hookCommand: String, eventName: String) -> String {
        "\(shellQuote(hookCommand)) \(shellQuote(eventName))"
    }

    /// `.literal` compares code units: the default comparison is
    /// grapheme-aware and misses a quote that a combining mark follows.
    private static func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''", options: .literal))'"
    }
}
