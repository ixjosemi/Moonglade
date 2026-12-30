import Foundation

/// A fixed set of sessions for taking screenshots of the real app.
///
/// `MOONGLADE_DEMO=1` points the app at a throwaway root seeded from here
/// instead of `~/.moonglade/state`, and the app then skips process
/// observation, so nothing reaps sessions whose processes do not exist. The
/// user's own state, session names and terminals are never read or touched.
/// `MOONGLADE_DEMO=permissions` is the same with two permission requests,
/// `MOONGLADE_DEMO=subagents` with subagents running in two of the sessions,
/// `MOONGLADE_DEMO=antigravity` with an Antigravity session,
/// `MOONGLADE_DEMO=limits` with the plan limits of two agents, and
/// `MOONGLADE_DEMO=setup` with the setup window open.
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
        environment[environmentKey] == "1"
            || showsPermissionRequests(in: environment)
            || showsSubagents(in: environment)
            || showsAntigravity(in: environment)
            || showsUsageLimits(in: environment)
            || showsSetup(in: environment)
    }

    /// `MOONGLADE_DEMO=permissions` adds `permissionRequests` to the same
    /// sessions. A variant of its own, so the captures `1` is retaken for
    /// keep matching the ones already published.
    public static func showsPermissionRequests(in environment: [String: String]) -> Bool {
        environment[environmentKey] == "permissions"
    }

    /// A variant of its own for the same reason.
    public static func showsSubagents(in environment: [String: String]) -> Bool {
        environment[environmentKey] == "subagents"
    }

    /// A variant for the same reason: the captures show no Antigravity row.
    public static func showsAntigravity(in environment: [String: String]) -> Bool {
        environment[environmentKey] == "antigravity"
    }

    /// `MOONGLADE_DEMO=limits` adds `usageLimitReports` to the same sessions.
    public static func showsUsageLimits(in environment: [String: String]) -> Bool {
        environment[environmentKey] == "limits"
    }

    /// One plan with margin and one that is nearly out.
    public static func usageLimitReports(now: Date) -> [UsageLimitReport] {
        func report(_ tool: AgentTool, fiveHours: Double, resetsIn: TimeInterval, week: Double, days: Double) -> UsageLimitReport {
            UsageLimitReport(tool: tool, observedAt: now, windows: [
                UsageLimitWindow(period: .fiveHours, usedPercentage: fiveHours, resetsAt: now.addingTimeInterval(resetsIn)),
                UsageLimitWindow(period: .week, usedPercentage: week, resetsAt: now.addingTimeInterval(days * 86_400)),
            ])
        }
        return [
            report(.claude, fiveHours: 15, resetsIn: 3 * 3_600, week: 42, days: 2),
            report(.codex, fiveHours: 93, resetsIn: 48 * 60, week: 64, days: 4),
        ]
    }

    /// `MOONGLADE_DEMO=setup` opens the setup window over `setupSystem`.
    public static func showsSetup(in environment: [String: String]) -> Bool {
        environment[environmentKey] == "setup"
    }

    /// Made-up answers for the setup window in every demo: no agent's
    /// configuration is read or written. Between them the tiles show every
    /// state: OpenCode is connected already, Pi is not installed, and Codex
    /// fails once before it connects.
    public static func setupSystem() -> SetupSystem {
        let answers = DemoSetupAnswers()
        return SetupSystem(
            isInstalled: { $0 != .pi },
            connection: { answers.isConnected($0) ? .complete : .absent },
            connect: { answers.connect($0) }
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
    public func seed(
        now: Date,
        showsPermissionRequests: Bool = false,
        showsSubagents: Bool = false,
        showsAntigravity: Bool = false
    ) throws -> [AgentSession] {
        let repository = StateRepository(directoryURL: stateDirectoryURL)
        try repository.prepareDirectory()
        let fixtures = Self.fixtures + (showsAntigravity ? [Self.antigravityFixture] : [])
        let sessions = try fixtures.map { fixture in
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
                sessionTitle: fixture.title,
                runningSubagents: showsSubagents ? Self.subagents[fixture.sessionID] : nil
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
    private static let openCodeSessionID = "demo-opencode"

    /// One of each wording, on a running row and on a blocked one.
    private static let subagents = [
        claudeSessionID: ["demo-worker", "demo-tester"],
        openCodeSessionID: ["demo-worker"],
    ]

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
            tool: .opencode, sessionID: openCodeSessionID, status: .needsAttention, attentionReason: .permission,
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

    /// Asking a question, which carries no attention reason.
    private static let antigravityFixture = Fixture(
        tool: .antigravity, sessionID: "demo-antigravity", status: .needsAttention, attentionReason: nil,
        title: "Plan the onboarding flow",
        project: DemoProject(slot: "e", name: "web"), branch: "feat/onboarding",
        currentStep: nil, elapsed: 64
    )
}

/// What the demo's setup window has been told so far.
private final class DemoSetupAnswers: @unchecked Sendable {
    private let lock = NSLock()
    private var connected: Set<AgentIntegration> = [.opencode]
    private var hasFailed = false

    func isConnected(_ agent: AgentIntegration) -> Bool {
        lock.withLock { connected.contains(agent) }
    }

    func connect(_ agent: AgentIntegration) -> SetupResult {
        lock.withLock {
            if agent == .codex, !hasFailed {
                hasFailed = true
                return .failed(SetupText.problem(with: agent, error: InstallationError.invalidCodexConfig(
                    path: "~/.codex/config.toml", reason: "the file is not valid UTF-8"
                )))
            }
            connected.insert(agent)
            return .connected(remark: nil)
        }
    }
}
