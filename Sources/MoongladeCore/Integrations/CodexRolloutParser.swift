import Foundation

public struct CodexRolloutParser: Sendable {
    private struct Envelope: Decodable {
        let timestamp: String
        let type: String
        let payload: Payload
    }

    private struct Payload: Decodable {
        let id: String?
        let cwd: String?
        let timestamp: String?
        let type: String?
        let parentThreadID: String?
        let source: Source?

        enum CodingKeys: String, CodingKey {
            case id, cwd, timestamp, type, source
            case parentThreadID = "parent_thread_id"
        }
    }

    private struct Source: Decodable {
        let isSubagent: Bool

        enum CodingKeys: String, CodingKey {
            case subagent
            case parentThreadID = "parent_thread_id"
        }

        /// Never throws: a shape this parser does not know must not drop the
        /// first `session_meta`, or the copied parent record behind it in a
        /// subagent rollout would bind instead. Unknown shapes read as a
        /// top-level session.
        init(from decoder: Decoder) {
            if let name = try? decoder.singleValueContainer().decode(String.self) {
                isSubagent = name == "subagent" || name.hasPrefix("subagent.")
            } else if let container = try? decoder.container(keyedBy: CodingKeys.self) {
                isSubagent = container.contains(.subagent) || container.contains(.parentThreadID)
            } else {
                isSubagent = false
            }
        }
    }

    private struct TokenCount: Decodable {
        struct Payload: Decodable {
            let type: String
            let rateLimits: RateLimits

            enum CodingKeys: String, CodingKey {
                case type
                case rateLimits = "rate_limits"
            }
        }

        struct RateLimits: Decodable {
            let limitID: String?
            let primary: Lenient<Window>?
            let secondary: Lenient<Window>?

            enum CodingKeys: String, CodingKey {
                case primary, secondary
                case limitID = "limit_id"
            }
        }

        struct Window: Decodable {
            let usedPercent: Double
            let windowMinutes: Double
            let resetsAt: TimeInterval

            enum CodingKeys: String, CodingKey {
                case usedPercent = "used_percent"
                case windowMinutes = "window_minutes"
                case resetsAt = "resets_at"
            }
        }

        let timestamp: String
        let type: String
        let payload: Payload
    }

    private static let decoder = JSONDecoder()
    // Codex writes millisecond timestamps; whole seconds are accepted too.
    // Both styles are Sendable values, so sharing them needs no lock.
    private static let fractionalTimestampStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let wholeSecondTimestampStyle = Date.ISO8601FormatStyle()
    private static let metadataMarker = Data(#""session_meta""#.utf8)
    private static let eventMarker = Data(#""event_msg""#.utf8)
    private static let tokenCountMarker = Data(#""token_count""#.utf8)
    /// The plan's own limit. Some models report one of their own beside it.
    private static let planLimitID = "codex"

    private let processID: Int32
    private var hasSeenMetadata = false
    private var sessionID: String?
    private var cwd: String?
    private var startedAt: Date?

    public init(processID: Int32) {
        self.processID = processID
    }

    public mutating func consume(line: Data) -> AgentSession? {
        // A conservative prefilter avoids decoding response/tool content.
        // Whitespace around the discriminator is allowed; the decoded
        // envelope below remains authoritative about the top-level type.
        guard line.range(of: Self.metadataMarker) != nil || line.range(of: Self.eventMarker) != nil,
              let envelope = try? Self.decoder.decode(Envelope.self, from: line) else {
            return nil
        }
        if envelope.type == "session_meta" {
            guard !hasSeenMetadata else { return nil }
            hasSeenMetadata = true
            guard envelope.payload.parentThreadID == nil,
                  envelope.payload.source?.isSubagent != true,
                  let id = envelope.payload.id, (1...128).contains(id.utf8.count),
                  let cwd = envelope.payload.cwd.flatMap(normalizedAbsolutePath),
                  let updatedAt = Self.parseDate(envelope.timestamp) else { return nil }
            sessionID = id
            self.cwd = cwd
            startedAt = envelope.payload.timestamp.flatMap(Self.parseDate) ?? updatedAt
            return makeSession(status: .working, reason: nil, updatedAt: updatedAt)
        }
        guard envelope.type == "event_msg", let eventType = envelope.payload.type else {
            return nil
        }
        guard let transition = Self.transition(for: eventType),
              let updatedAt = Self.parseDate(envelope.timestamp) else { return nil }
        return makeSession(status: transition.0, reason: transition.1, updatedAt: updatedAt)
    }

    /// The plan limits a `token_count` event carries. They belong to the
    /// account, so the session that reports them does not matter.
    package static func usageLimitReport(line: Data) -> UsageLimitReport? {
        guard line.range(of: tokenCountMarker) != nil,
              let event = try? decoder.decode(TokenCount.self, from: line),
              event.type == "event_msg", event.payload.type == "token_count",
              event.payload.rateLimits.limitID ?? planLimitID == planLimitID,
              let observedAt = parseDate(event.timestamp) else { return nil }
        let limits = event.payload.rateLimits
        let windows = [limits.primary, limits.secondary].compactMap { window -> UsageLimitWindow? in
            guard let window = window?.value,
                  let period = UsageLimitPeriod(minutes: window.windowMinutes) else { return nil }
            return UsageLimitWindow(
                period: period,
                usedPercentage: window.usedPercent,
                resetsAt: Date(timeIntervalSince1970: window.resetsAt)
            )
        }
        guard !windows.isEmpty else { return nil }
        return UsageLimitReport(tool: .codex, observedAt: observedAt, windows: windows)
    }

    private func makeSession(
        status: SessionStatus,
        reason: AttentionReason?,
        updatedAt: Date
    ) -> AgentSession? {
        guard let sessionID, let cwd, let startedAt else { return nil }
        return AgentSession(
            tool: .codex,
            sessionID: sessionID,
            pid: processID,
            status: status,
            attentionReason: reason,
            cwd: cwd,
            startedAt: startedAt,
            updatedAt: updatedAt
        )
    }

    private static func transition(
        for eventType: String
    ) -> (SessionStatus, AttentionReason?)? {
        let approvalEvents = [
            "exec_approval_request",
            "apply_patch_approval_request",
            "request_permissions",
            "request_user_input",
            "elicitation_request",
        ]
        if approvalEvents.contains(eventType) {
            return (.needsAttention, .permission)
        }
        if ["task_complete", "turn_complete"].contains(eventType) {
            return (.idle, .turnComplete)
        }
        if eventType == "turn_aborted" {
            return (.idle, nil)
        }
        if ["task_started", "turn_started", "exec_command_begin", "patch_apply_begin"]
            .contains(eventType) {
            return (.working, nil)
        }
        return nil
    }

    private static func parseDate(_ value: String) -> Date? {
        (try? fractionalTimestampStyle.parse(value)) ?? (try? wholeSecondTimestampStyle.parse(value))
    }
}
