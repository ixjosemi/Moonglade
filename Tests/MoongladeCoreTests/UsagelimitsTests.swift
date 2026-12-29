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
    try expect(usageLines(usageReport(usageWindow(used: 94), age: 599)),
               equals: ["Codex: 6% of the 5-hour limit left, resets at 14:30"], "a report of the last minutes is current")
    try expect(usageLines(usageReport(usageWindow(used: 94), age: 600)),
               equals: ["Codex: 6% of the 5-hour limit left, resets at 14:30, reported 10m ago"], "until it is ten minutes old")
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

/// An agent stopped by its limit writes nothing more, so its last report can be
/// hours old when Moonglade starts or the setting is turned on.
func testCodexUsageLimitsAreFoundInRolloutsThatWentQuiet() throws {
    let root = try usageTemporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    func writeRollout(_ name: String, _ lines: [String], age: TimeInterval) throws {
        let url = root.appendingPathComponent(name)
        try Data(lines.map { $0 + "\n" }.joined().utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: usageNow.addingTimeInterval(-age)], ofItemAtPath: url.path
        )
    }
    func used(_ percent: Int) -> String {
        #"{"used_percent":\#(percent),"window_minutes":300,"resets_at":1798554600}"#
    }
    let message = #"{"timestamp":"2026-12-29T10:00:01Z","type":"response_item","payload":{"type":"message"}}"#
    try writeRollout("stopped.jsonl", [
        codexTokenCount(timestamp: "2026-12-29T09:50:00Z", primary: used(98)),
        String(repeating: "x", count: 300_000),
        codexTokenCount(timestamp: "2026-12-29T09:55:00Z", primary: used(99)),
        codexTokenCount(timestamp: "2026-12-29T10:00:00Z", primary: used(100)),
        message,
    ], age: 7_200)
    try writeRollout("earlier.jsonl", [codexTokenCount(timestamp: "2026-12-29T09:00:00Z", primary: used(60))], age: 10_800)
    try writeRollout("silent.jsonl", [message], age: 3_700)
    try writeRollout("last-month.jsonl", [codexTokenCount(primary: used(5))], age: 30 * 86_400)

    let watcher = CodexSessionsWatcher(
        sessionsDirectoryURL: root,
        repository: StateRepository(directoryURL: root.appendingPathComponent("state", isDirectory: true)),
        ingestionWindow: 3_600,
        now: { usageNow },
        processResolver: { _ in nil }
    )
    try watcher.scan()
    try expect(watcher.usageLimits, equals: nil, "nothing is looked for while the setting is off")
    watcher.readsUsageLimits = true
    try watcher.scan()
    try expect(watcher.usageLimits?.windows.first?.usedPercentage, equals: 100, "the last report in the part read")
    try expect(usageLines(try watcher.usageLimits.unwrap(or: "no report")),
               equals: ["Codex: the 5-hour limit is used up, resets at 14:30, reported 2h ago"], "with its age")

    try writeRollout("stopped.jsonl", [codexTokenCount(timestamp: "2026-12-29T10:30:00Z", primary: used(7))], age: 5_400)
    watcher.readsUsageLimits = true
    try watcher.scan()
    try expect(watcher.usageLimits?.windows.first?.usedPercentage, equals: 100, "it looks back once, not on every tick")
}

// MARK: - Claude Code

private struct ClaudeUsageFixture {
    let root: URL
    let limits: ClaudeUsageLimits

    var directory: URL { root.appendingPathComponent("moonglade/usage", isDirectory: true) }
    var file: URL { directory.appendingPathComponent("claude.json") }

    init() throws {
        root = try usageTemporaryRoot()
        limits = ClaudeUsageLimits(moongladeDirectoryURL: root.appendingPathComponent("moonglade", isDirectory: true))
    }

    /// What `moonglade claude-limits` does with its stdin, which is a file here.
    func record(_ input: String, now: Date = usageNow) throws {
        let inputURL = root.appendingPathComponent("stdin")
        try Data(input.utf8).write(to: inputURL)
        let handle = try FileHandle(forReadingFrom: inputURL)
        defer { try? handle.close() }
        limits.record(statusLineFrom: handle, now: now)
        try expect(try handle.read(upToCount: 1) ?? Data(), equals: Data(), "the input is always read to its end")
    }

    /// A run of `session`'s status line, `after` seconds from `usageNow`, that
    /// says `used` of the 5-hour window, or nothing about it.
    func record(session: String, used: Int?, resetsAt: Int = 1_798_554_600, after: TimeInterval) throws {
        let window = used.map { #"{"used_percentage":\#($0),"resets_at":\#(resetsAt)}"# }
        try record(claudeStatusLine(session: session, fiveHour: window ?? "null"), now: usageNow.addingTimeInterval(after))
    }

    /// The 5-hour figure that counts, and how long after `usageNow` it was new.
    var fiveHour: String {
        guard let latest = limits.latest(), let window = latest.windows.first(where: { $0.period == .fiveHours }) else {
            return "none"
        }
        return "\(Int(window.usedPercentage))% at \(Int(latest.observedAt.timeIntervalSince(usageNow)))"
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private func claudeStatusLine(
    session: String = "synthetic-session",
    fiveHour: String = #"{"used_percentage":93.5,"resets_at":1798554600}"#,
    sevenDay: String = #"{"used_percentage":41.2,"resets_at":1799000000}"#
) -> String {
    #"{"session_id":"\#(session)","session_name":"synthetic-name","transcript_path":"/nonexistent/transcript.jsonl","cwd":"/tmp/synthetic-project","model":{"id":"synthetic-model"},"cost":{"total_cost_usd":1.5},"rate_limits":{"five_hour":\#(fiveHour),"seven_day":\#(sevenDay)}}"#
}

func testClaudeUsageLimitsAreKeptOnlyWhileTheSettingIsOn() throws {
    let fixture = try ClaudeUsageFixture()
    defer { fixture.remove() }
    try fixture.record(claudeStatusLine())
    try expect(FileManager.default.fileExists(atPath: fixture.directory.path), equals: false,
               "with the setting off the command leaves nothing behind")

    try fixture.limits.startKeeping()
    try expect(fixture.limits.latest(), equals: nil, "nothing reported yet")
    try fixture.record(claudeStatusLine())
    try expect(fixture.limits.latest(), equals: UsageLimitReport(tool: .claude, observedAt: usageNow, windows: [
        UsageLimitWindow(period: .fiveHours, usedPercentage: 93.5, resetsAt: Date(timeIntervalSince1970: 1_798_554_600)),
        UsageLimitWindow(period: .week, usedPercentage: 41.2, resetsAt: Date(timeIntervalSince1970: 1_799_000_000)),
    ]), "what the status line said")
    try fixture.limits.startKeeping()
    try expect(fixture.limits.latest() != nil, equals: true, "a relaunch keeps it")

    fixture.limits.stopKeeping()
    try expect(FileManager.default.fileExists(atPath: fixture.directory.path), equals: false, "turning it off removes it")
    try fixture.record(claudeStatusLine())
    try expect(FileManager.default.fileExists(atPath: fixture.directory.path), equals: false, "and it stays removed")
}

func testClaudeUsageLimitsKeepNothingButTheFigures() throws {
    let fixture = try ClaudeUsageFixture()
    defer { fixture.remove() }
    try fixture.limits.startKeeping()
    try fixture.record(claudeStatusLine())

    let stored = try JSONSerialization.jsonObject(with: try Data(contentsOf: fixture.file)) as? NSDictionary
    let windows: NSArray = [
        ["period": "five_hour", "used_percentage": 93.5, "resets_at": 1_798_554_600],
        ["period": "seven_day", "used_percentage": 41.2, "resets_at": 1_799_000_000],
    ]
    // The start of the SHA-256 of "synthetic-session".
    let kept: NSDictionary = [
        "latest": ["tool": "claude", "observed_at": 1_798_545_600, "windows": windows],
        "sessions": [["fingerprint": "c8462315c9a7e5a4", "windows": windows]],
    ]
    try expect(stored, equals: kept, "no session ID, name, path, model or cost")
    for (url, mode) in [(fixture.directory, 0o700), (fixture.file, 0o600)] {
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        try expect(permissions?.intValue, equals: mode, "\(url.lastPathComponent) is private")
    }
    try expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path), equals: ["claude.json"],
               "one file, and no temporary one")
}

/// The status line runs on timers, mode changes and an expiring cache too, and
/// then repeats what the session's last answer said.
func testAClaudeSessionThatRepeatsItselfBringsNoNews() throws {
    let fixture = try ClaudeUsageFixture()
    defer { fixture.remove() }
    try fixture.limits.startKeeping()
    try fixture.record(session: "idle", used: 40, after: 0)
    try fixture.record(session: "busy", used: 95, after: 3_600)
    try fixture.record(session: "idle", used: 40, after: 3_660)
    try expect(fixture.fiveHour, equals: "95% at 3600", "an idle session does not hide the busy one's figure")
    try fixture.record(session: "idle", used: nil, after: 3_720)
    try expect(fixture.fiveHour, equals: "95% at 3600", "nor when it leaves out a window")

    try fixture.record(session: "busy", used: 95, after: 7_200)
    let line = usageLines(try fixture.limits.latest().unwrap(or: "nothing kept"), at: usageNow.addingTimeInterval(7_200))
    try expect(line, equals: ["Claude Code: 5% of the 5-hour limit left, resets at 14:30, reported 1h ago"],
               "an equal figure keeps its age")
    try fixture.record(session: "busy", used: 96, after: 7_260)
    try expect(fixture.fiveHour, equals: "96% at 7260", "the next answer is news")
}

func testALowerClaudeFigureCountsOnceASessionHasMoved() throws {
    let fixture = try ClaudeUsageFixture()
    defer { fixture.remove() }
    try fixture.limits.startKeeping()
    try fixture.record(session: "a", used: 95, after: 0)
    // After /clear, a session has a new ID and its old figures.
    try fixture.record(session: "b", used: 40, after: 60)
    try expect(fixture.fiveHour, equals: "95% at 0", "the first run of a session may be repeating an old figure")
    try fixture.record(session: "b", used: 41, after: 120)
    try expect(fixture.fiveHour, equals: "41% at 120", "but not once it moves: the plan was upgraded, or its limit reset")
    try fixture.record(session: "a", used: 95, after: 180)
    try expect(fixture.fiveHour, equals: "41% at 120", "the old figure does not come back")

    try fixture.record(session: "c", used: 60, after: 240)
    try expect(fixture.fiveHour, equals: "60% at 240", "a first run that says more is news")
    try fixture.record(session: "d", used: 1, resetsAt: 1_798_560_000, after: 300)
    try expect(fixture.fiveHour, equals: "1% at 300", "and so is one about a window that resets later")
}

func testASetBackClockDoesNotHideARepeatedClaudeFigure() throws {
    let fixture = try ClaudeUsageFixture()
    defer { fixture.remove() }
    try fixture.limits.startKeeping()
    try fixture.record(session: "idle", used: 40, after: 3_000)
    try fixture.record(session: "busy", used: 95, after: 3_600)
    // The clock goes back an hour, and what was kept is dated ahead of it.
    try fixture.record(session: "busy", used: 95, after: 0)
    try expect(fixture.fiveHour, equals: "95% at 0", "a repeated figure counts from now")
    try fixture.record(session: "busy", used: 95, after: 60)
    try expect(fixture.fiveHour, equals: "95% at 0", "and only once")

    try fixture.record(session: "busy", used: 96, after: 3_600)
    try fixture.record(session: "idle", used: 40, after: 120)
    try expect(fixture.fiveHour, equals: "96% at 120", "an idle session does not put its own figure in its place")
}

func testClaudeUsageLimitsRememberABoundedNumberOfSessions() throws {
    let fixture = try ClaudeUsageFixture()
    defer { fixture.remove() }
    try fixture.limits.startKeeping()
    for index in 1...80 {
        try fixture.record(session: "session-\(index)", used: index, after: TimeInterval(index))
    }
    try expect(fixture.fiveHour, equals: "80% at 80", "the last one still counts")
    let kept = try JSONSerialization.jsonObject(with: try Data(contentsOf: fixture.file)) as? [String: Any]
    let remembered = (kept?["sessions"] as? [[String: Any]])?.compactMap {
        ($0["windows"] as? [[String: Any]])?.first?["used_percentage"] as? Int
    }
    try expect(remembered, equals: Array(49...80), "the 32 newest are the ones remembered")
    try fixture.record(session: "session-1", used: 1, after: 100)
    try fixture.record(session: "session-79", used: 79, after: 100)
    try expect(fixture.fiveHour, equals: "80% at 80", "forgotten or not, an old session brings no news")
    let size = try FileManager.default.attributesOfItem(atPath: fixture.file.path)[.size] as? NSNumber
    try expect((size?.intValue ?? 0) < 8_192, equals: true, "the file stays small: \(size?.intValue ?? 0) bytes")
}

func testTheClaudeStatusLineIsUntrustedInput() throws {
    let fixture = try ClaudeUsageFixture()
    defer { fixture.remove() }
    try fixture.limits.startKeeping()
    try fixture.record(claudeStatusLine())
    let kept = fixture.limits.latest()
    let unusable = [
        "", "not json", "[]", "{}", #"{"rate_limits":null}"#, #"{"rate_limits":{}}"#, #"{"rate_limits":"94%"}"#,
        #"{"rate_limits":{"spend_limit":{"used_percentage":99,"resets_at":1798554600}}}"#,
        claudeStatusLine(fiveHour: "null", sevenDay: #"{"used_percentage":"41","resets_at":1799000000}"#),
        claudeStatusLine() + String(repeating: " ", count: 2 * 1_048_576),
    ]
    for input in unusable {
        try fixture.record(input, now: usageNow.addingTimeInterval(60))
        try expect(fixture.limits.latest(), equals: kept, "unusable input changes nothing: \(input.prefix(80))")
    }
    try fixture.record(claudeStatusLine(
        fiveHour: #"{"used_percentage":94}"#, sevenDay: #"{"used_percentage":42,"resets_at":1799000000}"#
    ), now: usageNow.addingTimeInterval(60))
    try expect(fixture.limits.latest()?.windows.map(\.period), equals: [.week], "one bad window does not take the other")

    for damaged in ["not json", #"{"latest":{"tool":"codex","observed_at":1798545600,"windows":[]},"sessions":[]}"#] {
        try Data(damaged.utf8).write(to: fixture.file)
        try expect(fixture.limits.latest(), equals: nil, "a damaged file reads as nothing: \(damaged)")
    }
    try fixture.record(claudeStatusLine())
    try expect(fixture.limits.latest() != nil, equals: true, "and is replaced")
}

func testClaudeUsageLimitsStayInTheirOwnDirectory() throws {
    let fixture = try ClaudeUsageFixture()
    defer { fixture.remove() }
    let outside = fixture.root.appendingPathComponent("outside", isDirectory: true)
    try FileManager.default.createDirectory(
        at: outside, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
    )
    try FileManager.default.createDirectory(
        at: fixture.directory.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try FileManager.default.createSymbolicLink(at: fixture.directory, withDestinationURL: outside)
    do {
        try fixture.limits.startKeeping()
        throw TestFailure.expectation("a linked directory was accepted")
    } catch let error as POSIXError {
        try expect(error.code, equals: .ENOTDIR, "a linked directory is refused")
    }
    try fixture.record(claudeStatusLine())
    try expect(try FileManager.default.contentsOfDirectory(atPath: outside.path), equals: [], "nothing written through it")
    fixture.limits.stopKeeping()
    try expect(FileManager.default.fileExists(atPath: outside.path), equals: true, "removing the link spares its target")

    try fixture.limits.startKeeping()
    try fixture.record(claudeStatusLine())
    // Everything about the target is right but its place.
    let target = outside.appendingPathComponent("target.json")
    try FileManager.default.moveItem(at: fixture.file, to: target)
    let content = try Data(contentsOf: target)
    try FileManager.default.createSymbolicLink(at: fixture.file, withDestinationURL: target)
    try expect(fixture.limits.latest(), equals: nil, "a linked file is not read")
    try fixture.record(session: "another", used: 99, after: 60)
    try expect(try Data(contentsOf: target), equals: content, "nor written through")
    try expect(fixture.fiveHour, equals: "99% at 60", "a run replaces it with a file")
}

func testClaudeUsageLimitsNeedAPrivateDirectory() throws {
    let fixture = try ClaudeUsageFixture()
    defer { fixture.remove() }
    try FileManager.default.createDirectory(
        at: fixture.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755]
    )
    do {
        try fixture.limits.startKeeping()
        throw TestFailure.expectation("a directory others can read was accepted")
    } catch is POSIXError {}
    try fixture.record(claudeStatusLine())
    try expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path), equals: [],
               "nothing is written where others can read it")
}

/// A run that is writing can make the deletion fail; here a file nobody can
/// delete does.
func testTurningClaudeUsageLimitsOffHoldsWhenDeletingFails() throws {
    let fixture = try ClaudeUsageFixture()
    defer { fixture.remove() }
    try fixture.limits.startKeeping()
    try fixture.record(claudeStatusLine())
    try expect(chflags(fixture.file.path, UInt32(UF_IMMUTABLE)), equals: 0, "the file cannot be deleted")
    fixture.limits.stopKeeping()
    try expect(FileManager.default.fileExists(atPath: fixture.directory.path), equals: false, "the switch is off anyway")
    try fixture.record(claudeStatusLine())
    try expect(fixture.limits.latest(), equals: nil, "so later runs keep nothing")

    let moonglade = fixture.directory.deletingLastPathComponent()
    let left = try FileManager.default.subpathsOfDirectory(atPath: moonglade.path).first { $0.hasSuffix("claude.json") }
        .unwrap(or: "the file is gone without being deletable")
    try expect(chflags(moonglade.appendingPathComponent(left).path, 0), equals: 0, "it can be deleted again")
    fixture.limits.stopKeeping()
    try expect(try FileManager.default.contentsOfDirectory(atPath: moonglade.path), equals: [], "the next launch clears it")
}

/// Claude Code cancels a status line that is still running when the next one
/// is due, which can end the command between writing its file and renaming it.
func testClaudeUsageLimitsClearWhatACancelledRunLeft() throws {
    let fixture = try ClaudeUsageFixture()
    defer { fixture.remove() }
    try fixture.limits.startKeeping()
    try fixture.record(claudeStatusLine())
    try Data().write(to: fixture.directory.appendingPathComponent(".\(UUID().uuidString).tmp"))
    try fixture.limits.startKeeping()
    try expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path), equals: ["claude.json"],
               "only the figures are left")
}

func testClaudeLimitsCommandIsListedAndTakesNoArguments() throws {
    try expect(try CLICommand.parse(arguments: ["claude-limits"]), equals: .claudeLimits, "the command")
    try expect(CLICommand.usage.contains("claude-limits"), equals: true, "people chain it, so usage lists it")
    do {
        _ = try CLICommand.parse(arguments: ["claude-limits", "extra"])
        throw TestFailure.expectation("an extra argument was accepted")
    } catch CLIError.invalidArguments {}
}

/// Starts the built `moonglade claude-limits` in a home of its own. Foundation
/// takes the home directory from CFFIXED_USER_HOME; HOME alone would leave the
/// command in the real one. `swift build` builds the command, and running the
/// tests does not, so after a change to it build first.
private func startClaudeLimitsCommand(home: URL, input: String) throws -> (Process, output: Pipe) {
    let command = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        .appendingPathComponent("moonglade")
    guard FileManager.default.isExecutableFile(atPath: command.path) else {
        throw TestFailure.expectation("\(command.path) is missing: run swift build first")
    }
    let inputURL = home.appendingPathComponent(UUID().uuidString)
    try Data(input.utf8).write(to: inputURL)
    let output = Pipe()
    let process = Process()
    process.executableURL = command
    process.arguments = ["claude-limits"]
    process.environment = ["HOME": home.path, "CFFIXED_USER_HOME": home.path]
    process.standardInput = try FileHandle(forReadingFrom: inputURL)
    process.standardOutput = output
    process.standardError = output
    try process.run()
    return (process, output)
}

func testClaudeLimitsCommandKeepsTheFiguresInSilence() throws {
    let home = try usageTemporaryRoot()
    defer { try? FileManager.default.removeItem(at: home) }
    let moonglade = home.appendingPathComponent(".moonglade", isDirectory: true)
    let limits = ClaudeUsageLimits(moongladeDirectoryURL: moonglade)
    func run(_ input: String) throws {
        let (process, output) = try startClaudeLimitsCommand(home: home, input: input)
        try waitForTestProcess(process, timeout: 10)
        try expect(process.terminationStatus, equals: 0, "a status line never fails because of it: \(input.prefix(40))")
        try expect(output.fileHandleForReading.readDataToEndOfFile(), equals: Data(), "nor shows anything from it")
    }

    try run(claudeStatusLine())
    try expect(FileManager.default.fileExists(atPath: moonglade.path), equals: false, "with the setting off it keeps nothing")
    try limits.startKeeping()
    for input in ["", "not json", String(repeating: " ", count: 2 * 1_048_576)] { try run(input) }
    try expect(limits.latest(), equals: nil, "unusable input keeps nothing")
    try run(claudeStatusLine())
    try expect(limits.latest()?.windows.map(\.usedPercentage), equals: [93.5, 41.2], "with it on, the figures")
}

func testConcurrentClaudeStatusLinesLoseNoFigures() throws {
    let home = try usageTemporaryRoot()
    defer { try? FileManager.default.removeItem(at: home) }
    let limits = ClaudeUsageLimits(moongladeDirectoryURL: home.appendingPathComponent(".moonglade", isDirectory: true))
    let resetsAt = Int(Date().timeIntervalSince1970) + 3_600
    // Each is a session's first run, so the highest counts in any order.
    for round in 1...10 {
        limits.stopKeeping()
        try limits.startKeeping()
        let runs = try (90...97).map { used in
            try startClaudeLimitsCommand(home: home, input: claudeStatusLine(
                session: "\(used)", fiveHour: #"{"used_percentage":\#(used),"resets_at":\#(resetsAt)}"#
            )).0
        }
        for process in runs { try waitForTestProcess(process, timeout: 10) }
        try expect(limits.latest()?.windows.first?.usedPercentage, equals: 97, "no run undoes another, round \(round)")
    }
}

func testAClaudeStatusLineNeverWaitsLongForAnother() throws {
    let fixture = try ClaudeUsageFixture()
    defer { fixture.remove() }
    try fixture.limits.startKeeping()
    // A run that hangs with the lock, such as one stopped with its terminal.
    let hung = Darwin.open(fixture.directory.path, O_RDONLY)
    defer { Darwin.close(hung) }
    try expect(flock(hung, LOCK_EX | LOCK_NB), equals: 0, "the lock is taken")

    let startedAt = Date()
    try fixture.record(session: "a", used: 95, after: 0)
    try expect(Date().timeIntervalSince(startedAt) < 1, equals: true, "it gives up soon")
    try expect(fixture.fiveHour, equals: "none", "without writing over the other")
    try expect(flock(hung, LOCK_UN), equals: 0, "the lock is released")
    try fixture.record(session: "a", used: 95, after: 5)
    try expect(fixture.fiveHour, equals: "95% at 5", "the session's next run brings the figures")
}

// MARK: - Observation

private final class UsageReportLog: @unchecked Sendable {
    var latest: [UsageLimitReport]?
    var deliveries = 0
}

func testObservationDeliversUsageLimitsOnlyWhileTheSettingIsOn() throws {
    let fixture = try ClaudeUsageFixture()
    defer { fixture.remove() }
    let rollouts = fixture.root.appendingPathComponent("codex", isDirectory: true)
    try FileManager.default.createDirectory(at: rollouts, withIntermediateDirectories: true)
    let now = Date()
    let resetsAt = Int(now.timeIntervalSince1970) + 3_600
    let window = #"{"used_percent":95,"window_minutes":300,"resets_at":\#(resetsAt)}"#
    try Data((codexTokenCount(timestamp: now.ISO8601Format(), primary: window) + "\n").utf8)
        .write(to: rollouts.appendingPathComponent("rollout.jsonl"))
    let scheduler = ObservationScheduler(
        repository: StateRepository(directoryURL: fixture.root.appendingPathComponent("state", isDirectory: true)),
        processScanner: CountingProcessScanner([DetectedAgentProcess(
            tool: .codex, processID: getpid(), processIdentity: SystemProcessScanner.processIdentity(of: getpid()),
            cwd: "/tmp/usage-project", terminal: TerminalContext()
        )]),
        codexSessionsDirectoryURL: rollouts,
        convoyRunsDirectoryURL: fixture.root.appendingPathComponent("convoy"),
        claudeUsageLimits: fixture.limits,
        debounceInterval: 0.01
    )
    defer { scheduler.stop(); scheduler.waitUntilIdle() }
    let log = UsageReportLog()
    scheduler.onUsageLimitReports = {
        log.latest = $0
        log.deliveries += 1
    }
    func observe() {
        scheduler.requestTick()
        scheduler.waitUntilIdle()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    scheduler.setReadsUsageLimits(true)
    observe()
    try expect(log.latest?.map(\.tool), equals: [.codex], "Codex's own rollouts")
    try fixture.record(claudeStatusLine(fiveHour: #"{"used_percentage":97,"resets_at":\#(resetsAt)}"#), now: now)
    observe()
    try expect(log.latest?.map(\.tool), equals: [.claude, .codex], "and what the status line left")
    observe()
    try expect(log.deliveries, equals: 2, "a tick that reads nothing new delivers nothing")

    scheduler.setReadsUsageLimits(false)
    observe()
    try expect(log.latest, equals: [], "turning it off takes the lines away")
    try expect(FileManager.default.fileExists(atPath: fixture.directory.path), equals: false, "and what was kept")
}

// MARK: - The menu and the demo

func testUsageLimitLinesTakeTheirRoomFromTheList() throws {
    let layout = NotchLayout(
        screenMinX: 0, screenWidth: 1_512, screenMaxY: 982, screenHeight: 982,
        safeAreaTop: 38, leftNotchEdgeX: 666, rightNotchEdgeX: 846
    )
    let available = layout.maximumSessionListHeight
    try expect(SessionMenuLayout.maximumListHeight(within: available, usageLimitLineCount: 0), equals: available,
               "without a line the list keeps all of it")
    // The card's stack puts its spacing between the list and the lines.
    try expect(SessionMenuLayout.usageLimitsHeight(lineCount: 2),
               equals: SessionMenuLayout.cardStackSpacing + 2 * SessionMenuLayout.usageLimitLineHeight, "two lines")
    let list = SessionMenuLayout.maximumListHeight(within: available, usageLimitLineCount: 2)
    try expect(list + SessionMenuLayout.usageLimitsHeight(lineCount: 2), equals: available,
               "with two, the tallest card still fits the window")
    try expect(SessionMenuLayout.maximumListHeight(within: 40, usageLimitLineCount: 2),
               equals: SessionMenuLayout.sessionRowHeight, "a row always fits")
}

func testDemoLimitsVariantIsSeparateFromTheCaptureDemo() throws {
    let limits = ["MOONGLADE_DEMO": "limits"]
    try expect(DemoWorkspace.isEnabled(in: limits), equals: true, "it is a demo")
    try expect(DemoWorkspace.showsUsageLimits(in: limits), equals: true, "with plan limits")
    try expect(DemoWorkspace.showsPermissionRequests(in: limits), equals: false, "and no requests")
    for other in ["1", "permissions"] {
        try expect(DemoWorkspace.showsUsageLimits(in: ["MOONGLADE_DEMO": other]), equals: false,
                   "the \(other) demo is unchanged")
    }
    let root = try usageTemporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let sessions = try DemoWorkspace(rootURL: root).seed(now: usageNow)
    try expect(
        UsageLimitWarning.warnings(from: DemoWorkspace.usageLimitReports(now: usageNow), for: sessions, at: usageNow)
            .map(\.tool),
        equals: [.claude, .codex], "a line for each"
    )
}
