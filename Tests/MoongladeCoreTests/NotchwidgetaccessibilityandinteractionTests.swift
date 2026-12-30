import Foundation
import Observation

import MoongladeCore

// MARK: - Status vocabulary and accessibility

func testSessionStatusMapsOntoTheBarVocabulary() throws {
    try expect(SessionStatus.working.summaryKind, equals: .running, "working reads as running")
    try expect(SessionStatus.idle.summaryKind, equals: .waiting, "idle reads as waiting")
    try expect(SessionStatus.needsAttention.summaryKind, equals: .blocked, "attention reads as blocked")
    try expect(SessionStatus.ended.summaryKind, equals: nil, "an ended session has no place in the bar")
}

func testBlockedIndicatorGainsAGlyphWhenColourCannotCarryIt() throws {
    let blocked = SessionStatusSummary.StatusEntry.Kind.blocked
    try expect(
        blocked.indicatorStyle(differentiatingWithoutColor: false),
        equals: .redDot,
        "colour alone marks a blocked session by default"
    )
    try expect(
        blocked.indicatorStyle(differentiatingWithoutColor: true),
        equals: .attentionGlyph,
        "Differentiate Without Color gives blocked its own shape"
    )
    try expect(
        SessionStatusSummary.StatusEntry.Kind.waiting.indicatorStyle(differentiatingWithoutColor: true),
        equals: .greenDot,
        "waiting keeps the plain dot, so the two no longer share a shape"
    )
}

func testStatusSummaryAccessibilityLabelSpeaksEveryVisibleCount() throws {
    let sessions = [
        try AgentSession.decode(from: validStateJSON(sessionID: "a", status: "working")),
        try AgentSession.decode(from: validStateJSON(sessionID: "b", status: "working")),
        try AgentSession.decode(from: validStateJSON(sessionID: "c", status: "needs_attention")),
    ]

    try expect(
        SessionStatusSummary(sessions: sessions).accessibilityLabel,
        equals: "2 running, 1 blocked",
        "the bar announces the counts it draws, zero counts omitted"
    )
    try expect(
        SessionStatusSummary(sessions: []).accessibilityLabel,
        equals: "No active agents",
        "the quiet bar announces the idle mark"
    )
}

func testSessionRowAccessibilityLabelNamesToolTitleStatusAndElapsedTime() throws {
    try expect(
        SessionAccessibility.rowLabel(
            tool: .claude,
            title: "my-repo",
            status: .blocked,
            elapsed: "5m"
        ),
        equals: "Claude Code, my-repo, blocked, 5m",
        "the focus button carries the row's whole identity"
    )
}

func testEveryAgentToolHasASpokenName() throws {
    for tool in AgentTool.allCases {
        try expect(tool.displayName.isEmpty, equals: false, "\(tool) has a spoken name")
    }
    try expect(AgentTool.opencode.displayName, equals: "OpenCode", "brand capitalisation")
}

// MARK: - Menu visibility

func testHoverExpansionWaitsForItsDelayAndSchedulesOnce() throws {
    var visibility = NotchMenuVisibility()

    try expect(
        visibility.reduce(.hoverExpansionRequested),
        equals: [.scheduleExpansion],
        "hovering the bar schedules the expansion"
    )
    try expect(
        visibility.reduce(.hoverExpansionRequested),
        equals: [],
        "a second sample while one is pending schedules nothing"
    )
    try expect(visibility.isExpanded, equals: false, "nothing opens before the delay")
    _ = visibility.reduce(.expansionDelayElapsed)
    try expect(visibility.isExpanded, equals: true, "the delay opens the menu")
}

func testAHoverExpansionThatFiresAfterThePointerLeftDoesNotOpen() throws {
    var visibility = NotchMenuVisibility()
    _ = visibility.reduce(.pointerEntered)
    _ = visibility.reduce(.hoverExpansionRequested)

    let effects = visibility.reduce(.pointerExited)
    _ = visibility.reduce(.expansionDelayElapsed)

    try expect(effects.contains(.cancelExpansion), equals: true, "leaving cancels the pending expansion")
    try expect(visibility.isExpanded, equals: false, "a late delay cannot open the menu")
}

func testLeavingTheOpenMenuCollapsesItAfterTheDelay() throws {
    var visibility = NotchMenuVisibility()
    _ = visibility.reduce(.opened)
    _ = visibility.reduce(.pointerEntered)

    let effects = visibility.reduce(.pointerExited)
    try expect(effects.contains(.scheduleCollapse), equals: true, "leaving schedules the collapse")
    try expect(visibility.isExpanded, equals: true, "the menu waits out the delay")
    _ = visibility.reduce(.collapseDelayElapsed)
    try expect(visibility.isExpanded, equals: false, "the delay closes the menu")
}

func testReturningBeforeTheCollapseDelayKeepsTheMenuOpen() throws {
    var visibility = NotchMenuVisibility()
    _ = visibility.reduce(.opened)
    _ = visibility.reduce(.pointerExited)

    try expect(
        visibility.reduce(.pointerEntered),
        equals: [.cancelCollapse],
        "coming back cancels the pending collapse"
    )
    _ = visibility.reduce(.collapseDelayElapsed)
    try expect(visibility.isExpanded, equals: true, "a cancelled collapse that fires anyway is ignored")
}

func testAnOpenRowInteractionHoldsTheMenuUntilItIsReleased() throws {
    var visibility = NotchMenuVisibility()
    _ = visibility.reduce(.opened)
    _ = visibility.reduce(.pointerEntered)
    _ = visibility.reduce(.rowInteractionChanged(isActive: true))

    try expect(
        visibility.reduce(.pointerExited).contains(.scheduleCollapse),
        equals: false,
        "leaving while a row's actions are open does not schedule a collapse"
    )
    try expect(
        visibility.reduce(.rowInteractionChanged(isActive: false)),
        equals: [.settleAfterPointerRefresh],
        "releasing the lock re-reads the pointer before deciding"
    )
    try expect(
        visibility.reduce(.detachedInteractionSettled).contains(.scheduleCollapse),
        equals: true,
        "a pointer found outside then collapses the menu"
    )
}

func testALockTakenAfterTheCollapseWasScheduledCancelsIt() throws {
    var visibility = NotchMenuVisibility()
    _ = visibility.reduce(.opened)
    _ = visibility.reduce(.pointerExited)

    try expect(
        visibility.reduce(.rowInteractionChanged(isActive: true)),
        equals: [.cancelCollapse],
        "taking the lock cancels the pending collapse"
    )
    try expect(visibility.isCollapsePending, equals: false, "no collapse is left pending")
    _ = visibility.reduce(.collapseDelayElapsed)
    try expect(visibility.isExpanded, equals: true, "a cancelled collapse that fires anyway is ignored")
}

func testMenuTrackingHoldsTheMenuAndNeverCountsBelowZero() throws {
    var visibility = NotchMenuVisibility()
    _ = visibility.reduce(.opened)
    _ = visibility.reduce(.menuTrackingBegan)

    try expect(
        visibility.reduce(.pointerExited).contains(.scheduleCollapse),
        equals: false,
        "an open NSMenu keeps the panel open"
    )
    try expect(
        visibility.reduce(.menuTrackingEnded),
        equals: [.settleAfterPointerRefresh],
        "closing the menu re-reads the pointer"
    )
    _ = visibility.reduce(.menuTrackingEnded)
    try expect(visibility.openMenuTrackingCount, equals: 0, "an unmatched end cannot go negative")
    try expect(
        visibility.reduce(.detachedInteractionSettled).contains(.scheduleCollapse),
        equals: true,
        "with no menu left the exit collapses"
    )
}

func testOpeningAndDismissingCancelPendingWork() throws {
    var visibility = NotchMenuVisibility()
    _ = visibility.reduce(.hoverExpansionRequested)

    try expect(
        visibility.reduce(.opened),
        equals: [.cancelExpansion, .cancelCollapse],
        "a click opens at once and drops the hover timer"
    )
    _ = visibility.reduce(.pointerExited)
    try expect(
        visibility.reduce(.dismissed),
        equals: [.cancelExpansion, .cancelCollapse],
        "dismissing drops the pending collapse"
    )
    try expect(visibility.isExpanded, equals: false, "dismissed")
}

// MARK: - Inline actions selection

func testSessionActionsSelectionOpensOneRowAtATime() throws {
    var selection = SessionActionsSelection()

    selection.toggle("a")
    try expect(selection.sessionID, equals: "a", "the chevron opens its row")
    selection.toggle("b")
    try expect(selection.sessionID, equals: "b", "opening another row closes the first")
    selection.toggle("b")
    try expect(selection.sessionID, equals: nil, "the same chevron closes its row")
}

func testSessionActionsSelectionReleasesARowWhoseSessionLeft() throws {
    var selection = SessionActionsSelection()
    selection.toggle("a")

    try expect(
        selection.reconcile(liveSessionIDs: ["a", "b"]),
        equals: false,
        "a live session keeps its open actions"
    )
    try expect(selection.sessionID, equals: "a", "still open")
    try expect(
        selection.reconcile(liveSessionIDs: ["b"]),
        equals: true,
        "a departed session releases the row and its interaction lock"
    )
    try expect(selection.sessionID, equals: nil, "nothing stays open for a missing row")
    try expect(
        selection.reconcile(liveSessionIDs: []),
        equals: false,
        "nothing open, nothing to release"
    )
}

// MARK: - Session action failures

func testFocusFailuresReadAsSomethingTheUserCanActOn() throws {
    let messages: [(any Error, String)] = [
        (FocusError.sessionUnavailable, "This session has already ended."),
        (FocusError.missingHost, "Moonglade does not know which app runs this session."),
        (
            FocusError.paneWithoutHost,
            "Selected this session's pane, but Moonglade does not know which app shows it."
        ),
        (FocusError.tmuxHasNoClient, "No window is attached to this session's tmux server."),
        (FocusError.hostNotRaised("Goatty"), "Could not bring Goatty to the front."),
        (FocusError.commandFailed("/opt/homebrew/bin/herdr", 1), "Could not open this session."),
        (CocoaError(.fileReadNoPermission), "Could not open this session."),
    ]
    for (error, message) in messages {
        try expect(SessionActionMessage.focusFailure(error), equals: message, "\(error)")
    }
}

func testRaisingTheAppAloneNeverReadsAsHavingFoundTheSession() throws {
    let host = hostApp("Ghostty", "com.mitchellh.ghostty", pid: 900)
    func message(_ failure: (any Error)?) -> String? {
        SessionActionMessage.focusResult(.raised(host, failure: failure))
    }
    let hint = " If this keeps happening, check Moonglade in System Settings › Privacy & Security › Automation."

    try expect(SessionActionMessage.focusResult(.selected), equals: nil, "a selected session closes the menu")
    try expect(message(nil), equals: nil, "so does an app that offers nothing more")
    try expect(
        message(FocusError.commandFailed("/opt/homebrew/bin/tmux", 1)),
        equals: "Opened Ghostty, but could not find this session in it.",
        "a failure outside AppleScript never mentions the Automation permission"
    )
    try expect(
        message(FocusError.commandTimedOut("/usr/bin/osascript")),
        equals: "Opened Ghostty, but could not find this session in it." + hint,
        "a script that waited on the permission dialog mentions it"
    )
}

/// A focus script's own `error "…"` exits osascript with status 1, exactly as
/// a refused Automation grant does, and stderr is not kept to tell them apart.
func testAFailingFocusScriptIsNotBlamedOnTheAutomationPermission() throws {
    let scriptError = try runFailingAppleScript(
        #"error "Moonglade could not uniquely identify the Ghostty terminal""#
    )
    let host = hostApp("Ghostty", "com.mitchellh.ghostty", pid: 900)
    let message = try SessionActionMessage.focusResult(.raised(host, failure: scriptError))
        .unwrap(or: "a failed script closed the menu")

    try expect(
        message.hasPrefix("Opened Ghostty, but could not find this session in it."),
        equals: true,
        "a script error still says what failed"
    )
    try expect(
        message.contains("If this keeps happening"),
        equals: true,
        "the Automation permission is offered as a possibility, not the diagnosis"
    )
}

private func runFailingAppleScript(_ source: String) throws -> FocusError {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = ["-e", source]
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus != 0 else {
        throw TestFailure.expectation("the AppleScript error did not fail osascript")
    }
    return .commandFailed("/usr/bin/osascript", process.terminationStatus)
}

// MARK: - Status summary publication

/// Observation calls `onChange` from a `@Sendable` closure, so the flag it
/// raises cannot be a captured `var`.
private final class SummaryObservationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var observed = false

    func recordChange() {
        lock.lock()
        defer { lock.unlock() }
        observed = true
    }

    var sawChange: Bool {
        lock.lock()
        defer { lock.unlock() }
        return observed
    }
}

private func observeStatusSummary(of store: StateStore) -> SummaryObservationProbe {
    let probe = SummaryObservationProbe()
    withObservationTracking {
        _ = store.statusSummary
    } onChange: {
        probe.recordChange()
    }
    return probe
}

private func summaryTestSession(status: SessionStatus, updatedAt seconds: TimeInterval) -> AgentSession {
    AgentSession(
        tool: .claude,
        sessionID: "summary",
        pid: getpid(),
        status: status,
        cwd: "/tmp/project",
        startedAt: Date(timeIntervalSince1970: 1_000),
        updatedAt: Date(timeIntervalSince1970: seconds),
        terminal: TerminalContext()
    )
}

func testStateStoreRepublishesTheStatusSummaryOnlyWhenTheCountsMove() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory)
    let store = StateStore(repository: repository)
    try repository.save(summaryTestSession(status: .working, updatedAt: 1_000))
    try store.reload()
    try expect(store.statusSummary.runningCount, equals: 1, "the summary follows the loaded sessions")

    // A tool call rewrites the document with a fresh timestamp: the sessions
    // change, the counts the collapsed bar draws do not.
    let busyReload = observeStatusSummary(of: store)
    try repository.save(summaryTestSession(status: .working, updatedAt: 1_060))
    try store.reload()
    try expect(busyReload.sawChange, equals: false, "working to working leaves the bar untouched")

    let statusReload = observeStatusSummary(of: store)
    try repository.save(summaryTestSession(status: .needsAttention, updatedAt: 1_120))
    try store.reload()
    try expect(statusReload.sawChange, equals: true, "a status change republishes the summary")
    try expect(store.statusSummary.blockedCount, equals: 1, "blocked is counted")
}
