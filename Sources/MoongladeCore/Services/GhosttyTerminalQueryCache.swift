import Foundation

/// Remembers which Ghostty surface each agent process was *identified* with,
/// so later scans keep the match even after every title signal has drifted
/// away. Only identified assignments are offered here: a surface picked by
/// enumeration order is a guess, and remembering a guess would freeze one bad
/// tick into a permanently mislabelled session instead of letting the next
/// scan correct it. One absent pass is tolerated before expiring an entry;
/// generation keys keep pid recycling from resurrecting an old assignment.
public final class GhosttyAssignmentMemory: @unchecked Sendable {
    private let lock = NSLock()
    private var assignmentsByProcessKey: [String: String] = [:]
    private var missedProcessKeys: Set<String> = []

    public init() {}

    public func assignments() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return assignmentsByProcessKey
    }

    public func remember(_ identifiedTerminalIDs: [String: String]) {
        lock.lock()
        let retained = assignmentsByProcessKey.filter {
            identifiedTerminalIDs[$0.key] == nil && !missedProcessKeys.contains($0.key)
                && !identifiedTerminalIDs.values.contains($0.value)
        }
        assignmentsByProcessKey = identifiedTerminalIDs.merging(retained) { current, _ in current }
        missedProcessKeys = Set(retained.keys)
        lock.unlock()
    }
}

/// Caches the answer to "which terminals does Ghostty show right now".
/// Each query spawns osascript (~50 ms of CPU) and makes Ghostty service
/// Apple Events, so the observation heartbeat must not pay for it on every
/// tick. The cache refreshes immediately when the set of Ghostty-hosted
/// agent processes changes — a new session needs its terminal right away —
/// and otherwise ages out on a TTL that keeps tab titles reasonably fresh.
/// Consecutive query failures double the cooldown up to five minutes, reset
/// by a success or a changed process topology.
public final class GhosttyTerminalQueryCache: @unchecked Sendable {
    private let timeToLive: TimeInterval
    private let failureTimeToLive: TimeInterval
    private let isAutomationGranted: @Sendable () -> Bool
    private let query: @Sendable () -> [GhosttyTerminal]?
    private let lock = NSLock()
    private var cachedTerminals: [GhosttyTerminal]?
    private var cachedProcessKeys: Set<String> = []
    private var refreshedAt: Date = .distantPast
    private var failedProcessKeys: Set<String>?
    private var failedAt: Date = .distantPast
    private var failureCooldown: TimeInterval = 0
    private var queryGeneration: UInt64 = 0

    public init(
        timeToLive: TimeInterval,
        failureTimeToLive: TimeInterval,
        isAutomationGranted: @escaping @Sendable () -> Bool = { true },
        query: @escaping @Sendable () -> [GhosttyTerminal]?
    ) {
        self.timeToLive = timeToLive
        self.failureTimeToLive = failureTimeToLive
        self.isAutomationGranted = isAutomationGranted
        self.query = query
    }

    public func terminals(
        hostingProcessIDs processIDs: Set<pid_t>,
        processGenerationKeys: Set<String> = [],
        now: Date = Date()
    ) -> [GhosttyTerminal]? {
        let processKeys = processGenerationKeys.isEmpty
            ? Set(processIDs.map(String.init))
            : processGenerationKeys
        lock.lock()
        if let failedProcessKeys, processKeys != failedProcessKeys {
            self.failedProcessKeys = nil
            failureCooldown = 0
        }
        if let cachedTerminals,
           processKeys == cachedProcessKeys,
           now.timeIntervalSince(refreshedAt) < timeToLive {
            lock.unlock()
            return cachedTerminals
        }
        if let failedProcessKeys,
           processKeys == failedProcessKeys,
           now.timeIntervalSince(failedAt) < failureCooldown {
            lock.unlock()
            return nil
        }
        queryGeneration &+= 1
        let generation = queryGeneration
        lock.unlock()
        // Not granted yet is no failure and starts no cooldown: asking costs
        // little, and titles appear on the first scan after the grant.
        guard isAutomationGranted() else { return nil }
        guard let refreshed = query() else {
            lock.lock()
            if generation == queryGeneration {
                failureCooldown = failedProcessKeys == processKeys
                    ? min(300, failureCooldown * 2)
                    : min(300, failureTimeToLive)
                failedProcessKeys = processKeys
                failedAt = now
            }
            lock.unlock()
            return nil
        }
        lock.lock()
        if generation == queryGeneration {
            cachedTerminals = refreshed
            cachedProcessKeys = processKeys
            refreshedAt = now
            failedProcessKeys = nil
            failureCooldown = 0
        }
        lock.unlock()
        return refreshed
    }
}
