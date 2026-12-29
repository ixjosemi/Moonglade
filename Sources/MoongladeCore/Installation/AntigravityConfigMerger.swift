import Foundation

/// Antigravity's two configuration files. `hooks.json` maps hook names to
/// their handlers, so Moonglade adds one entry under its own name and never
/// reads another. `settings.json` has a single `statusLine` command, which
/// Moonglade takes only while nothing else holds it.
///
/// Both files travel between Macs in dotfiles, and what Moonglade wrote names
/// the home directory it was installed in. Its command is recognised in either
/// file whichever home that is, and only a command for this one counts as
/// installed.
public enum AntigravityConfigMerger {
    /// What holds the CLI's one status line command.
    public enum StatusLine: Equatable, Sendable {
        case absent
        case moonglade
        /// Moonglade's, written for another home directory.
        case moongladeElsewhere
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
    /// The model call that starts or resumes a turn, the stop that ends it,
    /// and the one tool whose call is a question to the user. No other tool
    /// is matched: a hook runs before every call it matches.
    private static let events: [(name: String, matcher: String?)] = [
        ("PreInvocation", nil),
        ("PreToolUse", "ask_question"),
        ("Stop", nil),
    ]

    public static func mergeHooks(hooksData: Data, hookCommand: String) throws -> Data {
        var root = try JSONSettingsFile.root(hooksData)
        root[hookName] = try merged(root[hookName] ?? [String: Any](), hookCommand: hookCommand)
        return try JSONSettingsFile.serialized(root)
    }

    /// Removes the handlers Moonglade wrote and nothing else: one its user
    /// added under the same name stays, and so does the entry then.
    public static func removeHooks(hooksData: Data, hookCommand: String) throws -> Data {
        var root = try JSONSettingsFile.root(hooksData)
        guard var entry = root[hookName] as? [String: Any],
              commands(in: entry).contains(where: { isOwn($0, script: hookCommand) }) else {
            return try JSONSettingsFile.serialized(root)
        }
        for (event, value) in entry {
            guard let items = value as? [Any], !items.isEmpty else { continue }
            let remaining = items.compactMap { replacingOwnCommand(in: $0, hookCommand: hookCommand, with: nil) }
            entry[event] = remaining.isEmpty ? nil : remaining
        }
        root[hookName] = entry.keys.allSatisfy { $0 == "enabled" } ? nil : entry
        return try JSONSettingsFile.serialized(root)
    }

    /// True when Moonglade's entry runs every hook this build installs — the
    /// read-only counterpart of `mergeHooks`. Whatever else the entry says, a
    /// timeout its user raised or `enabled`, is theirs and is left alone.
    public static func hooksAreInstalled(hooksData: Data, hookCommand: String) throws -> Bool {
        guard let installed = try JSONSettingsFile.root(hooksData)[hookName] else { return false }
        return NSDictionary(dictionary: try merged(installed, hookCommand: hookCommand)).isEqual(installed)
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

    /// True when the file holds a handler of Moonglade's, current or not —
    /// the read-only counterpart of `removeHooks`.
    public static func containsHooks(hooksData: Data, hookCommand: String) throws -> Bool {
        let entry = try JSONSettingsFile.root(hooksData)[hookName] ?? [String: Any]()
        return commands(in: entry).contains { isOwn($0, script: hookCommand) }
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
        if isOwn(command, script: statusLineCommand) {
            return .moongladeElsewhere
        }
        return runs(statusLineCommand, in: command) ? .chained : .foreign
    }

    /// Antigravity draws what the command prints, and Moonglade's prints
    /// nothing, so it is stacked under the built-in status line rather than
    /// put in its place. One written for another home keeps its settings.
    public static func addStatusLine(settingsData: Data, statusLineCommand: String) throws -> Data {
        var root = try JSONSettingsFile.root(settingsData)
        var statusLine = root[statusLineKey] as? [String: Any] ?? ["type": "command", "stack_with_default": true]
        statusLine["command"] = JSONSettingsFile.shellQuote(statusLineCommand)
        root[statusLineKey] = statusLine
        return try JSONSettingsFile.serialized(root)
    }

    public static func removeStatusLine(settingsData: Data) throws -> Data {
        var root = try JSONSettingsFile.root(settingsData)
        root.removeValue(forKey: statusLineKey)
        return try JSONSettingsFile.serialized(root)
    }

    /// The entry with every hook this build installs in it. A handler
    /// Moonglade wrote for another home is pointed at this one, a missing one
    /// goes last, and nothing else changes.
    private static func merged(_ existing: Any, hookCommand: String) throws -> [String: Any] {
        guard var entry = existing as? [String: Any] else {
            throw SettingsFileError(reason: "\"\(hookName)\" is not an object")
        }
        for event in events {
            guard let listed = (entry[event.name] ?? [Any]()) as? [Any] else {
                throw SettingsFileError(reason: "\"\(hookName).\(event.name)\" is not a list")
            }
            let command = "\(JSONSettingsFile.shellQuote(hookCommand)) \(JSONSettingsFile.shellQuote(event.name))"
            var items = listed.compactMap { replacingOwnCommand(in: $0, hookCommand: hookCommand, with: command) }
            if !commands(in: items).contains(command) {
                let handler: [String: Any] = ["type": "command", "command": command, "timeout": hookTimeoutSeconds]
                items.append(event.matcher.map { ["matcher": $0, "hooks": [handler]] } ?? handler)
            }
            entry[event.name] = items
        }
        return entry
    }

    /// One item of an event's list: a handler, or a matcher group of them. A
    /// command Moonglade wrote is replaced; without a replacement its handler
    /// goes, and a group left empty by that goes with it.
    private static func replacingOwnCommand(
        in item: Any,
        hookCommand: String,
        with replacement: String?
    ) -> Any? {
        guard var object = item as? [String: Any] else { return item }
        if let command = object["command"] as? String, isOwn(command, script: hookCommand) {
            guard let replacement else { return nil }
            object["command"] = replacement
            return object
        }
        guard let handlers = object["hooks"] as? [Any], !handlers.isEmpty else { return object }
        let remaining = handlers.compactMap {
            replacingOwnCommand(in: $0, hookCommand: hookCommand, with: replacement)
        }
        guard !remaining.isEmpty else { return nil }
        object["hooks"] = remaining
        return object
    }

    /// True for a command in the form Moonglade writes: the quoted path of its
    /// script in some home directory, alone or before a quoted event name. One
    /// its user wrote around the script is theirs.
    private static func isOwn(_ command: String, script: String) -> Bool {
        let tails = [""] + events.map { " " + JSONSettingsFile.shellQuote($0.name) }
        return tails.contains { tail in
            let ending = pathInHome(of: script) + "'" + tail
            guard command.hasPrefix("'/"), command.hasSuffix(ending) else { return false }
            // A bare quote before the script would end the path early, so
            // what comes first would be another command.
            return !command.dropFirst().dropLast(ending.count)
                .replacingOccurrences(of: "'\\''", with: "")
                .utf8.contains(UInt8(ascii: "'"))
        }
    }

    /// `/.moonglade/bin/<script>`: what an installed script's path ends in,
    /// whichever home it is in.
    private static func pathInHome(of script: String) -> String {
        "/" + URL(fileURLWithPath: script).pathComponents.suffix(3).joined(separator: "/")
    }

    /// Whether a command written by hand names this home's script, in full or
    /// behind `~` or `$HOME`, outside a comment. That it also pipes its input
    /// there is taken on trust.
    private static func runs(_ script: String, in command: String) -> Bool {
        // Quotes tell a comment from a `#` in some text, so comments go
        // first. After that quotes and backslashes only get in the way.
        let withoutComments = command.replacingOccurrences(
            of: #"('[^']*'|"(?:\\[\s\S]|[^"\\])*"|\\[\s\S])|(?<![^\s;&|()])#.*"#,
            with: "$1",
            options: .regularExpression
        )
        func unquoted(_ text: String) -> String { text.filter { !#"'"\"#.contains($0) } }
        let path = pathInHome(of: script)
        let home = NSRegularExpression.escapedPattern(for: unquoted(String(script.dropLast(path.count))))
        let pattern = #"(?<![^\s;&|()<>=`])(?:~|\$HOME|\$\{HOME\}|\#(home))"#
            + NSRegularExpression.escapedPattern(for: path) + #"(?![\w./-])"#
        return unquoted(withoutComments).range(of: pattern, options: .regularExpression) != nil
    }

    /// Every `command` under a value.
    private static func commands(in value: Any) -> [String] {
        if let object = value as? [String: Any] {
            return object.flatMap { key, value in
                key == "command" ? [value as? String ?? ""] : commands(in: value)
            }
        }
        return (value as? [Any] ?? []).flatMap(commands(in:))
    }
}
