import Foundation

/// Antigravity's two configuration files. `hooks.json` maps hook names to
/// their handlers, so Moonglade adds one entry under its own name and never
/// reads another. `settings.json` has a single `statusLine` command, which
/// Moonglade takes only while nothing else holds it.
public enum AntigravityConfigMerger {
    /// What holds the CLI's one status line command.
    public enum StatusLine: Equatable, Sendable {
        case absent
        case moonglade
        /// Another command's, which runs Moonglade's as part of its own.
        case chained
        case foreign
    }

    static let hookName = "moonglade"
    private static let statusLineKey = "statusLine"
    /// A hook holds up the model call or the question it precedes until it
    /// returns. Moonglade's takes milliseconds; were it ever to hang on the
    /// state lock, this is how long the agent waits before going on without it.
    private static let hookTimeoutSeconds = 5

    public static func mergeHooks(hooksData: Data, hookCommand: String) throws -> Data {
        var root = try JSONSettingsFile.root(hooksData)
        var updated = entry(hookCommand: hookCommand)
        if let existing = root[hookName] {
            guard isOwned(existing, hookCommand: hookCommand) else {
                throw SettingsFileError(
                    reason: "the hook named \"\(hookName)\" was not written by Moonglade and needs another name"
                )
            }
            // A repaired entry stays switched the way its user left it.
            updated["enabled"] = (existing as? [String: Any])?["enabled"]
        }
        root[hookName] = updated
        return try JSONSettingsFile.serialized(root)
    }

    /// Removes Moonglade's entry and nothing else; an entry a user gave the
    /// same name stays.
    public static func removeHooks(hooksData: Data, hookCommand: String) throws -> Data {
        var root = try JSONSettingsFile.root(hooksData)
        if let existing = root[hookName], isOwned(existing, hookCommand: hookCommand) {
            root.removeValue(forKey: hookName)
        }
        return try JSONSettingsFile.serialized(root)
    }

    /// True when Moonglade's entry runs every hook this build installs — the
    /// read-only counterpart of `mergeHooks`. Whatever else the entry says, a
    /// timeout its user raised or `enabled`, is theirs and is left alone.
    public static func hooksAreInstalled(hooksData: Data, hookCommand: String) throws -> Bool {
        guard let installed = try JSONSettingsFile.root(hooksData)[hookName],
              isOwned(installed, hookCommand: hookCommand) else {
            return false
        }
        return Set(commands(in: entry(hookCommand: hookCommand))).isSubset(of: commands(in: installed))
    }

    /// Antigravity skips an entry its user marked `"enabled": false`, in
    /// either file.
    public static func hooksAreSwitchedOff(hooksData: Data) throws -> Bool {
        try isSwitchedOff(hookName, in: hooksData)
    }

    public static func statusLineIsSwitchedOff(settingsData: Data) throws -> Bool {
        try isSwitchedOff(statusLineKey, in: settingsData)
    }

    private static func isSwitchedOff(_ key: String, in data: Data) throws -> Bool {
        (try JSONSettingsFile.root(data)[key] as? [String: Any])?["enabled"] as? Bool == false
    }

    /// True when the file holds an entry of Moonglade's, current or not —
    /// the read-only counterpart of `removeHooks`.
    public static func containsHooks(hooksData: Data, hookCommand: String) throws -> Bool {
        try JSONSettingsFile.root(hooksData)[hookName].map { isOwned($0, hookCommand: hookCommand) } ?? false
    }

    public static func statusLine(settingsData: Data, statusLineCommand: String) throws -> StatusLine {
        guard let configured = try JSONSettingsFile.root(settingsData)[statusLineKey] else {
            return .absent
        }
        // Antigravity reads a status line without a command as one that runs
        // nothing, but the key is still the user's.
        guard let command = (configured as? [String: Any])?["command"] as? String else {
            return .foreign
        }
        if command == JSONSettingsFile.shellQuote(statusLineCommand) {
            return .moonglade
        }
        // Written by hand, so the home directory in front of it may be `~` or
        // `$HOME`; the rest of the path is what tells ours from a script of
        // the same name.
        let script = "/" + URL(fileURLWithPath: statusLineCommand).pathComponents.suffix(3).joined(separator: "/")
        return command.contains(script) ? .chained : .foreign
    }

    /// Antigravity draws what the command prints, and Moonglade's prints
    /// nothing, so it is stacked under the built-in status line rather than
    /// put in its place.
    public static func addStatusLine(settingsData: Data, statusLineCommand: String) throws -> Data {
        var root = try JSONSettingsFile.root(settingsData)
        root[statusLineKey] = [
            "type": "command",
            "command": JSONSettingsFile.shellQuote(statusLineCommand),
            "stack_with_default": true,
        ] as [String: Any]
        return try JSONSettingsFile.serialized(root)
    }

    public static func removeStatusLine(settingsData: Data) throws -> Data {
        var root = try JSONSettingsFile.root(settingsData)
        root.removeValue(forKey: statusLineKey)
        return try JSONSettingsFile.serialized(root)
    }

    /// The model call that starts or resumes a turn, the stop that ends it,
    /// and the one tool whose call is a question to the user. No other tool
    /// is matched: a hook runs before every call it matches.
    private static func entry(hookCommand: String) -> [String: Any] {
        func handler(_ event: String) -> [String: Any] {
            [
                "type": "command",
                "command": "\(JSONSettingsFile.shellQuote(hookCommand)) \(JSONSettingsFile.shellQuote(event))",
                "timeout": hookTimeoutSeconds,
            ]
        }
        return [
            "PreInvocation": [handler("PreInvocation")],
            "PreToolUse": [["matcher": "ask_question", "hooks": [handler("PreToolUse")]] as [String: Any]],
            "Stop": [handler("Stop")],
        ]
    }

    /// An entry is Moonglade's when every command in it runs the hook
    /// script. The name alone proves nothing: a user may have chosen it first.
    private static func isOwned(_ entry: Any, hookCommand: String) -> Bool {
        let commands = commands(in: entry)
        let ownCommandPrefix = JSONSettingsFile.shellQuote(hookCommand) + " "
        return !commands.isEmpty && commands.allSatisfy { $0.hasPrefix(ownCommandPrefix) }
    }

    /// Every `command` under a value; one that is not a string counts as a
    /// command that is not Moonglade's.
    private static func commands(in value: Any) -> [String] {
        if let object = value as? [String: Any] {
            return object.flatMap { key, value in
                key == "command" ? [value as? String ?? ""] : commands(in: value)
            }
        }
        return (value as? [Any] ?? []).flatMap(commands(in:))
    }
}
