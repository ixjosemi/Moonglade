import Foundation

/// Why a settings file cannot be rewritten without changing what it means.
public struct SettingsFileError: Error, Equatable, Sendable, CustomStringConvertible {
    public let reason: String

    public var description: String { reason }
}

/// The JSON settings files other tools own, read and written the same way
/// wherever Moonglade adds an entry of its own to one.
enum JSONSettingsFile {
    /// The settings object, refused when rewriting it would change its
    /// meaning. Foundation keeps the first of two duplicate keys while the
    /// tools that read these files, like `JSON.parse`, keep the last, so
    /// re-serializing such a file would silently swap which value is in effect.
    static func root(_ settingsData: Data) throws -> [String: Any] {
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: settingsData)
        } catch {
            throw SettingsFileError(reason: "the file is not valid JSON")
        }
        guard let root = parsed as? [String: Any] else {
            throw SettingsFileError(reason: "the top level is not a JSON object")
        }
        if let key = try JSONDuplicateKeyScanner.firstDuplicateKey(in: settingsData) {
            throw SettingsFileError(reason: "the key \"\(key)\" appears twice in one object")
        }
        return root
    }

    static func serialized(_ root: [String: Any]) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
    }

    /// `.literal` compares code units: the default comparison is
    /// grapheme-aware and misses a quote that a combining mark follows.
    static func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''", options: .literal))'"
    }
}
