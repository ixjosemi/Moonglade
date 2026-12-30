import CoreGraphics
import Foundation

/// One tile of the setup window's second step.
public struct SetupAgent: Equatable, Identifiable, Sendable {
    public enum State: Equatable, Sendable {
        case notInstalled
        case available
        case connecting
        case connected
        /// What stands in the way, naming the agent and the file.
        case failed(String)
    }

    public let agent: AgentIntegration
    public internal(set) var state = State.notInstalled
    public private(set) var isPicked = false
    /// What connecting it left undone, for as long as that is so.
    public internal(set) var remark: String?

    public var id: AgentIntegration { agent }

    init(agent: AgentIntegration) {
        self.agent = agent
    }

    public var problem: String? {
        if case let .failed(problem) = state { problem } else { nil }
    }

    /// Every agent on this Mac starts picked. A failure stays on its tile
    /// until the user acts on it or the agent turns out to be connected.
    mutating func see(isInstalled: Bool, connection: AgentConnection) {
        if connection != .partial { remark = nil }
        if connection != .absent {
            state = .connected
            isPicked = true
        } else if !isInstalled {
            state = .notInstalled
            isPicked = false
        } else if state == .notInstalled || state == .connected {
            state = .available
            isPicked = true
        }
    }

    mutating func toggle() {
        guard state == .available || problem != nil else { return }
        isPicked = state == .available && !isPicked
        state = .available
    }

    /// What VoiceOver adds to the agent's name.
    public var spokenState: String {
        switch state {
        case .notInstalled: "Not installed"
        case .available: isPicked ? "Picked" : "Not picked"
        case .connecting: "Connecting"
        case .connected: "Connected"
        case .failed: "Could not be connected"
        }
    }
}

public struct SetupNote: Equatable, Sendable {
    public let text: String
    public let isProblem: Bool
}

/// What each step says, and how much moon and water it shows.
extension SetupController {
    public var heading: String { heading(of: step) }
    public var explanation: String { explanation(of: step) }
    public var note: SetupNote? { note(of: step) }

    /// By step, because the one sliding away keeps its own words, and the next
    /// one brings its own along.
    public func heading(of step: Step) -> String {
        switch step {
        case .notch: "Moonglade lives in your notch"
        case .agents: "Which agents do you use?"
        case .practice: isPracticeDone ? "You’re set" : "Try it: a session needs you"
        }
    }

    public func explanation(of step: Step) -> String {
        switch step {
        case .notch:
            "It counts your agent sessions and takes you to the one that needs you."
        case .agents where !agents.isEmpty && agents.allSatisfy { $0.state == .notInstalled }:
            "None of these is on your Mac yet. Install one and it lights up here."
        case .agents:
            "Pick the ones Moonglade should watch."
        case .practice:
            isPracticeDone
                ? "Moonglade stays up there. Sounds, limits and the rest are in Settings."
                : "Point at the notch and click the session with the red dot."
        }
    }

    public func note(of step: Step) -> SetupNote? {
        let remarks = agents.compactMap(\.remark)
        switch step {
        case .notch:
            return nil
        case .agents:
            if !failed.isEmpty {
                return SetupNote(text: (failed.compactMap(\.problem) + remarks).joined(separator: "\n"), isProblem: true)
            }
            return SetupNote(
                text: !newlyConnected.isEmpty && pending.isEmpty
                    ? (["Connected. \(restartReminder)"] + remarks).joined(separator: "\n")
                    : "Moonglade adds its hooks to each agent’s own configuration and leaves the rest alone.",
                isProblem: false
            )
        case .practice:
            // The one thing left to do, and the step before slid away too soon
            // to act on it.
            guard isPracticeDone, !newlyConnected.isEmpty else { return nil }
            return SetupNote(text: restartReminder, isProblem: false)
        }
    }

    /// OpenCode loads plugins in a service that outlives its windows.
    private var restartReminder: String {
        let restart = "Restart any agent that was already open."
        return newlyConnected.contains(.opencode)
            ? "\(restart) For OpenCode, also run “opencode service restart”."
            : restart
    }

    public var withoutFailedTitle: String {
        failed.count == 1 ? "Go on without it" : "Go on without them"
    }

    public var backTitle: String {
        step == .notch ? "Skip setup" : "Back"
    }

    public var mainTitle: String {
        switch step {
        case .notch: return "Set up"
        case .agents:
            if isConnecting { return "Connecting…" }
            if !failed.isEmpty { return "Try again" }
            guard !pending.isEmpty else { return "Continue" }
            return "Connect \(pending.count) \(pending.count == 1 ? "agent" : "agents")"
        case .practice: return isPracticeDone ? "Done" : "Finish without trying"
        }
    }

    /// How much of the moon is lit: it waxes with each step, and is full once
    /// the practice session has been opened.
    public var moonlight: CGFloat {
        switch step {
        case .notch: 0.13
        case .agents: 0.52
        case .practice: isPracticeDone ? 1 : 0.9
        }
    }

    /// How far down the water the moon's reflection reaches, as a fraction of
    /// it; past the bottom edge at the end, so none of it stays dark.
    public var glade: CGFloat {
        switch step {
        case .notch: 0
        case .agents: 0.22
        case .practice: isPracticeDone ? 1.18 : 0.36
        }
    }
}

enum SetupText {
    /// Moonglade's own errors say what to fix. The system's print as a dump of
    /// domains and codes, and only their localized text is for people.
    static func problem(with agent: AgentIntegration, error: Error) -> String {
        let text = switch error {
        case let error as InstallationError: error.description
        case let error as ResourceError: error.description
        default: error.localizedDescription
        }
        return sentence("\(agent.name): \(text)")
    }

    static func sentence(_ text: String) -> String {
        text.hasSuffix(".") ? text : text + "."
    }
}

extension AgentSession {
    /// The session the last step practises with: blocked, then running once
    /// clicked. It has no process and no terminal, and says what it is where
    /// a real row names its project. `StateStore` keeps it in memory.
    static func practice(isOpened: Bool, now: Date = Date()) -> AgentSession {
        AgentSession(
            tool: .claude,
            sessionID: "moonglade-practice",
            pid: 0,
            status: isOpened ? .working : .needsAttention,
            attentionReason: isOpened ? nil : .permission,
            cwd: "/practice session",
            startedAt: now,
            updatedAt: now,
            sessionTitle: "Run the migration tests"
        )
    }
}

/// The moon's dark side, drawn over a photograph of a full one.
public enum MoonPhase {
    /// The part of a disc around the origin that is not lit, with y growing
    /// downwards: its left limb, closed by the terminator, which bulges right
    /// before the half moon and left after it.
    public static func shade(lit: CGFloat, radius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: -radius))
        addHalfEllipse(to: path, bulge: -radius, from: -radius)
        addHalfEllipse(to: path, bulge: radius * (1 - 2 * lit), from: radius)
        path.closeSubpath()
        return path
    }

    /// From (0, start) to (0, -start) through (bulge, 0).
    private static func addHalfEllipse(to path: CGMutablePath, bulge: CGFloat, from start: CGFloat) {
        // The control point offset that makes a cubic follow a quarter circle.
        let handle: CGFloat = 0.5523
        path.addCurve(
            to: CGPoint(x: bulge, y: 0),
            control1: CGPoint(x: bulge * handle, y: start),
            control2: CGPoint(x: bulge, y: start * handle)
        )
        path.addCurve(
            to: CGPoint(x: 0, y: -start),
            control1: CGPoint(x: bulge, y: -start * handle),
            control2: CGPoint(x: bulge * handle, y: -start)
        )
    }
}
