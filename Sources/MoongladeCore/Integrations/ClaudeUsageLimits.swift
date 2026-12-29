import Darwin
import Foundation

/// The plan limits Claude Code gives its status line command, and nothing
/// else on this Mac.
///
/// Moonglade never takes the status line. People chain `moonglade
/// claude-limits` from their own script, and it leaves the figures here for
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

        let transcriptPath: String?
        let rateLimits: RateLimits

        enum CodingKeys: String, CodingKey {
            case transcriptPath = "transcript_path"
            case rateLimits = "rate_limits"
        }
    }

    private static let maximumFileSize = 4_096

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

    package func stopKeeping() {
        try? FileManager.default.removeItem(at: directoryURL)
    }

    /// Runs inside the user's own status line, so it has nothing to say when
    /// it fails: the next run brings the figures again.
    public func record(statusLineFrom input: FileHandle, now: Date = Date()) {
        guard isKeeping,
              let payload = try? BoundedInput.read(from: input),
              let report = Self.report(fromStatusLine: payload, now: now) else {
            return BoundedInput.discardRest(of: input)
        }
        let kept = latest()
        guard report != kept, report.supersedes(kept, at: now) else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let document = try? encoder.encode(report) else { return }
        try? SecureFileWriter.writeAtomically(document, to: fileURL)
    }

    package func latest() -> UsageLimitReport? {
        // Once more when a run replaces the file under the first read.
        guard let document = (try? readDocument()) ?? (try? readDocument()) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let report = try? decoder.decode(UsageLimitReport.self, from: document),
              report.tool == .claude else { return nil }
        return report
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

    private static func report(fromStatusLine payload: Data, now: Date) -> UsageLimitReport? {
        guard let statusLine = try? JSONDecoder().decode(StatusLine.self, from: payload) else { return nil }
        let limits = statusLine.rateLimits
        let windows = [(UsageLimitPeriod.fiveHours, limits.fiveHour), (.week, limits.sevenDay)]
            .compactMap { period, window in
                window?.value.map {
                    UsageLimitWindow(
                        period: period,
                        usedPercentage: $0.usedPercentage,
                        resetsAt: Date(timeIntervalSince1970: $0.resetsAt)
                    )
                }
            }
        guard !windows.isEmpty else { return nil }
        // The figures come from the session's last answer, not from this run:
        // an idle session's status line runs too, on a timer or a mode change,
        // and repeats them. When its transcript was last written dates them.
        let lastActivity = statusLine.transcriptPath.flatMap {
            try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date
        }
        let observedAt = min(lastActivity ?? now, now).timeIntervalSince1970.rounded(.down)
        return UsageLimitReport(
            tool: .claude,
            observedAt: Date(timeIntervalSince1970: observedAt),
            windows: windows
        )
    }
}
