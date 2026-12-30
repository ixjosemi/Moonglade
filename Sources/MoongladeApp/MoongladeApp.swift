import AppKit
import SwiftUI

import MoongladeCore

@main
struct MoongladeApplication: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // `body` runs once, before launch has created the store, and the
        // delegate is not observable, so nothing would run it again: the
        // settings view asks for the store when a pane is built instead.
        Settings {
            MoongladeSettingsView(
                store: { [appDelegate] in appDelegate.store },
                permissionPrompts: { [appDelegate] in appDelegate.permissionPrompts },
                observationScheduler: { [appDelegate] in appDelegate.observationScheduler },
                claudeStatusLine: { [appDelegate] in appDelegate.claudeStatusLine },
                updates: appDelegate.updates,
                showSetup: { [appDelegate] in appDelegate.showSetup() }
            )
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panelController: NotchPanelController?
    private(set) var store: StateStore?
    private(set) var permissionPrompts: PermissionPromptController?
    private let interactionCoordinator = InteractionCoordinator()
    private(set) var observationScheduler: ObservationScheduler?
    private(set) var claudeStatusLine: ClaudeStatusLineController?
    private var instanceLock: SingleInstanceLock?
    private var demoRootURL: URL?
    private var updateCheckTimer: Timer?
    /// Not tied to launch: the Settings scene may read it before
    /// `applicationDidFinishLaunching` runs.
    private(set) lazy var updates: UpdateController = .forRunningApp()
    /// A demo answers from memory: this Mac's configuration is never read.
    private lazy var setupWindow: SetupWindowController = {
        let isDemo = DemoWorkspace.isEnabled(in: ProcessInfo.processInfo.environment)
        let setup = SetupController(system: isDemo ? DemoWorkspace.setupSystem() : .live())
        setup.showPractice = { [weak self, weak setup] session in
            self?.store?.showPractice(session) { setup?.practiceOpened() }
        }
        return SetupWindowController(setup: setup)
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        if DemoWorkspace.isEnabled(in: ProcessInfo.processInfo.environment) {
            launchDemo()
            return
        }
        let stateDirectory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".moonglade/state", isDirectory: true)
        let moongladeDirectory = stateDirectory.deletingLastPathComponent()
        let isFirstLaunch = FirstLaunch.isFirst(moongladeDirectory: moongladeDirectory)
        let repository = StateRepository(directoryURL: stateDirectory)
        // Two live instances fight over state and stack duplicate panels.
        // The file lock is atomic across bundled and `swift run` launches;
        // unlike an NSRunningApplication preflight, simultaneous starts
        // cannot both decide that the other process should exit.
        do {
            try repository.prepareDirectory()
            guard let lock = try SingleInstanceLock.acquire(
                at: SingleInstanceLock.applicationLockURL(inMoongladeDirectory: moongladeDirectory)
            ) else {
                NSLog("Moonglade: another instance owns the application lock; exiting.")
                NSApp.terminate(nil)
                return
            }
            instanceLock = lock
        } catch {
            NSLog("Moonglade failed to acquire its application lock: %@", String(describing: error))
            NSApp.terminate(nil)
            return
        }
        // Session names live next to — never inside — the state directory:
        // the store watches that directory and decode-attempts every .json.
        let store = StateStore(
            repository: repository,
            nameOverridesFileURL: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".moonglade/session-names.json")
        )
        self.store = store
        // Built only now that the instance lock is held: a second app must not
        // take the socket from under the one that owns it.
        permissionPrompts = PermissionPromptController(service: PermissionPromptService(
            socketURL: PermissionPromptService.socketURL(inMoongladeDirectory: moongladeDirectory),
            coordinator: interactionCoordinator,
            sessions: { [weak store] in store?.sessions ?? [] }
        ))
        // Two-sound language: the system alert (user-configured sound and
        // volume) means "a session needs you"; the soft Tink means "the
        // agent finished its turn — the conversation is yours".
        UserDefaults.standard.register(defaults: [
            UpdateController.automaticChecksDefaultsKey: false,
            "attentionSoundEnabled": true,
            "turnCompleteSoundEnabled": true,
            "screenSelectionMode": ScreenSelectionMode.pointer.rawValue,
        ])
        store.onAttentionRaised = { _ in
            guard UserDefaults.standard.bool(forKey: "attentionSoundEnabled") else { return }
            NSSound.beep()
        }
        store.onTurnCompleted = { _ in
            guard UserDefaults.standard.bool(forKey: "turnCompleteSoundEnabled") else { return }
            NSSound(named: "Tink")?.play()
        }
        // Capture scheduler sources first, then build Convoy ownership and
        // reconcile persisted state off the main thread. The panel stays
        // hidden until that baseline is ready, so internal OpenCode phases
        // cannot flash as global sessions during cold start.
        let scheduler = ObservationScheduler(repository: repository)
        observationScheduler = scheduler
        scheduler.onUsageLimitReports = { [weak store] in store?.usageLimitReports = $0 }
        // Said when it is off too, so nothing is left from a time it was on.
        scheduler.setReadsUsageLimits(UserDefaults.standard.bool(forKey: UsageLimitDisplay.enabledDefaultsKey))
        claudeStatusLine = ClaudeStatusLineController(installer: Installer(
            homeDirectoryURL: FileManager.default.homeDirectoryForCurrentUser,
            executableURL: Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/bin/moonglade")
        ))
        scheduler.startWithInitialReconciliation { [weak self, weak scheduler, weak store] in
            guard let self,
                  self.observationScheduler === scheduler,
                  self.store === store else { return }
            guard let store else { return }
            do {
                // Arm event capture before reading the post-reconciliation
                // baseline. Polling is only a 30-second safety heartbeat.
                try store.startObserving(pollInterval: 30)
            } catch {
                store.stopObserving()
                store.reloadRecordingError()
                NSLog("Moonglade failed to start state observation: %@", String(describing: error))
            }
            self.panelController = NotchPanelController(store: store, coordinator: self.interactionCoordinator)
            self.panelController?.show()
            self.withdrawRequestsWithoutRows()
            self.permissionPrompts?.startIfEnabled()
            // Once the notch it describes is on screen.
            if isFirstLaunch { self.showSetup() }
        }
        scheduleAutomaticUpdateChecks()
    }

    func showSetup() {
        setupWindow.show()
    }

    /// Asks at launch and every hour after; the controller checks only while
    /// the user has automatic checks on and none has completed that day.
    private func scheduleAutomaticUpdateChecks() {
        let updates = updates
        Task { await updates.checkIfAutomatic() }
        updateCheckTimer = Timer.scheduledTimer(withTimeInterval: UpdateController.automaticCheckPollInterval, repeats: true) { _ in
            Task { @MainActor in await updates.checkIfAutomatic() }
        }
    }

    /// A request whose session left the list, or was resumed by another
    /// process, has no row to be shown under. The menu may well be closed when that happens, so this watches the store
    /// rather than a view.
    private func withdrawRequestsWithoutRows() {
        guard let store else { return }
        let sessions = withObservationTracking {
            store.sessions
        } onChange: { [weak self] in
            // Called before the new value is in place.
            DispatchQueue.main.async { self?.withdrawRequestsWithoutRows() }
        }
        interactionCoordinator.retain(sessions: sessions)
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionPrompts?.stop()
        updateCheckTimer?.invalidate()
        observationScheduler?.stop()
        store?.stopObserving()
        if let demoRootURL {
            try? FileManager.default.removeItem(at: demoRootURL)
        }
    }

    /// `MOONGLADE_DEMO=1`: the real panel over fixed sessions in a throwaway
    /// root, for screenshots. No observation scheduler, so nothing reaps the
    /// demo sessions, and no sounds; the user's own state is never opened.
    /// Quit any running Moonglade first, or the two panels stack.
    ///
    /// `MOONGLADE_DEMO=permissions` adds two requests that live only in
    /// memory: no socket is opened, and answering one just takes it away.
    /// `MOONGLADE_DEMO=limits` adds the plan limits of two agents the same way.
    /// `MOONGLADE_DEMO=subagents` has two of the sessions running some.
    /// `MOONGLADE_DEMO=antigravity` adds a session of that agent.
    /// `MOONGLADE_DEMO=setup` opens the setup window over made-up answers.
    private func launchDemo() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("moonglade-demo-\(UUID().uuidString)", isDirectory: true)
        demoRootURL = root
        let workspace = DemoWorkspace(rootURL: root)
        do {
            try workspace.seed(
                now: Date(),
                showsPermissionRequests: DemoWorkspace.showsPermissionRequests(in: ProcessInfo.processInfo.environment),
                showsSubagents: DemoWorkspace.showsSubagents(in: ProcessInfo.processInfo.environment),
                showsAntigravity: DemoWorkspace.showsAntigravity(in: ProcessInfo.processInfo.environment)
            )
            let store = StateStore(
                repository: StateRepository(directoryURL: workspace.stateDirectoryURL),
                nameOverridesFileURL: workspace.nameOverridesFileURL
            )
            try store.startObserving(pollInterval: 30)
            self.store = store
            if DemoWorkspace.showsPermissionRequests(in: ProcessInfo.processInfo.environment) {
                for request in DemoWorkspace.permissionRequests() {
                    interactionCoordinator.add(request) { _ in }
                }
            }
            if DemoWorkspace.showsUsageLimits(in: ProcessInfo.processInfo.environment) {
                store.usageLimitReports = DemoWorkspace.usageLimitReports(now: Date())
            }
            panelController = NotchPanelController(store: store, coordinator: interactionCoordinator)
            panelController?.show()
            if DemoWorkspace.showsSetup(in: ProcessInfo.processInfo.environment) { showSetup() }
        } catch {
            NSLog("Moonglade failed to start demo mode: %@", String(describing: error))
            NSApp.terminate(nil)
        }
    }

}
