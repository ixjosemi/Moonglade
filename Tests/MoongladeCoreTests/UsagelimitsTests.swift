import Foundation
import MoongladeCore

/// 2026-12-29 12:00:00 UTC, a Tuesday.
private let usageNow = Date(timeIntervalSince1970: 1_798_545_600)

private var usageCalendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}

private func usageSession(_ tool: AgentTool) -> AgentSession {
    AgentSession(
        tool: tool, sessionID: "usage-\(tool.rawValue)", pid: 321, status: .working,
        cwd: "/tmp/usage-project", startedAt: usageNow, updatedAt: usageNow
    )
}

private func usageWindow(
    _ period: UsageLimitPeriod = .fiveHours, used: Double, resetsIn: TimeInterval = 9_000
) -> UsageLimitWindow {
    UsageLimitWindow(period: period, usedPercentage: used, resetsAt: usageNow.addingTimeInterval(resetsIn))
}

private func usageReport(
    _ windows: UsageLimitWindow..., tool: AgentTool = .codex, age: TimeInterval = 0
) -> UsageLimitReport {
    UsageLimitReport(tool: tool, observedAt: usageNow.addingTimeInterval(-age), windows: windows)
}

private func usageLines(
    _ reports: UsageLimitReport...,
    sessions: [AgentSession] = [usageSession(.claude), usageSession(.codex)],
    at now: Date = usageNow,
    locale: String = "en_GB"
) -> [String] {
    UsageLimitWarning.warnings(
        from: reports, for: sessions, at: now, locale: Locale(identifier: locale), calendar: usageCalendar
    ).map(\.text)
}

// MARK: - What the line says, and when there is one

func testUsageLimitLineAppearsOnlyWhenAWindowIsNearlyUsedUp() throws {
    try expect(usageLines(usageReport(usageWindow(used: 94))),
               equals: ["Codex: 6% of the 5-hour limit left, resets at 14:30"], "nearly used up")
    try expect(usageLines(usageReport(usageWindow(used: 90), tool: .claude)),
               equals: ["Claude Code: 10% of the 5-hour limit left, resets at 14:30"], "the threshold itself")
    try expect(usageLines(usageReport(usageWindow(used: 89.9), usageWindow(.week, used: 50))),
               equals: [], "nothing while there is margin")
    try expect(usageLines(), equals: [], "nothing without a report")
}

func testUsageLimitLineNamesTheMostConstrainedWindowOfEachProvider() throws {
    let codex = usageReport(usageWindow(used: 92), usageWindow(.week, used: 97, resetsIn: 7_200))
    let claude = usageReport(usageWindow(used: 95), usageWindow(.week, used: 20, resetsIn: 7_200), tool: .claude)
    try expect(usageLines(claude, codex), equals: [
        "Claude Code: 5% of the 5-hour limit left, resets at 14:30",
        "Codex: 3% of the weekly limit left, resets at 14:00",
    ], "one line per provider, about the window with the least left")
    try expect(usageLines(usageReport(usageWindow(used: 95), usageWindow(.week, used: 95, resetsIn: 10_800))),
               equals: ["Codex: 5% of the weekly limit left, resets at 15:00"], "a tie goes to the later reset")
}

func testUsageLimitLineKeepsPercentagesHonest() throws {
    let expected: [(Double, String)] = [
        (93.5, "Codex: 6% of the 5-hour limit left, resets at 14:30"),
        (99.4, "Codex: less than 1% of the 5-hour limit left, resets at 14:30"),
        (100, "Codex: the 5-hour limit is used up, resets at 14:30"),
        (140, "Codex: the 5-hour limit is used up, resets at 14:30"),
    ]
    for (used, text) in expected {
        try expect(usageLines(usageReport(usageWindow(used: used))), equals: [text], "\(used)% used")
    }
    for used in [-20, .nan, .infinity, -.infinity] as [Double] {
        try expect(usageLines(usageReport(usageWindow(used: used))), equals: [], "\(used) is not a warning")
    }
}

func testUsageLimitLineWritesTheResetInTheUsersLocale() throws {
    let today = usageReport(usageWindow(used: 94))
    // ICU separates the day period with a narrow no-break space.
    try expect(usageLines(today, locale: "en_US").map { $0.replacingOccurrences(of: "\u{202F}", with: " ") },
               equals: ["Codex: 6% of the 5-hour limit left, resets at 2:30 PM"], "a 12-hour clock")
    let friday = try usageLines(usageReport(usageWindow(.week, used: 97, resetsIn: 3 * 86_400 + 9_000)))
        .first.unwrap(or: "no line for a reset on another day")
    for part in ["3% of the weekly limit left, resets ", "Fri", "1 Jan", "14:30"] {
        try expect(friday.contains(part), equals: true, "another day names the day: \(friday)")
    }
}

func testUsageLimitLineIsOnlyForAgentsThatAreOpen() throws {
    let codex = usageReport(usageWindow(used: 94))
    try expect(usageLines(codex, sessions: [usageSession(.claude)]), equals: [], "no Codex session is about to stop")
    try expect(usageLines(codex, sessions: []), equals: [], "no session at all")
    try expect(usageLines(codex, sessions: [usageSession(.convoy)]).count, equals: 1,
               "a Convoy run may be running on any of them")
}

// MARK: - Age

func testAnOldUsageLimitReportSaysHowOldItIs() throws {
    try expect(usageLines(usageReport(usageWindow(used: 94), age: 540)),
               equals: ["Codex: 6% of the 5-hour limit left, resets at 14:30"], "a report of the last minutes is current")
    try expect(usageLines(usageReport(usageWindow(used: 94), age: 2_400)),
               equals: ["Codex: 6% of the 5-hour limit left, resets at 14:30, reported 40m ago"], "an older one says so")
}

func testAUsageLimitWindowThatResetIsGone() throws {
    let report = usageReport(usageWindow(used: 100, resetsIn: 60), usageWindow(.week, used: 95, resetsIn: 7_200))
    try expect(usageLines(report), equals: ["Codex: the 5-hour limit is used up, resets at 12:01"], "before the reset")
    try expect(usageLines(report, at: usageNow.addingTimeInterval(60)),
               equals: ["Codex: 5% of the weekly limit left, resets at 14:00"], "after it, only the week is left")
}

func testAClockChangeNeverProducesAUsageLimitLine() throws {
    let nearlyOut = usageWindow(used: 97)
    try expect(usageLines(usageReport(nearlyOut, age: -3_600)), equals: [], "a report from the future")
    try expect(usageLines(usageReport(nearlyOut, age: 86_400)), equals: [], "a report older than its own window")
    try expect(usageLines(usageReport(usageWindow(used: 97, resetsIn: 86_400))), equals: [],
               "a 5-hour window that resets tomorrow")
    try expect(usageLines(usageReport(usageWindow(used: 97, resetsIn: 1e300))), equals: [], "an absurd reset")
}

func testTheMostRecentUsageLimitReportWins() throws {
    let earlierButHigher = usageReport(usageWindow(used: 99), age: 600)
    let laterButLower = usageReport(usageWindow(used: 12), age: 60)
    try expect(laterButLower.supersedes(earlierButHigher, at: usageNow), equals: true, "the later report")
    try expect(earlierButHigher.supersedes(laterButLower, at: usageNow), equals: false, "not the higher one")
    try expect(earlierButHigher.supersedes(nil, at: usageNow), equals: true, "anything beats nothing")

    let fromTheFuture = usageReport(usageWindow(used: 99), age: -3_600)
    try expect(fromTheFuture.supersedes(laterButLower, at: usageNow), equals: false, "a future report is not recent")
    try expect(laterButLower.supersedes(fromTheFuture, at: usageNow), equals: true,
               "one kept before the clock was set back does not hold its place")
}

// MARK: - Codex

private func codexTokenCount(
    timestamp: String = "2026-12-29T11:59:30.250Z",
    primary: String = #"{"used_percent":94.0,"window_minutes":300,"resets_at":1798554600}"#,
    secondary: String = #"{"used_percent":31.5,"window_minutes":10080,"resets_at":1799000000}"#,
    limitID: String = #""codex""#
) -> String {
    #"{"timestamp":"\#(timestamp)","type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{"limit_id":\#(limitID),"limit_name":null,"primary":\#(primary),"secondary":\#(secondary),"credits":null,"individual_limit":null,"plan_type":"plus","rate_limit_reached_type":null,"spend_control_reached":null}}}"#
}

private func codexReport(_ line: String) -> UsageLimitReport? {
    CodexRolloutParser.usageLimitReport(line: Data(line.utf8))
}

func testCodexUsageLimitsAreReadFromTokenCounts() throws {
    let report = try codexReport(codexTokenCount()).unwrap(or: "token_count was not read")
    try expect(report.tool, equals: .codex, "provider")
    try expect(abs(report.observedAt.timeIntervalSince(usageNow) + 29.75) < 0.001, equals: true, "when Codex wrote it")
    try expect(report.windows, equals: [
        UsageLimitWindow(period: .fiveHours, usedPercentage: 94, resetsAt: Date(timeIntervalSince1970: 1_798_554_600)),
        UsageLimitWindow(period: .week, usedPercentage: 31.5, resetsAt: Date(timeIntervalSince1970: 1_799_000_000)),
    ], "both windows")
}

func testCodexUsageLimitWindowsAreNamedByTheirLength() throws {
    let week = #"{"used_percent":97,"window_minutes":10079,"resets_at":1799000000}"#
    let fiveHours = #"{"used_percent":10,"window_minutes":299,"resets_at":1798554600}"#
    try expect(codexReport(codexTokenCount(primary: week, secondary: fiveHours))?.windows.map(\.period),
               equals: [.week, .fiveHours], "the position says nothing")
    let day = #"{"used_percent":99,"window_minutes":1440,"resets_at":1798600000}"#
    try expect(codexReport(codexTokenCount(primary: day, secondary: week))?.windows.map(\.period),
               equals: [.week], "a length Moonglade does not know is left out")
}

func testCodexUsageLimitsIgnoreWhatTheyDoNotRecognise() throws {
    let malformed = [
        "null", "[]", #""soon""#, #"{"used_percent":"94","window_minutes":300,"resets_at":1798554600}"#,
        #"{"used_percent":94,"window_minutes":null,"resets_at":1798554600}"#,
        #"{"used_percent":94,"window_minutes":300,"resets_at":null}"#,
        #"{"used_percent":94,"window_minutes":300,"resets_in_seconds":600}"#,
    ]
    for window in malformed {
        try expect(codexReport(codexTokenCount(primary: window))?.windows.map(\.period), equals: [.week],
                   "the other window survives \(window)")
        try expect(codexReport(codexTokenCount(primary: window, secondary: window)), equals: nil,
                   "no window, no report: \(window)")
    }
    try expect(codexReport(codexTokenCount(limitID: #""another_model""#)), equals: nil, "another model's own limit")
    try expect(codexReport(codexTokenCount(limitID: "null")) != nil, equals: true, "an unnamed limit is the plan's")
    try expect(codexReport(codexTokenCount(timestamp: "yesterday")), equals: nil, "a report without a time")
    try expect(codexReport(codexTokenCount().replacingOccurrences(of: "event_msg", with: "response_item")),
               equals: nil, "only Codex's own events count")
    try expect(codexReport("token_count rate_limits"), equals: nil, "not JSON")
}

private func usageTemporaryRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

func testCodexWatcherReadsUsageLimitsOnlyWhileAsked() throws {
    let root = try usageTemporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let rollout = root.appendingPathComponent("a.jsonl")
    let lower = #"{"used_percent":12,"window_minutes":300,"resets_at":1798554600}"#
    let higher = #"{"used_percent":99,"window_minutes":300,"resets_at":1798554600}"#
    try Data((codexTokenCount(primary: lower) + "\n").utf8).write(to: rollout)
    // Read after the first file, but reported before it.
    try Data((codexTokenCount(timestamp: "2026-12-29T11:50:00Z", primary: higher) + "\n").utf8)
        .write(to: root.appendingPathComponent("z.jsonl"))
    func makeWatcher() -> CodexSessionsWatcher {
        CodexSessionsWatcher(
            sessionsDirectoryURL: root,
            repository: StateRepository(directoryURL: root.appendingPathComponent("state", isDirectory: true)),
            now: { usageNow },
            processResolver: { _ in nil }
        )
    }

    let idle = makeWatcher()
    try idle.scan()
    try expect(idle.usageLimits, equals: nil, "nothing is read while the setting is off")

    let watcher = makeWatcher()
    watcher.readsUsageLimits = true
    try watcher.scan()
    try expect(watcher.usageLimits?.windows.first?.usedPercentage, equals: 12, "the most recent of several sessions")

    let handle = try FileHandle(forWritingTo: rollout)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data((codexTokenCount(timestamp: "2026-12-29T13:30:00Z", primary: higher) + "\n").utf8))
    try watcher.scan()
    try expect(watcher.usageLimits?.windows.first?.usedPercentage, equals: 12, "a report from the future is not read")
    try handle.write(contentsOf: Data((codexTokenCount(timestamp: "2026-12-29T11:59:59Z") + "\n").utf8))
    try watcher.scan()
    try expect(watcher.usageLimits?.windows.first?.usedPercentage, equals: 94, "a new answer replaces it")

    watcher.readsUsageLimits = false
    try expect(watcher.usageLimits, equals: nil, "turning it off forgets what was read")
}
