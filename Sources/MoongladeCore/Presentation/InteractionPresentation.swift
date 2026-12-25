import Foundation

/// Turns a tool call into what the panel shows. Every field of the input ends
/// up on screen: one no section describes is listed as JSON, never dropped.
struct InteractionPresentation {
    /// Past either limit nobody reads to the end, so nothing is offered that
    /// would approve it.
    static let maximumBytes = 64 * 1024
    static let maximumLines = 2_000
    /// In UTF-8 bytes.
    static let maximumSummaryLength = 100
    /// A longer tool name may not fit the block's header, so the content
    /// repeats it. In UTF-8 bytes, and for the narrowest panel.
    static let maximumHeaderNameLength = 24

    let content: InteractionContent
    /// False when the content was too large and only a notice is shown.
    let isWhole: Bool

    init(toolName: String, input: [String: Any]) {
        var builder = Builder(remaining: input)
        let summary = builder.describe(toolName)
        let name = DisplayText(toolName, singleLine: true)
        isWhole = builder.isWhole
        content = InteractionContent(
            toolName: name.text,
            summary: summary.text,
            sections: isWhole ? builder.sections : [.init(
                kind: .plain,
                title: "Too large to show here",
                text: "Review this request in the terminal. From Moonglade it can only be denied."
            )]
        )
    }
}

private struct Builder {
    /// Input no section has shown yet.
    var remaining: [String: Any]
    var sections: [InteractionContent.Section] = []
    private var isTooLarge = false
    private var subjectTitle: String?

    init(remaining: [String: Any]) {
        self.remaining = remaining
    }

    var isWhole: Bool {
        !isTooLarge
            && sections.reduce(0) { $0 + $1.text.utf8.count } <= InteractionPresentation.maximumBytes
            && sections.reduce(0) { $0 + Self.lines(in: $1.text) } <= InteractionPresentation.maximumLines
    }

    /// Fills the sections and returns the one-line summary.
    mutating func describe(_ toolName: String) -> DisplayText {
        let summary: DisplayText
        switch toolName {
        case "Bash":
            guard let command = take("command") else { return describeInput() }
            addBlock(.plain, title: "Command", command)
            if let description = take("description"), !description.isEmpty {
                addBlock(.note, title: "Description", description)
            }
            summary = Self.summary(ofCommand: command)
        case "Edit", "MultiEdit":
            guard let path = take("file_path") else { return describeInput() }
            summary = addSubject("File", path)
            addEdits()
        case "Write":
            guard let path = take("file_path") else { return describeInput() }
            summary = addSubject("File", path)
            if let content = take("content") { addBlock(.added, title: "Content", content) }
        case "NotebookEdit":
            guard let path = take("notebook_path") else { return describeInput() }
            summary = addSubject("File", path)
            if let source = take("new_source") { addBlock(.added, title: "New source", source) }
        case "Read":
            guard let path = take("file_path") else { return describeInput() }
            summary = addSubject("File", path)
        case "WebFetch":
            guard let url = take("url") else { return describeInput() }
            summary = addSubject("URL", url, keepingEnd: false)
            if let prompt = take("prompt") {
                sections.append(.init(kind: .plain, title: "Prompt", text: DisplayText(prompt).text))
            }
        case "WebSearch":
            guard let query = take("query") else { return describeInput() }
            summary = addSubject("Query", query, keepingEnd: false)
        case "Glob", "Grep":
            guard let pattern = take("pattern") else { return describeInput() }
            summary = addSubject("Pattern", pattern, keepingEnd: false)
        default:
            // The header would cut it in the middle, which is where two tools
            // of one server differ.
            let name = DisplayText(toolName, singleLine: true)
            if name.text.utf8.count > InteractionPresentation.maximumHeaderNameLength || !name.hasPredictableWidth {
                sections.append(.init(kind: .plain, title: "Tool", text: name.text))
            }
            return describeInput()
        }
        if !remaining.isEmpty {
            // First, because what no view expects matters most: this is where
            // a command that leaves the sandbox says so.
            let described = sections
            sections = []
            addJSON(title: "Other fields")
            sections += described.enumerated().map { index, section in
                index > 0 ? section : .init(kind: section.kind, title: subjectTitle, text: section.text)
            }
        }
        return summary
    }

    // MARK: - Fields

    /// Removes a text field, so that whatever is left at the end is what no
    /// section showed. A field of another type stays behind.
    private mutating func take(_ key: String) -> String? {
        guard let text = remaining[key] as? String else { return nil }
        remaining[key] = nil
        return text
    }

    private mutating func addEdits() {
        if let edit = Edit(remaining) {
            Edit.keys.forEach { remaining[$0] = nil }
            add(edit)
        }
        if let entries = remaining["edits"] as? [[String: Any]] {
            let edits = entries.compactMap { Set($0.keys).isSubset(of: Edit.keys) ? Edit($0) : nil }
            if edits.count == entries.count, !edits.isEmpty {
                remaining["edits"] = nil
                edits.forEach { add($0) }
            }
        }
    }

    private mutating func add(_ edit: Edit) {
        addBlock(.removed, title: "Removed", edit.removed)
        addBlock(.added, title: "Added", edit.added)
        if edit.replacesAll { sections.append(.init(kind: .note, text: "Replaces every match in the file.")) }
    }

    /// A tool with no view of its own, or one whose input is not what that
    /// view expects.
    private mutating func describeInput() -> DisplayText {
        let summary = DisplayText(Self.json(remaining), singleLine: true)
            .shortened(to: InteractionPresentation.maximumSummaryLength)
        addJSON(title: sections.isEmpty ? nil : "Input")
        return summary
    }

    // MARK: - Sections

    /// What the tool acts on. It comes first and speaks for itself, so it has
    /// a title only when other fields are put before it.
    private mutating func addSubject(_ title: String, _ value: String, keepingEnd: Bool = true) -> DisplayText {
        let text = DisplayText(value, singleLine: true)
        guard !value.isEmpty else {
            addBlock(.plain, title: title, value)
            return .empty
        }
        subjectTitle = title
        sections.append(.init(kind: .plain, text: text.text))
        return text.shortened(to: InteractionPresentation.maximumSummaryLength, keepingEnd: keepingEnd)
    }

    private mutating func addBlock(_ kind: InteractionContent.Section.Kind, title: String, _ value: String) {
        if sections.isEmpty { subjectTitle = title }
        guard !value.isEmpty else {
            sections.append(.init(kind: .plain, title: title, text: DisplayText.empty.text))
            return
        }
        sections.append(.init(kind: kind, text: DisplayText(value).text))
    }

    private mutating func addJSON(title: String?) {
        // Indentation multiplies the size of deeply nested input, so it is
        // measured before it is laid out.
        guard Self.json(remaining).utf8.count <= InteractionPresentation.maximumBytes else {
            isTooLarge = true
            return
        }
        let text = Self.json(remaining, options: .prettyPrinted)
        guard text.utf8.count <= InteractionPresentation.maximumBytes else {
            isTooLarge = true
            return
        }
        sections.append(.init(kind: .plain, title: title, text: DisplayText(text).text))
    }

    // MARK: - Text

    private static func json(_ object: [String: Any], options: JSONSerialization.WritingOptions = []) -> String {
        let data = try? JSONSerialization.data(
            withJSONObject: object,
            options: options.union([.sortedKeys, .withoutEscapingSlashes])
        )
        return String(decoding: data ?? Data(), as: UTF8.self)
    }

    /// The first line with something on it, marked when it is not the only one.
    private static func summary(ofCommand command: String) -> DisplayText {
        let line = command.unicodeScalars.split(separator: "\n").first { line in
            line.contains { !$0.properties.isWhitespace }
        }
        guard let line else { return .empty }
        return DisplayText(String(line) + (lines(in: command) > 1 ? " …" : ""), singleLine: true)
            .shortened(to: InteractionPresentation.maximumSummaryLength)
    }

    /// Counted in scalars: as a character, CR LF is not a line feed. A final
    /// line feed ends the last line instead of starting another.
    private static func lines(in text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        let feeds = text.unicodeScalars.reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
        return text.unicodeScalars.last == "\n" ? feeds : feeds + 1
    }
}

private struct Edit {
    static let keys: Set<String> = ["old_string", "new_string", "replace_all"]

    let removed: String
    let added: String
    let replacesAll: Bool

    init?(_ input: [String: Any]) {
        guard let removed = input["old_string"] as? String,
              let added = input["new_string"] as? String else { return nil }
        if let flag = input["replace_all"] {
            guard let flag = flag as? Bool else { return nil }
            replacesAll = flag
        } else {
            replacesAll = false
        }
        self.removed = removed
        self.added = added
    }
}

/// Text that reads as what it is. Anything invisible, or able to move or
/// cover other text, is spelled out as `\u{XXXX}`. A backslash that already
/// stood before `u{` is spelled out too, so what looks like an escape is one:
/// the literal text and the character it names never look the same.
struct DisplayText {
    /// Stands in for an empty value, which on screen would look like a bug.
    static let empty = DisplayText(text: "(empty)")

    /// Marks stacked past this draw over the neighbouring lines. No living
    /// script needs more on one letter.
    private static let maximumStackedMarks = 4

    let text: String

    /// Whether a length in bytes says how wide the text is drawn. Some single
    /// characters are as wide as a sentence, enough to push the rest of a
    /// command off its row, and right-to-left letters reorder what surrounds
    /// them. Common scripts are listed; the rest is spelled out in full.
    var hasPredictableWidth: Bool {
        text.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0..<0x0590, 0x1E00...0x1EFF, 0x2010...0x2027, 0x3041...0x9FFF, 0xAC00...0xD7A3, 0xFE0F: true
            default: scalar.properties.isEmoji
            }
        }
    }

    private init(text: String) {
        self.text = text
    }

    /// Line feeds and tabs are kept unless the text has to fit on one line.
    /// Blanks that end a line are spelled out: after a backslash, one decides
    /// whether a shell takes the next line as a command of its own.
    init(_ raw: String, singleLine: Bool = false) {
        var shown = String.UnicodeScalarView()
        var previous: Unicode.Scalar?
        var stackedMarks = 0
        // Scalars, not characters: a character can carry invisible ones.
        let scalars = Array(raw.unicodeScalars)
        var endsLine = [Bool](repeating: false, count: scalars.count)
        var onlyBlanksFollow = true
        for index in scalars.indices.reversed() {
            let isBlank = scalars[index] == " " || scalars[index] == "\t"
            endsLine[index] = isBlank && onlyBlanksFollow
            onlyBlanksFollow = scalars[index] == "\n" || endsLine[index]
        }
        for (index, scalar) in scalars.enumerated() {
            let imitatesEscape = scalar == "\\" && scalars[(index + 1)...].starts(with: "u{".unicodeScalars)
            stackedMarks = Self.isMark(scalar) ? stackedMarks + 1 : 0
            let isLayout = scalar == "\n" || scalar == "\t"
            if endsLine[index] ? false : isLayout ? !singleLine
                : !imitatesEscape && stackedMarks <= Self.maximumStackedMarks && Self.isVisible(scalar, after: previous) {
                shown.append(scalar)
            } else {
                shown.append(contentsOf: Self.escape(scalar).unicodeScalars)
            }
            previous = scalar
        }
        self.init(text: String(shown))
    }

    private static func escape(_ scalar: Unicode.Scalar) -> String {
        // Not String(format:), which takes seconds on a megabyte of these.
        let digits = String(scalar.value, radix: 16, uppercase: true)
        return "\\u{" + String(repeating: "0", count: max(0, 4 - digits.count)) + digits + "}"
    }

    /// Cut to a number of UTF-8 bytes, ellipsis included.
    func shortened(to limit: Int, keepingEnd: Bool = false) -> DisplayText {
        guard text.utf8.count > limit else { return self }
        var budget = limit - "…".utf8.count
        let fits: (Unicode.Scalar) -> Bool = { scalar in
            budget -= String(scalar).utf8.count
            return budget >= 0
        }
        let scalars = text.unicodeScalars
        if keepingEnd {
            let end = scalars.reversed().prefix(while: fits).reversed()
            return DisplayText(text: "…" + String(String.UnicodeScalarView(end)))
        }
        return DisplayText(text: String(scalars.prefix(while: fits)) + "…")
    }

    private static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .spacingMark: true
        default: false
        }
    }

    private static func isVisible(_ scalar: Unicode.Scalar, after previous: Unicode.Scalar?) -> Bool {
        if scalar.isASCII { return scalar.value >= 0x20 && scalar.value != 0x7F }
        // An emoji's own presentation selector is part of how it is typed;
        // anywhere else a selector is a place to hide data.
        if scalar == "\u{FE0F}", let previous, !previous.isASCII, previous.properties.isEmoji { return true }
        // Braille's empty cell and the object placeholder are symbols to
        // Unicode and a gap to the eye.
        if scalar == "\u{2800}" || scalar == "\u{FFFC}" || scalar.properties.isDefaultIgnorableCodePoint { return false }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator,
             .privateUse, .surrogate, .unassigned:
            return false
        default:
            return true
        }
    }
}
