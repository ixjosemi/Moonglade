import Foundation
import Observation

/// What connecting an agent came to.
public enum SetupResult: Equatable, Sendable {
    /// Its sessions reach the notch. `remark` says what was left undone, and
    /// goes with a `partial` connection.
    case connected(remark: String?)
    /// What stands in the way, in words for the person who has to fix it.
    case failed(String)
}

/// What the setup window asks of this Mac. Everything it reads or changes
/// goes through here, so tests and the demo can stand in for the Mac.
public struct SetupSystem: Sendable {
    public var isInstalled: @Sendable (AgentIntegration) -> Bool
    public var connection: @Sendable (AgentIntegration) -> AgentConnection
    public var connect: @Sendable (AgentIntegration) -> SetupResult

    public init(
        isInstalled: @escaping @Sendable (AgentIntegration) -> Bool,
        connection: @escaping @Sendable (AgentIntegration) -> AgentConnection,
        connect: @escaping @Sendable (AgentIntegration) -> SetupResult
    ) {
        self.isInstalled = isInstalled
        self.connection = connection
        self.connect = connect
    }

    /// This Mac. The parameters let a test run all of it over another home.
    public static func live(
        bundle: Bundle = .main,
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> SetupSystem {
        // The CLI inside the app, which is what `moonglade install` copies.
        // A `swift run` build has none, and the installer then says so.
        let commandLineTool = bundle.bundleURL.appendingPathComponent("Contents/Resources/bin/moonglade")
        let connection: @Sendable (AgentIntegration) -> AgentConnection = {
            InstallationDoctor(homeDirectoryURL: homeDirectoryURL).connection(of: $0)
        }
        return SetupSystem(
            isInstalled: { $0.isInstalled(homeDirectoryURL: homeDirectoryURL) },
            connection: connection,
            connect: { agent in
                func words(_ text: String) -> String {
                    text.replacingOccurrences(of: homeDirectoryURL.path + "/", with: "~/")
                }
                do {
                    let installer = Installer(homeDirectoryURL: homeDirectoryURL, executableURL: commandLineTool)
                    let notices = try installer.install([agent])
                    guard !notices.isEmpty else { return .connected(remark: nil) }
                    let text = words(notices.map(SetupText.sentence).joined(separator: "\n"))
                    return connection(agent) == .absent ? .failed(text) : .connected(remark: text)
                } catch {
                    return .failed(words(SetupText.problem(with: agent, error: error)))
                }
            }
        )
    }
}

/// The setup window's state: which step is showing, which agents are picked,
/// and the practice session of the last step. Looking changes nothing; an
/// agent's configuration is written only when the user connects it.
@MainActor
@Observable
public final class SetupController {
    public enum Step: Int, CaseIterable, Sendable {
        case notch
        case agents
        case practice
    }

    public private(set) var step = Step.notch
    /// Empty until the first look at this Mac.
    public private(set) var agents: [SetupAgent] = []
    public private(set) var isConnecting = false
    /// The user clicked the practice session, which is all there is to learn.
    public private(set) var isPracticeDone = false
    /// The agents connected since the window opened, whose open sessions need a
    /// restart.
    public private(set) var newlyConnected: Set<AgentIntegration> = []

    /// Puts the practice session in the notch, or takes it away.
    @ObservationIgnored public var showPractice: (AgentSession?) -> Void = { _ in }

    @ObservationIgnored private let system: SetupSystem
    /// The least time each agent is seen connecting, and how long the result
    /// stays on screen before the next step slides in.
    @ObservationIgnored private let pace: Duration
    @ObservationIgnored private let settle: Duration
    /// Counts what the user started. A look that began before the latest
    /// action would put an outdated answer over its result, so it is dropped.
    @ObservationIgnored private var generation = 0
    /// Counts the times the window opened or closed, so work that outlives it
    /// moves no step of the next one.
    @ObservationIgnored private var opening = 0

    public init(
        system: SetupSystem,
        pace: Duration = .milliseconds(450),
        settle: Duration = .milliseconds(900)
    ) {
        self.system = system
        self.pace = pace
        self.settle = settle
    }

    /// The window opened: from the first step, whatever happened last time.
    public func begin() {
        opening += 1
        step = .notch
        isPracticeDone = false
        newlyConnected = []
        for index in agents.indices { agents[index].remark = nil }
    }

    /// The window closed, at whichever step.
    public func end() {
        opening += 1
        step = .notch
        showPractice(nil)
    }

    /// Agents get installed, and connected by the command line, without the
    /// window hearing of it, so it looks again for as long as it is open.
    public func refresh() async {
        guard !isConnecting else { return }
        let started = generation
        let system = system
        let found = await Self.offMainThread {
            AgentIntegration.allCases.map {
                (agent: $0, isInstalled: system.isInstalled($0), connection: system.connection($0))
            }
        }
        guard started == generation else { return }
        let seen = found.map { found in
            var row = agents.first { $0.agent == found.agent } ?? SetupAgent(agent: found.agent)
            row.see(isInstalled: found.isInstalled, connection: found.connection)
            return row
        }
        // A look that finds nothing new must not redraw the window.
        if seen != agents { agents = seen }
    }

    /// Picks an agent or leaves it out. A connected one stays: the window
    /// connects, and `moonglade uninstall` is what takes hooks away.
    public func toggle(_ agent: AgentIntegration) {
        guard !isConnecting else { return }
        change(agent) { $0.toggle() }
    }

    public func go(to target: Step) {
        guard !isConnecting, !isPracticeDone, target != step else { return }
        step = target
        showPractice(target == .practice ? .practice(isOpened: false) : nil)
    }

    public func goBack() {
        Step(rawValue: step.rawValue - 1).map(go)
    }

    /// Looks at the next step without doing what this one offers.
    public func goNext() {
        Step(rawValue: step.rawValue + 1).map(go)
    }

    /// The main button of every step but the last, where it closes the window.
    public func advance() async {
        if step == .agents, !pending.isEmpty {
            await connect()
        } else {
            goNext()
        }
    }

    /// Leaves out the agents that failed and moves on.
    public func goOnWithoutFailed() {
        guard !isConnecting else { return }
        for agent in failed { toggle(agent.agent) }
        go(to: .practice)
    }

    /// The notch says its practice session was clicked.
    public func practiceOpened() {
        guard step == .practice, !isPracticeDone else { return }
        isPracticeDone = true
        showPractice(.practice(isOpened: true))
    }

    /// Picked and not connected yet.
    public var pending: [SetupAgent] {
        agents.filter { $0.isPicked && $0.state != .connected }
    }

    public var failed: [SetupAgent] {
        agents.filter { $0.problem != nil }
    }

    /// One agent at a time, and each on its own: what stops one leaves the
    /// others connected.
    private func connect() async {
        guard !isConnecting else { return }
        let started = opening
        let chosen = pending.map(\.agent)
        isConnecting = true
        for agent in chosen {
            change(agent) { $0.state = .connecting }
            let system = system
            async let shown: Void? = try? Task.sleep(for: pace)
            let result = await Self.offMainThread { system.connect(agent) }
            _ = await shown
            switch result {
            case let .failed(problem):
                change(agent) { $0.state = .failed(problem) }
            case let .connected(remark):
                change(agent) {
                    $0.state = .connected
                    $0.remark = remark
                }
                newlyConnected.insert(agent)
            }
        }
        isConnecting = false
        // Either one has to be read before the step slides away.
        guard failed.isEmpty, !agents.contains(where: { chosen.contains($0.agent) && $0.remark != nil }) else { return }
        let connected = generation
        try? await Task.sleep(for: settle)
        // Unless the user moved on, or picked something else, meanwhile.
        if started == opening, connected == generation, step == .agents { go(to: .practice) }
    }

    private func change(_ agent: AgentIntegration, _ body: (inout SetupAgent) -> Void) {
        generation += 1
        guard let index = agents.firstIndex(where: { $0.agent == agent }) else { return }
        body(&agents[index])
    }

    /// Every question here reads files, and connecting writes them.
    private nonisolated static func offMainThread<Value>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }
}
