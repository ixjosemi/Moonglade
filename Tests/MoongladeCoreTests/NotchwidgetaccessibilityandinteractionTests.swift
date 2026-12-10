import Foundation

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
