import Darwin
import Foundation

/// Offers Claude Code's permission prompts in the panel while it is running.
///
/// It decides who may ask. A hook that cannot be tied to a session on the
/// panel, or whose agent has no prompt of its own to fall back on, is hung up
/// on, which leaves the agent exactly where it would be without Moonglade.
@MainActor
public final class PermissionPromptService {
    private static let admissionInterval: TimeInterval = 0.1

    /// Where the app listens and the hooks look. claude-hook.sh finds it
    /// relative to itself, so the two move together.
    public nonisolated static func socketURL(inMoongladeDirectory directory: URL) -> URL {
        directory.appendingPathComponent("permission.sock")
    }

    private let socketURL: URL
    private let coordinator: InteractionCoordinator
    private let sessions: @MainActor () -> [AgentSession]
    private let processes: PermissionProcessFacts
    private let admissionAttempts: Int
    private var server: PermissionSocketServer?
    /// Counts the stops, so a request that was on its way to the main thread
    /// during one is not shown after it.
    private var stopCount = 0
    /// Requests whose session is not on the panel yet, in order of arrival.
    /// They are kept where a withdrawal reaches them, so none is shown after
    /// it was settled.
    private var arriving: [(request: InteractionRequest, connection: PermissionSocketServer.Connection)] = []

    public convenience init(
        socketURL: URL,
        coordinator: InteractionCoordinator,
        sessions: @escaping @MainActor () -> [AgentSession]
    ) {
        self.init(socketURL: socketURL, coordinator: coordinator, processes: .system, sessions: sessions)
    }

    package init(
        socketURL: URL,
        coordinator: InteractionCoordinator,
        processes: PermissionProcessFacts,
        admissionAttempts: Int = 10,
        sessions: @escaping @MainActor () -> [AgentSession]
    ) {
        self.socketURL = socketURL
        self.coordinator = coordinator
        self.processes = processes
        self.admissionAttempts = admissionAttempts
        self.sessions = sessions
    }

    public var isListening: Bool { server != nil }

    public func start() throws {
        guard server == nil else { return }
        let startedAfter = stopCount
        server = try PermissionSocketServer(socketURL: socketURL) { [weak self, processes] connection, message in
            switch message {
            case let .withdrawal(withdrawal):
                connection.close()
                DispatchQueue.main.async { self?.withdraw(withdrawal) }
            case let .request(agentProcessID, payload):
                guard let hookProcessID = connection.peerProcessID,
                      processes.canOfferPrompt(from: hookProcessID, of: agentProcessID),
                      let request = ClaudePermissionRequest.decode(payload, agentProcessID: agentProcessID) else {
                    return connection.close()
                }
                connection.onDisconnect = {
                    DispatchQueue.main.async { self?.withdraw(request.id) }
                }
                DispatchQueue.main.async {
                    guard let self, self.stopCount == startedAfter else { return connection.close() }
                    self.arriving.append((request, connection))
                    self.admit(request.id, attemptsLeft: self.admissionAttempts)
                }
            }
        }
    }

    public func stop() {
        stopCount += 1
        server?.stop()
        server = nil
        arriving = []
        coordinator.withdrawAll()
    }

    /// The panel reads a session's document moments after its hook wrote it,
    /// so a session that just started gets about a second to appear.
    private func admit(_ id: UUID, attemptsLeft: Int) {
        guard let request = arriving.first(where: { $0.request.id == id })?.request else { return }
        let hasSession = sessions().contains {
            $0.tool == request.tool && $0.sessionID == request.sessionID && $0.pid == request.agentProcessID
        }
        guard hasSession || attemptsLeft == 0 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.admissionInterval) { [weak self] in
                self?.admit(id, attemptsLeft: attemptsLeft - 1)
            }
            return
        }
        // With everything else its session has waiting, so one that arrived
        // later never gets ahead by finding the session first.
        let isAdmitted: (InteractionRequest) -> Bool = {
            hasSession
                ? $0.sessionRowID == request.sessionRowID && $0.agentProcessID == request.agentProcessID
                : $0.id == id
        }
        let leaving = arriving.filter { isAdmitted($0.request) }
        arriving.removeAll { isAdmitted($0.request) }
        for (request, connection) in leaving {
            guard hasSession, coordinator.add(request, respond: { decision in
                connection.close(answering: decision.map(PermissionWire.Answer.init))
            }) else {
                connection.close()
                continue
            }
        }
    }

    private func withdraw(_ id: UUID) {
        arriving.removeAll { $0.request.id == id }
        coordinator.withdraw(id)
    }

    private func withdraw(_ withdrawal: InteractionWithdrawal) {
        let settled = arriving.filter { withdrawal.covers($0.request) }
        arriving.removeAll { withdrawal.covers($0.request) }
        settled.forEach { $0.connection.close() }
        coordinator.withdraw(withdrawal)
    }
}

/// What the kernel says about the processes behind a request; replaced in
/// tests, where both ends of the socket are one process.
package struct PermissionProcessFacts: Sendable {
    /// The hook runs as Claude's child, or below a shell or two.
    private static let maximumHookDepth = 3

    private let parentProcessID: @Sendable (pid_t) -> pid_t?
    private let printsToTerminal: @Sendable (pid_t) -> Bool
    private let arguments: @Sendable (pid_t) -> [String]

    package init(
        parentProcessID: @escaping @Sendable (pid_t) -> pid_t?,
        printsToTerminal: @escaping @Sendable (pid_t) -> Bool,
        arguments: @escaping @Sendable (pid_t) -> [String]
    ) {
        self.parentProcessID = parentProcessID
        self.printsToTerminal = printsToTerminal
        self.arguments = arguments
    }

    package static let system = PermissionProcessFacts(
        parentProcessID: { SystemProcessScanner.parentProcessID(of: $0) },
        printsToTerminal: { SystemProcessScanner.printsToControllingTerminal($0) },
        arguments: { SystemProcessScanner.arguments(of: $0) }
    )

    /// Whether `hook` was started by `agent`, and `agent` has a prompt in a
    /// terminal that carries on when the panel stays silent. Claude Code has
    /// none when it was asked to print, or when its output is not a terminal.
    package func canOfferPrompt(from hook: pid_t, of agent: pid_t) -> Bool {
        guard agent > 1, isHook(hook, startedBy: agent), printsToTerminal(agent) else { return false }
        let arguments = arguments(agent)
        // Unreadable arguments cannot rule a non-interactive run out.
        return !arguments.isEmpty && !arguments.dropFirst().contains(where: Self.asksToPrint)
    }

    private func isHook(_ hook: pid_t, startedBy agent: pid_t) -> Bool {
        var current = hook
        for _ in 0..<Self.maximumHookDepth {
            guard let parent = parentProcessID(current), parent > 1 else { return false }
            if parent == agent { return true }
            current = parent
        }
        return false
    }

    private static func asksToPrint(_ argument: String) -> Bool {
        // Short flags combine, as in `-cp`.
        argument == "--print"
            || argument.hasPrefix("-") && !argument.hasPrefix("--") && argument.contains("p")
    }
}
