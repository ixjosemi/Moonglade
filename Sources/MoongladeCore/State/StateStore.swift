import Foundation
import Observation
import Darwin
import CoreFoundation

public struct StateObservationLayers: OptionSet, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let darwinNotification = StateObservationLayers(rawValue: 1 << 0)
    public static let fileSystem = StateObservationLayers(rawValue: 1 << 1)
    public static let polling = StateObservationLayers(rawValue: 1 << 2)
    public static let all: StateObservationLayers = [
        .darwinNotification,
        .fileSystem,
        .polling,
    ]
}

private final class StateStoreNotificationContext {
    weak var store: StateStore?

    init(store: StateStore) {
        self.store = store
    }
}

private let stateStoreNotificationCallback: CFNotificationCallback = {
    _, observer, _, _, _ in
    guard let observer else { return }
    let context = Unmanaged<StateStoreNotificationContext>
        .fromOpaque(observer)
        .takeUnretainedValue()
    DispatchQueue.main.async { [weak store = context.store] in
        store?.scheduleCoalescedReload()
    }
}

@Observable
public final class StateStore {
    public private(set) var sessions: [AgentSession] = []
    /// The counts the collapsed bar draws, published apart from `sessions`:
    /// most hook writes only move a timestamp, and a view that reads just
    /// the summary is then left alone.
    public private(set) var statusSummary = SessionStatusSummary(sessions: [])
    public private(set) var nameOverrides = SessionNameOverrides()
    /// The setup window's practice session. It exists only here: `sessions`
    /// leaves it out, so nothing saves, names, reaps or announces it.
    public private(set) var practiceSession: AgentSession?
    @ObservationIgnored private var onPracticeOpened: () -> Void = {}

    /// What the notch lists and counts.
    public var listedSessions: [AgentSession] {
        (practiceSession.map { [$0] } ?? []) + sessions
    }

    /// What each provider last said about its plan limits, set by the app
    /// layer. Nil while they are not shown.
    public var usageLimitReports: [UsageLimitReport]?

    /// Invoked from `reload()` with the sessions that just transitioned into
    /// `.needsAttention` — at most once per reload, never on the baseline
    /// load. The app layer hangs the alert chime on it.
    public var onAttentionRaised: (([AgentSession]) -> Void)?

    /// Invoked from `reload()` with the sessions that just went from
    /// `.working` to `.idle` — the agent handed the conversation back. A
    /// session born idle, or leaving `.needsAttention` (the user was already
    /// interacting), announces nothing.
    public var onTurnCompleted: (([AgentSession]) -> Void)?

    private let repository: StateRepository
    private let nameOverridesFileURL: URL?
    // nil until the first reload establishes the baseline.
    private var previousStatusesBySessionID: [String: SessionStatus]?
    private var pollingTimer: Timer?
    private var directorySource: DispatchSourceFileSystemObject?
    private var observedLayers: StateObservationLayers = []
    // The last reload failure logged, so a persistent one is logged once.
    private var reportedReloadFailure: String?
    private var observesDarwinNotifications = false
    private var darwinNotificationContext: StateStoreNotificationContext?
    private var isObserving = false
    private var observationGeneration = 0
    private var reloadScheduled = false

    /// The overrides file must live outside the repository's directory: the
    /// store watches that directory for session changes, and the repository
    /// decode-attempts every `.json` in it.
    public init(repository: StateRepository, nameOverridesFileURL: URL? = nil) {
        self.repository = repository
        self.nameOverridesFileURL = nameOverridesFileURL
        if let nameOverridesFileURL,
           let data = try? SecureFileReader.read(at: nameOverridesFileURL),
           let stored = try? JSONDecoder().decode(SessionNameOverrides.self, from: data) {
            nameOverrides = stored
        }
    }

    deinit { stopObserving() }

    /// Focus resolves against the latest on-disk lifecycle and enrichment,
    /// rather than the value captured when SwiftUI rendered a row.
    public var stateDirectoryURL: URL { repository.directoryURL }

    /// Reloading is strictly a read: ended sessions are filtered from the UI
    /// but their files stay on disk for the reaper to delete on its own
    /// queue. A reload that writes would re-trigger this store's directory
    /// observation and feed back into itself.
    public func reload() throws {
        let snapshot = try repository.loadSnapshot()
        let loaded = snapshot.sessions
            .filter { $0.status != .ended }
            .sorted(by: Self.precedes)
        publish(loaded, to: \.sessions)
        publish(SessionStatusSummary(sessions: listedSessions), to: \.statusSummary)
        raiseStatusTransitions(carryingForward: snapshot.skippedSessionIDs)
        // Pruning by absence needs every document read: an unreadable one
        // must not cost its session the name the user gave it.
        guard snapshot.skippedDocumentCount == 0 else { return }
        var prunedOverrides = nameOverrides
        prunedOverrides.prune(keeping: loaded)
        if publish(prunedOverrides, to: \.nameOverrides) {
            persistNameOverrides()
        }
    }

    /// Assigns only when the value actually differs, reporting whether it did.
    ///
    /// Observation invalidates observers on assignment, not on change, and
    /// every hook notification and directory event triggers a reload — most of
    /// which decode state that has not moved. Writing unconditionally rebuilt
    /// the widget's view tree and relaid the notch window for nothing, which
    /// measured as the largest single share of the app's idle CPU.
    @discardableResult
    private func publish<Value: Equatable>(
        _ value: Value,
        to keyPath: ReferenceWritableKeyPath<StateStore, Value>
    ) -> Bool {
        guard self[keyPath: keyPath] != value else { return false }
        self[keyPath: keyPath] = value
        return true
    }

    /// Lists the practice session above the real ones, or takes it away.
    public func showPractice(_ session: AgentSession?, onOpened: @escaping () -> Void = {}) {
        practiceSession = session
        onPracticeOpened = onOpened
        publish(SessionStatusSummary(sessions: listedSessions), to: \.statusSummary)
    }

    /// Answers a click on the practice session, which has no terminal to go
    /// to. False for a real one.
    public func openPractice(_ session: AgentSession) -> Bool {
        guard session.id == practiceSession?.id else { return false }
        onPracticeOpened()
        return true
    }

    /// Renames a session for display; a blank name restores the project name.
    public func rename(_ session: AgentSession, to name: String) {
        nameOverrides.rename(session, to: name)
        persistNameOverrides()
    }

    /// An incomplete load still announces the sessions it read. The ones it
    /// could not read keep their previous status in the baseline, so a
    /// document that comes back unchanged announces nothing twice. Only
    /// those: a session that ended is forgotten as on any other load.
    private func raiseStatusTransitions(carryingForward unreadSessionIDs: Set<String>) {
        var statusesBySessionID = Dictionary(
            sessions.map { ($0.id, $0.status) },
            uniquingKeysWith: { $1 }
        )
        for sessionID in unreadSessionIDs where statusesBySessionID[sessionID] == nil {
            statusesBySessionID[sessionID] = previousStatusesBySessionID?[sessionID]
        }
        defer { previousStatusesBySessionID = statusesBySessionID }
        guard let previousStatusesBySessionID else { return }
        let newlyRaised = sessions.filter {
            $0.status == .needsAttention
                && previousStatusesBySessionID[$0.id] != .needsAttention
        }
        if !newlyRaised.isEmpty {
            onAttentionRaised?(newlyRaised)
        }
        let newlyCompleted = sessions.filter {
            $0.status == .idle && previousStatusesBySessionID[$0.id] == .working
        }
        if !newlyCompleted.isEmpty {
            onTurnCompleted?(newlyCompleted)
        }
    }

    /// Drops every custom session name, in memory and on disk — the reset
    /// offered from Settings.
    public func clearAllSessionNames() {
        nameOverrides = SessionNameOverrides()
        persistNameOverrides()
    }

    /// Row title precedence: a manual rename always wins, then the name the
    /// agent reported for the session, then the cleaned live tab title (the
    /// reaper refreshes `windowTitleHint` from the Ghostty scan each tick),
    /// then the directory name. The reported name outranks the tab title
    /// because a tab title is only ever as right as the pane it was scraped
    /// from, and panes in one directory are not reliably distinguishable.
    public func displayName(for session: AgentSession) -> String {
        nameOverrides.displayName(for: session)
            ?? session.sessionTitle.map {
                SessionTitleFormatter.truncate($0, to: SessionTitleFormatter.maximumTitleLength)
            }
            ?? SessionTitleFormatter.rowTitle(
                tabTitle: session.terminal.windowTitleHint,
                fallback: session.projectName
            )
    }

    /// Persistence failures only cost the custom names on the next launch;
    /// they must never take down reload or rename, so they are logged and
    /// swallowed here.
    private func persistNameOverrides() {
        guard let nameOverridesFileURL else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let parentDirectory = nameOverridesFileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: parentDirectory,
                withIntermediateDirectories: true
            )
            var metadata = stat()
            if Darwin.lstat(parentDirectory.path, &metadata) == 0,
               metadata.st_mode & 0o777 != 0o700 {
                guard Darwin.chmod(parentDirectory.path, 0o700) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            try SecureFileWriter.writeAtomically(
                try encoder.encode(nameOverrides),
                to: nameOverridesFileURL
            )
        } catch {
            NSLog(
                "Moonglade could not persist session names: %@",
                String(describing: error)
            )
        }
    }

    /// Throws only when a layer cannot be armed. A baseline that fails to
    /// load leaves every layer armed and is logged; the next event or poll
    /// retries it, so a transient failure at launch does not leave the
    /// panel unobserved until a relaunch.
    public func startObserving(
        pollInterval: TimeInterval?,
        layers: StateObservationLayers = .all
    ) throws {
        stopObserving()
        try repository.prepareDirectory()
        isObserving = true
        observedLayers = layers
        do {
            // Arm event capture before reading the baseline. A write during
            // that read is then either present in the snapshot or schedules a
            // follow-up reload; there is no unobserved gap between the two.
            if layers.contains(.darwinNotification) {
                startDarwinObservation()
            }
            if layers.contains(.fileSystem) {
                try startDirectoryObservation()
            }
        } catch {
            stopObserving()
            throw error
        }
        if layers.contains(.polling), let pollInterval {
            startPolling(every: pollInterval)
        }
        reloadRecordingError()
    }

    private func startPolling(every pollInterval: TimeInterval) {
        let pollingGeneration = observationGeneration
        let timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) {
            [weak self] _ in
            guard let self,
                  self.isObserving,
                  self.observationGeneration == pollingGeneration else { return }
            self.reloadRecordingError()
        }
        // Polling is only a safety net behind the event-driven layers;
        // tolerance lets the kernel coalesce the wakeup with other timers.
        timer.tolerance = pollInterval / 5
        pollingTimer = timer
    }

    public func stopObserving() {
        observationGeneration += 1
        isObserving = false
        observedLayers = []
        reloadScheduled = false
        pollingTimer?.invalidate()
        pollingTimer = nil
        directorySource?.cancel()
        directorySource = nil
        if observesDarwinNotifications {
            guard let context = darwinNotificationContext else { return }
            let observer = Unmanaged.passUnretained(context).toOpaque()
            CFNotificationCenterRemoveObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                observer,
                CFNotificationName(repository.stateChangeNotifier.notificationName as CFString),
                nil
            )
            darwinNotificationContext = nil
            observesDarwinNotifications = false
        }
    }

    private func startDarwinObservation() {
        guard !observesDarwinNotifications else { return }
        let context = StateStoreNotificationContext(store: self)
        darwinNotificationContext = context
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(context).toOpaque(),
            stateStoreNotificationCallback,
            repository.stateChangeNotifier.notificationName as CFString,
            nil,
            .deliverImmediately
        )
        observesDarwinNotifications = true
    }

    private func startDirectoryObservation() throws {
        guard directorySource == nil else { return }
        let descriptor = Darwin.open(repository.directoryURL.path, O_EVTONLY)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .extend, .rename, .delete],
            queue: .main
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            // A deleted or moved directory takes the watched descriptor
            // with it. Drop the watch; the next reload re-arms it on the
            // path once a directory is there again.
            if !source.data.isDisjoint(with: [.delete, .rename]) {
                self.dropDirectoryObservation()
            }
            self.scheduleCoalescedReload()
        }
        source.setCancelHandler { Darwin.close(descriptor) }
        directorySource = source
        source.resume()
    }

    private func dropDirectoryObservation() {
        directorySource?.cancel()
        directorySource = nil
    }

    private func restoreDirectoryObservation() {
        guard isObserving, observedLayers.contains(.fileSystem), directorySource == nil else {
            return
        }
        do {
            try startDirectoryObservation()
        } catch let error as POSIXError where error.code == .ENOENT {
            // Not back yet; the next event or poll tries again.
        } catch {
            NSLog("MOONGLADE_STATE_WATCH_FAILED: %@", String(describing: error))
        }
    }

    /// Coalesces bursts of directory events into one reload per 150ms window
    /// so that an aggressive writer — another process, or a misbehaving
    /// integration — can never storm the main thread with reloads.
    fileprivate func scheduleCoalescedReload() {
        guard isObserving, !reloadScheduled else { return }
        reloadScheduled = true
        let scheduledGeneration = observationGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self,
                  self.isObserving,
                  self.observationGeneration == scheduledGeneration else { return }
            self.reloadScheduled = false
            self.reloadRecordingError()
        }
    }

    /// Every retry path lands here: the poll, the coalesced event reload,
    /// and the baseline. A failure is logged once until a reload succeeds.
    package func reloadRecordingError() {
        restoreDirectoryObservation()
        do {
            try reload()
            reportedReloadFailure = nil
        } catch {
            let description = String(describing: error)
            guard description != reportedReloadFailure else { return }
            reportedReloadFailure = description
            NSLog("MOONGLADE_STATE_RELOAD_FAILED: %@", description)
        }
    }

    private static let statusRank: [SessionStatus: Int] = [
        .needsAttention: 0,
        .working: 1,
        .idle: 2,
        .ended: 3,
    ]

    private static func precedes(_ lhs: AgentSession, _ rhs: AgentSession) -> Bool {
        let leftRank = statusRank[lhs.status, default: 3]
        let rightRank = statusRank[rhs.status, default: 3]
        if leftRank != rightRank {
            return leftRank < rightRank
        }
        return lhs.updatedAt > rhs.updatedAt
    }
}
