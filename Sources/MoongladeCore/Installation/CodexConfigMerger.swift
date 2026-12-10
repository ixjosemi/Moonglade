import Foundation

/// Reads and edits the root-table `notify` key of Codex's config.toml as
/// text, so every other byte of the user's file survives.
package enum CodexConfigMerger {
    /// The config with a root `notify` pointing at `script` prepended, or nil
    /// when the root table already sets `notify` — the key holds a single
    /// command, and replacing another tool's would silently disconnect it.
    static func merged(config: String, script: String) -> String? {
        guard rootNotifyValue(in: config) == nil else { return nil }
        // The top of the file is the only insertion point that is inside the
        // root table whatever the existing content: a multi-line value may
        // continue on a line that begins with "[".
        return notifyLine(script: script) + "\n" + config
    }

    /// The config without the line `merged` added, including the blank line
    /// that followed it.
    static func removed(config: String, script: String) -> String {
        let line = notifyLine(script: script)
        let withSeparator = config.replacingOccurrences(of: line + "\n", with: "", options: .literal)
        return withSeparator != config
            ? withSeparator
            : config.replacingOccurrences(of: line, with: "", options: .literal)
    }

    /// The value of the root table's `notify` key, if it sets one. Only
    /// key positions the scanner reached outside a value count, so a line
    /// reading `notify = …` inside a multi-line string is content.
    package static func rootNotifyValue(in config: String) -> String? {
        let root = rootTable(of: config)
        let assignments = root.keyStarts.lazy.compactMap { keyStart in
            root.text[keyStart...].range(
                of: #"^notify[ \t]*=[ \t]*"#,
                options: [.regularExpression, .anchored]
            )
        }
        guard let assignment = assignments.first else { return nil }
        let tail = root.text[assignment.upperBound...]
        guard tail.first == "[" else { return String(tail.prefix { !$0.isNewline }) }
        return String(bracketedPrefix(of: tail))
    }

    /// Whether a `notify` value runs `script`, directly or as an argument a
    /// chaining tool forwards to — escaped, because it travels as a nested string.
    static func notify(_ value: String, reaches script: String) -> Bool {
        value.replacingOccurrences(of: "\\", with: "", options: .literal).contains(script)
    }

    /// The command `notify` actually invokes, named by its last path component.
    static func notifyOwner(in value: String) -> String {
        guard let quoted = value.range(of: #""[^"]+""#, options: .regularExpression) else {
            return "another command"
        }
        let path = value[quoted].dropFirst().dropLast()
        return URL(fileURLWithPath: String(path)).lastPathComponent
    }

    private static func notifyLine(script: String) -> String {
        "notify = [\"\(escapedTomlString(script))\"]\n"
    }

    /// `.literal` compares code units: the default comparison is
    /// grapheme-aware and misses a quote or backslash a combining mark follows.
    private static func escapedTomlString(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\", options: .literal)
            .replacingOccurrences(of: "\"", with: "\\\"", options: .literal)
    }

    /// Everything before the first table header, and where each of its keys
    /// starts. A line that opens with "[" is a header only outside a value:
    /// inside a multi-line array or string it is content, so strings,
    /// comments and bracket depth are tracked. Scans Unicode scalars, not
    /// characters, so a combining mark cannot fuse with a quote or bracket
    /// and hide it.
    private static func rootTable(of config: String) -> (text: Substring, keyStarts: [String.Index]) {
        let scalars = config.unicodeScalars
        var depth = 0
        var atLineStart = true
        var keyStarts: [String.Index] = []
        var index = scalars.startIndex
        while index < scalars.endIndex {
            switch scalars[index] {
            case "\n":
                atLineStart = true
            case " ", "\t", "\r":
                break
            case "#":
                index = scalars[index...].firstIndex(of: "\n") ?? scalars.endIndex
                continue
            case "\"", "'":
                index = endOfString(in: scalars, from: index)
                atLineStart = false
                continue
            case "[":
                if atLineStart, depth == 0 { return (config[..<index], keyStarts) }
                depth += 1
                atLineStart = false
            case "]":
                depth = max(0, depth - 1)
                atLineStart = false
            default:
                if atLineStart, depth == 0 { keyStarts.append(index) }
                atLineStart = false
            }
            index = scalars.index(after: index)
        }
        return (config[...], keyStarts)
    }

    /// The index just past the string that opens at `start`: basic or
    /// literal, single-line or triple-quoted.
    private static func endOfString(
        in scalars: String.UnicodeScalarView,
        from start: String.Index
    ) -> String.Index {
        let quote = scalars[start]
        let delimiter = Array(repeating: quote, count: 3)
        let isMultiLine = scalars[start...].starts(with: delimiter)
        var index = scalars.index(start, offsetBy: isMultiLine ? 3 : 1)
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if quote == "\"", scalar == "\\" {
                index = scalars.index(index, offsetBy: 2, limitedBy: scalars.endIndex) ?? scalars.endIndex
                continue
            }
            if isMultiLine, scalars[index...].starts(with: delimiter) {
                return scalars.index(index, offsetBy: 3)
            }
            if !isMultiLine, scalar == quote || scalar == "\n" {
                return scalars.index(after: index)
            }
            index = scalars.index(after: index)
        }
        return scalars.endIndex
    }

    /// Consumes a TOML array, closing on bracket depth rather than at the first
    /// newline because the value may span lines, and ignoring brackets that sit
    /// inside strings — a forwarded chain carries whole quoted arrays as
    /// arguments.
    private static func bracketedPrefix(of tail: Substring) -> Substring {
        var depth = 0
        var inString = false
        var escaped = false
        for index in tail.indices {
            if escaped {
                escaped = false
                continue
            }
            switch tail[index] {
            case "\\": escaped = true
            case "\"": inString.toggle()
            case "[" where !inString: depth += 1
            case "]" where !inString:
                depth -= 1
                if depth == 0 { return tail[...index] }
            default: break
            }
        }
        return tail
    }
}
