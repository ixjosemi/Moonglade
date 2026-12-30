import Darwin
import Foundation

public struct ReaperResult: Equatable, Sendable {
    public let removedSessionIDs: [String]
    public let createdSessionIDs: [String]
}

public struct ReaperService: Sendable {
    private let repository: StateRepository
    private let now: @Sendable () -> Date
    private let nativeMisses = NativeSessionMissTracker()
    /// How long a native document may stay quiet before it is verified
    /// against the detected agent set. The observation scheduler sets it to
    /// its live cadence; two consecutive misses then distinguish stale state
    /// from one transient per-process metadata read failure.
    public var liveStaleSessionInterval: TimeInterval = ObservationCadence.activeInterval

    public init(
        repository: StateRepository,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.repository = repository
        self.now = now
    }

    /// Reaps against an already-completed scan, so callers that drive several
    /// consumers from one scan (for example the observation scheduler) do not
    /// trigger a rescan per consumer.
    public func reap(detected activeProcesses: [DetectedAgentProcess]) throws -> ReaperResult {
        try reap(detected: activeProcesses, preservingSessionIDs: [])
    }

    public func reap(
        detected activeProcesses: [DetectedAgentProcess],
        preservingSessionIDs: Set<String>
    ) throws -> ReaperResult {
        var snapshot = try repository.loadSnapshot()
        return reap(
            detected: activeProcesses,
            preservingSessionIDs: preservingSessionIDs,
            snapshot: &snapshot
        )
    }

    /// One pass over every session. A repository failure on one document is
    /// logged and left for the next pass; it never costs the other sessions
    /// their reconciliation.
    package func reap(
        detected activeProcesses: [DetectedAgentProcess],
        preservingSessionIDs: Set<String>,
        snapshot: inout StateSnapshot
    ) -> ReaperResult {
        let sessions = snapshot.sessions
        nativeMisses.retain(sessionIDs: Set(sessions.map(\.id)))
        var removedSessionIDs: [String] = []
        let live = removing(
            sessions, preserving: preservingSessionIDs,
            removedSessionIDs: &removedSessionIDs, snapshot: &snapshot
        ) { isGone($0, activeProcesses: activeProcesses) }
        let assignments = rebindingAssignments(for: live, to: activeProcesses)
        let survivors = removing(
            live, preserving: preservingSessionIDs,
            removedSessionIDs: &removedSessionIDs, snapshot: &snapshot
        ) { session in
            hasGoneStale(session, isBound: assignments[session.id] != nil
                || activeProcesses.contains { processMatches(session, $0) })
        }
        let tracked = pruneSupersededSessions(
            rebind(survivors, assignments: assignments, activeProcesses: activeProcesses, snapshot: &snapshot),
            activeProcesses: activeProcesses,
            removedSessionIDs: &removedSessionIDs,
            snapshot: &snapshot
        )
        let createdSessionIDs = reconcileFallbacks(for: activeProcesses, tracked: tracked, snapshot: &snapshot)
        return ReaperResult(
            removedSessionIDs: removedSessionIDs.sorted(),
            createdSessionIDs: createdSessionIDs.sorted()
        )
    }

    /// Applies optional terminal enrichment after liveness reconciliation.
    /// Terminal automation must never sit in front of the reaper, so the
    /// scheduler calls this only after the basic libproc pass has completed.
    /// Missing enrichment is not evidence that a basic detection has died.
    public func applyTerminalEnrichment(enriched: [DetectedAgentProcess]) throws {
        var snapshot = try repository.loadSnapshot()
        try applyTerminalEnrichment(enriched: enriched, snapshot: &snapshot)
    }

    package func applyTerminalEnrichment(
        enriched: [DetectedAgentProcess],
        snapshot: inout StateSnapshot
    ) throws {
        let sessions = snapshot.sessions
        for session in sessions {
            guard let process = enriched.first(where: { processMatches(session, $0) }) else { continue }
            try adoptScannedTerminal(session, from: process, snapshot: &snapshot)
        }
    }

    /// The agents a user can see: those with terminal evidence and those a
    /// session document describes. Editor extension hosts and background
    /// services are neither, so they must not hold the observation cadence
    /// at its active rate.
    package func userVisibleAgentCount(
        in processes: [DetectedAgentProcess],
        sessions: [AgentSession]
    ) -> Int {
        processes.filter { process in
            Self.hasUserVisibleTerminal(process.terminal)
                || sessions.contains { processMatches($0, process) }
        }.count
    }

    /// Creates a fallback for each visible process no document describes,
    /// and keeps existing fallbacks and documents current with the scan.
    private func reconcileFallbacks(
        for activeProcesses: [DetectedAgentProcess],
        tracked: [String: AgentSession],
        snapshot: inout StateSnapshot
    ) -> [String] {
        var createdSessionIDs: [String] = []
        for process in activeProcesses {
            if let existing = tracked[processKey(process)]
                ?? tracked.values.first(where: { processMatches($0, process) }) {
                attempt("refresh") {
                    try refreshFallback(existing, from: process, snapshot: &snapshot)
                    try adoptScannedTerminal(existing, from: process, snapshot: &snapshot)
                }
                continue
            }
            // A fallback is a placeholder for a session the user can see,
            // so it requires terminal evidence. Editor extension hosts
            // (Cursor's bundled `codex`, VS Code servers) spawn agent
            // binaries with pipes and no terminal ancestry; tracking them
            // breeds phantom sessions with no surface to show them on.
            guard Self.hasUserVisibleTerminal(process.terminal) else { continue }
            // A Convoy phase's hidden document speaks for its process, and
            // the pipeline row already represents it to the user.
            guard !snapshot.convoyOwnedSessions.contains(where: { processMatches($0, process) }) else {
                continue
            }
            let sessionID = "reaper-\(process.processID)"
            let created = attempt("create") {
                let fallback = fallbackSession(sessionID, for: process)
                try repository.save(
                    fallback.replacingTerminal(scannedTerminal(for: fallback, from: process)),
                    updating: &snapshot
                )
            }
            if created { createdSessionIDs.append(sessionID) }
        }
        return createdSessionIDs
    }

    /// No plugin or hook has spoken for this process yet — idle (the silent
    /// baseline) beats guessing "working" and lighting the spinner for what
    /// may just be a session sitting at a prompt. Its elapsed time starts
    /// when the process did, not when Moonglade first saw it.
    private func fallbackSession(_ sessionID: String, for process: DetectedAgentProcess) -> AgentSession {
        let detectedAt = Date()
        let isKnownAge = (0..<detectedAt.timeIntervalSince1970).contains(process.elapsedSeconds)
        return AgentSession(
            tool: process.tool,
            sessionID: sessionID,
            pid: process.processID,
            processIdentity: process.processIdentity,
            status: .idle,
            cwd: process.cwd,
            startedAt: isKnownAge ? detectedAt.addingTimeInterval(-process.elapsedSeconds) : detectedAt,
            updatedAt: detectedAt,
            terminal: process.terminal,
            source: .reaper
        )
    }

    /// Runs one session's repository work, logging a failure instead of
    /// letting it abort the pass. Returns whether the work completed.
    @discardableResult
    private func attempt(_ action: String, _ work: () throws -> Void) -> Bool {
        do {
            try work()
            return true
        } catch {
            NSLog("Moonglade reaper could not %@ a session: %@", action, String(describing: error))
            return false
        }
    }

    /// The sessions left after removing each unpreserved one `condemns`; a
    /// session whose removal fails stays for this pass and is retried next.
    private func removing(
        _ sessions: [AgentSession],
        preserving preservingSessionIDs: Set<String>,
        removedSessionIDs: inout [String],
        snapshot: inout StateSnapshot,
        where condemns: (AgentSession) -> Bool
    ) -> [AgentSession] {
        var kept: [AgentSession] = []
        for session in sessions {
            if preservingSessionIDs.contains(session.id) || !condemns(session) {
                kept.append(session)
                continue
            }
            // A session that stays — rewritten since the tick read it, as a
            // resumed session is, or not removable this pass — is kept as
            // the snapshot now holds it.
            if !remove(session, recordingIn: &removedSessionIDs, snapshot: &snapshot),
               let current = snapshot.sessions.first(where: { $0.id == session.id }) {
                kept.append(current)
            }
        }
        return kept
    }

    @discardableResult
    private func remove(
        _ session: AgentSession,
        recordingIn removedSessionIDs: inout [String],
        snapshot: inout StateSnapshot
    ) -> Bool {
        var removed = false
        guard attempt("remove", { removed = try repository.remove(session, updating: &snapshot) }),
              removed else {
            return false
        }
        removedSessionIDs.append(session.sessionID)
        return true
    }

    /// A terminal shows one session at a time, so several documents pointing
    /// at the same process describe at most one visible session. OpenCode
    /// accumulates the rest — child sessions spawned for subagents and chats
    /// abandoned inside a long-lived TUI — all rebound to the same visible
    /// process. Keep the winner per process, delete the noise. Documents no
    /// scanned process backs are left alone: a shared daemon PID says nothing
    /// about which window they belong to.
    private func pruneSupersededSessions(
        _ sessions: [AgentSession],
        activeProcesses: [DetectedAgentProcess],
        removedSessionIDs: inout [String],
        snapshot: inout StateSnapshot
    ) -> [String: AgentSession] {
        var tracked: [String: AgentSession] = [:]
        for session in sessions where activeProcesses.contains(where: { processMatches(session, $0) }) {
            let key = processKey(session)
            guard let incumbent = tracked[key] else {
                tracked[key] = session
                continue
            }
            let candidateWins = supersedes(session, incumbent, lifecycleSessions: snapshot.lifecycleSessions)
            tracked[key] = candidateWins ? session : incumbent
            remove(candidateWins ? incumbent : session, recordingIn: &removedSessionIDs, snapshot: &snapshot)
        }
        return tracked
    }

    /// Native documents always beat reaper fallbacks — a fallback carries no
    /// real status, only "the process exists". A session waiting on the user
    /// on its own process beats one that is not: OpenCode keeps a closed
    /// window's session, and its last write must not erase the attention an
    /// open window asks for. A rebound document's attention counts for
    /// nothing, because it may be that closed window's leftover: joined to
    /// the only process in its directory, it would delete the open window's
    /// document on every pass and, bound, never go stale. Among the rest,
    /// freshest wins; the session identifier breaks exact timestamp ties
    /// deterministically.
    private func supersedes(
        _ candidate: AgentSession,
        _ incumbent: AgentSession,
        lifecycleSessions: [AgentSession]
    ) -> Bool {
        if (candidate.source == .reaper) != (incumbent.source == .reaper) {
            return incumbent.source == .reaper
        }
        let candidateWaits = isWaitingOnItsOwnProcess(candidate, lifecycleSessions: lifecycleSessions)
        if candidateWaits != isWaitingOnItsOwnProcess(incumbent, lifecycleSessions: lifecycleSessions) {
            return candidateWaits
        }
        if candidate.updatedAt != incumbent.updatedAt {
            return candidate.updatedAt > incumbent.updatedAt
        }
        return candidate.sessionID > incumbent.sessionID
    }

    /// Waiting on the user, with the process its integration recorded rather
    /// than one the reaper rebound it to.
    private func isWaitingOnItsOwnProcess(_ session: AgentSession, lifecycleSessions: [AgentSession]) -> Bool {
        session.status == .needsAttention
            && lifecycleSessions.first(where: { $0.id == session.id })?.pid == session.pid
    }

    /// Ended, dead, or a fallback whose process is gone or never had a
    /// terminal: removed whatever the scan says about anything else.
    private func isGone(_ session: AgentSession, activeProcesses: [DetectedAgentProcess]) -> Bool {
        if session.status == .ended || !isAlive(session) {
            nativeMisses.clear(sessionID: session.id)
            return true
        }
        guard session.source == .reaper else { return false }
        let key = processKey(session)
        guard let process = activeProcesses.first(where: { processKey($0) == key }) else {
            return true
        }
        // A fallback kept only by liveness must not outlive the gate
        // that created it: pre-gate phantoms (editor extension hosts)
        // are deleted on the first tick that re-observes their process.
        return !Self.hasUserVisibleTerminal(process.terminal)
    }

    /// A native document no scanned process backs and no rebind adopts.
    /// A freshly written one gets one full scheduler interval to be
    /// correlated with its terminal: hooks and plugins can write before the
    /// scanner observes the process, so removing it earlier races a
    /// legitimate startup. One per-process metadata read can also fail while
    /// the process table is changing, so the same old document must miss two
    /// complete scans before its still-live PID is treated as unrelated.
    private func hasGoneStale(_ session: AgentSession, isBound: Bool) -> Bool {
        guard session.source != .reaper else { return false }
        guard !isBound, now().timeIntervalSince(session.updatedAt) >= liveStaleSessionInterval else {
            nativeMisses.clear(sessionID: session.id)
            return false
        }
        return nativeMisses.recordMiss(sessionID: session.id) >= 2
    }

    private struct RebindClaim {
        let session: AgentSession
        let process: DetectedAgentProcess
        /// The session could describe no other process.
        let isOnlyCandidate: Bool
    }

    /// Sessions written from a shared daemon (OpenCode 2's background
    /// service, Codex's app-server) record the daemon PID, which the scanner
    /// never reports as an agent. Such a session adopts the visible same-tool
    /// process it describes — by terminal identity, else by directory —
    /// among those no other document holds, so windows are matched
    /// one-to-one. A session whose only candidate is already held joins it:
    /// the window switched sessions or spawned a subagent, and pruning keeps
    /// one, exactly as when the plugin runs inside the TUI. Several
    /// sessions join one process together only when none could describe
    /// another; otherwise none of the ambiguous claims is accepted. A
    /// document left unbound is an ordinary unbacked document: once stale it
    /// is removed, and its window keeps only its fallback row.
    private func rebindingAssignments(
        for sessions: [AgentSession],
        to activeProcesses: [DetectedAgentProcess]
    ) -> [String: DetectedAgentProcess] {
        let unbound = sessions.filter { session in
            session.source != .reaper && !activeProcesses.contains { processMatches(session, $0) }
        }
        var held = Set(sessions.filter { $0.source != .reaper }.compactMap { session in
            activeProcesses.first { processMatches(session, $0) }.map(processKey)
        })
        var assignments: [String: DetectedAgentProcess] = [:]
        var changed = true
        while changed {
            let claims = unbound
                .filter { assignments[$0.id] == nil }
                .compactMap { rebindClaim(for: $0, among: activeProcesses, held: held) }
            let accepted = Dictionary(grouping: claims, by: { processKey($0.process) }).values.flatMap {
                $0.count == 1 ? $0 : $0.filter(\.isOnlyCandidate)
            }
            for claim in accepted {
                assignments[claim.session.id] = claim.process
                held.insert(processKey(claim.process))
            }
            changed = !accepted.isEmpty
        }
        return assignments
    }

    private func rebindClaim(
        for session: AgentSession,
        among activeProcesses: [DetectedAgentProcess],
        held: Set<String>
    ) -> RebindClaim? {
        let candidates = candidatesForRebinding(session, to: activeProcesses)
        let available = candidates.filter { !held.contains(processKey($0)) }
        if available.count == 1 {
            return RebindClaim(session: session, process: available[0], isOnlyCandidate: candidates.count == 1)
        }
        guard available.isEmpty, candidates.count == 1 else { return nil }
        return RebindClaim(session: session, process: candidates[0], isOnlyCandidate: true)
    }

    /// Persists each adopted process. A legacy exact PID match also adopts
    /// the scanned kernel identity without changing its activity timestamp.
    private func rebind(
        _ sessions: [AgentSession],
        assignments: [String: DetectedAgentProcess],
        activeProcesses: [DetectedAgentProcess],
        snapshot: inout StateSnapshot
    ) -> [AgentSession] {
        sessions.map { session in
            let exactLegacyMatch = session.processIdentity == nil
                ? activeProcesses.first {
                    $0.tool == session.tool && $0.processID == session.pid && $0.processIdentity != nil
                }
                : nil
            guard let process = assignments[session.id] ?? exactLegacyMatch else { return session }
            var rebound: AgentSession?
            attempt("rebind") {
                rebound = try repository.saveEnrichment(
                    for: session,
                    process: process,
                    terminal: nil,
                    updating: &snapshot
                )
            }
            return rebound ?? session
        }
    }

    private func refreshFallback(
        _ session: AgentSession,
        from process: DetectedAgentProcess,
        snapshot: inout StateSnapshot
    ) throws {
        guard session.source == .reaper,
              session.terminal.termProgram != process.terminal.termProgram
                || session.terminal.tty != process.terminal.tty
                || session.cwd != process.cwd else {
            return
        }
        try repository.save(AgentSession(
            tool: session.tool,
            sessionID: session.sessionID,
            pid: session.pid,
            processIdentity: session.processIdentity,
            status: session.status,
            attentionReason: session.attentionReason,
            cwd: process.cwd,
            startedAt: session.startedAt,
            updatedAt: Date(),
            terminal: TerminalContext(
                termProgram: process.terminal.termProgram,
                hostBundleIdentifier: session.terminal.hostBundleIdentifier,
                orcaTerminalHandle: session.terminal.orcaTerminalHandle,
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
                tty: process.terminal.tty,
                windowTitleHint: session.terminal.windowTitleHint
            ),
            source: .reaper
        ), updating: &snapshot)
    }

    /// Hook- and plugin-written documents often lack the controlling TTY and
    /// cannot see which Ghostty surface hosts their process. The process scan
    /// supplies those exact identifiers without changing lifecycle activity:
    /// an integration's document gets an overlay, while a fallback row is the
    /// reaper's own document and is rewritten in place.
    private func adoptScannedTerminal(
        _ session: AgentSession,
        from process: DetectedAgentProcess,
        snapshot: inout StateSnapshot
    ) throws {
        let current = snapshot.sessions.first(where: { $0.id == session.id }) ?? session
        guard processMatches(current, process) else { return }
        let terminal = scannedTerminal(for: current, from: process)
        guard terminal != current.terminal else { return }
        guard let latest = try repository.reload(current, updating: &snapshot),
              processMatches(latest, process) else { return }
        let adopted = scannedTerminal(for: latest, from: process)
        guard latest.source != .reaper else {
            try repository.save(latest.replacingTerminal(adopted), updating: &snapshot)
            return
        }
        _ = try repository.saveEnrichment(
            for: latest,
            process: process,
            terminal: adopted,
            updating: &snapshot
        )
    }

    private func scannedTerminal(
        for session: AgentSession,
        from process: DetectedAgentProcess
    ) -> TerminalContext {
        let current = session.terminal
        let scanned = process.terminal
        // nil means no successful Ghostty query; false with no id is a
        // successful miss. Fallback rows never publish guesses or their titles.
        let observedGhostty = scanned.ghosttyTerminalIdentified != nil || scanned.ghosttyTerminalID != nil
        let acceptsSurface = session.source != .reaper || scanned.ghosttyTerminalIdentified == true
        let surfaceID = acceptsSurface ? scanned.ghosttyTerminalID : nil
        let title = observedGhostty && (!acceptsSurface || surfaceID == nil)
            ? nil : (titleMeaningfullyChanged(scanned: scanned.windowTitleHint, current: current.windowTitleHint)
                ? scanned.windowTitleHint : current.windowTitleHint)
        return TerminalContext(
            termProgram: scanned.termProgram ?? current.termProgram,
            hostBundleIdentifier: current.hostBundleIdentifier,
            orcaTerminalHandle: scanned.orcaTerminalHandle ?? current.orcaTerminalHandle,
            ghosttyTerminalID: observedGhostty ? surfaceID : current.ghosttyTerminalID,
            ghosttyTerminalIdentified: observedGhostty ? (acceptsSurface ? scanned.ghosttyTerminalIdentified : false)
                : current.ghosttyTerminalIdentified,
            cmuxSurfaceID: current.cmuxSurfaceID,
            herdrPaneID: current.herdrPaneID,
            herdrSocketPath: current.herdrSocketPath,
            herdrCoreTerminalID: current.herdrCoreTerminalID,
            herdrCoreSocketPath: current.herdrCoreSocketPath,
            itermSessionID: current.itermSessionID,
            tmuxPane: current.tmuxPane ?? scanned.tmuxPane,
            tmuxSocketPath: current.tmuxSocketPath ?? scanned.tmuxSocketPath,
            tty: current.tty ?? scanned.tty,
            windowTitleHint: session.tool == .convoy ? nil : title
        )
    }

    /// Agents decorate tab titles with spinners and status emoji that churn
    /// every few seconds; comparing display-cleaned titles keeps that churn
    /// from rewriting the document — and storming the state observers — on
    /// every tick. A scan without a title never clears an existing one.
    private func titleMeaningfullyChanged(scanned: String?, current: String?) -> Bool {
        guard let scanned else { return false }
        return SessionTitleFormatter.rowTitle(tabTitle: scanned, fallback: "")
            != SessionTitleFormatter.rowTitle(tabTitle: current, fallback: "")
    }

    /// Terminal evidence that a detected process fronts a user-visible
    /// session: a controlling tty (shells, tmux panes), an ancestor the scan
    /// recognizes (Ghostty, Orca, Claude for Desktop), or a surface identifier
    /// from enrichment. Any single signal suffices; running under some other
    /// app is not one, or every helper an editor starts would get a row.
    private static func hasUserVisibleTerminal(_ terminal: TerminalContext) -> Bool {
        let hasHerdrBinding = terminal.herdrPaneID?.isEmpty == false
            && terminal.herdrSocketPath?.isEmpty == false
        return hasHerdrBinding || [
            terminal.tty,
            terminal.termProgram,
            terminal.ghosttyTerminalID,
            terminal.cmuxSurfaceID,
            terminal.itermSessionID,
            terminal.tmuxPane,
        ].contains { $0?.isEmpty == false }
    }

    private func isAlive(_ session: AgentSession) -> Bool {
        guard session.pid > 0 else { return false }
        if let currentIdentity = SystemProcessScanner.processIdentity(of: session.pid) {
            return session.processIdentity.map { $0 == currentIdentity } ?? true
        }
        // A zombie has no active identity. EPERM remains conservative for a
        // process owned by another user, although integrations normally only
        // publish the current user's agents.
        return Darwin.kill(session.pid, 0) != 0 && errno == EPERM
    }

    private func processMatches(_ session: AgentSession, _ process: DetectedAgentProcess) -> Bool {
        guard session.tool == process.tool, session.pid == process.processID else { return false }
        guard let sessionIdentity = session.processIdentity,
              let detectedIdentity = process.processIdentity else { return true }
        return sessionIdentity == detectedIdentity
    }

    private func processKey(_ process: DetectedAgentProcess) -> String {
        if let identity = process.processIdentity {
            return "\(process.tool.rawValue)-\(identity.processID)-\(identity.kernelStartTimeMicroseconds)"
        }
        return "\(process.tool.rawValue)-\(process.processID)"
    }

    private func processKey(_ session: AgentSession) -> String {
        if let identity = session.processIdentity {
            return "\(session.tool.rawValue)-\(identity.processID)-\(identity.kernelStartTimeMicroseconds)"
        }
        return "\(session.tool.rawValue)-\(session.pid)"
    }

    /// Prefer a terminal identity over cwd when several agents of the same
    /// kind run in one repository. Cwd remains the fallback for daemon-hosted
    /// plugins that cannot report a tty or terminal surface.
    private func candidatesForRebinding(
        _ session: AgentSession,
        to activeProcesses: [DetectedAgentProcess]
    ) -> [DetectedAgentProcess] {
        let sameDirectory = activeProcesses.filter {
            $0.tool == session.tool && $0.cwd == session.cwd
        }
        let relationships = sameDirectory.map { process in
            (process, terminalRelationship(session.terminal, process.terminal))
        }
        let terminalMatches = relationships.compactMap { process, relationship in
            relationship == .match ? process : nil
        }
        if !terminalMatches.isEmpty { return terminalMatches }
        // A known-but-different tty or terminal surface is positive evidence
        // that cwd alone refers to another session. Fall back to cwd only
        // when neither side exposes a comparable identity.
        if relationships.contains(where: { $0.1 == .conflict }) { return [] }
        return sameDirectory
    }

    private enum TerminalRelationship {
        case match
        case conflict
        case unavailable
    }

    private func terminalRelationship(
        _ lhs: TerminalContext,
        _ rhs: TerminalContext
    ) -> TerminalRelationship {
        if let leftHerdr = herdrIdentity(lhs), let rightHerdr = herdrIdentity(rhs) {
            return leftHerdr == rightHerdr ? .match : .conflict
        }
        if lhs.termProgram?.lowercased() == "orca"
            || rhs.termProgram?.lowercased() == "orca"
            || lhs.orcaTerminalHandle != nil
            || rhs.orcaTerminalHandle != nil {
            guard let leftOrca = lhs.orcaTerminalHandle,
                  let rightOrca = rhs.orcaTerminalHandle else {
                return .conflict
            }
            return leftOrca == rightOrca ? .match : .conflict
        }
        let identities: [(String?, String?)] = [
            (lhs.ghosttyTerminalID, rhs.ghosttyTerminalID),
            (lhs.itermSessionID, rhs.itermSessionID),
            (lhs.tmuxPane, rhs.tmuxPane),
            (lhs.tty, rhs.tty),
        ]
        for (left, right) in identities {
            guard let left, let right else { continue }
            return left == right ? .match : .conflict
        }
        return .unavailable
    }

    private func herdrIdentity(_ terminal: TerminalContext) -> [String]? {
        guard let paneID = terminal.herdrPaneID, !paneID.isEmpty,
              let socketPath = terminal.herdrSocketPath, !socketPath.isEmpty else {
            return nil
        }
        return [paneID, socketPath]
    }
}

private final class NativeSessionMissTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    func recordMiss(sessionID: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        counts[sessionID, default: 0] += 1
        return counts[sessionID, default: 0]
    }

    func clear(sessionID: String) {
        lock.lock()
        counts[sessionID] = nil
        lock.unlock()
    }

    func retain(sessionIDs: Set<String>) {
        lock.lock()
        counts = counts.filter { sessionIDs.contains($0.key) }
        lock.unlock()
    }
}
