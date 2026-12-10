import Foundation

/// The compact, tool-agnostic view of active agent work. Provider identity is
/// useful in the expanded session list, but the notch itself should answer the
/// immediate question: what is running, waiting, or blocked right now?
public struct SessionStatusSummary: Equatable, Sendable {
    public let runningCount: Int
    public let waitingCount: Int
    public let blockedCount: Int

    public var activeSessionCount: Int {
        runningCount + waitingCount + blockedCount
    }

    public init(sessions: [AgentSession]) {
        runningCount = sessions.count { $0.status.summaryKind == .running }
        waitingCount = sessions.count { $0.status.summaryKind == .waiting }
        blockedCount = sessions.count { $0.status.summaryKind == .blocked }
    }

    public struct StatusEntry: Equatable, Sendable, Identifiable {
        public enum Kind: String, Sendable, CaseIterable {
            case running
            case waiting
            case blocked
        }

        public let kind: Kind
        public let count: Int

        public var id: Kind { kind }

        public init(kind: Kind, count: Int) {
            self.kind = kind
            self.count = count
        }
    }

    /// The bar only surfaces states that actually exist right now: a
    /// zero-count indicator is visual noise, so it leaves no slot behind.
    public var visibleEntries: [StatusEntry] {
        [
            StatusEntry(kind: .running, count: runningCount),
            StatusEntry(kind: .waiting, count: waitingCount),
            StatusEntry(kind: .blocked, count: blockedCount),
        ].filter { $0.count > 0 }
    }

    /// What VoiceOver says for the collapsed bar: the counts it draws, in the
    /// order it draws them, or the idle mark's meaning when there are none.
    public var accessibilityLabel: String {
        let entries = visibleEntries
        guard !entries.isEmpty else { return "No active agents" }
        return entries
            .map { "\($0.count) \($0.kind.accessibilityName)" }
            .joined(separator: ", ")
    }
}

public extension SessionStatus {
    /// The bar's vocabulary for a live status. An ended session has none:
    /// `StateStore` filters it out before any view sees it.
    var summaryKind: SessionStatusSummary.StatusEntry.Kind? {
        switch self {
        case .working: .running
        case .idle: .waiting
        case .needsAttention: .blocked
        case .ended: nil
        }
    }
}

public extension SessionStatusSummary.StatusEntry.Kind {
    /// User-facing status word, shared by the bar and the session rows. It
    /// mirrors the README "Session states" table, so VoiceOver reads the same
    /// words the compact indicators stand for.
    var accessibilityName: String {
        switch self {
        case .running: "running"
        case .waiting: "waiting"
        case .blocked: "blocked"
        }
    }
}
