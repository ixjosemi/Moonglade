import CryptoKit
import Darwin
import Foundation

/// The plan limits Claude Code gives its status line command, and nothing
/// else on this Mac.
///
/// The status line hands them to `moonglade claude-limits`, connected from
/// Settings or from the user's own script, and it leaves the figures here for
/// the app. The directory is the switch between the two processes: it exists
/// only while the setting is on, so a run that is late has nowhere to write.
/// It sits beside the state directory, never in it, because every JSON file
/// there is read as a session.
public struct ClaudeUsageLimits: Sendable {
    private struct StatusLine: Decodable {
        struct RateLimits: Decodable {
            let fiveHour: Lenient<Window>?
            let sevenDay: Lenient<Window>?

            enum CodingKeys: String, CodingKey {
                case fiveHour = "five_hour"
                case sevenDay = "seven_day"
            }
        }

        struct Window: Decodable {
            let usedPercentage: Double
            let resetsAt: TimeInterval

            enum CodingKeys: String, CodingKey {
                case usedPercentage = "used_percentage"
                case resetsAt = "resets_at"
            }
        }

        let sessionID: String
        let rateLimits: RateLimits

        enum CodingKeys: String, CodingKey {
            case sessionID = "session_id"
            case rateLimits = "rate_limits"
        }
    }

    /// The JSON does not say when its figures were obtained, and most runs
    /// repeat old ones: a timer, a mode change or an expiring cache runs an
    /// idle session's status line too. So the figures are dated by the first
    /// run that said them, which takes knowing what each session said last.
    private struct Kept: Codable {
        struct Session: Codable {
            /// The start of a digest of the session's ID, enough to know it
            /// again.
            let fingerprint: String
            let windows: [UsageLimitWindow]
        }

        let latest: UsageLimitReport
        let sessions: [Session]
    }

    private static let maximumFileSize = 16_384
    /// The last ones that said something else than before.
    private static let maximumSessions = 32
    private static let lockTimeout: TimeInterval = 0.5

    private let directoryURL: URL
    private var fileURL: URL { directoryURL.appendingPathComponent("claude.json") }

    public init(moongladeDirectoryURL: URL) {
        directoryURL = moongladeDirectoryURL.appendingPathComponent("usage", isDirectory: true)
    }

    /// Also clears the temporary file of a run that Claude Code cancelled
    /// before its rename.
    package func startKeeping() throws {
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        guard isKeeping else { throw POSIXError(.ENOTDIR) }
        for url in try FileManager.default.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil)
        where url.pathExtension == "tmp" {
            try FileManager.default.removeItem(at: url)
        }
    }

    /// Moved away before it is deleted: a run that is writing can make the
    /// deletion fail, and the directory would then still take figures.
    package func stopKeeping() {
        let removedURL = directoryURL.appendingPathExtension("removed")
        try? FileManager.default.removeItem(at: removedURL)
        Darwin.rename(directoryURL.path, removedURL.path)
        try? FileManager.default.removeItem(at: removedURL)
    }

    /// Runs inside the user's own status line, so it has nothing to say when
    /// it fails: the next run brings the figures again.
    public func record(statusLineFrom input: FileHandle, now: Date = Date()) {
        guard isKeeping,
              let payload = try? BoundedInput.read(from: input),
              let session = Self.session(fromStatusLine: payload) else {
            return BoundedInput.discardRest(of: input)
        }
        whileLocked { keep(session, at: now) }
    }

    package func latest() -> UsageLimitReport? {
        read()?.latest
    }

    /// Two status lines can run at once, and each has to see what the other
    /// kept. The lock goes with the process, however that ends. One that is
    /// still taken after `lockTimeout` is not worth holding up the user's
    /// status line for: the session's next run brings the figures.
    private func whileLocked(_ body: () -> Void) {
        let descriptor = Darwin.open(directoryURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        defer { Darwin.close(descriptor) }
        let deadline = Date().addingTimeInterval(Self.lockTimeout)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard Date() < deadline else { return }
            usleep(5_000)
        }
        body()
    }

    private func keep(_ session: Kept.Session, at now: Date) {
        let kept = read()
        let last = kept?.sessions.first { $0.fingerprint == session.fingerprint }
        // A clock set back since leaves what is known dated ahead of it, where
        // it counts for nothing. It is dated again, by any run.
        let isAhead = kept?.latest.isFromTheFuture(at: now) ?? false
        let known = isAhead ? kept.map { Self.report($0.latest.windows, at: now) } : kept?.latest
        let isNews: Bool
        if let last {
            // Fewer windows than last time is one that reset, not another
            // answer.
            isNews = !session.windows.allSatisfy(last.windows.contains)
            guard isNews || isAhead else { return }
        } else {
            // A session not heard from before can be repeating old figures as
            // well: it was open before the setting was on, or /clear gave it a
            // new ID. Until it moves, it counts only if it says more than is
            // known.
            isNews = !Self.covers(known?.currentWindows(at: now) ?? [], session.windows)
        }
        let latest = (isNews ? nil : known) ?? Self.report(session.windows, at: now)
        let others = (kept?.sessions ?? []).filter { other in
            other.fingerprint != session.fingerprint && other.windows.contains { now < $0.resetsAt }
        }
        write(Kept(latest: latest, sessions: (others + [session]).suffix(Self.maximumSessions)))
    }

    private static func report(_ windows: [UsageLimitWindow], at now: Date) -> UsageLimitReport {
        let observedAt = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
        return UsageLimitReport(tool: .claude, observedAt: observedAt, windows: windows)
    }

    private static func covers(_ known: [UsageLimitWindow], _ windows: [UsageLimitWindow]) -> Bool {
        windows.allSatisfy { window in
            known.contains {
                $0.period == window.period
                    && $0.resetsAt >= window.resetsAt
                    && $0.usedPercentage >= window.usedPercentage
            }
        }
    }

    private func read() -> Kept? {
        // Once more when a run replaces the file under the first read.
        guard let document = (try? readDocument()) ?? (try? readDocument()) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let kept = try? decoder.decode(Kept.self, from: document), kept.latest.tool == .claude else { return nil }
        return kept
    }

    private func write(_ kept: Kept) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let document = try? encoder.encode(kept) else { return }
        try? SecureFileWriter.writeAtomically(document, to: fileURL)
    }

    private func readDocument() throws -> Data {
        try SecureFileReader.read(
            at: fileURL,
            maximumSize: Self.maximumFileSize,
            requiredPermissions: 0o600,
            followSymlinks: false
        )
    }

    private var isKeeping: Bool {
        var metadata = stat()
        return Darwin.lstat(directoryURL.path, &metadata) == 0
            && metadata.st_mode & S_IFMT == S_IFDIR
            && metadata.st_uid == getuid()
            && metadata.st_mode & 0o777 == 0o700
    }

    private static func session(fromStatusLine payload: Data) -> Kept.Session? {
        guard let statusLine = try? JSONDecoder().decode(StatusLine.self, from: payload) else { return nil }
        let limits = statusLine.rateLimits
        let windows = [(UsageLimitPeriod.fiveHours, limits.fiveHour), (.week, limits.sevenDay)]
            .compactMap { period, window in
                window?.value.map {
                    UsageLimitWindow(
                        period: period,
                        usedPercentage: $0.usedPercentage,
                        // Whole, so that what is read back compares equal.
                        resetsAt: Date(timeIntervalSince1970: $0.resetsAt.rounded())
                    )
                }
            }
        guard !windows.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data(statusLine.sessionID.utf8))
        return Kept.Session(
            fingerprint: digest.prefix(8).map { String(format: "%02x", $0) }.joined(),
            windows: windows
        )
    }
}
