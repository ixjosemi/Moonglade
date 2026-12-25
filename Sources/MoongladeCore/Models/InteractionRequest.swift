import CryptoKit
import Foundation

/// Something an agent asked and is waiting on, answerable from the panel.
///
/// It lives in memory only while it is pending: nothing here is `Codable`, so
/// it cannot reach a state document, a log or `moonglade debug` by accident.
public struct InteractionRequest: Identifiable, Equatable, Sendable {
    /// Minted by the app for this one ask. Every action names it, so a button
    /// can only ever answer the request it was drawn for.
    public let id: UUID
    public let tool: AgentTool
    /// The agent's own session identifier, as in `AgentSession.sessionID`.
    public let sessionID: String
    /// The agent process that is waiting. A session resumed in another
    /// terminal keeps its identifier, and must not inherit this request.
    public let agentProcessID: Int32?
    /// Set when a subagent asked; nil for the main conversation.
    public let agentID: String?
    public let agentType: String?
    public let fingerprint: ToolCallFingerprint
    public let content: InteractionContent
    /// In display order. Holds `.allowOnce` and `.deny` once each, unless the
    /// content could not be shown whole, when nothing that approves is here.
    public let choices: [InteractionChoice]

    /// `AgentSession.id` of the row this request belongs to.
    public var sessionRowID: String { "\(tool.rawValue)-\(sessionID)" }

    public init(
        id: UUID = UUID(),
        tool: AgentTool,
        sessionID: String,
        agentProcessID: Int32? = nil,
        agentID: String? = nil,
        agentType: String? = nil,
        fingerprint: ToolCallFingerprint,
        content: InteractionContent,
        choices: [InteractionChoice]
    ) {
        self.id = id
        self.tool = tool
        self.sessionID = sessionID
        self.agentProcessID = agentProcessID
        self.agentID = agentID
        self.agentType = agentType
        self.fingerprint = fingerprint
        self.content = content
        self.choices = choices
    }
}

/// What the user decided. It carries no rule: a suggestion travels as its
/// position in the list the agent sent, so the app cannot author or alter one.
public enum InteractionDecision: Hashable, Sendable {
    case allowOnce
    case deny
    case suggestion(index: Int)
}

/// One button.
public struct InteractionChoice: Hashable, Sendable {
    public let decision: InteractionDecision
    /// Short enough for a button.
    public let label: String
    /// The whole effect in words, present when `label` had to be cut. It is
    /// shown with the content, so it is read before the choice can be taken.
    public let fullLabel: String?

    public init(decision: InteractionDecision, label: String, fullLabel: String? = nil) {
        self.decision = decision
        self.label = label
        self.fullLabel = fullLabel
    }
}

/// What the user reads before deciding. Every string is already escaped:
/// control, ANSI and bidirectional characters appear as visible text.
public struct InteractionContent: Equatable, Sendable {
    public struct Section: Equatable, Sendable {
        /// A note is about the request and not part of what will run.
        public enum Kind: Equatable, Sendable { case plain, removed, added, note }
        public let kind: Kind
        /// Only where the text does not say by itself what it is.
        public let title: String?
        public let text: String

        public init(kind: Kind, title: String? = nil, text: String) {
            self.kind = kind
            self.title = title
            self.text = text
        }
    }

    public let toolName: String
    /// One line that tells this request from others when spoken.
    public let summary: String
    /// The whole request.
    public let sections: [Section]

    public init(toolName: String, summary: String, sections: [Section]) {
        self.toolName = toolName
        self.summary = summary
        self.sections = sections
    }
}

/// Recognises the same tool call in two hook payloads, since Claude Code gives
/// a permission request no `tool_use_id`. Only an equal call counts: one that
/// merely resembles it may still be waiting. Digests of names and values
/// alike, so holding or sending one exposes nothing.
public struct ToolCallFingerprint: Hashable, Codable, Sendable {
    public let toolName: String
    private let fieldDigests: [String: String]

    public init(toolName: String, toolInput: [String: Any]) {
        self.toolName = toolName
        // A finished call's input can spell out what the request left unsaid,
        // such as `"replace_all": false`; both mean the same.
        fieldDigests = Dictionary(uniqueKeysWithValues: toolInput.filter { !Self.isUnset($1) }.map {
            (Self.digest($0), Self.digest($1))
        })
    }

    private static func isUnset(_ value: Any) -> Bool {
        value is NSNull || (CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() && value as? Bool == false)
    }

    /// Wrapped in an array because a bare string or number is not a JSON
    /// document to `isValidJSONObject`, which must be asked first:
    /// serialising a non-finite number raises instead of throwing.
    private static func digest(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject([value]),
              let canonical = try? JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys]) else {
            return ""
        }
        return Data(SHA256.hash(data: canonical)).base64EncodedString()
    }
}

/// News that requests are settled elsewhere. It only ever takes a request off
/// the panel; it has no way to express a decision.
///
/// It exists because answering "Yes" in the terminal does not end the waiting
/// hook: Claude Code 2.1 kills it on "No", Esc and exit, but leaves it running
/// after an approval, so the connection closing cannot be the only signal.
public struct InteractionWithdrawal: Equatable, Codable, Sendable {
    public enum Scope: Equatable, Codable, Sendable {
        /// A tool call ran, so its prompt was answered. Same agent only.
        case toolFinished(ToolCallFingerprint)
        /// The main conversation moved on. Subagents may still be waiting.
        case turnEnded
        case sessionEnded
    }

    public let sessionID: String
    public let agentProcessID: Int32
    public let agentID: String?
    public let scope: Scope

    public init(sessionID: String, agentProcessID: Int32, agentID: String?, scope: Scope) {
        self.sessionID = sessionID
        self.agentProcessID = agentProcessID
        self.agentID = agentID
        self.scope = scope
    }

    /// Identical calls cannot be told apart, so one that finishes covers them
    /// all: keeping one might keep the one that ran.
    public func covers(_ request: InteractionRequest) -> Bool {
        guard request.sessionID == sessionID, request.agentProcessID == agentProcessID else { return false }
        switch scope {
        case let .toolFinished(call):
            return request.agentID == agentID && request.fingerprint == call
        case .turnEnded:
            return request.agentID == nil
        case .sessionEnded:
            return true
        }
    }
}
