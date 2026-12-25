import Foundation
import Observation

/// Holds the requests that are pending right now, each beside the closure that
/// answers the connection it came in on.
///
/// Three things end a request — an answer, a withdrawal, or closing — and only
/// `answer` carries a decision. Everything else calls the responder with nil,
/// which leaves the agent on its own prompt.
@MainActor
@Observable
public final class InteractionCoordinator {
    public typealias Responder = (InteractionDecision?) -> Void

    public static let maximumPendingRequests = 32

    /// In order of arrival. A request never changes once it is here.
    public private(set) var requests: [InteractionRequest] = []
    @ObservationIgnored private var responders: [UUID: Responder] = [:]

    public init() {}

    public func requests(forSessionRow rowID: String) -> [InteractionRequest] {
        requests.filter { $0.sessionRowID == rowID }
    }

    /// Returns false, without calling `respond`, when there is no room.
    @discardableResult
    public func add(_ request: InteractionRequest, respond: @escaping Responder) -> Bool {
        guard requests.count < Self.maximumPendingRequests, responders[request.id] == nil else { return false }
        responders[request.id] = respond
        requests.append(request)
        return true
    }

    /// Answers one request. A request that is gone, or a decision it never
    /// offered, does nothing.
    public func answer(_ id: UUID, with decision: InteractionDecision) {
        guard let request = requests.first(where: { $0.id == id }),
              request.choices.contains(where: { $0.decision == decision }) else { return }
        finish([id], with: decision)
    }

    public func withdraw(_ id: UUID) {
        finish([id], with: nil)
    }

    public func withdraw(_ withdrawal: InteractionWithdrawal) {
        finish(requests.filter(withdrawal.covers).map(\.id), with: nil)
    }

    /// Drops the requests whose session no longer has a row, or whose row now
    /// stands for another process.
    public func retain(sessions: [AgentSession]) {
        let processes = Dictionary(sessions.map { ($0.id, $0.pid) }) { first, _ in first }
        finish(requests.filter { processes[$0.sessionRowID] != $0.agentProcessID }.map(\.id), with: nil)
    }

    public func withdrawAll() {
        finish(requests.map(\.id), with: nil)
    }

    private func finish(_ ids: [UUID], with decision: InteractionDecision?) {
        guard !ids.isEmpty else { return }
        let finished = ids.compactMap { responders.removeValue(forKey: $0) }
        requests.removeAll { ids.contains($0.id) }
        finished.forEach { $0(decision) }
    }
}
