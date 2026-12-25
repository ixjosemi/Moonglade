import Foundation

/// Reads Claude Code's `PermissionRequest` hook input and writes the hook's
/// answer. Both sides start from the same payload: the app shows what
/// `decode` made of it, and the hook that received it answers with
/// `response`, so nothing the app says can add to or alter what was asked.
public enum ClaudePermissionRequest {
    private static let event = "PermissionRequest"
    /// These ask the user something other than yes or no.
    private static let terminalOnlyTools: Set<String> = ["AskUserQuestion", "ExitPlanMode"]
    /// The longest tool name Claude's API accepts.
    private static let maximumToolNameLength = 128
    /// Far past any tool's input: keys in one object, and in all of them.
    private static let maximumObjectWidth = 1_000
    private static let maximumKeys = 10_000
    /// Claude sends one to three.
    private static let maximumSuggestions = 16
    private static let maximumLabelSubject = 40
    private static let maximumFullLabelSubject = 2_000

    /// nil when the payload is malformed, is not a `PermissionRequest`, or is
    /// a tool that must stay in the terminal.
    public static func decode(_ payload: Data, agentProcessID: Int32? = nil) -> InteractionRequest? {
        guard let root = object(from: payload),
              root["hook_event_name"] as? String == event,
              let sessionID = root["session_id"] as? String, !sessionID.isEmpty,
              let toolName = root["tool_name"] as? String, !toolName.isEmpty,
              toolName.unicodeScalars.count <= maximumToolNameLength,
              !terminalOnlyTools.contains(toolName),
              let toolInput = root["tool_input"] as? [String: Any] else { return nil }
        let presentation = InteractionPresentation(toolName: toolName, input: toolInput)
        var choices = [InteractionChoice(decision: .deny, label: "Deny")]
        if presentation.isWhole {
            choices.append(InteractionChoice(decision: .allowOnce, label: "Allow once"))
            let offered = suggestions(in: root).enumerated().compactMap { index, entry in
                label(for: entry).map {
                    InteractionChoice(decision: .suggestion(index: index), label: $0.short, fullLabel: $0.full)
                }
            }
            // Two buttons that read the same could not be told apart.
            let uses = Dictionary(grouping: offered, by: \.label)
            choices += offered.filter { uses[$0.label]?.count == 1 }
        }
        return InteractionRequest(
            tool: .claude,
            sessionID: sessionID,
            agentProcessID: agentProcessID,
            agentID: root["agent_id"] as? String,
            agentType: (root["agent_type"] as? String).map {
                DisplayText($0, singleLine: true).shortened(to: maximumLabelSubject).text
            },
            fingerprint: ToolCallFingerprint(toolName: toolName, toolInput: toolInput),
            content: presentation.content,
            choices: choices
        )
    }

    /// The exact bytes for Claude's stdout, built from the payload the hook
    /// itself received. nil when the decision is not one this payload offers.
    public static func response(to payload: Data, decision: InteractionDecision) -> Data? {
        guard let request = decode(payload),
              request.choices.contains(where: { $0.decision == decision }),
              let root = object(from: payload) else { return nil }
        var answer: [String: Any]
        switch decision {
        case .allowOnce:
            answer = ["behavior": "allow"]
        case .deny:
            answer = ["behavior": "deny", "message": "The user denied this request from Moonglade."]
        case let .suggestion(index):
            answer = ["behavior": "allow", "updatedPermissions": [suggestions(in: root)[index]]]
        }
        return try? JSONSerialization.data(
            withJSONObject: ["hookSpecificOutput": ["hookEventName": event, "decision": answer]],
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
    }

    // MARK: - Payload

    /// The payload, only if Foundation and JavaScript read the same thing in
    /// it: what is shown has to be what Claude runs.
    private static func object(from payload: Data) -> [String: Any]? {
        // Foundation also reads UTF-16 and UTF-32, which the repeated key scan
        // cannot follow. No UTF-8 JSON holds a raw NUL, and both of those do.
        guard !payload.contains(0),
              let value = try? JSONSerialization.jsonObject(with: payload),
              // -1e999 parses to an infinity that raises when written back.
              JSONSerialization.isValidJSONObject(value),
              hasReadableKeys(value),
              keyCount(value) <= maximumKeys,
              hasUniqueKeys(payload) else { return nil }
        return value as? [String: Any]
    }

    private static func hasUniqueKeys(_ payload: Data) -> Bool {
        do {
            return try JSONDuplicateKeyScanner.firstDuplicateKey(in: payload) == nil
        } catch {
            return false
        }
    }

    /// Two spellings of one accented key are different keys in JSON and the
    /// same one in a Swift dictionary, which would silently keep just one.
    /// Wide objects are refused because the repeated key scan takes time
    /// quadratic in the width of an object.
    private static func hasReadableKeys(_ value: Any) -> Bool {
        if let object = value as? NSDictionary {
            return object.count <= maximumObjectWidth
                && Set(object.allKeys.compactMap { $0 as? String }).count == object.count
                && object.allValues.allSatisfy(hasReadableKeys)
        }
        return (value as? NSArray)?.allSatisfy(hasReadableKeys) ?? true
    }

    private static func keyCount(_ value: Any) -> Int {
        if let object = value as? NSDictionary {
            return object.allValues.reduce(object.count) { $0 + keyCount($1) }
        }
        return (value as? NSArray)?.reduce(0) { $0 + keyCount($1) } ?? 0
    }

    // MARK: - Suggestions

    private static func suggestions(in root: [String: Any]) -> [Any] {
        Array((root["permission_suggestions"] as? [Any] ?? []).prefix(maximumSuggestions))
    }

    /// What a suggestion does, in words, starting with the allowing: each one
    /// also lets the pending call run. nil unless every part of it is
    /// understood: one that cannot be described exactly is not offered.
    private static func label(for entry: Any) -> (short: String, full: String?)? {
        guard let entry = entry as? [String: Any],
              let scope = (entry["destination"] as? String).flatMap(scope) else { return nil }
        let verb: String
        let subject: String
        switch entry["type"] as? String {
        case "addRules":
            guard Set(entry.keys) == ["type", "rules", "behavior", "destination"],
                  entry["behavior"] as? String == "allow",
                  let rules = entry["rules"] as? [Any], !rules.isEmpty else { return nil }
            let names = rules.compactMap(ruleName)
            guard names.count == rules.count, let list = list(names) else { return nil }
            verb = "Always allow "
            subject = list
        case "addDirectories":
            guard Set(entry.keys) == ["type", "directories", "destination"],
                  let directories = entry["directories"] as? [String],
                  !directories.isEmpty, !directories.contains(""),
                  let list = list(directories) else { return nil }
            verb = "Allow and give access to "
            subject = list
        case "setMode":
            guard Set(entry.keys) == ["type", "mode", "destination"],
                  let change = (entry["mode"] as? String).flatMap(modeChange) else { return nil }
            return ("\(change) \(scope)", nil)
        default:
            return nil
        }
        let text = DisplayText(subject, singleLine: true)
        guard text.text.utf8.count <= maximumFullLabelSubject else { return nil }
        // Only the subject is cut: how far the rule reaches always shows.
        let short = text.shortened(to: maximumLabelSubject)
        return (
            "\(verb)\(short.text) \(scope)",
            short.text == text.text && text.hasPredictableWidth ? nil : "\(verb)\(text.text) \(scope)"
        )
    }

    /// nil when an item holds the separator itself: one directory called
    /// "/a, /b" must not read as two.
    private static func list(_ items: [String]) -> String? {
        items.contains { $0.contains(", ") } ? nil : items.joined(separator: ", ")
    }

    private static func ruleName(_ rule: Any) -> String? {
        guard let rule = rule as? [String: Any],
              Set(rule.keys).isSubset(of: ["toolName", "ruleContent"]),
              let toolName = rule["toolName"] as? String, !toolName.isEmpty else { return nil }
        guard let content = rule["ruleContent"] else { return "every use of \(toolName)" }
        // An empty content could mean nothing or everything.
        guard let content = content as? String, !content.isEmpty else { return nil }
        return "\(toolName)(\(content))"
    }

    private static func scope(_ destination: String) -> String? {
        switch destination {
        case "session": "for this session"
        case "localSettings": "in this project (local settings)"
        case "projectSettings": "in this project (shared settings)"
        case "userSettings": "in every project (user settings)"
        default: nil
        }
    }

    private static func modeChange(_ mode: String) -> String? {
        switch mode {
        case "acceptEdits": "Allow and accept edits"
        case "plan": "Allow and switch to plan mode"
        case "default": "Allow and switch to the default permission mode"
        default: nil
        }
    }
}
