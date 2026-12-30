import Darwin
import Foundation

/// Publishes convoy pipeline runs as sessions by reading the run metadata
/// convoy itself maintains (`~/.convoy/runs/<runID>/metadata.json`). The
/// integration is read-only: convoy needs no hook or plugin, and a run's
/// document dies with its process through the regular reaper pass.
public final class ConvoyRunsWatcher {
    /// Tolerance between a process's kernel start time and the server
    /// timestamp convoy records, guarding pid reuse across old runs.
    private static let processStartSlack: TimeInterval = 120
    package static let maximumOwnershipWatchDirectoryCount = 64
    /// Upper bound of the parsed-metadata cache below. Sized like the watcher
    /// bound today, but it caps a different resource — memory held by parsed
    /// runs — so it is its own knob rather than a reuse of that one.
    private static let maximumParsedRunCacheEntries = 64

    private let runsDirectoryURL: URL
    private let repository: StateRepository
    private let metadataParseObserver: ((URL) -> Void)?
    /// Full parsed runs use a bounded LRU. Finished-run ownership retains only
    /// fingerprints and phase IDs outside it, until their directories vanish.
    private var parsedRunsByFileURL: [URL: (fingerprint: MetadataFingerprint, run: ConvoyRun?)] = [:]
    private var parsedRunAccessOrder: [URL] = []
    private var finishedOwnershipByFileURL: [URL: (fingerprint: MetadataFingerprint, sessionIDs: Set<String>)] = [:]
    private var ownershipInventoryDirty = true
    private var cachedOwnershipInventory: (
        fingerprint: MetadataFingerprint?,
        value: OwnershipInventory
    )?
    private var trackedRuns: [String: TrackedRun] = [:]
    package private(set) var ownershipWatchDirectoryURLs: Set<URL> = []

    public struct ScanResult {
        public let preservingSessionIDs: Set<String>
        public let runDirectoryURLs: Set<URL>
        fileprivate let runs: [ConvoyRun]
    }

    private struct TrackedRun {
        let metadataURL: URL
        let process: DetectedAgentProcess
        let startedAt: Date
        var missedHeartbeats: Int
    }

    /// A parsed run remains paired with the metadata file it came from. The
    /// metadata's run ID is untrusted and may identify the published session,
    /// but it must never be used to reconstruct a filesystem path.
    private struct DiscoveredRun {
        let metadataURL: URL
        let run: ConvoyRun
    }

    private struct MetadataFingerprint: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: time_t
        let modifiedNanoseconds: Int

        init(_ metadata: stat) {
            device = metadata.st_dev
            inode = metadata.st_ino
            size = metadata.st_size
            modifiedSeconds = metadata.st_mtimespec.tv_sec
            modifiedNanoseconds = metadata.st_mtimespec.tv_nsec
        }

        var modifiedAt: Date {
            Date(
                timeIntervalSince1970: TimeInterval(modifiedSeconds)
                    + TimeInterval(modifiedNanoseconds) / 1_000_000_000
            )
        }
    }

    private struct ParsedMetadata {
        let run: ConvoyRun?
    }

    private struct OwnershipInventory {
        var sessionIDs: Set<String> = []
        var finishedSessionIDs: Set<String> = []
        var watchDirectoryURLs: Set<URL> = []
        var isComplete = true
        var directoryIsAbsent = false
    }

    public init(runsDirectoryURL: URL, repository: StateRepository) {
        self.runsDirectoryURL = runsDirectoryURL
        self.repository = repository
        metadataParseObserver = nil
    }

    package init(
        runsDirectoryURL: URL,
        repository: StateRepository,
        metadataParseObserver: @escaping (URL) -> Void
    ) {
        self.runsDirectoryURL = runsDirectoryURL
        self.repository = repository
        self.metadataParseObserver = metadataParseObserver
    }

    package func scan(detected: [DetectedAgentProcess]) throws {
        try refreshOwnershipIndex()
        var snapshot = try repository.loadSnapshot()
        let result = try observe(
            detected: detected,
            isHeartbeat: false,
            snapshot: &snapshot
        )
        try suppressPipelineOwnedOpenCodeSessions(of: result.runs, snapshot: &snapshot)
    }

    /// Publishes metadata before the reaper runs and retains only associations
    /// that were verified while their server was alive. A process-exit event
    /// can therefore consume serverless final metadata, and one full heartbeat
    /// leaves the terminal state visible long enough for StateStore to notify.
    package func observe(
        detected: [DetectedAgentProcess],
        isHeartbeat: Bool,
        invalidatedMetadataURLs: Set<URL> = []
    ) throws -> ScanResult {
        for metadataURL in invalidatedMetadataURLs {
            invalidateOwnershipInventory(metadataURL: metadataURL)
        }
        try refreshOwnershipIndex()
        var snapshot = try repository.loadSnapshot()
        return try observe(
            detected: detected,
            isHeartbeat: isHeartbeat,
            snapshot: &snapshot
        )
    }

    package func observe(
        detected: [DetectedAgentProcess],
        isHeartbeat: Bool,
        updatesLiveness: Bool = true,
        snapshot: inout StateSnapshot
    ) throws -> ScanResult {
        let convoyProcesses = detected.filter { $0.tool == .convoy }
        let discoveredRuns = convoyProcesses.isEmpty
            ? []
            : currentRuns(startedAfter: oldestProcessStart(of: convoyProcesses))
        var liveRuns: [ConvoyRun] = []
        var publishedRunIDs: Set<String> = []
        for process in convoyProcesses {
            guard let discoveredRun = run(ownedBy: process, in: discoveredRuns) else { continue }
            let run = discoveredRun.run
            let startedAt = run.serverStartedAt ?? Date(timeIntervalSinceNow: -process.elapsedSeconds)
            let selectedSession = session(for: run, process: process, startedAt: startedAt)
            guard publish(selectedSession, superseding: process, snapshot: &snapshot) else { continue }
            let missedHeartbeats = updatesLiveness
                ? 0
                : trackedRuns[run.runID]?.missedHeartbeats ?? 0
            trackedRuns[run.runID] = TrackedRun(
                metadataURL: discoveredRun.metadataURL,
                process: process,
                startedAt: startedAt,
                missedHeartbeats: missedHeartbeats
            )
            liveRuns.append(run)
            publishedRunIDs.insert(run.runID)
        }
        for runID in trackedRuns.keys.sorted() where !publishedRunIDs.contains(runID) {
            guard var tracked = trackedRuns[runID] else { continue }
            let processIsPresent = convoyProcesses.contains { processMatches($0, tracked.process) }
            if updatesLiveness {
                if processIsPresent {
                    tracked.missedHeartbeats = 0
                } else if isHeartbeat {
                    tracked.missedHeartbeats += 1
                }
            }
            guard tracked.missedHeartbeats <= 1 else {
                trackedRuns[runID] = nil
                continue
            }
            trackedRuns[runID] = tracked
            if let run = parsedRunAtCurrentModificationDate(tracked.metadataURL) {
                do {
                    try repository.save(
                        session(for: run, process: tracked.process, startedAt: tracked.startedAt),
                        updating: &snapshot
                    )
                    liveRuns.append(run)
                } catch {
                    NSLog("Moonglade Convoy run %@ final publication failed: %@", runID, String(describing: error))
                }
            }
        }
        return ScanResult(
            preservingSessionIDs: Set(trackedRuns.keys.map { "convoy-\($0)" }),
            runDirectoryURLs: Set(trackedRuns.values.map { $0.metadataURL.deletingLastPathComponent() }),
            runs: liveRuns
        )
    }

    /// Phase IDs are durable ownership evidence even after Convoy clears its
    /// transient `server` field or the app restarts. Index every securely
    /// readable run, independently from the smaller set that can currently be
    /// correlated to a live Convoy process and shown as a pipeline row.
    @discardableResult
    package func refreshOwnershipIndex() throws -> Bool {
        let directoryFingerprint = runsDirectoryFingerprint()
        let inventory: OwnershipInventory
        if !ownershipInventoryDirty,
           let cachedOwnershipInventory,
           cachedOwnershipInventory.fingerprint == directoryFingerprint {
            inventory = cachedOwnershipInventory.value
        } else {
            inventory = try ownershipInventory()
            // Absence is stable until the directory appears. Other incomplete
            // views retry: metadata may become readable without a vnode event.
            ownershipInventoryDirty = !inventory.isComplete && !inventory.directoryIsAbsent
            cachedOwnershipInventory = ownershipInventoryDirty ? nil : (directoryFingerprint, inventory)
        }
        ownershipWatchDirectoryURLs = Set(
            inventory.watchDirectoryURLs
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
                .prefix(Self.maximumOwnershipWatchDirectoryCount)
        )
        guard !inventory.directoryIsAbsent else { return false }
        let changed = try repository.mergeConvoyOwnedSessionIDs(
            inventory.sessionIDs,
            allowingInvalidIndexRepair: inventory.isComplete,
            inventoryIsComplete: inventory.isComplete
        )
        try repository.retireConvoyOwnedSessions(inventory.finishedSessionIDs)
        return changed
    }

    private func ownershipInventory() throws -> OwnershipInventory {
        let runDirectoryURLs: [URL]
        do {
            runDirectoryURLs = try FileManager.default.contentsOfDirectory(
                at: runsDirectoryURL,
                includingPropertiesForKeys: nil
            )
        } catch CocoaError.fileReadNoSuchFile {
            return OwnershipInventory(isComplete: false, directoryIsAbsent: true)
        }
        var sessionIDs: Set<String> = []
        var watchDirectoryURLs: Set<URL> = []
        var finishedSessionIDs: Set<String> = []
        var changingSessionIDs: Set<String> = []
        var isComplete = true
        var availableMetadataURLs: Set<URL> = []
        for runDirectoryURL in runDirectoryURLs {
            var directoryMetadata = stat()
            guard Darwin.lstat(runDirectoryURL.path, &directoryMetadata) == 0 else {
                isComplete = false
                continue
            }
            guard directoryMetadata.st_mode & S_IFMT == S_IFDIR else {
                if directoryMetadata.st_mode & S_IFMT == S_IFLNK { isComplete = false }
                continue
            }
            guard directoryMetadata.st_uid == getuid(),
                  directoryMetadata.st_mode & 0o022 == 0 else {
                isComplete = false
                continue
            }
            // A just-created run may not have published metadata yet. Keep
            // its directory armed and never call that transient view complete.
            watchDirectoryURLs.insert(runDirectoryURL)
            let metadataURL = runDirectoryURL.appendingPathComponent("metadata.json")
            var metadata = stat()
            guard Darwin.lstat(metadataURL.path, &metadata) == 0 else {
                isComplete = false
                continue
            }
            guard metadata.st_mode & S_IFMT == S_IFREG,
                  metadata.st_uid == getuid(),
                  metadata.st_mode & 0o022 == 0 else {
                isComplete = false
                continue
            }
            availableMetadataURLs.insert(metadataURL)
            let fingerprint = MetadataFingerprint(metadata)
            if let finished = finishedOwnershipByFileURL[metadataURL], finished.fingerprint == fingerprint {
                sessionIDs.formUnion(finished.sessionIDs)
                finishedSessionIDs.formUnion(finished.sessionIDs)
                watchDirectoryURLs.remove(runDirectoryURL)
                continue
            }
            finishedOwnershipByFileURL[metadataURL] = nil
            guard let parsed = parsedMetadata(at: metadataURL, modifiedAfter: .distantPast),
                  let run = parsed.run else {
                isComplete = false
                continue
            }
            let phaseSessionIDs = Set(run.phases.compactMap(\.sessionID).filter {
                !$0.isEmpty && $0.utf8.count <= 128
            })
            sessionIDs.formUnion(phaseSessionIDs)
            if run.mayStillChange {
                changingSessionIDs.formUnion(phaseSessionIDs)
            } else {
                watchDirectoryURLs.remove(runDirectoryURL)
                finishedSessionIDs.formUnion(phaseSessionIDs)
                finishedOwnershipByFileURL[metadataURL] = (fingerprint, phaseSessionIDs)
            }
        }
        parsedRunsByFileURL = parsedRunsByFileURL.filter {
            availableMetadataURLs.contains($0.key)
        }
        finishedOwnershipByFileURL = finishedOwnershipByFileURL.filter {
            availableMetadataURLs.contains($0.key)
        }
        return OwnershipInventory(
            sessionIDs: sessionIDs,
            finishedSessionIDs: finishedSessionIDs.subtracting(changingSessionIDs),
            watchDirectoryURLs: watchDirectoryURLs,
            isComplete: isComplete
        )
    }

    package func invalidateOwnershipInventory(metadataURL: URL? = nil) {
        ownershipInventoryDirty = true
        if let metadataURL {
            parsedRunsByFileURL[metadataURL] = nil
            finishedOwnershipByFileURL[metadataURL] = nil
        }
    }

    private func runsDirectoryFingerprint() -> MetadataFingerprint? {
        var metadata = stat()
        guard Darwin.lstat(runsDirectoryURL.path, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFDIR else { return nil }
        return MetadataFingerprint(metadata)
    }

    private func touchParsedRun(_ url: URL) {
        parsedRunAccessOrder.removeAll { $0 == url }
        parsedRunAccessOrder.append(url)
        while parsedRunAccessOrder.count > Self.maximumParsedRunCacheEntries {
            let evicted = parsedRunAccessOrder.removeFirst()
            parsedRunsByFileURL[evicted] = nil
        }
    }

    package func suppressOpenCodeSessions(
        for result: ScanResult,
        snapshot: inout StateSnapshot
    ) throws {
        try suppressPipelineOwnedOpenCodeSessions(of: result.runs, snapshot: &snapshot)
    }

    /// Exact phase IDs are hidden by StateRepository's durable ownership
    /// projection. This cleanup remains only for app-owned reaper fallbacks,
    /// whose synthetic IDs can never occur in Convoy metadata.
    ///
    /// The embedded server shares its cwd with the pipeline's target
    /// directory but is never named by any phase's session ID — Ghostty's
    /// scripting bridge often cannot enumerate its tab, so before its own
    /// plugin ever writes a document, the reaper can create a generic
    /// "reaper-<pid>" fallback for it that sessionID matching would never
    /// catch. Matching by directory as well as by session ID suppresses
    /// that fallback too.
    private func suppressPipelineOwnedOpenCodeSessions(
        of runs: [ConvoyRun],
        snapshot: inout StateSnapshot
    ) throws {
        let pipelineTargetDirs = Set(runs.map(\.targetDir))
        guard !pipelineTargetDirs.isEmpty else { return }
        let sessions = snapshot.sessions
        for session in sessions
        where session.tool == .opencode
            && session.source == .reaper
            && pipelineTargetDirs.contains(session.cwd) {
            try repository.remove(session, updating: &snapshot)
        }
    }

    // MARK: Run discovery

    private func oldestProcessStart(of processes: [DetectedAgentProcess]) -> Date {
        let longestElapsed = processes.map(\.elapsedSeconds).max() ?? 0
        guard longestElapsed.isFinite else { return .distantPast }
        return Date(timeIntervalSinceNow: -longestElapsed - Self.processStartSlack)
    }

    /// A live process created its run after it started, so metadata last
    /// written before any visible convoy process began cannot describe a
    /// current run and is skipped without parsing.
    private func currentRuns(startedAfter cutoff: Date) -> [DiscoveredRun] {
        let runDirectoryURLs = (try? FileManager.default.contentsOfDirectory(
            at: runsDirectoryURL,
            includingPropertiesForKeys: [.isDirectoryKey]
        )) ?? []
        var availableMetadataURLs: Set<URL> = []
        var runs: [DiscoveredRun] = []
        for runDirectoryURL in runDirectoryURLs {
            var directoryMetadata = stat()
            guard Darwin.lstat(runDirectoryURL.path, &directoryMetadata) == 0,
                  directoryMetadata.st_mode & S_IFMT == S_IFDIR,
                  directoryMetadata.st_uid == getuid(),
                  directoryMetadata.st_mode & 0o022 == 0 else {
                continue
            }
            let metadataURL = runDirectoryURL.appendingPathComponent("metadata.json")
            var metadataFileMetadata = stat()
            guard Darwin.lstat(metadataURL.path, &metadataFileMetadata) == 0 else { continue }
            availableMetadataURLs.insert(metadataURL)
            // A securely inventoried, serverless finished run cannot match a
            // live process. Keep it out of the full-run LRU during discovery.
            if let finished = finishedOwnershipByFileURL[metadataURL],
               finished.fingerprint == MetadataFingerprint(metadataFileMetadata) {
                continue
            }
            guard let parsed = parsedMetadata(at: metadataURL, modifiedAfter: cutoff) else { continue }
            if let run = parsed.run?.publishable() {
                runs.append(DiscoveredRun(metadataURL: metadataURL, run: run))
            }
        }
        // Ownership indexing needs historical runs while live publication
        // uses a recent cutoff. Retain fingerprints across both passes and
        // prune only metadata paths that actually disappeared.
        parsedRunsByFileURL = parsedRunsByFileURL.filter {
            availableMetadataURLs.contains($0.key)
        }
        return runs
    }

    private func parsedMetadata(
        at url: URL,
        modifiedAfter cutoff: Date
    ) -> ParsedMetadata? {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var metadata = stat()
        guard Darwin.fstat(descriptor, &metadata) == 0,
               metadata.st_mode & S_IFMT == S_IFREG,
               metadata.st_uid == getuid(),
               metadata.st_mode & 0o022 == 0 else { return nil }
        let fingerprint = MetadataFingerprint(metadata)
        guard fingerprint.modifiedAt >= cutoff else { return nil }
        if let cached = parsedRunsByFileURL[url], cached.fingerprint == fingerprint {
            touchParsedRun(url)
            return ParsedMetadata(run: cached.run)
        }
        metadataParseObserver?(url)
        guard let data = try? BoundedInput.read(from: handle) else {
            parsedRunsByFileURL[url] = (fingerprint, nil)
            touchParsedRun(url)
            return ParsedMetadata(run: nil)
        }
        var metadataAfterRead = stat()
        guard Darwin.fstat(descriptor, &metadataAfterRead) == 0,
              MetadataFingerprint(metadataAfterRead) == fingerprint else {
            return ParsedMetadata(run: nil)
        }
        let run = ConvoyRun.decode(data)
        parsedRunsByFileURL[url] = (fingerprint, run)
        touchParsedRun(url)
        return ParsedMetadata(run: run)
    }

    private func parsedRunAtCurrentModificationDate(_ metadataURL: URL) -> ConvoyRun? {
        parsedMetadata(at: metadataURL, modifiedAfter: .distantPast)?.run?.publishable()
    }

    /// The run a process owns records that process as its server; convoy's
    /// own run browser applies the same check. The recorded server start
    /// must fall within the process's lifetime so a recycled pid can never
    /// resurrect an old run.
    private func run(
        ownedBy process: DetectedAgentProcess,
        in runs: [DiscoveredRun]
    ) -> DiscoveredRun? {
        let processStartedAt = process.elapsedSeconds.isFinite
            ? Date(timeIntervalSinceNow: -process.elapsedSeconds - Self.processStartSlack)
            : Date.distantPast
        return runs
            .filter {
                $0.run.serverPid == process.processID
                    && ($0.run.serverStartedAt ?? .distantPast) >= processStartedAt
            }
            .max {
                ($0.run.serverStartedAt ?? .distantPast) < ($1.run.serverStartedAt ?? .distantPast)
            }
    }

    // MARK: Session mapping

    private func session(
        for run: ConvoyRun,
        process: DetectedAgentProcess,
        startedAt: Date
    ) -> AgentSession {
        let state = run.sessionState()
        return AgentSession(
            tool: .convoy,
            sessionID: run.runID,
            pid: process.processID,
            processIdentity: process.processIdentity,
            status: state.status,
            attentionReason: state.attentionReason,
            cwd: run.targetDir,
            startedAt: startedAt,
            updatedAt: run.updatedAt,
            // No cmux surface ID: `process` comes from the scanner, which reads
            // proc_pidinfo and argv, and the surface ID exists only in the
            // environment. Copying the field would always copy nil. Convoy runs
            // under cmux only bring it forward until the scanner learns cmux
            // (#10).
            terminal: TerminalContext(
                termProgram: process.terminal.termProgram,
                ghosttyTerminalID: process.terminal.ghosttyTerminalID,
                itermSessionID: process.terminal.itermSessionID,
                tmuxPane: process.terminal.tmuxPane,
                tty: process.terminal.tty,
                windowTitleHint: nil
            ),
            currentStep: state.currentStep
        )
    }


    private func processMatches(_ lhs: DetectedAgentProcess, _ rhs: DetectedAgentProcess) -> Bool {
        guard lhs.processID == rhs.processID else { return false }
        guard let left = lhs.processIdentity, let right = rhs.processIdentity else { return true }
        return left == right
    }

    /// One run's persistence failure is logged and isolated: it must not
    /// abort other runs or final-state grace. A replacement that persisted
    /// stays tracked even when retiring the run it supersedes fails.
    private func publish(
        _ session: AgentSession,
        superseding process: DetectedAgentProcess,
        snapshot: inout StateSnapshot
    ) -> Bool {
        do {
            try repository.save(session, updating: &snapshot)
        } catch {
            NSLog("Moonglade Convoy run %@ publication failed: %@", session.sessionID, String(describing: error))
            return false
        }
        do {
            try retireSupersededRuns(selectedRunID: session.sessionID, for: process, snapshot: &snapshot)
        } catch {
            NSLog("Moonglade Convoy run %@ superseded-run retirement failed: %@", session.sessionID, String(describing: error))
        }
        return true
    }

    private func retireSupersededRuns(
        selectedRunID: String,
        for process: DetectedAgentProcess,
        snapshot: inout StateSnapshot
    ) throws {
        guard let processIdentity = process.processIdentity else { return }
        let supersededRunIDs = trackedRuns.compactMap { runID, tracked in
            runID != selectedRunID && tracked.process.processIdentity == processIdentity
                ? runID
                : nil
        }
        for runID in supersededRunIDs {
            if let session = snapshot.sessions.first(where: {
                $0.tool == .convoy
                    && $0.sessionID == runID
                    && $0.processIdentity == processIdentity
            }) {
                try repository.remove(session, updating: &snapshot)
            }
            trackedRuns[runID] = nil
        }
    }
}

/// The slice of convoy's run metadata this integration consumes.
struct ConvoyRun {
    struct Phase {
        let name: String
        let status: String
        let startedAt: Date?
        let sessionID: String?
    }

    let runID: String
    let targetDir: String
    let updatedAt: Date
    let serverPid: Int32?
    let serverStartedAt: Date?
    /// Ordered by phase start so the earliest-started phase leads displays.
    let phases: [Phase]
    let humanStepNames: Set<String>

    var mayStillChange: Bool {
        serverPid != nil || phases.contains {
            $0.status == "pending" || $0.status == "running" || $0.status == "thinking"
        }
    }

    func sessionState() -> (
        status: SessionStatus,
        attentionReason: AttentionReason?,
        currentStep: String?
    ) {
        let runningPhases = phases.filter { $0.status == "running" || $0.status == "thinking" }
        // A human gate registers as a running phase, but the pipeline is
        // paused waiting for the user's verdict — that is attention, not
        // work, and it outranks agent phases still running alongside it.
        if let waitingGate = runningPhases.first(where: { humanStepNames.contains($0.name) }) {
            return (.needsAttention, .permission, waitingGate.name)
        }
        if !runningPhases.isEmpty {
            let stepNames = runningPhases.map(\.name).joined(separator: " + ")
            return (.working, nil, stepNames)
        }
        if let failedPhase = phases.last(where: { $0.status == "failed" }) {
            return (.needsAttention, .turnComplete, "\(failedPhase.name) failed")
        }
        // Every phase completed or skipped: the run sits on its finish
        // screen waiting to be dismissed, like an agent idling at a prompt.
        return (.idle, nil, nil)
    }

    /// The run as a session: its ID names the published document and its
    /// target directory becomes the session's cwd, so both must be sound.
    /// Ownership indexing reads phase IDs without this check, so a run that
    /// cannot be shown still owns its phases.
    func publishable() -> ConvoyRun? {
        guard !runID.isEmpty, runID.utf8.count <= 128,
              let targetDir = normalizedAbsolutePath(targetDir) else {
            return nil
        }
        return ConvoyRun(
            runID: runID,
            targetDir: targetDir,
            updatedAt: updatedAt,
            serverPid: serverPid,
            serverStartedAt: serverStartedAt,
            phases: phases,
            humanStepNames: humanStepNames
        )
    }

    static func decode(_ data: Data) -> ConvoyRun? {
        guard let file = try? JSONDecoder().decode(MetadataFile.self, from: data) else {
            return nil
        }
        let phases = file.phases
            .map { name, phase in
                Phase(
                    name: name,
                    status: phase.status,
                    startedAt: phase.startedAt.map(date(fromEpochMilliseconds:)),
                    sessionID: phase.sessionID
                )
            }
            .sorted {
                ($0.startedAt ?? .distantFuture, $0.name)
                    < ($1.startedAt ?? .distantFuture, $1.name)
            }
        let humanStepNames = (file.pipeline?.steps ?? [])
            .filter { $0.type == "human" }
            .map(\.name)
        return ConvoyRun(
            runID: file.runID,
            targetDir: file.targetDir,
            updatedAt: date(fromEpochMilliseconds: file.updatedAt),
            serverPid: file.server?.pid,
            serverStartedAt: file.server.map { date(fromEpochMilliseconds: $0.startedAt) },
            phases: phases,
            humanStepNames: Set(humanStepNames)
        )
    }

    private static func date(fromEpochMilliseconds milliseconds: Double) -> Date {
        Date(timeIntervalSince1970: milliseconds / 1000)
    }

    private struct MetadataFile: Decodable {
        struct Server: Decodable {
            let pid: Int32
            let startedAt: Double
        }

        struct PhaseEntry: Decodable {
            let status: String
            let startedAt: Double?
            let sessionID: String?
        }

        struct PipelineStep: Decodable {
            let type: String?
            let name: String
        }

        struct Pipeline: Decodable {
            let steps: [PipelineStep]
        }

        let runID: String
        let targetDir: String
        let updatedAt: Double
        let server: Server?
        let phases: [String: PhaseEntry]
        let pipeline: Pipeline?
    }
}
