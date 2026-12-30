import Foundation

/// Tails Codex rollout files and publishes the sessions they describe.
/// The watcher is long-lived: read offsets persist across scans, so each
/// scan only consumes newly appended bytes.
public final class CodexSessionsWatcher {
    private static let readChunkSize = 65_536
    private static let maximumLineSize = 1_048_576
    private static let futureTimestampTolerance: TimeInterval = 5
    /// How long before the ingestion window a date directory's day may have
    /// ended and still be listed: a session keeps writing into the directory
    /// of the day it started, so a cold launch after midnight must still
    /// find yesterday's live rollout.
    private static let dateDirectoryLookback: TimeInterval = 3 * 24 * 60 * 60
    private static let lookBackRolloutCount = 5
    private static let lookBackTailSize: UInt64 = 262_144
    private let sessionsDirectoryURL: URL
    private let repository: StateRepository
    /// Offers the sole visible process that may own a parsed session. The
    /// watcher still verifies that rollout activity occurred during that
    /// process generation before granting the session its kernel identity.
    public var processResolver: @Sendable (AgentSession) -> DetectedAgentProcess?
    /// Off unless the plan limits are shown; without it, token counts are
    /// skipped as before. Turning it off forgets what was read.
    package var readsUsageLimits = false {
        didSet {
            guard readsUsageLimits != oldValue else { return }
            usageLimits = nil
            looksBackForUsageLimits = readsUsageLimits
        }
    }
    private var looksBackForUsageLimits = false
    /// The most recent plan limits any rollout reported.
    package private(set) var usageLimits: UsageLimitReport?
    private let ingestionWindow: TimeInterval?
    private let now: @Sendable () -> Date
    private var offsets: [URL: UInt64] = [:]
    private var buffers: [URL: Data] = [:]
    private var parsers: [URL: CodexRolloutParser] = [:]
    private var pendingSessions: [URL: AgentSession] = [:]
    private var failedSaves: Set<URL> = []
    private var discardingOversizedLines: Set<URL> = []

    package init(
        sessionsDirectoryURL: URL,
        repository: StateRepository,
        processID: Int32,
        ingestionWindow: TimeInterval? = nil
    ) {
        self.sessionsDirectoryURL = sessionsDirectoryURL
        self.repository = repository
        processResolver = { session in
            guard let identity = SystemProcessScanner.processIdentity(of: processID) else {
                return nil
            }
            return DetectedAgentProcess(
                tool: .codex,
                processID: processID,
                processIdentity: identity,
                cwd: session.cwd,
                terminal: TerminalContext()
            )
        }
        self.ingestionWindow = ingestionWindow
        now = { Date() }
    }

    package init(
        sessionsDirectoryURL: URL,
        repository: StateRepository,
        ingestionWindow: TimeInterval? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        processResolver: @escaping @Sendable (AgentSession) -> DetectedAgentProcess?
    ) {
        self.sessionsDirectoryURL = sessionsDirectoryURL
        self.repository = repository
        self.processResolver = processResolver
        self.ingestionWindow = ingestionWindow
        self.now = now
    }

    package func scan() throws {
        try scan { try repository.save($0) }
    }

    package func scan(snapshot: inout StateSnapshot) throws {
        try scan { try repository.save($0, updating: &snapshot) }
    }

    private func scan(saveSession: (AgentSession) throws -> Void) throws {
        try lookBackForUsageLimits()
        let cutoff = ingestionWindow.map { now().addingTimeInterval(-$0) }
        let fileURLs = try rolloutFileURLs(cutoff: cutoff)
        for fileURL in fileURLs {
            try consumeNewData(from: fileURL, saveSession: saveSession)
        }
        publishPendingSessions(saveSession: saveSession)
        pruneFileState(keeping: Set(fileURLs))
    }

    /// An agent stopped by its limit writes nothing more, so the report that
    /// matters can be older than the ingestion window, or already read past.
    /// Once each time the reading is turned on, this takes it from the end of
    /// the rollouts written last. It reads token counts only, never sessions,
    /// so it needs no Codex running: one that hit its limit is often closed.
    package func lookBackForUsageLimits() throws {
        guard looksBackForUsageLimits else { return }
        looksBackForUsageLimits = false
        let rollouts = try rolloutFileURLs(cutoff: now().addingTimeInterval(-UsageLimitPeriod.week.length))
            .map { url in
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                return (url: url, writtenAt: values?.contentModificationDate ?? .distantPast)
            }
            .sorted { $0.writtenAt > $1.writtenAt }
        for rollout in rollouts.prefix(Self.lookBackRolloutCount) {
            guard let tail = try? Self.tail(of: rollout.url),
                  let report = tail.split(separator: 0x0A).reversed().lazy
                      .compactMap({ CodexRolloutParser.usageLimitReport(line: Data($0)) }).first,
                  report.supersedes(usageLimits, at: now()) else { continue }
            usageLimits = report
        }
    }

    private static func tail(of fileURL: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: size - min(size, lookBackTailSize))
        return try handle.read(upToCount: Int(lookBackTailSize)) ?? Data()
    }

    /// Rollout files age out of the ingestion window and normally never
    /// return; their read state would otherwise accumulate for the lifetime
    /// of the app. The rare file that does come back — a session resumed
    /// after a long pause — is re-ingested from the start.
    private func pruneFileState(keeping fileURLs: Set<URL>) {
        offsets = offsets.filter { fileURLs.contains($0.key) }
        buffers = buffers.filter { fileURLs.contains($0.key) }
        parsers = parsers.filter { fileURLs.contains($0.key) }
        pendingSessions = pendingSessions.filter { fileURLs.contains($0.key) }
        failedSaves.formIntersection(fileURLs)
        discardingOversizedLines.formIntersection(fileURLs)
    }

    /// Sessions parsed while their process was not yet visible are retried
    /// on every scan: the resolver may have been retargeted since, and the
    /// rollout bytes that described them were already consumed.
    private func publishPendingSessions(
        saveSession: (AgentSession) throws -> Void
    ) {
        for (fileURL, session) in pendingSessions {
            publish(session, from: fileURL, saveSession: saveSession)
        }
    }

    private func publish(
        _ session: AgentSession,
        from fileURL: URL,
        saveSession: (AgentSession) throws -> Void
    ) {
        pendingSessions[fileURL] = session
        guard let process = verifiedProcess(for: session, rolloutURL: fileURL) else { return }
        do {
            try saveSession(session.replacingProcess(process))
            pendingSessions[fileURL] = nil
            failedSaves.remove(fileURL)
        } catch {
            if failedSaves.insert(fileURL).inserted {
                NSLog("Moonglade Codex session save failed: %@", String(describing: error))
            }
        }
    }

    /// A rollout path and its contents are untrusted. CWD narrows candidates,
    /// but only activity written during the scanned kernel generation is
    /// enough to bind a session and make it actionable.
    private func verifiedProcess(
        for session: AgentSession,
        rolloutURL: URL
    ) -> DetectedAgentProcess? {
        guard let process = processResolver(session),
              process.tool == .codex,
              process.cwd == session.cwd,
              process.processID > 0,
              let identity = process.processIdentity,
              identity.processID == process.processID,
              let modificationDate = try? rolloutURL.resourceValues(
                  forKeys: [.contentModificationDateKey]
              ).contentModificationDate else {
            return nil
        }
        let processStartedAt = Date(
            timeIntervalSince1970: TimeInterval(identity.kernelStartTimeMicroseconds) / 1_000_000
        )
        guard session.updatedAt >= processStartedAt,
              session.updatedAt <= now().addingTimeInterval(Self.futureTimestampTolerance),
              modificationDate >= processStartedAt else {
            return nil
        }
        return process
    }

    private func rolloutFileURLs(cutoff: Date?) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: sessionsDirectoryURL,
            includingPropertiesForKeys: [
                .isRegularFileKey,
                .isDirectoryKey,
                .isSymbolicLinkKey,
                .contentModificationDateKey,
            ]
        ) else {
            return []
        }
        var fileURLs: [URL] = []
        while let element = enumerator.nextObject() {
            guard let url = element as? URL,
                  let values = try? url.resourceValues(forKeys: [
                      .isRegularFileKey,
                      .isDirectoryKey,
                      .isSymbolicLinkKey,
                      .contentModificationDateKey,
                  ]) else {
                continue
            }
            if values.isDirectory == true {
                if let cutoff,
                   Self.datePeriodEndsBeforeCutoff(
                       url,
                       root: sessionsDirectoryURL,
                       cutoff: cutoff.addingTimeInterval(-Self.dateDirectoryLookback)
                   ),
                   !containsTrackedRollout(url) {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard url.pathExtension == "jsonl",
                  values.isRegularFile == true,
                  values.isSymbolicLink != true else {
                continue
            }
            if let cutoff,
               let modificationDate = values.contentModificationDate,
               modificationDate < cutoff {
                continue
            }
            fileURLs.append(url)
        }
        return fileURLs.sorted { $0.path < $1.path }
    }

    /// A rollout stays in the directory of the day its session started while
    /// Codex keeps appending to it, so a directory holding a file this
    /// watcher already reads is always descended into, however old; the file
    /// then stays tracked while its own modification date is in the window.
    private func containsTrackedRollout(_ directoryURL: URL) -> Bool {
        let prefix = directoryURL.path + "/"
        return offsets.keys.contains { $0.path.hasPrefix(prefix) }
    }

    /// Codex stores rollouts under date-named directories (YYYY/MM/DD), named
    /// for the day the session started. A directory whose date period ends
    /// before the cutoff, which callers move back by the lookback, holds no
    /// rollout created then, so unless it holds a tracked one its subtree is
    /// skipped without visiting it — the tree grows without bound and file
    /// mtimes alone would still cost one stat per file. Names that do not parse as date components are always
    /// traversed.
    private static func datePeriodEndsBeforeCutoff(
        _ directoryURL: URL,
        root: URL,
        cutoff: Date
    ) -> Bool {
        let components = directoryURL.pathComponents.dropFirst(root.pathComponents.count)
        let numbers = components.compactMap { Int($0) }
        guard numbers.count == components.count, (1...3).contains(numbers.count) else {
            return false
        }
        var dateComponents = DateComponents()
        dateComponents.year = numbers[0]
        dateComponents.month = numbers.count >= 2 ? numbers[1] : 1
        dateComponents.day = numbers.count >= 3 ? numbers[2] : 1
        let calendar = Calendar.current
        let period: Calendar.Component = switch numbers.count {
        case 1: .year
        case 2: .month
        default: .day
        }
        guard let periodStart = calendar.date(from: dateComponents),
              let periodEnd = calendar.date(byAdding: period, value: 1, to: periodStart) else {
            return false
        }
        return periodEnd < cutoff
    }

    private func consumeNewData(
        from fileURL: URL,
        saveSession: (AgentSession) throws -> Void
    ) throws {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        let previousOffset = offsets[fileURL, default: 0]
        if size < previousOffset {
            reset(fileURL)
        }
        let offset = offsets[fileURL, default: 0]
        try handle.seek(toOffset: offset)
        while let data = try handle.read(upToCount: Self.readChunkSize), !data.isEmpty {
            offsets[fileURL, default: offset] += UInt64(data.count)
            buffers[fileURL, default: Data()].append(data)
            consumeCompleteLines(for: fileURL, saveSession: saveSession)
            if buffers[fileURL, default: Data()].count > Self.maximumLineSize {
                buffers[fileURL] = Data()
                discardingOversizedLines.insert(fileURL)
            }
        }
    }

    private func consumeCompleteLines(
        for fileURL: URL,
        saveSession: (AgentSession) throws -> Void
    ) {
        var buffer = buffers[fileURL, default: Data()]
        var parser = parsers[fileURL] ?? CodexRolloutParser(processID: 0)
        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
            let line = buffer[..<newlineIndex]
            buffer.removeSubrange(...newlineIndex)
            if discardingOversizedLines.remove(fileURL) != nil { continue }
            guard line.count <= Self.maximumLineSize else { continue }
            if readsUsageLimits,
               let report = CodexRolloutParser.usageLimitReport(line: Data(line)),
               report.supersedes(usageLimits, at: now()) {
                usageLimits = report
            }
            if let session = parser.consume(line: Data(line)) {
                buffers[fileURL] = buffer
                parsers[fileURL] = parser
                publish(session, from: fileURL, saveSession: saveSession)
            }
        }
        buffers[fileURL] = buffer
        parsers[fileURL] = parser
    }

    private func reset(_ fileURL: URL) {
        offsets[fileURL] = 0
        buffers[fileURL] = Data()
        parsers[fileURL] = CodexRolloutParser(processID: 0)
        pendingSessions[fileURL] = nil
        failedSaves.remove(fileURL)
        discardingOversizedLines.remove(fileURL)
    }
}
