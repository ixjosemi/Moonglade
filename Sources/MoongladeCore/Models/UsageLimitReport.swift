import Foundation

/// A plan window Moonglade can show. The raw values are the names
/// Claude Code gives them.
public enum UsageLimitPeriod: String, Codable, Sendable {
    case fiveHours = "five_hour"
    case week = "seven_day"

    var length: TimeInterval {
        switch self {
        case .fiveHours: 5 * 60 * 60
        case .week: 7 * 24 * 60 * 60
        }
    }

    /// Codex gives its windows a length instead of a name, and either one can
    /// come first. The length is approximate: Codex itself reads it with the
    /// same 5% of slack.
    init?(minutes: Double) {
        let period = [Self.fiveHours, .week].first {
            abs(minutes * 60 - $0.length) <= $0.length * 0.05
        }
        guard let period else { return nil }
        self = period
    }
}

public struct UsageLimitWindow: Codable, Equatable, Sendable {
    public let period: UsageLimitPeriod
    /// As reported. It can be over 100.
    public let usedPercentage: Double
    public let resetsAt: Date

    public init(period: UsageLimitPeriod, usedPercentage: Double, resetsAt: Date) {
        self.period = period
        self.usedPercentage = usedPercentage
        self.resetsAt = resetsAt
    }

    enum CodingKeys: String, CodingKey {
        case period
        case usedPercentage = "used_percentage"
        case resetsAt = "resets_at"
    }
}

/// How much of its plan an agent said was used, and when it said so. The
/// limits belong to the account, so one report speaks for every session of
/// the tool.
public struct UsageLimitReport: Codable, Equatable, Sendable {
    /// Reports carry this Mac's own time, so one from the future means the
    /// clock was set back since.
    private static let clockTolerance: TimeInterval = 60

    public let tool: AgentTool
    public let observedAt: Date
    public let windows: [UsageLimitWindow]

    public init(tool: AgentTool, observedAt: Date, windows: [UsageLimitWindow]) {
        self.tool = tool
        self.observedAt = observedAt
        self.windows = windows
    }

    enum CodingKeys: String, CodingKey {
        case tool
        case observedAt = "observed_at"
        case windows
    }

    /// The windows this report was made inside of, which no reading taken with
    /// the clock elsewhere passes. One of them can have reset since.
    func soundWindows(at now: Date) -> [UsageLimitWindow] {
        guard !isFromTheFuture(at: now) else { return [] }
        return windows.filter {
            let startsAt = $0.resetsAt.addingTimeInterval(-$0.period.length)
            return $0.usedPercentage.isFinite
                && observedAt < $0.resetsAt
                && startsAt <= observedAt.addingTimeInterval(Self.clockTolerance)
        }
    }

    /// The windows this report still describes: a window that has reset is
    /// gone, not exhausted.
    func currentWindows(at now: Date) -> [UsageLimitWindow] {
        soundWindows(at: now).filter { now < $0.resetsAt }
    }

    /// Whether any of it is still about now.
    package func isCurrent(at now: Date) -> Bool {
        !currentWindows(at: now).isEmpty
    }

    /// Whether whoever handed it over can be taken to still do so. A week's
    /// window outlives by days the status line that reported it.
    func isRecent(at now: Date) -> Bool {
        !isFromTheFuture(at: now) && now.timeIntervalSince(observedAt) < UsageLimitPeriod.fiveHours.length
    }

    /// The latest report wins, not the highest: several sessions report the
    /// same window, and a new window starts low.
    package func supersedes(_ other: UsageLimitReport?, at now: Date) -> Bool {
        guard !isFromTheFuture(at: now) else { return false }
        guard let other, !other.isFromTheFuture(at: now) else { return true }
        return observedAt >= other.observedAt
    }

    func isFromTheFuture(at now: Date) -> Bool {
        observedAt > now.addingTimeInterval(Self.clockTolerance)
    }
}

/// A value whose shape is not Moonglade's to rely on: one that does not
/// decode reads as absent instead of failing what is around it.
struct Lenient<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) {
        value = try? Value(from: decoder)
    }
}
