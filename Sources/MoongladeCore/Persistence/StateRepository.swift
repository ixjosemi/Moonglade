import Foundation
import Darwin

public enum StateRepositoryError: Error, Equatable, Sendable {
    case insecureDirectory
    case concurrentlyReplaced
    case enrichmentTooLarge
    case ownershipIndexTooLarge
    case invalidOwnershipIndex
    case sessionIdentifierTooLong
    case writeLockTimeout
}

package struct StateSnapshot: Sendable {
    package fileprivate(set) var sessions: [AgentSession]
    package fileprivate(set) var skippedDocumentCount: Int
    /// The sessions the skipped documents belong to, as `AgentSession.id`,
    /// for those whose names decode; a name that does not decode is counted
    /// in `skippedDocumentCount` only.
    package fileprivate(set) var skippedSessionIDs: Set<String> = []
    /// Lifecycle documents of Convoy phases. They never become rows, but
    /// their processes are spoken for: the pipeline row represents them.
    package fileprivate(set) var convoyOwnedSessions: [AgentSession]
    package fileprivate(set) var lifecycleSessions: [AgentSession]
    fileprivate let convoyOwnedSessionIDs: Set<String>

    fileprivate mutating func upsert(lifecycle: AgentSession, merged: AgentSession) {
        upsert(lifecycle, in: &lifecycleSessions)
        if convoyOwnedSessionIDs.contains(merged.sessionID) {
            sessions.removeAll { $0.id == merged.id }
            upsert(merged, in: &convoyOwnedSessions)
        } else {
            upsert(merged, in: &sessions)
        }
    }

    private func upsert(_ session: AgentSession, in sessions: inout [AgentSession]) {
        if let index = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[index] = session
            return
        }
        sessions.append(session)
    }

    fileprivate mutating func remove(_ session: AgentSession) {
        sessions.removeAll { $0.id == session.id }
        convoyOwnedSessions.removeAll { $0.id == session.id }
        lifecycleSessions.removeAll { $0.id == session.id }
    }
}

private struct ConvoyOwnershipDocument: Codable, Equatable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let sessionIDs: [String]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case sessionIDs = "session_ids"
    }
}

private struct SessionEnrichmentDocument: Codable, Equatable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let tool: AgentTool
    let sessionID: String
    let lifecyclePID: Int32
    let lifecycleProcessIdentity: ProcessIdentity?
    let lifecycleStartedAt: Date
    let processIdentity: ProcessIdentity
    let terminal: TerminalEnrichmentDocument?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case tool
        case sessionID = "session_id"
        case lifecyclePID = "lifecycle_pid"
        case lifecycleProcessIdentity = "lifecycle_process_identity"
        case lifecycleStartedAt = "lifecycle_started_at"
        case processIdentity = "process_identity"
        case terminal
    }
}

private struct TerminalEnrichmentDocument: Codable, Equatable {
    let termProgram: String?
    let orcaTerminalHandle: String?
    let ghosttyTerminalID: String?
    let ghosttyTerminalIdentified: Bool?
    let herdrPaneID: String?
    let herdrSocketPath: String?
    let tmuxPane: String?
    let tmuxSocketPath: String?
    let tty: String?
    let windowTitleHint: String?

    enum CodingKeys: String, CodingKey {
        case termProgram = "term_program"
        case orcaTerminalHandle = "orca_terminal_handle"
        case ghosttyTerminalID = "ghostty_terminal_id"
        case ghosttyTerminalIdentified = "ghostty_terminal_identified"
        case herdrPaneID = "herdr_pane_id"
        case herdrSocketPath = "herdr_socket_path"
        case tmuxPane = "tmux_pane"
        case tmuxSocketPath = "tmux_socket_path"
        case tty
        case windowTitleHint = "window_title_hint"
    }
}

public struct StateRepository: Sendable {
    private final class LockedCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = 0

        var value: Int {
            get {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
            set {
                lock.lock()
                storage = newValue
                lock.unlock()
            }
        }

        func increment() {
            lock.lock()
            storage += 1
            lock.unlock()
        }
    }

    /// How long a writer polls for another process's advisory lock before
    /// failing with `writeLockTimeout`. Far above any real critical section —
    /// they are short local filesystem operations — while keeping a wedged
    /// holder from parking every hook on the machine. `package` so tests can
    /// shorten the wait; production code never mutates it.
    package static var writeLockAcquisitionTimeout: TimeInterval = 5
    private static let maximumStateFileSize = 1_048_576
    private static let maximumEnrichmentFileSize = 16_384
    private static let maximumOwnershipIndexFileSize = 16 * 1_048_576
    private static let maximumOwnershipEntryCount = 65_536
    private static let maximumSessionIdentifierBytes = 128
    private static let abandonedTemporaryFileAge: TimeInterval = 60
    private static let enrichmentFilePrefix = "enrichment-"
    private static let enrichmentFileExtension = "overlay"
    private static let convoyOwnershipFileName = "convoy-opencode-ownership.index"
    private static let decodedDocumentCounter = LockedCounter()
    package static var documentsDecodedForTesting: Int {
        get { decodedDocumentCounter.value }
        set { decodedDocumentCounter.value = newValue }
    }
    public let directoryURL: URL
    /// The channel this repository announces writes on and its stores observe.
    package let stateChangeNotifier: StateChangeNotifier
    private let materializationObserver: (@Sendable () -> Void)?
    private let reloadObserver: (@Sendable () throws -> Void)?
    package var didReadDocumentForTesting: (@Sendable () -> Void)?

    public init(directoryURL: URL) {
        self.init(directoryURL: directoryURL, stateChangeNotifier: .standard)
    }

    package init(directoryURL: URL, stateChangeNotifier: StateChangeNotifier) {
        self.init(
            directoryURL: directoryURL,
            stateChangeNotifier: stateChangeNotifier,
            materializationObserver: nil,
            reloadObserver: nil
        )
    }

    package init(
        directoryURL: URL,
        stateChangeNotifier: StateChangeNotifier,
        materializationObserver: @escaping @Sendable () -> Void
    ) {
        self.init(
            directoryURL: directoryURL,
            stateChangeNotifier: stateChangeNotifier,
            materializationObserver: materializationObserver,
            reloadObserver: nil
        )
    }

    package init(
        directoryURL: URL,
        stateChangeNotifier: StateChangeNotifier,
        reloadObserver: @escaping @Sendable () throws -> Void
    ) {
        self.init(
            directoryURL: directoryURL,
            stateChangeNotifier: stateChangeNotifier,
            materializationObserver: nil,
            reloadObserver: reloadObserver
        )
    }

    private init(
        directoryURL: URL,
        stateChangeNotifier: StateChangeNotifier,
        materializationObserver: (@Sendable () -> Void)?,
        reloadObserver: (@Sendable () throws -> Void)?
    ) {
        self.directoryURL = directoryURL
        self.stateChangeNotifier = stateChangeNotifier
        self.materializationObserver = materializationObserver
        self.reloadObserver = reloadObserver
        didReadDocumentForTesting = nil
    }

    public func prepareDirectory() throws {
        try ensurePrivateDirectory()
    }

    public func loadSessions() throws -> [AgentSession] {
        try loadSnapshot().sessions
    }

    package func loadLifecycleSessions() throws -> [AgentSession] {
        try loadLifecycleSnapshot().lifecycleSessions
    }

    /// Lifecycle documents only, without overlays or the ownership index: what
    /// a hook needs to find its session and then save through
    /// `save(_:updating:)` without decoding the directory a second time.
    ///
    /// The snapshot is read outside the state lock, trading the re-read under
    /// the lock for one decode per hook. A row the reaper writes in between,
    /// such as a placeholder for a just-started process, survives the save and
    /// shows beside the hook's session until the reaper's next pass prunes it.
    package func loadLifecycleSnapshot() throws -> StateSnapshot {
        try materializeSnapshot(mergingEnrichments: false)
    }

    /// The same documents, read and acted on under one hold of the state
    /// lock: for a writer whose decision another process may be changing.
    package func withLifecycleSnapshot(_ body: (inout StateSnapshot) throws -> Void) throws {
        try prepareDirectory()
        try withWriteLock {
            var snapshot = try loadLifecycleSnapshot()
            try body(&snapshot)
        }
    }

    package func loadSnapshot() throws -> StateSnapshot {
        try materializeSnapshot(mergingEnrichments: true)
    }

    private func materializeSnapshot(mergingEnrichments: Bool) throws -> StateSnapshot {
        defer { materializationObserver?() }
        if FileManager.default.fileExists(atPath: directoryURL.path) {
            try ensurePrivateDirectory()
        }
        let fileURLs: [URL]
        do {
            fileURLs = try FileManager.default.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: nil
            )
        } catch CocoaError.fileReadNoSuchFile {
            return StateSnapshot(
                sessions: [],
                skippedDocumentCount: 0,
                convoyOwnedSessions: [],
                lifecycleSessions: [],
                convoyOwnedSessionIDs: []
            )
        }
        let convoyOwnedSessionIDs = mergingEnrichments
            ? try loadConvoyOwnedSessionIDs()
            : []
        let (lifecycleSessions, convoyOwnedSessions, skippedDocumentCount, skippedSessionIDs) =
            loadLifecycleDocuments(in: fileURLs, owning: convoyOwnedSessionIDs)
        guard mergingEnrichments else {
            return StateSnapshot(
                sessions: lifecycleSessions,
                skippedDocumentCount: skippedDocumentCount,
                skippedSessionIDs: skippedSessionIDs,
                convoyOwnedSessions: [],
                lifecycleSessions: lifecycleSessions,
                convoyOwnedSessionIDs: convoyOwnedSessionIDs
            )
        }

        let enrichmentFileNames = Set(
            fileURLs.lazy
                .filter(isRecognizedEnrichmentFile)
                .map(\.lastPathComponent)
        )
        let sessions = lifecycleSessions.map { lifecycle in
            let fileURL: URL
            do {
                fileURL = directoryURL.appendingPathComponent(try enrichmentFileName(for: lifecycle))
            } catch {
                return lifecycle
            }
            guard enrichmentFileNames.contains(fileURL.lastPathComponent) else {
                return lifecycle
            }
            guard let enrichment = loadEnrichment(for: lifecycle, at: fileURL) else {
                return lifecycle
            }
            return merging(enrichment, into: lifecycle)
        }
        return StateSnapshot(
            sessions: sessions.filter {
                !convoyOwnedSessionIDs.contains($0.sessionID)
            },
            skippedDocumentCount: skippedDocumentCount,
            skippedSessionIDs: skippedSessionIDs,
            convoyOwnedSessions: convoyOwnedSessions,
            lifecycleSessions: lifecycleSessions,
            convoyOwnedSessionIDs: convoyOwnedSessionIDs
        )
    }

    /// Decodes every lifecycle document in the listing, last name first.
    ///
    /// Only a document stored under the name `fileName(for:)` gives its own
    /// session is loaded. Removal and reload address that name, so a row
    /// read from any other file — a copy, or an identifier too long to name
    /// — could never be retired; it is skipped and reported once instead.
    /// Canonical names also make every session ID appear at most once.
    ///
    /// A Convoy-owned session's document is decoded into its own list: it
    /// never becomes a row, but its process stays spoken for. Ownership is
    /// read from the file name, so no producer rewrite can race an internal
    /// phase back into the effective sessions.
    private func loadLifecycleDocuments(
        in fileURLs: [URL],
        owning convoyOwnedSessionIDs: Set<String>
    ) -> (
        sessions: [AgentSession],
        convoyOwnedSessions: [AgentSession],
        skippedDocumentCount: Int,
        skippedSessionIDs: Set<String>
    ) {
        var sessions: [AgentSession] = []
        var convoyOwnedSessions: [AgentSession] = []
        var skippedDocumentCount = 0
        var skippedSessionIDs = Set<String>()
        for fileURL in fileURLs.sorted(by: { $0.lastPathComponent > $1.lastPathComponent })
            where fileURL.pathExtension == "json" {
            let documentName = fileURL.lastPathComponent
            let isConvoyOwned = Self.encodedIdentifierComponent(from: documentName)
                .flatMap(Self.decodedIdentifier)
                .map(convoyOwnedSessionIDs.contains) == true
            let session: AgentSession
            do {
                Self.decodedDocumentCounter.increment()
                session = try AgentSession.decode(from: secureDataWithRetry(at: fileURL))
            } catch let error as POSIXError where error.code == .ENOENT {
                // Removed between the listing and the open: gone, not unreadable.
                continue
            } catch {
                skippedDocumentCount += 1
                if let sessionID = Self.sessionID(fromDocumentName: documentName) {
                    skippedSessionIDs.insert(sessionID)
                }
                Self.decodeFailureLog.reportOnce(documentName, error: error)
                continue
            }
            Self.decodeFailureLog.reportSuccess(documentName)
            guard (try? fileName(for: session)) == documentName else {
                Self.decodeFailureLog.reportNonCanonical(documentName)
                continue
            }
            if isConvoyOwned {
                convoyOwnedSessions.append(session)
            } else {
                sessions.append(session)
            }
        }
        return (sessions, convoyOwnedSessions, skippedDocumentCount, skippedSessionIDs)
    }

    /// Deletes overlays with no lifecycle owner and temporary files a killed
    /// writer left behind. The write lock is taken only when there is
    /// something to delete, since this runs on every scheduler tick.
    package func pruneOrphanedEnrichments(against snapshot: StateSnapshot) throws {
        let ownedFileNames = try ownedEnrichmentFileNames(in: snapshot)
        let fileURLs: [URL]
        do {
            fileURLs = try FileManager.default.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: nil
            )
        } catch CocoaError.fileReadNoSuchFile {
            return
        }
        let orphanURLs = fileURLs.filter {
            (isRecognizedEnrichmentFile($0) && !ownedFileNames.contains($0.lastPathComponent))
                || isAbandonedTemporaryFile($0)
        }
        guard !orphanURLs.isEmpty else { return }
        try withWriteLock {
            for fileURL in orphanURLs {
                try unlinkOwnedFile(at: fileURL)
            }
        }
    }

    private func ownedEnrichmentFileNames(in snapshot: StateSnapshot) throws -> Set<String> {
        var ownedFileNames = Set(try snapshot.lifecycleSessions.map(enrichmentFileName(for:)))
        // Projected documents stay out of the lifecycle list. Preserve their
        // overlays for every runner until finished-run cleanup retires the
        // lifecycle owner.
        for sessionID in snapshot.convoyOwnedSessionIDs {
            for tool in AgentTool.allCases {
                ownedFileNames.insert(try enrichmentFileName(tool: tool, sessionID: sessionID))
            }
        }
        return ownedFileNames
    }

    /// Every writer — this one and both plugins — renames a `.<name>.tmp`
    /// into place within milliseconds, so one older than the grace period
    /// belongs to a writer that was killed before its rename.
    private func isAbandonedTemporaryFile(_ fileURL: URL) -> Bool {
        let name = fileURL.lastPathComponent
        guard name.hasPrefix("."), fileURL.pathExtension == "tmp" else { return false }
        var metadata = stat()
        guard Darwin.lstat(fileURL.path, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_uid == getuid() else {
            return false
        }
        let modifiedAt = TimeInterval(metadata.st_mtimespec.tv_sec)
        return Date().timeIntervalSince1970 - modifiedAt > Self.abandonedTemporaryFileAge
    }

    private func unlinkOwnedFile(at fileURL: URL) throws {
        var metadata = stat()
        guard Darwin.lstat(fileURL.path, &metadata) == 0 else {
            if errno == ENOENT { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard metadata.st_uid == getuid() else {
            throw StateRepositoryError.insecureDirectory
        }
        if Darwin.unlink(fileURL.path) != 0, errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    package func reload(
        _ session: AgentSession,
        updating snapshot: inout StateSnapshot
    ) throws -> AgentSession? {
        guard FileManager.default.fileExists(atPath: directoryURL.path) else {
            snapshot.remove(session)
            return nil
        }
        try ensurePrivateDirectory()
        guard let lifecycle = try loadLifecycleDocument(matching: session) else {
            snapshot.remove(session)
            return nil
        }
        let current = mergedSession(for: lifecycle)
        snapshot.upsert(lifecycle: lifecycle, merged: current)
        try reloadObserver?()
        return current
    }

    /// Unreadable documents are skipped so one bad integration cannot blank
    /// the whole UI, but each is reported once per process so the failure
    /// stays diagnosable — reloads run too often to log unconditionally.
    private final class DecodeFailureLog: @unchecked Sendable {
        private static let maximumEntries = 256
        private let lock = NSLock()
        private var reportedFileNames: Set<String> = []
        private var reportedNonCanonicalFileNames: Set<String> = []

        func reportOnce(_ fileName: String, error: Error) {
            lock.lock()
            defer { lock.unlock() }
            guard reportedFileNames.insert(fileName).inserted else { return }
            if reportedFileNames.count > Self.maximumEntries {
                reportedFileNames.removeFirst()
            }
            NSLog(
                "MOONGLADE_STATE_READ_FAILED: %@ (%@)",
                Self.redactedFileName(fileName),
                String(describing: type(of: error))
            )
        }

        /// Once per process, like `reportOnce`: nothing but a hand edit
        /// renames such a document, and loads run far too often to log it
        /// on every tick.
        func reportNonCanonical(_ fileName: String) {
            lock.lock()
            defer { lock.unlock() }
            guard reportedNonCanonicalFileNames.insert(fileName).inserted else { return }
            if reportedNonCanonicalFileNames.count > Self.maximumEntries {
                reportedNonCanonicalFileNames.removeFirst()
            }
            NSLog("MOONGLADE_NONCANONICAL_STATE: %@", Self.redactedFileName(fileName))
        }

        func reportSuccess(_ fileName: String) {
            lock.lock()
            reportedFileNames.remove(fileName)
            lock.unlock()
        }

        private static func redactedFileName(_ fileName: String) -> String {
            let extensionName = (fileName as NSString).pathExtension
            let prefix = fileName.split(separator: "-", maxSplits: 1).first.map(String.init)
                ?? "state"
            return "\(prefix)-<redacted>.\(extensionName)"
        }
    }

    private static let decodeFailureLog = DecodeFailureLog()

    public func save(_ session: AgentSession) throws {
        try prepareDirectory()
        try withWriteLock {
            var snapshot = try snapshotForSave(of: session)
            try saveLocked(session, updating: &snapshot)
        }
    }

    /// Convoy owns every phase session named in its run metadata, regardless of runner.
    /// Keep active lifecycle documents behind an app-owned projection: a hook
    /// or plugin can rewrite its file at any time, while an exact session ID
    /// remains owned even after finished-run cleanup retires its documents.
    @discardableResult
    package func mergeConvoyOwnedSessionIDs(
        _ sessionIDs: Set<String>,
        allowingInvalidIndexRepair: Bool = false,
        inventoryIsComplete: Bool = false
    ) throws -> Bool {
        try validateOwnershipSessionIDs(sessionIDs)
        // A cached inventory still validates the on-disk policy, but an
        // unchanged valid index needs no state-directory write lock.
        do {
            let existing = try loadConvoyOwnedSessionIDs()
            if inventoryIsComplete ? sessionIDs == existing : sessionIDs.isSubset(of: existing) {
                return false
            }
        } catch StateRepositoryError.invalidOwnershipIndex {
            guard allowingInvalidIndexRepair else { throw StateRepositoryError.invalidOwnershipIndex }
        }
        try prepareDirectory()
        // Read-modify-write of a single index file: without the lock a
        // concurrent merge reads the same baseline and the later rename wins,
        // silently dropping the other writer's IDs.
        return try withWriteLock {
            try mergeConvoyOwnedSessionIDsLocked(
                sessionIDs,
                allowingInvalidIndexRepair: allowingInvalidIndexRepair,
                inventoryIsComplete: inventoryIsComplete
            )
        }
    }

    /// Finished metadata is retirement evidence even for documents skipped
    /// before decode. Keep the durable index so a late producer write remains
    /// hidden, and repeat cleanup on cached inventories to collect that write.
    package func retireConvoyOwnedSessions(_ sessionIDs: Set<String>) throws {
        guard !sessionIDs.isEmpty else { return }
        try ensurePrivateDirectory()
        let fileURLs = try FileManager.default.contentsOfDirectory(
            at: directoryURL, includingPropertiesForKeys: nil
        ).filter { fileURL in
            var lifecycleFileName = fileURL.lastPathComponent
            if isRecognizedEnrichmentFile(fileURL) {
                let stem = fileURL.deletingPathExtension().lastPathComponent
                lifecycleFileName = String(stem.dropFirst(Self.enrichmentFilePrefix.count)) + ".json"
            }
            guard let encoded = Self.encodedIdentifierComponent(from: lifecycleFileName),
                  let sessionID = Self.decodedIdentifier(encoded) else { return false }
            return sessionIDs.contains(sessionID)
        }
        guard !fileURLs.isEmpty else { return }
        try withWriteLock {
            var removed = false
            // One entry that cannot be removed must not keep every other
            // finished phase on disk; it is retried on the next refresh.
            for fileURL in fileURLs {
                do {
                    if try removeOwnedRegularFile(at: fileURL) { removed = true }
                } catch {
                    NSLog("Moonglade Convoy phase retirement failed: %@", String(describing: error))
                }
            }
            if removed {
                stateChangeNotifier.post()
            }
        }
    }

    private func mergeConvoyOwnedSessionIDsLocked(
        _ sessionIDs: Set<String>,
        allowingInvalidIndexRepair: Bool,
        inventoryIsComplete: Bool
    ) throws -> Bool {
        let existing: Set<String>
        let repairsInvalidIndex: Bool
        do {
            existing = try loadConvoyOwnedSessionIDs()
            repairsInvalidIndex = false
        } catch StateRepositoryError.invalidOwnershipIndex {
            guard allowingInvalidIndexRepair, ownershipIndexCanBeReplaced() else {
                throw StateRepositoryError.invalidOwnershipIndex
            }
            // The inventory is a complete scan of durable Convoy metadata, so
            // an invalid app-owned regular file can be rebuilt safely. Never
            // replace a link, directory, FIFO, or file owned by another user.
            existing = []
            repairsInvalidIndex = true
        }
        let combined = inventoryIsComplete ? sessionIDs : existing.union(sessionIDs)
        guard repairsInvalidIndex || combined != existing else { return false }
        guard combined.count <= Self.maximumOwnershipEntryCount else {
            throw StateRepositoryError.ownershipIndexTooLarge
        }
        let document = ConvoyOwnershipDocument(
            schemaVersion: ConvoyOwnershipDocument.currentSchemaVersion,
            sessionIDs: combined.sorted()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(document)
        guard data.count <= Self.maximumOwnershipIndexFileSize else {
            throw StateRepositoryError.ownershipIndexTooLarge
        }
        let destinationURL = directoryURL.appendingPathComponent(Self.convoyOwnershipFileName)
        try SecureFileWriter.writeAtomically(data, to: destinationURL)
        stateChangeNotifier.post()
        return true
    }

    private func ownershipIndexCanBeReplaced() -> Bool {
        let fileURL = directoryURL.appendingPathComponent(Self.convoyOwnershipFileName)
        var metadata = stat()
        guard Darwin.lstat(fileURL.path, &metadata) == 0 else { return false }
        return metadata.st_mode & S_IFMT == S_IFREG && metadata.st_uid == getuid()
    }

    private func loadConvoyOwnedSessionIDs() throws -> Set<String> {
        let fileURL = directoryURL.appendingPathComponent(Self.convoyOwnershipFileName)
        let data: Data
        do {
            data = try secureDataWithRetry(
                at: fileURL,
                maximumSize: Self.maximumOwnershipIndexFileSize,
                requiredPermissions: 0o600
            )
        } catch let error as POSIXError where error.code == .ENOENT {
            return []
        } catch StateRepositoryError.insecureDirectory {
            // Wrong mode/size on an owner-controlled regular app file is
            // explicit corruption and can be rebuilt from a complete Convoy
            // inventory. A stable-looking file that merely changed while it
            // was read remains a transient I/O failure and is never replaced.
            var metadata = stat()
            guard Darwin.lstat(fileURL.path, &metadata) == 0,
                  metadata.st_mode & S_IFMT == S_IFREG,
                  metadata.st_uid == getuid() else {
                throw StateRepositoryError.insecureDirectory
            }
            if metadata.st_mode & 0o7777 != 0o600
                || metadata.st_size < 0
                || metadata.st_size > Self.maximumOwnershipIndexFileSize {
                throw StateRepositoryError.invalidOwnershipIndex
            }
            throw StateRepositoryError.insecureDirectory
        }
        let document: ConvoyOwnershipDocument
        do {
            document = try JSONDecoder().decode(ConvoyOwnershipDocument.self, from: data)
        } catch {
            throw StateRepositoryError.invalidOwnershipIndex
        }
        guard document.schemaVersion == ConvoyOwnershipDocument.currentSchemaVersion,
              document.sessionIDs.count <= Self.maximumOwnershipEntryCount else {
            throw StateRepositoryError.invalidOwnershipIndex
        }
        let sessionIDs = Set(document.sessionIDs)
        guard sessionIDs.count == document.sessionIDs.count else {
            throw StateRepositoryError.invalidOwnershipIndex
        }
        try validateOwnershipSessionIDs(sessionIDs)
        return sessionIDs
    }

    private func validateOwnershipSessionIDs(_ sessionIDs: Set<String>) throws {
        guard sessionIDs.count <= Self.maximumOwnershipEntryCount,
              sessionIDs.allSatisfy({
                  let count = $0.utf8.count
                  return count > 0 && count <= Self.maximumSessionIdentifierBytes
              }) else {
            throw StateRepositoryError.invalidOwnershipIndex
        }
    }

    package func save(
        _ session: AgentSession,
        changingSubagents change: SubagentChange = .none,
        updating snapshot: inout StateSnapshot
    ) throws {
        try prepareDirectory()
        try withWriteLock {
            try saveLocked(session, changingSubagents: change, updating: &snapshot)
        }
    }

    /// Changes which subagents a session has running and nothing else, not
    /// even its update time: a subagent coming or going says nothing about the
    /// session's status, and must not make a status event that is still on its
    /// way look outdated. A session without a document gets none, and one that
    /// went on in another process is left alone.
    package func changeSubagents(
        ofSession sessionID: String,
        tool: AgentTool,
        processID: Int32,
        by change: SubagentChange
    ) throws {
        try prepareDirectory()
        try withWriteLock {
            let fileURL = directoryURL.appendingPathComponent(try fileName(tool: tool, sessionID: sessionID))
            let session: AgentSession
            do {
                session = try AgentSession.decode(from: secureDataWithRetry(at: fileURL))
            } catch let error as POSIXError where error.code == .ENOENT {
                return
            }
            guard session.pid == processID,
                  session.processIdentity == SystemProcessScanner.processIdentity(of: processID) else {
                return
            }
            let changed = session.replacingRunningSubagents(change.applied(to: session.runningSubagents))
            guard changed != session else { return }
            try SecureFileWriter.writeAtomically(try encode(changed), to: fileURL)
            stateChangeNotifier.post()
        }
    }

    /// A save reads only the lifecycle documents it preserves fields from:
    /// overlays and Convoy ownership change nothing it writes, so a hook's
    /// write neither pays for them nor fails on a corrupt ownership index.
    /// A reaper fallback preserves nothing and reads nothing.
    private func snapshotForSave(of session: AgentSession) throws -> StateSnapshot {
        if session.source == .reaper {
            return StateSnapshot(
                sessions: [],
                skippedDocumentCount: 0,
                convoyOwnedSessions: [],
                lifecycleSessions: [],
                convoyOwnedSessionIDs: []
            )
        }
        return try materializeSnapshot(mergingEnrichments: false)
    }

    private func saveLocked(
        _ session: AgentSession,
        changingSubagents change: SubagentChange = .none,
        updating snapshot: inout StateSnapshot
    ) throws {
        let existingSessions = session.source == .reaper ? [] : snapshot.lifecycleSessions
        var session = preservingProcessIdentity(in: session, from: existingSessions)
        session = preservingHerdrBinding(in: session, from: existingSessions)
        session = preservingEnvironmentHost(in: session, from: existingSessions)
        session = preservingOrcaTerminalHandle(in: session, from: existingSessions)
        let destinationURL = directoryURL.appendingPathComponent(try fileName(for: session))
        if session.source != .reaper {
            let supersededSessions = existingSessions.filter {
                let isFallback = $0.source == .reaper
                    && $0.tool == session.tool
                    && $0.pid == session.pid
                let isOlderCodexCorrelation = session.tool == .codex
                    && $0.tool == .codex
                    && $0.pid == session.pid
                    && $0.sessionID != session.sessionID
                return isFallback || isOlderCodexCorrelation
            }
            for supersededSession in supersededSessions {
                try remove(supersededSession, updating: &snapshot)
            }
        }
        let existingData = try? secureDataWithRetry(at: destinationURL)
        if session.source != .reaper,
           let existing = existingData.flatMap({ try? AgentSession.decode(from: $0) }) {
            // The caller read the directory before it took the lock, and other
            // hooks report subagents meanwhile, so the list comes from the
            // document as it is now. Subagents end with their process: a
            // resumed session starts with none.
            let isSameProcess = existing.pid == session.pid
                && existing.processIdentity == session.processIdentity
            let subagents = isSameProcess ? change.applied(to: existing.runningSubagents) : nil
            if existing.updatedAt > session.updatedAt {
                // A later event was written first and stands. What this one
                // knows about its subagent still holds.
                let current = isSameProcess ? existing.replacingRunningSubagents(subagents) : existing
                guard current != existing else {
                    snapshot.upsert(lifecycle: existing, merged: mergedSession(for: existing))
                    return
                }
                session = current
            } else {
                session = session.replacingRunningSubagents(subagents)
            }
        } else {
            session = session.replacingRunningSubagents(change.applied(to: session.runningSubagents))
        }
        let data = try encode(session)
        if existingData == data {
            snapshot.upsert(lifecycle: session, merged: mergedSession(for: session))
            return
        }
        try SecureFileWriter.writeAtomically(data, to: destinationURL)
        snapshot.upsert(lifecycle: session, merged: mergedSession(for: session))
        stateChangeNotifier.post()
    }

    /// The advisory lock every writer of this directory takes. It sits
    /// beside the directory, so sibling state directories share it.
    package var writeLockURL: URL {
        directoryURL.deletingLastPathComponent()
            .appendingPathComponent(".moonglade-state-write.lock")
    }

    private func withWriteLock<Value>(_ body: () throws -> Value) throws -> Value {
        try StateDirectoryWriteLock.forLockFile(at: writeLockURL).withLock(body)
    }

    /// Publishes app-owned process and terminal metadata without replacing the
    /// integration-owned lifecycle document. The sidecar is rebound to the
    /// latest lifecycle bytes immediately before its own independent rename.
    package func saveEnrichment(
        for session: AgentSession,
        process: DetectedAgentProcess,
        terminal: TerminalContext?,
        updating snapshot: inout StateSnapshot
    ) throws -> AgentSession? {
        guard session.source != .reaper,
              process.tool == session.tool,
              process.processID > 0,
              let processIdentity = validatedIdentity(for: process) else {
            return nil
        }
        try prepareDirectory()
        return try withWriteLock {
            try saveEnrichmentLocked(
                for: session,
                processIdentity: processIdentity,
                process: process,
                terminal: terminal,
                updating: &snapshot
            )
        }
    }

    private func saveEnrichmentLocked(
        for session: AgentSession,
        processIdentity: ProcessIdentity,
        process: DetectedAgentProcess,
        terminal: TerminalContext?,
        updating snapshot: inout StateSnapshot
    ) throws -> AgentSession? {
        guard let lifecycle = try loadLifecycleDocument(matching: session) else {
            _ = try removeEnrichment(for: session)
            snapshot.remove(session)
            return nil
        }

        let enrichmentURL = directoryURL.appendingPathComponent(
            try enrichmentFileName(for: lifecycle)
        )
        let existingEnrichment = loadEnrichment(for: lifecycle, at: enrichmentURL)
        let latest = existingEnrichment.map { merging($0, into: lifecycle) } ?? lifecycle
        guard request(session, stillTargets: lifecycle, merged: latest, existingEnrichment) else {
            snapshot.upsert(lifecycle: lifecycle, merged: latest)
            return nil
        }

        let terminalEnrichment: TerminalEnrichmentDocument?
        if let terminal {
            let herdr = herdrBinding(
                in: lifecycle.terminal
            ) ?? herdrBinding(in: terminal)
                ?? existingEnrichment.flatMap { enrichment -> HerdrBinding? in
                    guard enrichment.processIdentity == processIdentity else { return nil }
                    return enrichment.terminal.flatMap { herdrBinding(in: $0) }
                }
            let lifecycleOrcaHandle = verifiedOrcaTerminalHandle(
                in: lifecycle,
                matching: processIdentity
            )
            let orcaTerminalHandle = lifecycleOrcaHandle
                ?? terminal.orcaTerminalHandle
                ?? existingEnrichment.flatMap { enrichment -> String? in
                    guard enrichment.processIdentity == processIdentity else { return nil }
                    return enrichment.terminal?.orcaTerminalHandle
                }
            terminalEnrichment = TerminalEnrichmentDocument(
                termProgram: terminal.termProgram,
                orcaTerminalHandle: orcaTerminalHandle,
                ghosttyTerminalID: terminal.ghosttyTerminalID,
                ghosttyTerminalIdentified: terminal.ghosttyTerminalIdentified,
                herdrPaneID: herdr?.paneID,
                herdrSocketPath: herdr?.socketPath,
                tmuxPane: lifecycle.terminal.tmuxPane == nil ? terminal.tmuxPane : nil,
                tmuxSocketPath: lifecycle.terminal.tmuxSocketPath == nil ? terminal.tmuxSocketPath : nil,
                tty: lifecycle.terminal.tty == nil ? terminal.tty : nil,
                windowTitleHint: terminal.windowTitleHint.map(Self.boundedWindowTitleHint)
            )
        } else if existingEnrichment?.processIdentity == processIdentity {
            terminalEnrichment = existingEnrichment?.terminal
        } else {
            terminalEnrichment = nil
        }
        let enrichment = SessionEnrichmentDocument(
            schemaVersion: SessionEnrichmentDocument.currentSchemaVersion,
            tool: lifecycle.tool,
            sessionID: lifecycle.sessionID,
            lifecyclePID: lifecycle.pid,
            lifecycleProcessIdentity: lifecycle.processIdentity,
            lifecycleStartedAt: lifecycle.startedAt,
            processIdentity: processIdentity,
            terminal: terminalEnrichment
        )
        let data = try encode(enrichment)
        guard data.count <= Self.maximumEnrichmentFileSize else {
            throw StateRepositoryError.enrichmentTooLarge
        }
        let merged = merging(enrichment, into: lifecycle)
        if let existingData = try? secureData(
            at: enrichmentURL,
            maximumSize: Self.maximumEnrichmentFileSize,
            requiredPermissions: 0o600
        ), existingData == data {
            snapshot.upsert(lifecycle: lifecycle, merged: merged)
            return merged
        }

        try SecureFileWriter.writeAtomically(data, to: enrichmentURL)
        snapshot.upsert(lifecycle: lifecycle, merged: merged)
        stateChangeNotifier.post()
        return merged
    }

    private func preservingProcessIdentity(
        in session: AgentSession,
        from existingSessions: [AgentSession]
    ) -> AgentSession {
        guard session.processIdentity == nil,
              let identity = existingSessions.first(where: {
                  $0.tool == session.tool
                      && $0.sessionID == session.sessionID
                      && $0.pid == session.pid
              })?.processIdentity,
              SystemProcessScanner.processIdentity(of: session.pid) == identity else {
            return session
        }
        return session.replacingProcessIdentity(identity)
    }

    /// Herdr's pane and socket form one binding. A complete observation is
    /// allowed to replace the previous pair, while a partial or empty later
    /// observation cannot turn a known target into a malformed one. The match
    /// key is the document identity plus a verified process generation:
    /// Codex's notify hook timestamps `startedAt` with its receipt time while
    /// the rollout watcher uses the session_meta timestamp, so a `startedAt`
    /// condition would drop a notify-captured binding on the watcher's next
    /// save.
    private func preservingHerdrBinding(
        in session: AgentSession,
        from existingSessions: [AgentSession]
    ) -> AgentSession {
        guard let existing = existingSessions.first(where: {
            $0.tool == session.tool
                && $0.sessionID == session.sessionID
                && $0.pid == session.pid
        }), let processIdentity = session.processIdentity,
           existing.processIdentity == processIdentity else {
            return session
        }
        let current = herdrBinding(in: session.terminal)
        let previous = herdrBinding(in: existing.terminal)
        guard current == nil, let previous else { return session }
        let terminal = TerminalContext(
            termProgram: session.terminal.termProgram,
            hostBundleIdentifier: session.terminal.hostBundleIdentifier,
            orcaTerminalHandle: session.terminal.orcaTerminalHandle,
            ghosttyTerminalID: session.terminal.ghosttyTerminalID,
            ghosttyTerminalIdentified: session.terminal.ghosttyTerminalIdentified,
            cmuxSurfaceID: session.terminal.cmuxSurfaceID,
            herdrPaneID: previous.paneID,
            herdrSocketPath: previous.socketPath,
            herdrCoreTerminalID: session.terminal.herdrCoreTerminalID,
            herdrCoreSocketPath: session.terminal.herdrCoreSocketPath,
            itermSessionID: session.terminal.itermSessionID,
            tmuxPane: session.terminal.tmuxPane,
            tmuxSocketPath: session.terminal.tmuxSocketPath,
            tty: session.terminal.tty,
            windowTitleHint: session.terminal.windowTitleHint
        )
        return session.replacingTerminal(terminal)
    }

    /// The host app and herdr-core's terminal binding are read from the
    /// agent's environment, so only integration events observe them. A save
    /// that observed no environment — the Codex rollout watcher's, which
    /// carries the scanner's view of the process — keeps what the same
    /// verified process generation already reported, on the Herdr binding's
    /// match rule; a save that names a host or a binding replaces them.
    private func preservingEnvironmentHost(
        in session: AgentSession,
        from existingSessions: [AgentSession]
    ) -> AgentSession {
        guard let existing = existingSessions.first(where: {
            $0.tool == session.tool
                && $0.sessionID == session.sessionID
                && $0.pid == session.pid
        }), let processIdentity = session.processIdentity,
           existing.processIdentity == processIdentity else {
            return session
        }
        let hostBundleIdentifier = session.terminal.hostBundleIdentifier ?? existing.terminal.hostBundleIdentifier
        let keepsBinding = session.terminal.herdrCoreTerminalID == nil
            && session.terminal.herdrCoreSocketPath == nil
            && existing.terminal.herdrCoreTerminalID != nil
            && existing.terminal.herdrCoreSocketPath != nil
        guard keepsBinding || hostBundleIdentifier != session.terminal.hostBundleIdentifier else { return session }
        let terminal = TerminalContext(
            termProgram: session.terminal.termProgram,
            hostBundleIdentifier: hostBundleIdentifier,
            orcaTerminalHandle: session.terminal.orcaTerminalHandle,
            ghosttyTerminalID: session.terminal.ghosttyTerminalID,
            ghosttyTerminalIdentified: session.terminal.ghosttyTerminalIdentified,
            cmuxSurfaceID: session.terminal.cmuxSurfaceID,
            herdrPaneID: session.terminal.herdrPaneID,
            herdrSocketPath: session.terminal.herdrSocketPath,
            herdrCoreTerminalID: keepsBinding
                ? existing.terminal.herdrCoreTerminalID
                : session.terminal.herdrCoreTerminalID,
            herdrCoreSocketPath: keepsBinding
                ? existing.terminal.herdrCoreSocketPath
                : session.terminal.herdrCoreSocketPath,
            itermSessionID: session.terminal.itermSessionID,
            tmuxPane: session.terminal.tmuxPane,
            tmuxSocketPath: session.terminal.tmuxSocketPath,
            tty: session.terminal.tty,
            windowTitleHint: session.terminal.windowTitleHint
        )
        return session.replacingTerminal(terminal)
    }

    /// Orca's handle is a process-owned observation. An omitted later value
    /// may retain a known handle only when the lifecycle document names the
    /// same verified process generation; a rollout with no terminal context
    /// preserves the Orca host too. A recycled PID must not inherit a terminal
    /// target from its predecessor.
    private func preservingOrcaTerminalHandle(
        in session: AgentSession,
        from existingSessions: [AgentSession]
    ) -> AgentSession {
        guard session.terminal.orcaTerminalHandle == nil,
              session.terminal.termProgram == nil
                || session.terminal.termProgram?.lowercased() == "orca",
              let existing = existingSessions.first(where: {
                  $0.tool == session.tool
                      && $0.sessionID == session.sessionID
                      && $0.pid == session.pid
              }),
              let processIdentity = session.processIdentity,
              existing.processIdentity == processIdentity,
              existing.terminal.termProgram?.lowercased() == "orca",
              let handle = existing.terminal.orcaTerminalHandle else {
            return session
        }
        let terminal = TerminalContext(
            termProgram: session.terminal.termProgram ?? existing.terminal.termProgram,
            hostBundleIdentifier: session.terminal.hostBundleIdentifier,
            orcaTerminalHandle: handle,
            ghosttyTerminalID: session.terminal.ghosttyTerminalID,
            ghosttyTerminalIdentified: session.terminal.ghosttyTerminalIdentified,
            cmuxSurfaceID: session.terminal.cmuxSurfaceID,
            herdrPaneID: session.terminal.herdrPaneID,
            herdrSocketPath: session.terminal.herdrSocketPath,
            herdrCoreTerminalID: session.terminal.herdrCoreTerminalID,
            herdrCoreSocketPath: session.terminal.herdrCoreSocketPath,
            itermSessionID: session.terminal.itermSessionID,
            tmuxPane: session.terminal.tmuxPane,
            tmuxSocketPath: session.terminal.tmuxSocketPath,
            tty: session.terminal.tty,
            windowTitleHint: session.terminal.windowTitleHint
        )
        return session.replacingTerminal(terminal)
    }

    /// A lifecycle document that predates process identity can still replace a
    /// verified overlay when its PID names the live overlay generation. This
    /// is the only identity-less path: an unverified or recycled PID never
    /// supplies an Orca target.
    private func verifiedOrcaTerminalHandle(
        in lifecycle: AgentSession,
        matching processIdentity: ProcessIdentity
    ) -> String? {
        guard lifecycle.terminal.termProgram?.lowercased() == "orca",
              let handle = lifecycle.terminal.orcaTerminalHandle,
              lifecycle.pid == processIdentity.processID else {
            return nil
        }
        if lifecycle.processIdentity == processIdentity {
            return handle
        }
        guard lifecycle.processIdentity == nil,
              SystemProcessScanner.processIdentity(of: lifecycle.pid) == processIdentity else {
            return nil
        }
        return handle
    }

    private struct HerdrBinding {
        let paneID: String
        let socketPath: String
    }

    private func herdrBinding(in terminal: TerminalContext) -> HerdrBinding? {
        guard let paneID = terminal.herdrPaneID, !paneID.isEmpty,
              let socketPath = terminal.herdrSocketPath, !socketPath.isEmpty else {
            return nil
        }
        return HerdrBinding(paneID: paneID, socketPath: socketPath)
    }

    private func herdrBinding(in enrichment: TerminalEnrichmentDocument) -> HerdrBinding? {
        guard let paneID = enrichment.herdrPaneID, !paneID.isEmpty,
              let socketPath = enrichment.herdrSocketPath, !socketPath.isEmpty else {
            return nil
        }
        return HerdrBinding(paneID: paneID, socketPath: socketPath)
    }

    /// Reports whether it acted: false when the document was rewritten
    /// since the session was read and is therefore kept.
    @discardableResult
    public func remove(_ session: AgentSession) throws -> Bool {
        // A directory that never existed holds neither the document nor the
        // overlay, and its parent has no lock file to open — return before
        // the lock acquisition can fail on the missing path.
        var directoryMetadata = stat()
        guard Darwin.lstat(directoryURL.path, &directoryMetadata) == 0 else {
            if errno == ENOENT { return true }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let fileURL = directoryURL.appendingPathComponent(try fileName(for: session))
        return try withWriteLock {
            guard try lifecycleDocument(at: fileURL, stillDescribes: session) else { return false }
            var removed = false
            do {
                try FileManager.default.removeItem(at: fileURL)
                removed = true
            } catch CocoaError.fileNoSuchFile {
                // The lifecycle writer may already have removed its document;
                // its app-owned overlay must still be retired.
            }
            if try removeEnrichment(for: session) {
                removed = true
            }
            if removed {
                stateChangeNotifier.post()
            }
            return true
        }
    }

    /// A document the guard kept is reloaded into the snapshot rather than
    /// dropped, so the caller goes on seeing the session that replaced it.
    @discardableResult
    package func remove(_ session: AgentSession, updating snapshot: inout StateSnapshot) throws -> Bool {
        guard try remove(session) else {
            _ = try reload(session, updating: &snapshot)
            return false
        }
        snapshot.remove(session)
        return true
    }

    /// Nil only when the document is gone. Any other failure is thrown:
    /// callers retire the session and its overlay on nil, and a read that
    /// merely failed must not cost a live session its state.
    private func loadLifecycleDocument(matching session: AgentSession) throws -> AgentSession? {
        let fileURL = directoryURL.appendingPathComponent(try fileName(for: session))
        let lifecycle: AgentSession
        do {
            lifecycle = try AgentSession.decode(from: secureDataWithRetry(at: fileURL))
        } catch let error as POSIXError where error.code == .ENOENT {
            return nil
        }
        return lifecycle.id == session.id ? lifecycle : nil
    }

    /// Removal is decided from a snapshot read before the lock. A writer
    /// that replaced the document since — the resumed session's next
    /// process, say — must not lose it to that stale decision. The session
    /// may be the merged row, whose process comes from its overlay. Dates
    /// round-trip through second-precision ISO 8601, so they match to the
    /// second. A missing document still lets the overlay be retired.
    private func lifecycleDocument(
        at fileURL: URL,
        stillDescribes session: AgentSession
    ) throws -> Bool {
        let current: AgentSession
        do {
            current = try AgentSession.decode(from: secureDataWithRetry(at: fileURL))
        } catch let error as POSIXError where error.code == .ENOENT {
            return true
        }
        guard abs(current.updatedAt.timeIntervalSince(session.updatedAt)) < 1,
              abs(current.startedAt.timeIntervalSince(session.startedAt)) < 1 else {
            return false
        }
        return [current, mergedSession(for: current)].contains {
            $0.pid == session.pid && $0.processIdentity == session.processIdentity
        }
    }

    private func mergedSession(for lifecycle: AgentSession) -> AgentSession {
        guard lifecycle.source != .reaper,
              let fileName = try? enrichmentFileName(for: lifecycle) else {
            return lifecycle
        }
        let fileURL = directoryURL.appendingPathComponent(fileName)
        return loadEnrichment(for: lifecycle, at: fileURL)
            .map { merging($0, into: lifecycle) } ?? lifecycle
    }

    private func loadEnrichment(
        for lifecycle: AgentSession,
        at fileURL: URL
    ) -> SessionEnrichmentDocument? {
        do {
            let data = try secureData(
                at: fileURL,
                maximumSize: Self.maximumEnrichmentFileSize,
                requiredPermissions: 0o600
            )
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let enrichment = try decoder.decode(SessionEnrichmentDocument.self, from: data)
            guard enrichmentIsValid(enrichment, for: lifecycle) else {
                return nil
            }
            return enrichment
        } catch let error as POSIXError where error.code == .ENOENT {
            return nil
        } catch {
            Self.decodeFailureLog.reportOnce(fileURL.lastPathComponent, error: error)
            return nil
        }
    }

    private func enrichmentIsValid(
        _ enrichment: SessionEnrichmentDocument,
        for lifecycle: AgentSession
    ) -> Bool {
        guard enrichment.schemaVersion == SessionEnrichmentDocument.currentSchemaVersion,
              lifecycle.source != .reaper,
              enrichment.tool == lifecycle.tool,
              enrichment.sessionID == lifecycle.sessionID,
              enrichment.lifecyclePID == lifecycle.pid,
              enrichment.lifecycleProcessIdentity == lifecycle.processIdentity,
              enrichment.lifecycleStartedAt == lifecycle.startedAt,
              enrichment.processIdentity.processID > 0 else {
            return false
        }
        if let currentIdentity = SystemProcessScanner.processIdentity(
            of: enrichment.processIdentity.processID
        ) {
            return currentIdentity == enrichment.processIdentity
        }
        return true
    }

    private func merging(
        _ enrichment: SessionEnrichmentDocument,
        into lifecycle: AgentSession
    ) -> AgentSession {
        let isRebound = lifecycle.processIdentity.map { $0 != enrichment.processIdentity }
            ?? (lifecycle.pid != enrichment.processIdentity.processID)
        let lifecycle = isRebound
            ? lifecycle.replacingTerminal(withoutInheritedTab(lifecycle.terminal))
            : lifecycle
        let terminal: TerminalContext
        if let enriched = enrichment.terminal {
            let herdr = herdrBinding(in: lifecycle.terminal)
                ?? herdrBinding(in: enriched)
            let orcaTerminalHandle = verifiedOrcaTerminalHandle(
                in: lifecycle,
                matching: enrichment.processIdentity
            )
            terminal = TerminalContext(
                termProgram: enriched.termProgram ?? lifecycle.terminal.termProgram,
                hostBundleIdentifier: lifecycle.terminal.hostBundleIdentifier,
                orcaTerminalHandle: orcaTerminalHandle ?? enriched.orcaTerminalHandle,
                ghosttyTerminalID: enriched.ghosttyTerminalID,
                ghosttyTerminalIdentified: enriched.ghosttyTerminalIdentified,
                // Only the hook observes CMUX_SURFACE_ID; the scanner reads
                // proc_pidinfo and can never recover it, so enrichment must
                // carry the lifecycle value forward rather than drop it.
                cmuxSurfaceID: lifecycle.terminal.cmuxSurfaceID,
                herdrPaneID: herdr?.paneID,
                herdrSocketPath: herdr?.socketPath,
                // Same for the host app above and herdr-core's binding: both
                // exist only in the agent's environment.
                herdrCoreTerminalID: lifecycle.terminal.herdrCoreTerminalID,
                herdrCoreSocketPath: lifecycle.terminal.herdrCoreSocketPath,
                itermSessionID: lifecycle.terminal.itermSessionID,
                tmuxPane: lifecycle.terminal.tmuxPane ?? enriched.tmuxPane,
                tmuxSocketPath: lifecycle.terminal.tmuxSocketPath ?? enriched.tmuxSocketPath,
                tty: lifecycle.terminal.tty ?? enriched.tty,
                windowTitleHint: lifecycle.tool == .convoy
                    ? nil
                    : (enriched.ghosttyTerminalIdentified != nil
                        ? enriched.windowTitleHint
                        : enriched.windowTitleHint ?? lifecycle.terminal.windowTitleHint)
            )
        } else {
            terminal = lifecycle.terminal
        }
        return AgentSession(
            schemaVersion: lifecycle.schemaVersion,
            tool: lifecycle.tool,
            sessionID: lifecycle.sessionID,
            pid: enrichment.processIdentity.processID,
            processIdentity: enrichment.processIdentity,
            status: lifecycle.status,
            attentionReason: lifecycle.attentionReason,
            askingConversationID: lifecycle.askingConversationID,
            cwd: lifecycle.cwd,
            startedAt: lifecycle.startedAt,
            updatedAt: lifecycle.updatedAt,
            terminal: terminal,
            source: lifecycle.source,
            currentStep: lifecycle.currentStep,
            sessionTitle: lifecycle.sessionTitle,
            runningSubagents: runningSubagents(in: lifecycle)
        )
    }

    /// A rebound session was reported by a shared process — Codex's daemon,
    /// OpenCode's service — whose environment names the iTerm2 session or cmux
    /// surface of the window that started it, not of the one the session is in.
    private func withoutInheritedTab(_ terminal: TerminalContext) -> TerminalContext {
        TerminalContext(
            termProgram: terminal.termProgram,
            hostBundleIdentifier: terminal.hostBundleIdentifier,
            orcaTerminalHandle: terminal.orcaTerminalHandle,
            ghosttyTerminalID: terminal.ghosttyTerminalID,
            ghosttyTerminalIdentified: terminal.ghosttyTerminalIdentified,
            herdrPaneID: terminal.herdrPaneID,
            herdrSocketPath: terminal.herdrSocketPath,
            herdrCoreTerminalID: terminal.herdrCoreTerminalID,
            herdrCoreSocketPath: terminal.herdrCoreSocketPath,
            tmuxPane: terminal.tmuxPane,
            tmuxSocketPath: terminal.tmuxSocketPath,
            tty: terminal.tty,
            windowTitleHint: terminal.windowTitleHint
        )
    }

    /// The list is only as good as the process that keeps it. A rebound session
    /// outlives that process — OpenCode's service can restart behind an open
    /// window — and whatever it had running went with it. A process that
    /// started after the document was last written, to the whole second its
    /// dates have, is another one with the same PID.
    private func runningSubagents(in lifecycle: AgentSession) -> [String]? {
        guard lifecycle.runningSubagents != nil,
              let writer = SystemProcessScanner.processIdentity(of: lifecycle.pid),
              Double(writer.kernelStartTimeMicroseconds) / 1_000_000
                < lifecycle.updatedAt.timeIntervalSince1970 + 1 else { return nil }
        return lifecycle.runningSubagents
    }

    private func validatedIdentity(for process: DetectedAgentProcess) -> ProcessIdentity? {
        guard let identity = process.processIdentity
                ?? SystemProcessScanner.processIdentity(of: process.processID),
              identity.processID == process.processID else {
            return nil
        }
        if let currentIdentity = SystemProcessScanner.processIdentity(of: process.processID),
           currentIdentity != identity {
            return nil
        }
        return identity
    }

    private func request(
        _ requested: AgentSession,
        stillTargets lifecycle: AgentSession,
        merged latest: AgentSession,
        _ existingEnrichment: SessionEnrichmentDocument?
    ) -> Bool {
        guard requested.id == lifecycle.id,
              requested.startedAt == lifecycle.startedAt else {
            return false
        }
        if requested.pid != lifecycle.pid {
            guard existingEnrichment != nil, requested.pid == latest.pid else {
                return false
            }
        }
        if requested.pid == latest.pid,
           let requestedIdentity = requested.processIdentity,
           let latestIdentity = latest.processIdentity,
           requestedIdentity != latestIdentity {
            return false
        }
        return true
    }

    private func encode(_ document: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(document)
    }

    private func removeEnrichment(for session: AgentSession) throws -> Bool {
        try removeOwnedRegularFile(
            at: directoryURL.appendingPathComponent(try enrichmentFileName(for: session))
        )
    }

    /// Unlinks a regular file this user owns; one already gone is no error.
    private func removeOwnedRegularFile(at fileURL: URL) throws -> Bool {
        var metadata = stat()
        guard Darwin.lstat(fileURL.path, &metadata) == 0 else {
            if errno == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_uid == getuid() else {
            throw StateRepositoryError.insecureDirectory
        }
        guard Darwin.unlink(fileURL.path) == 0 else {
            if errno == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return true
    }

    private func isRecognizedEnrichmentFile(_ fileURL: URL) -> Bool {
        fileURL.pathExtension == Self.enrichmentFileExtension
            && fileURL.lastPathComponent.hasPrefix(Self.enrichmentFilePrefix)
    }

    private func fileName(for session: AgentSession) throws -> String {
        try fileName(tool: session.tool, sessionID: session.sessionID)
    }

    private func fileName(tool: AgentTool, sessionID: String) throws -> String {
        "\(tool.rawValue)-\(try encodedIdentifier(sessionID)).json"
    }

    private func enrichmentFileName(for session: AgentSession) throws -> String {
        try enrichmentFileName(tool: session.tool, sessionID: session.sessionID)
    }

    private func enrichmentFileName(tool: AgentTool, sessionID: String) throws -> String {
        "\(Self.enrichmentFilePrefix)\(tool.rawValue)-\(try encodedIdentifier(sessionID)).\(Self.enrichmentFileExtension)"
    }

    package func encodedIdentifierForTesting(_ sessionID: String) throws -> String {
        try encodedIdentifier(sessionID)
    }

    package func decodedIdentifierForTesting(_ encoded: String) -> String? {
        Self.decodedIdentifier(encoded)
    }

    private func encodedIdentifier(_ sessionID: String) throws -> String {
        let identifierData = Data(sessionID.utf8)
        guard identifierData.count <= Self.maximumSessionIdentifierBytes else {
            throw StateRepositoryError.sessionIdentifierTooLong
        }
        return identifierData.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// The `AgentSession.id` a lifecycle document's name stands for, read
    /// back from the name `fileName(for:)` gives it; nil for any other name.
    private static func sessionID(fromDocumentName fileName: String) -> String? {
        guard fileName.hasSuffix(".json"), let separator = fileName.firstIndex(of: "-"),
              let tool = AgentTool(rawValue: String(fileName[..<separator])) else {
            return nil
        }
        let encodedEnd = fileName.index(fileName.endIndex, offsetBy: -".json".count)
        let encoded = String(fileName[fileName.index(after: separator)..<encodedEnd])
        guard let sessionID = decodedIdentifier(encoded) else { return nil }
        return "\(tool.rawValue)-\(sessionID)"
    }

    private static func encodedIdentifierComponent(from fileName: String) -> String? {
        guard fileName.hasSuffix(".json"),
              let tool = AgentTool.allCases.first(where: { fileName.hasPrefix("\($0.rawValue)-") }) else {
            return nil
        }
        let start = fileName.index(fileName.startIndex, offsetBy: tool.rawValue.count + 1)
        let end = fileName.index(fileName.endIndex, offsetBy: -".json".count)
        return String(fileName[start..<end])
    }

    private static func decodedIdentifier(_ encoded: String) -> String? {
        guard !encoded.isEmpty,
              encoded.allSatisfy({ $0.isNumber || $0.isLetter || $0 == "-" || $0 == "_" }) else {
            return nil
        }
        let base64 = encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64 + padding),
              data.count <= maximumSessionIdentifierBytes,
              let identifier = String(data: data, encoding: .utf8),
              !identifier.isEmpty else { return nil }
        return identifier
    }

    private func ensurePrivateDirectory() throws {
        var metadata = stat()
        if Darwin.lstat(directoryURL.path, &metadata) == 0 {
            guard metadata.st_mode & S_IFMT == S_IFDIR,
                  metadata.st_uid == getuid() else {
                throw StateRepositoryError.insecureDirectory
            }
        } else if errno == ENOENT {
            var newlyCreated: [URL] = []
            var ancestor = directoryURL
            while Darwin.access(ancestor.path, F_OK) != 0 {
                newlyCreated.append(ancestor)
                ancestor.deleteLastPathComponent()
            }
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )
            for createdURL in newlyCreated {
                guard Darwin.chmod(createdURL.path, 0o700) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            return
        } else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard metadata.st_mode & 0o777 != 0o700 else { return }
        guard Darwin.chmod(directoryURL.path, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func secureData(
        at fileURL: URL,
        maximumSize: Int = Self.maximumStateFileSize,
        requiredPermissions: mode_t? = nil
    ) throws -> Data {
        do {
            return try SecureFileReader.read(
                at: fileURL,
                maximumSize: maximumSize,
                requiredPermissions: requiredPermissions,
                followSymlinks: false,
                afterReading: didReadDocumentForTesting
            )
        } catch SecureFileReaderError.changedWhileReading {
            throw StateRepositoryError.concurrentlyReplaced
        } catch SecureFileReaderError.insecure, SecureFileReaderError.tooLarge {
            throw StateRepositoryError.insecureDirectory
        }
    }

    private func secureDataWithRetry(
        at fileURL: URL,
        maximumSize: Int = Self.maximumStateFileSize,
        requiredPermissions: mode_t? = nil
    ) throws -> Data {
        do {
            return try secureData(
                at: fileURL,
                maximumSize: maximumSize,
                requiredPermissions: requiredPermissions
            )
        } catch StateRepositoryError.concurrentlyReplaced {
            return try secureData(
                at: fileURL,
                maximumSize: maximumSize,
                requiredPermissions: requiredPermissions
            )
        }
    }

    /// An overlay embeds the scraped tab title, which arrives unbounded. Cut
    /// on a character boundary to the budget herdr-core titles already
    /// keep, so one long title cannot push the overlay past its size limit
    /// and stop enrichment for every session after it.
    private static func boundedWindowTitleHint(_ title: String) -> String {
        var byteCount = 0
        let end = title.firstIndex { character in
            byteCount += character.utf8.count
            return byteCount > HerdrCoreTerminal.maximumTitleBytes
        } ?? title.endIndex
        return String(title[..<end])
    }
}

/// Serialises every mutation of one state directory.
///
/// Two layers are needed because they solve different halves of the problem.
/// The advisory file lock excludes *other* processes: integration hooks run as
/// short-lived CLI invocations while the app is writing. It cannot exclude
/// this process from itself — POSIX record locks are held per process, so
/// every thread acquires immediately, and the first descriptor closed releases
/// the lock for all of them. The recursive mutex covers that half, and its
/// depth count keeps the descriptor open until the outermost caller returns,
/// so a nested write (a save that retires superseded documents) neither
/// deadlocks nor drops the lock its caller is standing on.
///
/// One instance exists per lock file for the lifetime of the process, keyed
/// by the lock file rather than the directory: sibling state directories
/// share one lock file, and two mutexes over it would let one writer's close
/// release the other's lock. A process writes to a single directory in
/// production; the registry only grows across the many temporary
/// directories a test run creates.
package final class StateDirectoryWriteLock: @unchecked Sendable {
    private static let registryLock = NSLock()
    private static var locksByLockFilePath: [String: StateDirectoryWriteLock] = [:]

    package static func forLockFile(at lockURL: URL) -> StateDirectoryWriteLock {
        let key = lockURL.standardizedFileURL.path
        registryLock.lock()
        defer { registryLock.unlock() }
        if let existing = locksByLockFilePath[key] { return existing }
        let created = StateDirectoryWriteLock(lockURL: lockURL)
        locksByLockFilePath[key] = created
        return created
    }

    private let lockURL: URL
    private let mutex = NSRecursiveLock()
    private var depth = 0
    private var descriptor: Int32 = -1

    private init(lockURL: URL) {
        self.lockURL = lockURL
    }

    package func withLock<Value>(_ body: () throws -> Value) throws -> Value {
        mutex.lock()
        defer { mutex.unlock() }
        if depth == 0 {
            try acquireFileLock()
        }
        depth += 1
        defer {
            depth -= 1
            if depth == 0 { releaseFileLock() }
        }
        return try body()
    }

    /// Acquires the advisory file lock without ever blocking indefinitely.
    ///
    /// Integration hooks call into here from inside an agent's turn. A holder
    /// that dies releases the lock through the kernel, but a holder that is
    /// merely wedged would park every hook on this machine — and with them
    /// every agent — behind an unbounded `F_LOCK`. Polling `F_TLOCK` against
    /// a deadline turns that machine-wide hang into one loud, local failure.
    private func acquireFileLock() throws {
        let opened = Darwin.open(
            lockURL.path,
            O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW,
            0o600
        )
        guard opened >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let deadline = Date().addingTimeInterval(StateRepository.writeLockAcquisitionTimeout)
        while Darwin.lockf(opened, F_TLOCK, 0) != 0 {
            guard errno == EAGAIN || errno == EACCES || errno == EINTR else {
                let failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                _ = Darwin.close(opened)
                throw failure
            }
            guard Date() < deadline else {
                _ = Darwin.close(opened)
                NSLog("MOONGLADE_STATE_LOCK_TIMEOUT: a writer held the state lock past the deadline")
                throw StateRepositoryError.writeLockTimeout
            }
            usleep(Self.lockRetryIntervalMicroseconds)
        }
        descriptor = opened
    }

    private static let lockRetryIntervalMicroseconds: UInt32 = 25_000

    private func releaseFileLock() {
        guard descriptor >= 0 else { return }
        _ = Darwin.lockf(descriptor, F_ULOCK, 0)
        _ = Darwin.close(descriptor)
        descriptor = -1
    }
}
