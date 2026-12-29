import CoreServices
import Foundation
import Observation

/// What the setup window asks of this Mac. Everything it reads or changes
/// goes through here, so tests and the demo can stand in for the Mac.
public struct SetupSystem: Sendable {
    /// Moonglade's own files, then what is wired into each agent.
    public var checkInstallation: @Sendable () -> [DoctorCheck]
    public var checkIntegrations: @Sendable () -> [DoctorCheck]
    /// Throws what `install` would refuse, without writing anything.
    public var preflight: @Sendable () throws -> Void
    public var install: @Sendable () throws -> Void
    /// Shows the macOS dialog, and waits for its answer, only when the flag
    /// is true.
    public var automationAccess: @Sendable (TerminalApp, _ askingUser: Bool) -> AutomationAccess
    public var jump: @Sendable (TerminalApp) -> JumpTest.Outcome
    public var isInstalled: @MainActor @Sendable (TerminalApp) -> Bool
    public var isRunning: @MainActor @Sendable (TerminalApp) -> Bool
    public var isInFront: @MainActor @Sendable (TerminalApp) -> Bool

    public init(
        checkInstallation: @escaping @Sendable () -> [DoctorCheck],
        checkIntegrations: @escaping @Sendable () -> [DoctorCheck],
        preflight: @escaping @Sendable () throws -> Void,
        install: @escaping @Sendable () throws -> Void,
        automationAccess: @escaping @Sendable (TerminalApp, _ askingUser: Bool) -> AutomationAccess,
        jump: @escaping @Sendable (TerminalApp) -> JumpTest.Outcome,
        isInstalled: @escaping @MainActor @Sendable (TerminalApp) -> Bool,
        isRunning: @escaping @MainActor @Sendable (TerminalApp) -> Bool,
        isInFront: @escaping @MainActor @Sendable (TerminalApp) -> Bool
    ) {
        self.checkInstallation = checkInstallation
        self.checkIntegrations = checkIntegrations
        self.preflight = preflight
        self.install = install
        self.automationAccess = automationAccess
        self.jump = jump
        self.isInstalled = isInstalled
        self.isRunning = isRunning
        self.isInFront = isInFront
    }

    /// This Mac. The app supplies the three questions only AppKit answers.
    public static func live(
        isInstalled: @escaping @MainActor @Sendable (TerminalApp) -> Bool,
        isRunning: @escaping @MainActor @Sendable (TerminalApp) -> Bool,
        isInFront: @escaping @MainActor @Sendable (TerminalApp) -> Bool
    ) -> SetupSystem {
        live(
            bundle: .main,
            homeDirectoryURL: FileManager.default.homeDirectoryForCurrentUser,
            determine: { AEDeterminePermissionToAutomateTarget($0, $1, $2, $3) },
            query: { try JumpTest.queryFrontTab($0) },
            focus: { try FocusService.focus($0) },
            isInstalled: isInstalled,
            isRunning: isRunning,
            isInFront: isInFront
        )
    }

    /// The same with the calls that leave the process handed in, so a test can
    /// run all the rest.
    package static func live(
        bundle: Bundle,
        homeDirectoryURL: URL,
        determine: @escaping AutomationAccess.Determination,
        query: @escaping @Sendable (_ script: String) throws -> BoundedProcessResult,
        focus: @escaping @Sendable (AgentSession) throws -> Void,
        isInstalled: @escaping @MainActor @Sendable (TerminalApp) -> Bool,
        isRunning: @escaping @MainActor @Sendable (TerminalApp) -> Bool,
        isInFront: @escaping @MainActor @Sendable (TerminalApp) -> Bool
    ) -> SetupSystem {
        // The CLI inside the app, which is what `moonglade install` copies.
        // A `swift run` build has none, and the preflight then says so.
        let commandLineTool = bundle.bundleURL.appendingPathComponent("Contents/Resources/bin/moonglade")
        let installer = { @Sendable in
            Installer(homeDirectoryURL: homeDirectoryURL, executableURL: commandLineTool)
        }
        return SetupSystem(
            checkInstallation: { InstallationDoctor(homeDirectoryURL: homeDirectoryURL).installationChecks() },
            checkIntegrations: { InstallationDoctor(homeDirectoryURL: homeDirectoryURL).integrationChecks() },
            preflight: { try installer().preflight() },
            install: { try installer().install() },
            automationAccess: { AutomationAccess.check($0, askingUser: $1, determine: determine) },
            jump: { JumpTest.run(in: $0, query: query, focus: focus) },
            isInstalled: isInstalled,
            isRunning: isRunning,
            isInFront: isInFront
        )
    }
}

/// The setup window's state. `refresh` only looks: hooks are written, macOS
/// asks for access, and a terminal is brought forward only when the user
/// presses the button for it.
@MainActor
@Observable
public final class SetupController {
    /// Nil until the first look at this Mac.
    public private(set) var integrations: [SetupIntegration]?
    public private(set) var terminals: [SetupTerminal] = []
    /// One line on the installed terminals a jump cannot reach.
    public private(set) var detectionOnlyNote: String?
    public private(set) var isSettingUp = false
    /// Why the installer would refuse, checked before offering it.
    private var refusal: String?
    /// What stopped the last attempt, until everything is set up.
    private var installFailure: String?

    @ObservationIgnored private let system: SetupSystem
    /// Counts what the user started. A look that began before the latest
    /// action would put an outdated answer over its result, so it is dropped.
    @ObservationIgnored private var generation = 0

    public init(system: SetupSystem) {
        self.system = system
    }

    public var needsSetUp: Bool {
        integrations?.contains { $0.state == .notSetUp } ?? false
    }

    public var canSetUp: Bool {
        needsSetUp && !isSettingUp && refusal == nil
    }

    public var setUpProblem: String? {
        refusal ?? installFailure
    }

    public func refresh() async {
        let started = generation
        let system = system
        let installed = TerminalApp.allCases.filter(system.isInstalled)
        // One being asked about waits for the user's answer instead.
        let asking = Set(terminals.filter { $0.activity == .askingForAccess }.map(\.app))
        let scan = await Self.offMainThread {
            let checks = system.checkInstallation().filter { !$0.passed } + system.checkIntegrations()
            var refusal: Error?
            if checks.contains(where: \.fixedByInstall) {
                do { try system.preflight() } catch { refusal = error }
            }
            let access = installed
                .filter { $0.support == .exactTab && !asking.contains($0) }
                .map { ($0, system.automationAccess($0, false)) }
            return (checks: checks, refusal: refusal, access: Dictionary(uniqueKeysWithValues: access))
        }
        guard started == generation else { return }

        update(\.integrations, to: scan.checks.map(SetupIntegration.init))
        update(\.refusal, to: scan.refusal.map { "Moonglade can't set these up yet: \(Self.sentence(for: $0))" })
        if !needsSetUp { update(\.installFailure, to: nil) }
        update(\.terminals, to: installed.filter { $0.support != .detectionOnly }.map { app in
            var row = terminals.first { $0.app == app } ?? SetupTerminal(app: app, access: .notRunning)
            if app.support == .appOnly {
                row.access = system.isRunning(app) ? .notNeeded : .notRunning
            } else if let access = scan.access[app] {
                row.access = access
            }
            return row
        })
        update(\.detectionOnlyNote, to: SetupText.detectionOnly(installed.filter { $0.support == .detectionOnly }))
    }

    /// Runs the installer, which wires every agent at once.
    public func setUpIntegrations() async {
        guard canSetUp else { return }
        isSettingUp = true
        installFailure = nil
        generation += 1
        let system = system
        installFailure = await Self.offMainThread {
            do {
                try system.install()
                return nil
            } catch {
                // The installer checks everything it can before it writes, so
                // what stops it now stops it halfway.
                return "Setting up stopped: \(Self.sentence(for: error)) What was already done stays in place, and Set Up can be pressed again."
            }
        }
        generation += 1
        isSettingUp = false
        await refresh()
    }

    /// Lets macOS show its dialog, and waits for the answer.
    public func requestAccess(to app: TerminalApp) async {
        guard terminal(app)?.action == .allowAccess else { return }
        change(app) { $0.activity = .askingForAccess }
        let system = system
        let access = await Self.offMainThread { system.automationAccess(app, true) }
        change(app) {
            $0.activity = nil
            $0.access = access
        }
    }

    public func testJump(to app: TerminalApp) async {
        guard terminal(app)?.action == .testJump else { return }
        change(app) { $0.activity = .jumping }
        let system = system
        var outcome = await Self.offMainThread { system.jump(app) }
        if outcome == .reached, await !comesToFront(app) { outcome = .notInFront }
        change(app) {
            $0.activity = nil
            $0.jump = outcome
        }
    }

    public func terminal(_ app: TerminalApp) -> SetupTerminal? {
        terminals.first { $0.app == app }
    }

    /// The jump returns once the terminal has accepted it; macOS switches
    /// applications a moment later.
    private func comesToFront(_ app: TerminalApp) async -> Bool {
        for _ in 0..<10 {
            if system.isInFront(app) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return system.isInFront(app)
    }

    private func change(_ app: TerminalApp, _ body: (inout SetupTerminal) -> Void) {
        generation += 1
        guard let index = terminals.firstIndex(where: { $0.app == app }) else { return }
        body(&terminals[index])
    }

    /// The window looks again every couple of seconds; one that finds nothing
    /// new must not redraw it.
    private func update<Value: Equatable>(_ property: ReferenceWritableKeyPath<SetupController, Value>, to value: Value) {
        if self[keyPath: property] != value { self[keyPath: property] = value }
    }

    /// Moonglade's own errors say what to fix. The system's print as a dump of
    /// domains and codes, and only their localized text is for people.
    private nonisolated static func sentence(for error: Error) -> String {
        let text = switch error {
        case let error as InstallationError: error.description
        case let error as ResourceError: error.description
        default: error.localizedDescription
        }
        return text.hasSuffix(".") ? text : text + "."
    }

    /// Every question here reads files or waits on another process.
    private nonisolated static func offMainThread<Value>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }
}
