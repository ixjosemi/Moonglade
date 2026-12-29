import Foundation

/// A fixed set of sessions for taking screenshots of the real app.
///
/// `MOONGLADE_DEMO=1` points the app at a throwaway root seeded from here
/// instead of `~/.moonglade/state`, and the app then skips process
/// observation, so nothing reaps sessions whose processes do not exist. The
/// user's own state, session names and terminals are never read or touched.
/// `MOONGLADE_DEMO=permissions` is the same with two permission requests, and
/// `MOONGLADE_DEMO=setup` the same with the setup window open.
public struct DemoWorkspace: Sendable {
    public static let environmentKey = "MOONGLADE_DEMO"

    public let rootURL: URL

    public var stateDirectoryURL: URL {
        rootURL.appendingPathComponent("state", isDirectory: true)
    }

    public var nameOverridesFileURL: URL {
        rootURL.appendingPathComponent("session-names.json")
    }

    public init(rootURL: URL) {
        self.rootURL = rootURL
    }

    public static func isEnabled(in environment: [String: String]) -> Bool {
        environment[environmentKey] == "1" || showsPermissionRequests(in: environment) || showsSetup(in: environment)
    }

    /// `MOONGLADE_DEMO=permissions` adds `permissionRequests` to the same
    /// sessions. A variant of its own, so the captures `1` is retaken for
    /// keep matching the ones already published.
    public static func showsPermissionRequests(in environment: [String: String]) -> Bool {
        environment[environmentKey] == "permissions"
    }

    /// `MOONGLADE_DEMO=setup` opens the setup window over `setupSystem`.
    public static func showsSetup(in environment: [String: String]) -> Bool {
        environment[environmentKey] == "setup"
    }

    /// Made-up answers for the setup window in every demo: no agent's
    /// configuration is read, macOS is asked nothing and no terminal moves.
    /// Between them the rows show every state, and setting up and allowing
    /// access work, in memory.
    public static func setupSystem() -> SetupSystem {
        let answers = DemoSetupAnswers()
        return SetupSystem(
            checkInstallation: { [] },
            checkIntegrations: {
                [
                    DoctorCheck(title: "Claude Code hooks", passed: true, detail: ""),
                    DoctorCheck(title: "OpenCode plugin", passed: answers.isSetUp, detail: "", fixedByInstall: true),
                    DoctorCheck(
                        title: "Codex notify",
                        passed: false,
                        detail: """
                        ~/.codex/config.toml points notify at another-tool, which does not forward to ours — \
                        add ~/.moonglade/bin/codex-notify.sh to that tool's notify chain
                        """
                    ),
                    DoctorCheck(title: "Pi extension", passed: true, detail: ""),
                ]
            },
            preflight: {},
            install: { answers.setUp() },
            automationAccess: { app, askingUser in answers.access(to: app, askingUser: askingUser) },
            jump: { _ in .reached },
            isInstalled: { [.ghostty, .iTerm, .terminal, .cmux, .goatty, .wezTerm, .kitty].contains($0) },
            isRunning: { $0 != .terminal },
            isInFront: { _ in true }
        )
    }

    /// Two requests of the demo Claude session, held in memory like real ones
    /// and read by the same decoder: a command too long for its summary, and a
    /// subagent's edit.
    public static func permissionRequests() -> [InteractionRequest] {
        let command: [String: Any] = [
            "tool_name": "Bash",
            "tool_input": ["command": """
            set -euo pipefail
            swift build -c release --arch arm64
            for size in 16 32 128 256 512; do
              rsvg-convert -w "$size" assets/icon.svg -o ".build/icon-$size.png"
            done
            codesign --force --options runtime --sign - .build/Moonglade.app
            ditto -c -k --keepParent .build/Moonglade.app .build/Moonglade-arm64.zip
            shasum -a 256 .build/Moonglade-arm64.zip > .build/SHA256SUMS
            """],
            "permission_suggestions": [
                ["type": "setMode", "mode": "acceptEdits", "destination": "session"],
            ],
        ]
        let edit: [String: Any] = [
            "agent_id": "demo-agent",
            "agent_type": "code-reviewer",
            "tool_name": "Edit",
            "tool_input": [
                "file_path": "Sources/MoongladeCore/Services/GhosttySessionMatcher.swift",
                "old_string": "guard let title = pane.title else { return nil }",
                "new_string": """
                guard let title = pane.title, !title.isEmpty else { return nil }
                guard !Self.readsAsCommand(title) else { return nil }
                """,
            ],
        ]
        return [command, edit].compactMap { call in
            let payload = call.merging(
                ["hook_event_name": "PermissionRequest", "session_id": claudeSessionID]
            ) { $1 }
            return (try? JSONSerialization.data(withJSONObject: payload)).flatMap { ClaudePermissionRequest.decode($0) }
        }
    }

    /// Writes the demo projects and their state documents, and returns the
    /// sessions it saved. Elapsed times are measured back from `now`.
    @discardableResult
    public func seed(now: Date, showsPermissionRequests: Bool = false) throws -> [AgentSession] {
        let repository = StateRepository(directoryURL: stateDirectoryURL)
        try repository.prepareDirectory()
        let sessions = try Self.fixtures.map { fixture in
            let isAsking = showsPermissionRequests && fixture.sessionID == Self.claudeSessionID
            let project = try makeProject(fixture.project, branch: fixture.branch)
            return AgentSession(
                tool: fixture.tool,
                sessionID: fixture.sessionID,
                pid: ProcessInfo.processInfo.processIdentifier,
                status: isAsking ? .needsAttention : fixture.status,
                attentionReason: isAsking ? .permission : fixture.attentionReason,
                cwd: project.path,
                startedAt: now.addingTimeInterval(-fixture.elapsed),
                updatedAt: now,
                currentStep: fixture.currentStep,
                sessionTitle: fixture.title
            )
        }
        for session in sessions {
            try repository.save(session)
        }
        return sessions
    }

    /// Each project is a directory with only a `.git/HEAD`, which is all
    /// `GitWorkspaceInspector` reads to name the branch.
    private func makeProject(_ project: DemoProject, branch: String) throws -> URL {
        let directory = rootURL
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(project.slot, isDirectory: true)
            .appendingPathComponent(project.name, isDirectory: true)
        let git = directory.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        try Data("ref: refs/heads/\(branch)\n".utf8).write(to: git.appendingPathComponent("HEAD"))
        return directory
    }

    private struct DemoProject {
        /// Keeps two checkouts of one project apart on disk while the row,
        /// which shows only the last path component, names both the same.
        let slot: String
        let name: String
    }

    private struct Fixture {
        let tool: AgentTool
        let sessionID: String
        let status: SessionStatus
        let attentionReason: AttentionReason?
        let title: String
        let project: DemoProject
        let branch: String
        let currentStep: String?
        let elapsed: TimeInterval
    }

    private static let claudeSessionID = "demo-claude"

    /// Two running, one waiting at the prompt, one blocked on a permission
    /// ask: one of every state the collapsed bar counts.
    private static let fixtures: [Fixture] = [
        Fixture(
            tool: .claude, sessionID: claudeSessionID, status: .working, attentionReason: nil,
            title: "Refactor the session matcher",
            project: DemoProject(slot: "a", name: "moonglade"), branch: "feat/ghostty-identity",
            currentStep: nil, elapsed: 252
        ),
        Fixture(
            tool: .opencode, sessionID: "demo-opencode", status: .needsAttention, attentionReason: .permission,
            title: "Wire the release pipeline",
            project: DemoProject(slot: "b", name: "moonglade"), branch: "ci/release-pipeline",
            currentStep: nil, elapsed: 18
        ),
        Fixture(
            tool: .convoy, sessionID: "demo-convoy", status: .working, attentionReason: nil,
            title: "Add inline session actions",
            project: DemoProject(slot: "c", name: "api"), branch: "feat/inline-actions",
            currentStep: "implement", elapsed: 428
        ),
        Fixture(
            tool: .codex, sessionID: "demo-codex", status: .idle, attentionReason: nil,
            title: "Audit the state repository",
            project: DemoProject(slot: "d", name: "moonglade"), branch: "main",
            currentStep: nil, elapsed: 100
        ),
    ]
}

/// What the demo's setup window has been told so far.
private final class DemoSetupAnswers: @unchecked Sendable {
    private let lock = NSLock()
    private var wired = false
    private var allowed: Set<TerminalApp> = [.ghostty]

    var isSetUp: Bool {
        lock.withLock { wired }
    }

    func setUp() {
        lock.withLock { wired = true }
    }

    func access(to app: TerminalApp, askingUser: Bool) -> AutomationAccess {
        lock.withLock {
            if askingUser { allowed.insert(app) }
            if allowed.contains(app) { return .granted }
            switch app {
            case .terminal: return .notRunning
            case .cmux: return .denied
            default: return .notRequested
            }
        }
    }
}
