import Foundation

/// How the user reads their plan limits, chosen in Settings > Usage.
public struct UsageLimitDisplay: Equatable, Sendable {
    /// Off until the user turns it on.
    public static let enabledDefaultsKey = "usageLimitsEnabled"

    /// Which limit stands for an agent beside the Settings button.
    public enum Headline: String, CaseIterable, Sendable {
        case fiveHours
        case week
        case tightest
    }

    public var headline: Headline
    /// What is left instead of what is used.
    public var showsRemaining: Bool

    public init(headline: Headline = .fiveHours, showsRemaining: Bool = false) {
        self.headline = headline
        self.showsRemaining = showsRemaining
    }
}

/// One agent's plan limits, ready to show: the figure beside the Settings
/// button and the meters under it.
public struct UsageLimitSummary: Equatable, Identifiable, Sendable {
    /// The agents that say how much of their plan is used, as they are listed.
    public static let tools: [AgentTool] = [.claude, .codex]
    /// How much of a window, in percent, counts as nearly out.
    private static let nearlyOut: Double = 10
    /// An agent at work reports after every answer, so a report within this
    /// is as good as current. An older one carries its age.
    private static let currentAge: TimeInterval = 10 * 60

    public struct Meter: Equatable, Identifiable, Sendable {
        public let period: UsageLimitPeriod
        /// How much of the bar is filled, from 0 to 1.
        public let fraction: Double
        public let percentage: String
        /// Empty for a window that has reset, until the agent reports again.
        public let reset: String
        public let isNearlyOut: Bool
        public let accessibilityLabel: String

        public var id: UsageLimitPeriod { period }

        public var name: String {
            switch period {
            case .fiveHours: "5-hour"
            case .week: "Weekly"
            }
        }
    }

    public struct Headline: Equatable, Sendable {
        public let text: String
        public let isNearlyOut: Bool
        public let accessibilityLabel: String
    }

    public let tool: AgentTool
    /// In the order of their length. Empty until the agent has said something.
    public let meters: [Meter]
    /// Nil while there is nothing to say.
    public let headline: Headline?
    /// How long ago the figures were reported, once that is worth saying.
    public let age: String?

    public var id: AgentTool { tool }
    public var name: String { Self.name(of: tool) }

    /// The plan's name, not the command line tool's: one subscription covers
    /// every app of the provider.
    public static func name(of tool: AgentTool) -> String {
        tool == .claude ? "Claude" : tool.displayName
    }

    public init(
        tool: AgentTool,
        reports: [UsageLimitReport],
        display: UsageLimitDisplay,
        at now: Date,
        locale: Locale = .autoupdatingCurrent,
        calendar: Calendar = .autoupdatingCurrent
    ) {
        let report = reports.first { $0.tool == tool }
        let windows = (report?.soundWindows(at: now) ?? [])
            .map { Reading(window: $0, now: now) }
            .sorted { $0.period.length < $1.period.length }
        let clock = Clock(now: now, locale: locale, calendar: calendar)
        self.tool = tool
        meters = windows.map { $0.meter(showsRemaining: display.showsRemaining, clock: clock) }
        headline = Self.headlineReading(among: windows, chosen: display.headline)
            .map { $0.headline(showsRemaining: display.showsRemaining, clock: clock) }
        age = report.flatMap { report in
            guard !windows.isEmpty, now.timeIntervalSince(report.observedAt) >= Self.currentAge else { return nil }
            return SessionDurationFormatter.string(from: report.observedAt, to: now)
        }
    }

    /// A used up limit speaks before the chosen one, because the agent is
    /// stopped whatever the other says, and the one that resets last says when
    /// it is back. A plan without the chosen limit shows the one it has.
    private static func headlineReading(among readings: [Reading], chosen: UsageLimitDisplay.Headline) -> Reading? {
        if let stopped = readings.filter({ $0.remaining <= 0 }).max(by: { $0.resetsAt < $1.resetsAt }) {
            return stopped
        }
        let tightest = readings.min { ($0.remaining, $1.resetsAt) < ($1.remaining, $0.resetsAt) }
        return switch chosen {
        case .fiveHours: readings.first { $0.period == .fiveHours } ?? tightest
        case .week: readings.first { $0.period == .week } ?? tightest
        case .tightest: tightest
        }
    }

    private struct Clock {
        let now: Date
        let locale: Locale
        let calendar: Calendar

        /// The time for what comes within a day, the weekday after that.
        func text(for date: Date) -> (text: String, isTime: Bool) {
            let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
            let isTime = date.timeIntervalSince(now) < 24 * 60 * 60
            return (date.formatted(isTime ? style.hour().minute() : style.weekday(.abbreviated)), isTime)
        }
    }

    private struct Reading {
        let period: UsageLimitPeriod
        let remaining: Double
        let resetsAt: Date
        let hasReset: Bool

        /// A window past its reset has started over. What was used since, here
        /// or in the provider's other apps, is not known until the next report,
        /// so it holds nobody up and shows no figure.
        init(window: UsageLimitWindow, now: Date) {
            period = window.period
            resetsAt = window.resetsAt
            hasReset = window.resetsAt <= now
            remaining = hasReset ? 100 : 100 - min(max(window.usedPercentage, 0), 100)
        }

        private var isNearlyOut: Bool { remaining <= UsageLimitSummary.nearlyOut }

        /// What is left is rounded down and what is used rounded up, so neither
        /// promises more than there is.
        private func percentage(showsRemaining: Bool) -> String {
            guard !hasReset else { return "–" }
            let left = Int(remaining)
            guard remaining > 0, remaining < 1 else { return "\(showsRemaining ? left : 100 - left)%" }
            return showsRemaining ? "<1%" : "99%"
        }

        private var spokenLimit: String {
            switch period {
            case .fiveHours: "5-hour limit"
            case .week: "weekly limit"
            }
        }

        private func spoken(showsRemaining: Bool) -> String {
            guard !hasReset else { return "\(spokenLimit) reset, nothing reported since" }
            return remaining <= 0
                ? "\(spokenLimit) used up"
                : "\(percentage(showsRemaining: showsRemaining)) of the \(spokenLimit) \(showsRemaining ? "left" : "used")"
        }

        func meter(showsRemaining: Bool, clock: Clock) -> Meter {
            let moment = clock.text(for: resetsAt)
            let reset = if hasReset {
                ""
            } else if remaining <= 0 {
                moment.isTime ? "back at \(moment.text)" : "back \(moment.text)"
            } else {
                "resets \(moment.text)"
            }
            return Meter(
                period: period,
                fraction: hasReset ? 0 : (showsRemaining ? remaining : 100 - remaining) / 100,
                percentage: percentage(showsRemaining: showsRemaining),
                reset: reset,
                isNearlyOut: isNearlyOut,
                accessibilityLabel: [spoken(showsRemaining: showsRemaining), reset]
                    .filter { !$0.isEmpty }.joined(separator: ", ")
            )
        }

        func headline(showsRemaining: Bool, clock: Clock) -> Headline {
            guard remaining <= 0 else {
                return Headline(
                    text: percentage(showsRemaining: showsRemaining),
                    isNearlyOut: isNearlyOut,
                    accessibilityLabel: spoken(showsRemaining: showsRemaining)
                )
            }
            let wait = SessionDurationFormatter.string(from: clock.now, to: resetsAt)
            return Headline(
                text: wait,
                isNearlyOut: true,
                accessibilityLabel: "\(spokenLimit) used up, back in \(wait)"
            )
        }
    }
}
