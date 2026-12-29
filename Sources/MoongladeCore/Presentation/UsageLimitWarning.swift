import Foundation

/// The line the open menu shows when a plan limit is about to stop an agent.
/// It is the only thing Moonglade says about usage: with margin left there is
/// no line.
public struct UsageLimitWarning: Equatable, Identifiable, Sendable {
    /// Off until the user turns it on.
    public static let enabledDefaultsKey = "usageLimitWarningEnabled"
    /// How much of a window, in percent, still counts as running out.
    private static let threshold: Double = 10
    /// An agent at work reports after every answer, so a report within this
    /// is as good as current. An older one carries its age.
    private static let currentAge: TimeInterval = 10 * 60

    public let tool: AgentTool
    public let text: String

    public var id: AgentTool { tool }

    /// At most one line per report, for the agents among `sessions`. A Convoy
    /// row does not say which agent runs its phases, so it stands for any.
    public static func warnings(
        from reports: [UsageLimitReport],
        for sessions: [AgentSession],
        at now: Date,
        locale: Locale = .autoupdatingCurrent,
        calendar: Calendar = .autoupdatingCurrent
    ) -> [UsageLimitWarning] {
        reports.compactMap { report in
            guard sessions.contains(where: { $0.tool == report.tool || $0.tool == .convoy }),
                  let window = mostConstrainedWindow(of: report, at: now) else { return nil }
            let age = now.timeIntervalSince(report.observedAt)
            return UsageLimitWarning(
                tool: report.tool,
                text: "\(report.tool.displayName): \(state(of: window)), "
                    + "resets \(resetText(window.resetsAt, now: now, locale: locale, calendar: calendar))"
                    + (age < currentAge
                        ? ""
                        : ", reported \(SessionDurationFormatter.string(from: report.observedAt, to: now)) ago")
            )
        }
    }

    /// Between two equally short windows, the one that takes longer to reset.
    private static func mostConstrainedWindow(of report: UsageLimitReport, at now: Date) -> UsageLimitWindow? {
        report.currentWindows(at: now)
            .filter { $0.usedPercentage.isFinite && $0.remainingPercentage <= threshold }
            .min { ($0.remainingPercentage, $1.resetsAt) < ($1.remainingPercentage, $0.resetsAt) }
    }

    /// Rounded down, so the line never promises more than is left.
    private static func state(of window: UsageLimitWindow) -> String {
        let limit = switch window.period {
        case .fiveHours: "5-hour limit"
        case .week: "weekly limit"
        }
        return switch window.remainingPercentage {
        case 1...: "\(Int(window.remainingPercentage))% of the \(limit) left"
        case let remaining where remaining > 0: "less than 1% of the \(limit) left"
        default: "the \(limit) is used up"
        }
    }

    private static func resetText(_ date: Date, now: Date, locale: Locale, calendar: Calendar) -> String {
        let time = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
            .hour().minute()
        return calendar.isDate(date, inSameDayAs: now)
            ? "at \(date.formatted(time))"
            : date.formatted(time.weekday(.abbreviated).day().month(.abbreviated))
    }
}

private extension UsageLimitWindow {
    var remainingPercentage: Double { 100 - min(max(usedPercentage, 0), 100) }
}
