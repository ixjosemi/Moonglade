import Foundation

/// One line of the setup window's Agents section.
public struct SetupIntegration: Equatable, Identifiable, Sendable {
    public enum State: Equatable, Sendable {
        case ready
        case notSetUp
        /// Installing would not help, or would be refused: what to do, in the
        /// doctor's own words.
        case needsUser(String)
    }

    public let title: String
    public let state: State

    public var id: String { title }

    init(_ check: DoctorCheck) {
        // Some checks are titled in lowercase, for the CLI's one-line report.
        title = check.title.prefix(1).uppercased() + check.title.dropFirst()
        if check.passed {
            state = .ready
        } else {
            state = check.fixedByInstall ? .notSetUp : .needsUser(check.detail)
        }
    }

    public var status: String {
        switch state {
        case .ready: "Ready"
        case .notSetUp: "Not set up"
        case .needsUser: "Needs attention"
        }
    }
}

/// One line of the setup window's Terminals section: an installed terminal
/// Moonglade can jump to, what macOS allows there, and the one thing worth
/// doing about it.
public struct SetupTerminal: Equatable, Identifiable, Sendable {
    public enum Activity: Equatable, Sendable {
        case askingForAccess
        case jumping
    }

    public enum Action: Equatable, Sendable {
        case allowAccess
        case openAutomationSettings
        case testJump
    }

    public let app: TerminalApp
    public internal(set) var access: AutomationAccess {
        // What a jump proved holds only while access does.
        didSet { if !access.allowsJump { jump = nil } }
    }
    public internal(set) var activity: Activity?
    public internal(set) var jump: JumpTest.Outcome?

    public var id: TerminalApp { app }

    init(app: TerminalApp, access: AutomationAccess) {
        self.app = app
        self.access = access
    }

    /// Nil while something is under way, and where only opening the terminal
    /// would help.
    public var action: Action? {
        guard activity == nil else { return nil }
        switch access {
        case .granted, .notNeeded: return .testJump
        case .notRequested: return .allowAccess
        case .denied: return .openAutomationSettings
        case .notRunning, .unknown: return nil
        }
    }

    public var status: String {
        switch activity {
        case .askingForAccess: return "Answer the macOS dialog to continue."
        case .jumping: return "Jumping to \(app.name)…"
        case nil: break
        }
        let line = jump.map { Self.result(of: $0, in: app) } ?? accessStatus
        // Said whatever else is true of it, not found out afterwards.
        return app.support == .appOnly
            ? "\(line) A jump can only bring \(app.name) forward, not select a pane."
            : line
    }

    private var accessStatus: String {
        switch access {
        case .granted:
            return "Allowed. Clicking a session selects its tab."
        case .notNeeded:
            return "Needs no permission."
        case .notRunning where app.support == .appOnly:
            return "Not open."
        case .notRequested:
            return "macOS needs your permission before Moonglade can jump here."
        case .denied:
            return "Turned off. Allow \(app.name) under Moonglade in Privacy & Security › Automation."
        case .notRunning:
            return "Not open. macOS can only tell while \(app.name) is running."
        case let .unknown(status):
            return "macOS could not tell whether jumps are allowed (error \(status))."
        }
    }

    /// Says what the test proved and nothing beyond it.
    private static func result(of jump: JumpTest.Outcome, in app: TerminalApp) -> String {
        switch jump {
        case .reached where app.support == .appOnly:
            return "It works: Moonglade brought \(app.name) forward."
        case .reached:
            return "It works: Moonglade found the front tab by its identifier and brought it forward."
        case .noWindow:
            return "\(app.name) has no window to jump to. Open one, then test again."
        case .notInFront:
            return "\(app.name) took the jump but did not come to the front."
        case .failed:
            switch app {
            case .ghostty: return "The jump failed. Ghostty must be 1.3 or later, with AppleScript turned on."
            case .cmux: return "The jump failed. cmux needs AppleScript turned on."
            default: return "The jump failed: \(app.name) did not answer as expected."
            }
        }
    }
}

extension SetupTerminal.Action {
    public var title: String {
        switch self {
        case .allowAccess: "Allow…"
        case .openAutomationSettings: "Open System Settings"
        case .testJump: "Test Jump"
        }
    }

    /// Several rows carry the same button, so VoiceOver hears which terminal
    /// each one is about.
    public func accessibilityLabel(for app: TerminalApp) -> String {
        switch self {
        case .allowAccess: "Allow Moonglade to control \(app.name)"
        case .openAutomationSettings: "Open System Settings to allow \(app.name)"
        case .testJump: "Test the jump to \(app.name)"
        }
    }
}

public enum SetupText {
    public static let title = "Moonglade is running"
    public static let summary = """
    The notch, or the top of a display without one, counts your agent sessions: a spinner for \
    running, a green dot for waiting, a red mark for blocked. Point at it to see them, and click \
    one to jump to its terminal.
    """
    public static let setUpExplanation =
        "Set Up adds Moonglade's hooks to each agent's own configuration and leaves the rest of it alone."
    public static let restartReminder =
        "Restart agents that were already running, so they pick up the hooks. For OpenCode, also run “opencode service restart”."

    /// The installed terminals a jump cannot reach, in one sentence; nil when
    /// there are none.
    public static func detectionOnly(_ apps: [TerminalApp]) -> String? {
        guard !apps.isEmpty else { return nil }
        let names = apps.map(\.name).formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
        return "Sessions in \(names) are listed in the notch too, but Moonglade can't jump to them."
    }
}
