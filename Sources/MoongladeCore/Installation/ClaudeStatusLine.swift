import Foundation

/// The status line setting that hands Claude Code's plan limits to Moonglade.
///
/// Claude Code gives them only to its status line command, and there is one.
/// So the user's own command stays whole inside Moonglade's, which passes the
/// same JSON to both: it prints what it always printed, also when Moonglade is
/// gone from this Mac.
package enum ClaudeStatusLine {
    private static let key = "statusLine"

    /// True as soon as the command reaches Moonglade, whoever wrote it.
    package static func isConnected(settingsData: Data) throws -> Bool {
        try command(in: ClaudeSettingsMerger.settingsRoot(settingsData))?.contains("claude-limits") ?? false
    }

    package static func connected(settingsData: Data, executable: String) throws -> Data {
        var root = try ClaudeSettingsMerger.settingsRoot(settingsData)
        var statusLine = root[key] as? [String: Any] ?? ["type": "command"]
        if let command = try command(in: root) {
            statusLine["command"] = opening(executable: executable) + command + closing
        } else {
            statusLine["command"] = recording(executable: executable)
        }
        root[key] = statusLine
        return try ClaudeSettingsMerger.serialized(root)
    }

    /// The settings with the user's command back as it was, or nil when there
    /// is nothing of Moonglade's to take out. A command the user wrote that
    /// reaches Moonglade on its own is theirs, and a status line that is not
    /// understood was never touched.
    package static func disconnected(settingsData: Data, executable: String) throws -> Data? {
        var root = try ClaudeSettingsMerger.settingsRoot(settingsData)
        guard var statusLine = root[key] as? [String: Any], let command = statusLine["command"] as? String else { return nil }
        let opening = opening(executable: executable)
        if command == recording(executable: executable) {
            root[key] = nil
        } else if command.hasPrefix(opening), command.hasSuffix(closing) {
            statusLine["command"] = String(command.dropFirst(opening.count).dropLast(closing.count))
            root[key] = statusLine
        } else {
            return nil
        }
        return try ClaudeSettingsMerger.serialized(root)
    }

    /// True when Moonglade's command was changed after it was connected, so the
    /// user's own can no longer be told apart inside it.
    package static func wasEdited(settingsData: Data, executable: String) throws -> Bool {
        let command = try command(in: ClaudeSettingsMerger.settingsRoot(settingsData)) ?? ""
        return command.contains(opening(executable: executable))
            && !(command.hasPrefix(opening(executable: executable)) && command.hasSuffix(closing))
    }

    private static func recording(executable: String) -> String {
        "\(ClaudeSettingsMerger.shellQuote(executable)) claude-limits"
    }

    /// The braces take the command on lines of its own, so a comment, a
    /// here-document or a trailing backslash in it ends where it did, and one
    /// that is empty is still a command. `$(cat)` drops the final newline that
    /// a command reading by lines waits for, so it is put back.
    private static func opening(executable: String) -> String {
        "moonglade_input=$(cat); printf '%s' \"$moonglade_input\" | \(recording(executable: executable)) 2>/dev/null; "
            + "printf '%s\\n' \"$moonglade_input\" | { :\n"
    }

    private static let closing = "\n\n}"

    private static func command(in root: [String: Any]) throws -> String? {
        guard let value = root[key] else { return nil }
        guard let statusLine = value as? [String: Any], let command = statusLine["command"] as? String else {
            throw ClaudeSettingsError(reason: "\"\(key)\" is not a command")
        }
        return command
    }
}