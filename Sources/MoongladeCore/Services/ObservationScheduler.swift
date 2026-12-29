import Darwin
import Foundation

/// Drives all background observation from a single serial queue: one process
/// scan per liveness tick feeds both the reaper and the Codex sessions watcher,
/// while Convoy-only metadata ticks reuse that verified snapshot. No consumer
/// ever triggers its own process-table scan.
///
/// `start()` and `stop()` must be called on the main thread; every scan and
/// state write runs on the internal serial queue, which also confines the
/// Codex watcher state.
public final class ObservationScheduler {
    private let repository: StateRepository
    private let processScanner: any ProcessScanning
    private let codexSessionsDirectoryURL: URL
    private let convoyRunsDirectoryURL: URL
    private let claudeUsageLimits: ClaudeUsageLimits
    private var currentHeartbeatInterval: TimeInterval
    private let debounceInterval: TimeInterval
    private var reaper: ReaperService
    private let workQueue = DispatchQueue(
        label: "com.moonglade.observation",
        qos: .utility
    )
    private var heartbeatTimer: DispatchSourceTimer?

    // Only touched by the documented main-thread lifecycle APIs and by
    // reconciliation completions delivered on main.
    private var lifecycleGeneration = 0

    /// Each provider's latest plan limits, delivered whenever one changes.
    /// Set before starting.
    public var onUsageLimitReports: (@MainActor @Sendable ([UsageLimitReport]) -> Void)?

    // Only touched on workQueue.
    private var readsUsageLimits = false
    private var usageLimitReports: [UsageLimitReport] = []
    private var codexWatcher: CodexSessionsWatcher?
    private var convoyWatcher: ConvoyRunsWatcher?
    private var convoyRunsDirectorySource: DispatchSourceFileSystemObject?
    private var convoyRunDirectorySources: [URL: DispatchSourceFileSystemObject] = [:]
    private var exitWatchers: [String: DispatchSourceProcess] = [:]
    private var tickScheduled = false
    private var pendingReasons: TickReasons = []
    private var pendingConvoyMetadataURLs: Set<URL> = []
    private var idleWaiters: [DispatchSemaphore] = []
    private var lastVerifiedProcesses: [DetectedAgentProcess]?
    private var generation = 0
    private var convoyMetadataRevision: UInt64 = 0

    private struct TickReasons: OptionSet {
        let rawValue: Int
        static let explicit = TickReasons(rawValue: 1 << 0)
        static let heartbeat = TickReasons(rawValue: 1 << 1)
        static let convoyMetadata = TickReasons(rawValue: 1 << 3)
        static let processExit = TickReasons(rawValue: 1 << 4)
    }

    public init(
        repository: StateRepository,
        processScanner: any ProcessScanning = SystemProcessScanner(),
        codexSessionsDirectoryURL: URL? = nil,
        convoyRunsDirectoryURL: URL? = nil,
        claudeUsageLimits: ClaudeUsageLimits? = nil,
        heartbeatInterval: TimeInterval = 5,
        debounceInterval: TimeInterval = 0.3
    ) {
        self.repository = repository
        self.processScanner = processScanner
        self.codexSessionsDirectoryURL = codexSessionsDirectoryURL
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".codex/sessions", isDirectory: true)
        self.convoyRunsDirectoryURL = convoyRunsDirectoryURL
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".convoy/runs", isDirectory: true)
        self.claudeUsageLimits = claudeUsageLimits ?? ClaudeUsageLimits(
            moongladeDirectoryURL: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".moonglade", isDirectory: true)
        )
        currentHeartbeatInterval = heartbeatInterval
        self.debounceInterval = debounceInterval
        reaper = ReaperService(repository: repository)
    }

    /// `stop()` cannot run here: its work is queued behind a weak reference
    /// that is already gone by the time the queue drains, so the descriptors
    /// the watchers hold would never be closed. Nothing else can reach this
    /// instance any more — a pending block would have kept it alive — so the
    /// confined state is safe to touch directly.
    deinit {
        idleWaiters.forEach { $0.signal() }
        idleWaiters.removeAll()
        cancelObservationSources()
    }

    package func start() {
        stop()
        lifecycleGeneration += 1
        requestTick()
        workQueue.async { [weak self] in
            self?.startObservationSources()
        }
    }

    /// Establishes event capture immediately, then reconciles persisted state
    /// before any normal startup or event tick can run on the serial queue.
    public func startWithInitialReconciliation(
        completion: (@MainActor @Sendable () -> Void)? = nil
    ) {
        stop()
        lifecycleGeneration += 1
        let startupGeneration = lifecycleGeneration
        workQueue.async { [weak self] in
            guard let self else { return }
            self.startObservationSources()
            self.refreshConvoyOwnershipIndex()
            let detected: [DetectedAgentProcess]
            do {
                detected = try self.processScanner.basicActiveProcesses()
            } catch {
                NSLog("Moonglade initial process reconciliation failed")
                self.finishInitialReconciliationWhenConvoyMetadataIsQuiet(
                    startupGeneration: startupGeneration,
                    startedAt: .now(),
                    completion: completion
                )
                return
            }
            do {
                if !detected.isEmpty {
                    _ = try self.reaper.reap(detected: detected)
                }
            } catch {
                NSLog(
                    "Moonglade initial process reconciliation failed: %@",
                    String(describing: error)
                )
            }
            self.finishInitialReconciliationWhenConvoyMetadataIsQuiet(
                startupGeneration: startupGeneration,
                startedAt: .now(),
                completion: completion
            )
        }
    }

    private func finishInitialReconciliationWhenConvoyMetadataIsQuiet(
        startupGeneration: Int,
        startedAt: DispatchTime,
        completion: (@MainActor @Sendable () -> Void)?
    ) {
        dispatchPrecondition(condition: .onQueue(workQueue))
        let finalizationGeneration = generation
        let inventoryRevision = convoyMetadataRevision
        refreshConvoyOwnershipIndex()
        workQueue.asyncAfter(deadline: .now() + debounceInterval) { [weak self] in
            guard let self, self.generation == finalizationGeneration else { return }
            let elapsed = DispatchTime.now().uptimeNanoseconds - startedAt.uptimeNanoseconds
            let deadlineReached = elapsed >= 5_000_000_000
            guard deadlineReached || self.convoyMetadataRevision == inventoryRevision else {
                self.finishInitialReconciliationWhenConvoyMetadataIsQuiet(
                    startupGeneration: startupGeneration,
                    startedAt: startedAt,
                    completion: completion
                )
                return
            }
            // A quiet window proves only that no event arrived, not that none
            // is owed: delivery lags the write, so metadata already on disk
            // can still be missing from the cached inventory. Re-read it.
            self.convoyWatcher?.invalidateOwnershipInventory()
            self.refreshConvoyOwnershipIndex()
            if let completion {
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.lifecycleGeneration == startupGeneration else { return }
                    completion()
                }
            }
            self.scheduleCoalescedTick(reason: .explicit)
        }
    }

    public func stop() {
        lifecycleGeneration += 1
        workQueue.async { [weak self] in
            guard let self else { return }
            self.generation += 1
            self.tickScheduled = false
            self.pendingReasons = []
            self.pendingConvoyMetadataURLs = []
            self.idleWaiters.forEach { $0.signal() }
            self.idleWaiters.removeAll()
            self.lastVerifiedProcesses = nil
            self.cancelObservationSources()
        }
    }

    /// Cancels every dispatch source this scheduler owns. The file-system
    /// sources close their descriptors from a cancel handler, so skipping this
    /// leaks one descriptor per watched directory.
    ///
    /// Called on `workQueue` from `stop()`, and off it from `deinit`, which is
    /// the one point where no other reference to this instance can exist.
    private func cancelObservationSources() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        convoyRunsDirectorySource?.cancel()
        convoyRunsDirectorySource = nil
        convoyRunDirectorySources.values.forEach { $0.cancel() }
        convoyRunDirectorySources.removeAll()
        exitWatchers.values.forEach { $0.cancel() }
        exitWatchers.removeAll()
    }

    /// Follows the usage limit warning's setting. Reading rides on the
    /// observation ticks. Codex rollouts already read are not read again, so
    /// Codex's figures come with its next answer.
    public func setReadsUsageLimits(_ isOn: Bool) {
        workQueue.async { [weak self] in
            guard let self else { return }
            self.readsUsageLimits = isOn
            if isOn {
                do {
                    try self.claudeUsageLimits.startKeeping()
                } catch {
                    NSLog("Moonglade cannot keep Claude Code's plan limits: %@", String(describing: error))
                }
            } else {
                self.claudeUsageLimits.stopKeeping()
                self.codexWatcher?.readsUsageLimits = false
            }
            self.publishUsageLimits()
        }
    }

    package func requestTick() {
        workQueue.async { [weak self] in self?.scheduleCoalescedTick(reason: .explicit) }
    }

    package func requestConvoyMetadataTick() {
        workQueue.async { [weak self] in
            guard let self else { return }
            self.convoyWatcher?.invalidateOwnershipInventory()
            self.convoyMetadataRevision &+= 1
            self.scheduleCoalescedTick(reason: .convoyMetadata)
        }
    }

    package func requestHeartbeatTick() {
        workQueue.async { [weak self] in self?.scheduleCoalescedTick(reason: .heartbeat) }
    }

    package func waitUntilIdle() {
        let waiter = DispatchSemaphore(value: 0)
        workQueue.async { [weak self] in
            guard let self else {
                waiter.signal()
                return
            }
            if !self.tickScheduled {
                waiter.signal()
            } else {
                self.idleWaiters.append(waiter)
            }
        }
        _ = waiter.wait(timeout: .now() + max(1, debounceInterval * 4))
    }

    private func startObservationSources() {
        dispatchPrecondition(condition: .onQueue(workQueue))
        startConvoyRunsDirectorySource()
        guard heartbeatTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(
            deadline: .now() + currentHeartbeatInterval,
            repeating: currentHeartbeatInterval,
            leeway: .milliseconds(Int(currentHeartbeatInterval * 200))
        )
        timer.setEventHandler { [weak self] in self?.scheduleCoalescedTick(reason: .heartbeat) }
        heartbeatTimer = timer
        timer.resume()
    }

    /// Coalesces bursts of tick requests (directory events and process exits
    /// arrive in clusters) into one observation per debounce window.
    private func scheduleCoalescedTick(
        reason: TickReasons,
        invalidatedConvoyMetadataURL: URL? = nil
    ) {
        dispatchPrecondition(condition: .onQueue(workQueue))
        pendingReasons.formUnion(reason)
        if let invalidatedConvoyMetadataURL {
            pendingConvoyMetadataURLs.insert(invalidatedConvoyMetadataURL)
        }
        guard !tickScheduled else { return }
        tickScheduled = true
        let scheduledGeneration = generation
        workQueue.asyncAfter(deadline: .now() + debounceInterval) { [weak self] in
            guard let self, self.generation == scheduledGeneration else { return }
            self.tickScheduled = false
            let reasons = self.pendingReasons
            let invalidatedConvoyMetadataURLs = self.pendingConvoyMetadataURLs
            self.pendingReasons = []
            self.pendingConvoyMetadataURLs = []
            self.tick(
                reasons: reasons,
                invalidatedConvoyMetadataURLs: invalidatedConvoyMetadataURLs
            )
            guard !self.tickScheduled else { return }
            self.idleWaiters.forEach { $0.signal() }
            self.idleWaiters.removeAll()
        }
    }

    private func tick(
        reasons: TickReasons,
        invalidatedConvoyMetadataURLs: Set<URL>
    ) {
        dispatchPrecondition(condition: .onQueue(workQueue))
        refreshConvoyOwnershipIndex(invalidatedMetadataURLs: invalidatedConvoyMetadataURLs)
        if reasons == .convoyMetadata, let detected = lastVerifiedProcesses {
            tickConvoyMetadata(
                detected: detected
            )
            return
        }
        let detected: [DetectedAgentProcess]
        do {
            detected = try processScanner.basicActiveProcesses()
        } catch {
            NSLog("Moonglade process scan failed: %@", String(describing: error))
            return
        }
        lastVerifiedProcesses = detected
        var snapshot: StateSnapshot
        do {
            snapshot = try repository.loadSnapshot()
        } catch {
            NSLog("Moonglade state snapshot failed: %@", String(describing: error))
            return
        }
        updateHeartbeatCadence(
            agentCount: reaper.userVisibleAgentCount(in: detected, sessions: snapshot.sessions)
        )
        if snapshot.skippedDocumentCount == 0 {
            do {
                try repository.pruneOrphanedEnrichments(against: snapshot)
            } catch {
                NSLog("Moonglade orphan enrichment pruning failed")
            }
        }
        let convoyResult = scanConvoyRuns(
            detected: detected,
            isHeartbeat: reasons.contains(.heartbeat),
            updatesLiveness: true,
            snapshot: &snapshot
        )
        _ = reaper.reap(
            detected: detected,
            preservingSessionIDs: convoyResult?.preservingSessionIDs ?? [],
            snapshot: &snapshot
        )
        // The reported session names are what tell apart several agent panes
        // sharing one project directory, which Ghostty alone cannot do. One
        // process can hold documents for several sessions — a TUI the user
        // switched between — and its pane carries the name of the one it is
        // showing, so the most recently updated session wins the process.
        // The herdr-core binding follows the same rule: only an integration
        // sees it, so the scanner learns it from the documents.
        let sessionsByRecency = snapshot.sessions.sorted { $0.updatedAt < $1.updatedAt }
        let enriched = processScanner.enrichTerminalContexts(
            in: detected,
            sessionTitles: Dictionary(
                sessionsByRecency.compactMap { session in session.sessionTitle.map { (session.pid, $0) } },
                uniquingKeysWith: { $1 }
            ),
            herdrCoreBindings: Dictionary(
                sessionsByRecency.compactMap { session in
                    HerdrCoreTerminalBinding(session.terminal).map { (session.pid, $0) }
                },
                uniquingKeysWith: { $1 }
            )
        )
        do {
            try reaper.applyTerminalEnrichment(
                enriched: enriched,
                snapshot: &snapshot
            )
        } catch {
            NSLog("Moonglade terminal enrichment failed: %@", String(describing: error))
        }
        refreshCodexWatcher(
            detected: enriched,
            snapshot: &snapshot,
            shouldScan: enriched.contains(where: { $0.tool == .codex })
        )
        publishUsageLimits()
        if let convoyResult {
            do {
                try convoyWatcher?.suppressOpenCodeSessions(
                    for: convoyResult,
                    snapshot: &snapshot
                )
            } catch {
                NSLog("Moonglade convoy suppression failed: %@", String(describing: error))
            }
            refreshConvoyRunDirectorySources(
                convoyResult.runDirectoryURLs.union(
                    convoyWatcher?.ownershipWatchDirectoryURLs ?? []
                )
            )
        }
        refreshExitWatchers(detected: detected)
    }

    private func updateHeartbeatCadence(agentCount: Int) {
        dispatchPrecondition(condition: .onQueue(workQueue))
        let interval = ObservationCadence.interval(afterAgentCount: agentCount)
        guard interval != currentHeartbeatInterval else { return }
        currentHeartbeatInterval = interval
        reaper.liveStaleSessionInterval = interval
        heartbeatTimer?.schedule(
            deadline: .now() + interval,
            repeating: interval,
            leeway: .milliseconds(Int(interval * 200))
        )
    }

    /// A Convoy vnode event carries metadata, not liveness evidence. Reuse the
    /// most recent generation-aware process scan to map the run, but leave
    /// reaping and heartbeat grace to ticks that perform a fresh scan.
    private func tickConvoyMetadata(
        detected: [DetectedAgentProcess]
    ) {
        var snapshot: StateSnapshot
        do {
            snapshot = try repository.loadSnapshot()
        } catch {
            NSLog("Moonglade state snapshot failed: %@", String(describing: error))
            return
        }
        guard let convoyResult = scanConvoyRuns(
            detected: detected,
            isHeartbeat: false,
            updatesLiveness: false,
            snapshot: &snapshot
        ) else { return }
        do {
            try convoyWatcher?.suppressOpenCodeSessions(
                for: convoyResult,
                snapshot: &snapshot
            )
        } catch {
            NSLog("Moonglade convoy suppression failed: %@", String(describing: error))
        }
        refreshConvoyRunDirectorySources(
            convoyResult.runDirectoryURLs.union(
                convoyWatcher?.ownershipWatchDirectoryURLs ?? []
            )
        )
    }

    /// Convoy metadata events are primary; the heartbeat remains a backstop
    /// for missed vnode events and drives final-state grace expiration.
    private func scanConvoyRuns(
        detected: [DetectedAgentProcess],
        isHeartbeat: Bool,
        updatesLiveness: Bool,
        snapshot: inout StateSnapshot
    ) -> ConvoyRunsWatcher.ScanResult? {
        let watcher = convoyWatcher ?? ConvoyRunsWatcher(
            runsDirectoryURL: convoyRunsDirectoryURL,
            repository: repository
        )
        convoyWatcher = watcher
        do {
            return try watcher.observe(
                detected: detected,
                isHeartbeat: isHeartbeat,
                updatesLiveness: updatesLiveness,
                snapshot: &snapshot
            )
        } catch {
            NSLog("Moonglade convoy watcher failed: %@", String(describing: error))
        }
        return nil
    }

    /// Ownership inventory is independent from process detection: completed
    /// runs clear their server metadata, and an app restart must still know
    /// that their phase documents are internal implementation state.
    /// Run this before every state materialization so a plugin rewrite can
    /// never race a snapshot back into the UI.
    private func refreshConvoyOwnershipIndex(invalidatedMetadataURLs: Set<URL> = []) {
        let watcher = convoyWatcher ?? ConvoyRunsWatcher(
            runsDirectoryURL: convoyRunsDirectoryURL,
            repository: repository
        )
        convoyWatcher = watcher
        for metadataURL in invalidatedMetadataURLs {
            watcher.invalidateOwnershipInventory(metadataURL: metadataURL)
        }
        do {
            try watcher.refreshOwnershipIndex()
        } catch {
            NSLog("Moonglade Convoy ownership indexing failed: %@", String(describing: error))
        }
        refreshConvoyRunDirectorySources(watcher.ownershipWatchDirectoryURLs)
    }

    /// Registers a kernel exit notification (EVFILT_PROC) per tracked agent
    /// so a closed terminal disappears on the next debounce window instead of
    /// waiting for the heartbeat. Costs nothing between events. A process
    /// that dies before registration is caught by the heartbeat backstop.
    private func refreshExitWatchers(detected: [DetectedAgentProcess]) {
        dispatchPrecondition(condition: .onQueue(workQueue))
        let processesByKey = Dictionary(
            detected.map { (processGenerationKey($0), $0) },
            uniquingKeysWith: { $1 }
        )
        for (key, watcher) in exitWatchers where processesByKey[key] == nil {
            watcher.cancel()
            exitWatchers[key] = nil
        }
        for (key, process) in processesByKey where exitWatchers[key] == nil {
            let watcher = DispatchSource.makeProcessSource(
                identifier: process.processID,
                eventMask: .exit,
                queue: workQueue
            )
            watcher.setEventHandler { [weak self] in self?.scheduleCoalescedTick(reason: .processExit) }
            watcher.resume()
            exitWatchers[key] = watcher
        }
    }

    private func processGenerationKey(_ process: DetectedAgentProcess) -> String {
        if let identity = process.processIdentity {
            return "\(identity.processID)-\(identity.kernelStartTimeMicroseconds)"
        }
        return String(process.processID)
    }

    /// Keeps one long-lived Codex watcher and retargets its process resolver
    /// whenever the set of visible Codex processes changes, then lets it
    /// ingest new rollout lines. Retargeting in place preserves the read
    /// offsets, so a process-table change never re-ingests already-consumed
    /// rollout bytes. Heartbeat polling enumerates the sessions root afresh,
    /// including nested files and a root deleted and recreated between ticks.
    private func refreshCodexWatcher(
        detected: [DetectedAgentProcess],
        snapshot: inout StateSnapshot,
        shouldScan: Bool
    ) {
        let processesByCWD = Dictionary(grouping: detected.filter { $0.tool == .codex }, by: \.cwd)
        let currentProcesses = processesByCWD.compactMapValues {
            $0.count == 1 ? $0[0] : nil
        }
        let capturedProcesses = currentProcesses
        let resolver: @Sendable (AgentSession) -> DetectedAgentProcess? = {
            capturedProcesses[$0.cwd]
        }
        if let codexWatcher {
            codexWatcher.processResolver = resolver
        } else {
            codexWatcher = CodexSessionsWatcher(
                sessionsDirectoryURL: codexSessionsDirectoryURL,
                repository: repository,
                ingestionWindow: 3600,
                processResolver: resolver
            )
        }
        codexWatcher?.readsUsageLimits = readsUsageLimits
        guard shouldScan else { return }
        do {
            try codexWatcher?.scan(snapshot: &snapshot)
        } catch {
            NSLog("Moonglade Codex watcher failed: %@", String(describing: error))
        }
    }

    private func publishUsageLimits() {
        dispatchPrecondition(condition: .onQueue(workQueue))
        let reports = readsUsageLimits
            ? [claudeUsageLimits.latest(), codexWatcher?.usageLimits].compactMap { $0 }
            : []
        guard reports != usageLimitReports else { return }
        usageLimitReports = reports
        DispatchQueue.main.async { [weak self] in self?.onUsageLimitReports?(reports) }
    }

    private func startConvoyRunsDirectorySource() {
        dispatchPrecondition(condition: .onQueue(workQueue))
        guard convoyRunsDirectorySource == nil,
              FileManager.default.fileExists(atPath: convoyRunsDirectoryURL.path) else { return }
        let descriptor = Darwin.open(convoyRunsDirectoryURL.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .extend, .rename, .delete],
            queue: workQueue
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.convoyWatcher?.invalidateOwnershipInventory()
            self.convoyMetadataRevision &+= 1
            guard let source = self.convoyRunsDirectorySource else { return }
            if !source.data.intersection([.rename, .delete]).isEmpty {
                source.cancel()
                self.convoyRunsDirectorySource = nil
            }
            self.scheduleCoalescedTick(reason: .convoyMetadata)
        }
        source.setCancelHandler { Darwin.close(descriptor) }
        convoyRunsDirectorySource = source
        source.resume()
    }

    private func refreshConvoyRunDirectorySources(_ directoryURLs: Set<URL>) {
        for (url, source) in convoyRunDirectorySources where !directoryURLs.contains(url) {
            source.cancel()
            convoyRunDirectorySources[url] = nil
        }
        for url in directoryURLs where convoyRunDirectorySources[url] == nil {
            let descriptor = Darwin.open(url.path, O_EVTONLY)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor,
                eventMask: [.write, .extend, .rename, .delete],
                queue: workQueue
            )
            source.setEventHandler { [weak self] in
                guard let self else { return }
                self.convoyWatcher?.invalidateOwnershipInventory()
                self.convoyMetadataRevision &+= 1
                guard let source = self.convoyRunDirectorySources[url] else { return }
                if !source.data.intersection([.rename, .delete]).isEmpty {
                    source.cancel()
                    self.convoyRunDirectorySources[url] = nil
                }
                self.scheduleCoalescedTick(
                    reason: .convoyMetadata,
                    invalidatedConvoyMetadataURL: url.appendingPathComponent("metadata.json")
                )
            }
            source.setCancelHandler { Darwin.close(descriptor) }
            convoyRunDirectorySources[url] = source
            source.resume()
        }
        if convoyRunsDirectorySource == nil { startConvoyRunsDirectorySource() }
    }
}
