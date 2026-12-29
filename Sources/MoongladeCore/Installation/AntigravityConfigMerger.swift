import Foundation

/// Antigravity's two configuration files. `hooks.json` maps hook names to
/// their handlers, so Moonglade adds one entry under its own name and never
/// reads another. `settings.json` has a single `statusLine` command, which
/// Moonglade takes only while nothing else holds it.
///
/// Both files travel between Macs in dotfiles, and a command Moonglade wrote
/// names the home directory it was installed in. Only a command for this home
/// is its own: one for another belongs to the Moonglade of another Mac, which
/// would be undone there by a change made here.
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
        guard try containsHooks(hooksData: hooksData, hookCommand: hookCommand),
              var entry = root[hookName] as? [String: Any] else {
            return try JSONSettingsFile.serialized(root)
        }
        for (event, value) in entry {
            guard let items = value as? [Any], !items.isEmpty else { continue }
            let remaining = items.compactMap { removing(ownCommands(hookCommand), from: $0) }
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

    /// True when the file holds a handler Moonglade wrote for this home — the
    /// read-only counterpart of `removeHooks`.
    public static func containsHooks(hooksData: Data, hookCommand: String) throws -> Bool {
        let entry = try JSONSettingsFile.root(hooksData)[hookName] ?? [String: Any]()
        return !ownCommands(hookCommand).isDisjoint(with: commands(in: entry))
    }

    /// True when a command in either file names the script, in whichever home:
    /// one its user wrote around it, or another Mac's.
    public static func mentions(_ script: String, in data: Data) throws -> Bool {
        commands(in: try JSONSettingsFile.root(data)).contains { $0.contains(pathInHome(of: script)) }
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
        return runs(statusLineCommand, in: command) ? .chained : .foreign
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

    /// The entry with every hook this build installs in it: a missing one goes
    /// last in its event's list, and nothing else changes.
    private static func merged(_ existing: Any, hookCommand: String) throws -> [String: Any] {
        guard var entry = existing as? [String: Any] else {
            throw SettingsFileError(reason: "\"\(hookName)\" is not an object")
        }
        for event in events {
            guard let items = (entry[event.name] ?? [Any]()) as? [Any] else {
                throw SettingsFileError(reason: "\"\(hookName).\(event.name)\" is not a list")
            }
            let command = command(hookCommand, for: event.name)
            guard !commands(in: items).contains(command) else { continue }
            let handler: [String: Any] = ["type": "command", "command": command, "timeout": hookTimeoutSeconds]
            entry[event.name] = items + [event.matcher.map { ["matcher": $0, "hooks": [handler]] } ?? handler]
        }
        return entry
    }

    /// One item of an event's list, a handler or a matcher group of them,
    /// without the handlers that run one of `commands`; nil when that leaves
    /// nothing of it.
    private static func removing(_ commands: Set<String>, from item: Any) -> Any? {
        guard var object = item as? [String: Any] else { return item }
        if let command = object["command"] as? String, commands.contains(command) { return nil }
        guard let handlers = object["hooks"] as? [Any], !handlers.isEmpty else { return object }
        let remaining = handlers.compactMap { removing(commands, from: $0) }
        guard !remaining.isEmpty else { return nil }
        object["hooks"] = remaining
        return object
    }

    private static func command(_ hookCommand: String, for event: String) -> String {
        "\(JSONSettingsFile.shellQuote(hookCommand)) \(JSONSettingsFile.shellQuote(event))"
    }

    private static func ownCommands(_ hookCommand: String) -> Set<String> {
        Set(events.map { command(hookCommand, for: $0.name) })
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
