import Foundation

import MoongladeCore

private func makePanelRequest(
    id: UUID = UUID(),
    sessionID: String = "s1",
    choices: [InteractionChoice] = [
        InteractionChoice(decision: .deny, label: "Deny"),
        InteractionChoice(decision: .allowOnce, label: "Allow once"),
    ]
) -> InteractionRequest {
    InteractionRequest(
        id: id,
        tool: .claude,
        sessionID: sessionID,
        fingerprint: ToolCallFingerprint(toolName: "Bash", toolInput: ["command": "ls"]),
        content: InteractionContent(
            toolName: "Bash",
            summary: "ls",
            sections: [.init(kind: .plain, text: "ls")]
        ),
        choices: choices
    )
}

private let denyChoice = InteractionChoice(decision: .deny, label: "Deny")
private let allowChoice = InteractionChoice(decision: .allowOnce, label: "Allow once")
private let shortSuggestion = InteractionChoice(decision: .suggestion(index: 0), label: "Always allow npm test")
private let cutSuggestion = InteractionChoice(
    decision: .suggestion(index: 1),
    label: "Always allow npm run…",
    fullLabel: "Always allow npm run build -- --all"
)

// MARK: - What may be pressed

func testNothingIsApprovedBeforeItsContentIsMeasured() throws {
    let request = makePanelRequest(choices: [denyChoice, allowChoice, shortSuggestion])
    try expect(
        PermissionControl.enabled(for: request, contentHeight: nil),
        equals: [.content, .choice(.deny)],
        "nobody knows yet whether all of it shows"
    )
    try expect(
        PermissionControl.enabled(for: request, contentHeight: SessionMenuLayout.maximumPermissionContentHeight),
        equals: [.content, .choice(.deny), .choice(.allowOnce), .choice(.suggestion(index: 0))],
        "all of it on screen, in display order"
    )
}

func testARequestTooLongToShowIsApprovedInTheTerminal() throws {
    let request = makePanelRequest(choices: [denyChoice, allowChoice, shortSuggestion])
    let tooTall = SessionMenuLayout.maximumPermissionContentHeight + 0.5
    try expect(request.needsTerminal(contentHeight: tooTall), equals: true, "even by half a point")
    try expect(
        PermissionControl.enabled(for: request, contentHeight: tooTall),
        equals: [.content, .choice(.deny), .terminal],
        "nothing that approves"
    )
}

func testARequestThatCanOnlyBeDeniedOffersTheTerminal() throws {
    let request = makePanelRequest(choices: [denyChoice])
    try expect(
        PermissionControl.enabled(for: request, contentHeight: 30),
        equals: [.content, .choice(.deny), .terminal],
        "its notice sends to the terminal, and the button goes there"
    )
}

/// What a button cannot show whole, the content does.
func testPermissionOptionsAButtonWouldCutAreSpelledOut() throws {
    let request = makePanelRequest(choices: [denyChoice, allowChoice, shortSuggestion, cutSuggestion])
    let spelledOut = request.spellingOutOptions { $0 == shortSuggestion.label }

    try expect(spelledOut.id, equals: request.id, "the same request")
    try expect(spelledOut.choices.map(\.label), equals: request.choices.map(\.label), "with the same buttons")
    try expect(
        spelledOut.choices.map(\.fullLabel),
        equals: [nil, nil, shortSuggestion.label, cutSuggestion.fullLabel],
        "only the options, and only those that need it"
    )
}

// MARK: - Holds

func testPermissionKeyboardAndActionsEachKeepTheMenuOpen() throws {
    let request = makePanelRequest()
    var interaction = SessionMenuInteraction()
    interaction.toggleActions("claude-s2")
    interaction.takeKeyboard(for: request.id)

    interaction.toggleActions("claude-s2")
    try expect(interaction.holdsMenuOpen, equals: true, "closing the actions leaves the request's hold")

    interaction.toggleActions("claude-s2")
    interaction.releaseKeyboard()
    try expect(interaction.holdsMenuOpen, equals: true, "releasing the keyboard leaves the actions' hold")

    interaction.toggleActions("claude-s2")
    try expect(interaction.holdsMenuOpen, equals: false, "nothing open, nothing held")
}

func testPermissionRequestAndRenameShareTheKeyboard() throws {
    let request = makePanelRequest()
    var interaction = SessionMenuInteraction()
    interaction.toggleActions("claude-s2")
    interaction.setRenaming("claude-s2", isActive: true)
    interaction.takeKeyboard(for: request.id)
    try expect(interaction.takesFocus(request.id), equals: false, "a name being typed keeps the focus")

    interaction.setRenaming("claude-s2", isActive: false)
    try expect(interaction.needsKeyboard, equals: true, "ending the rename leaves the request's keyboard")
    try expect(interaction.takesFocus(request.id), equals: true, "and hands it the focus")

    interaction.setRenaming("claude-s2", isActive: true)
    interaction.releaseKeyboard()
    try expect(interaction.needsKeyboard, equals: true, "the rename still has it")

    interaction.setRenaming("claude-s2", isActive: false)
    try expect(interaction.needsKeyboard, equals: false, "nobody needs it")
}

func testRenameEndingLateOnOneRowKeepsTheRenameOnAnother() throws {
    var interaction = SessionMenuInteraction()
    interaction.setRenaming("a", isActive: true)
    interaction.setRenaming("b", isActive: true)

    interaction.setRenaming("a", isActive: false)

    try expect(interaction.needsKeyboard, equals: true, "row b is still being renamed")
}

func testClosingTheActionsEndsTheRenameInsideThem() throws {
    var interaction = SessionMenuInteraction()
    interaction.toggleActions("a")
    interaction.setRenaming("a", isActive: true)

    interaction.toggleActions("a")

    try expect(interaction.needsKeyboard, equals: false, "the field is gone with its row's actions")
}

func testPermissionRequestThatDisappearsReleasesItsHoldAndTheKeyboard() throws {
    let request = makePanelRequest()
    var interaction = SessionMenuInteraction()
    interaction.takeKeyboard(for: request.id)

    interaction.reconcile(liveSessionIDs: ["claude-s1"], liveRequests: [])

    try expect(interaction.keyboardRequestID, equals: nil, "keyboard request forgotten")
    try expect(interaction.holdsMenuOpen, equals: false, "hold released")
    try expect(interaction.needsKeyboard, equals: false, "keyboard released")
}

func testSessionThatDisappearsReleasesItsActionsAndRename() throws {
    let request = makePanelRequest()
    var interaction = SessionMenuInteraction()
    interaction.toggleActions("gone")
    interaction.setRenaming("gone", isActive: true)
    interaction.takeKeyboard(for: request.id)

    interaction.reconcile(liveSessionIDs: ["claude-s1"], liveRequests: [request])

    try expect(interaction.actions.isExpanded, equals: false, "actions closed")
    try expect(interaction.keyboardRequestID, equals: request.id, "another session's request keeps the keyboard")
    try expect(interaction.takesFocus(request.id), equals: true, "the rename no longer competes")
}

func testASessionThatAsksShowsItsRequestInsteadOfItsActions() throws {
    let request = makePanelRequest()
    let sessions = [request.sessionRowID, "other"]
    var interaction = SessionMenuInteraction()
    interaction.toggleActions(request.sessionRowID)

    interaction.reconcile(liveSessionIDs: sessions, liveRequests: [request])
    try expect(interaction.actions.sessionID, equals: nil, "closed when the request arrives")
    try expect(interaction.holdsMenuOpen, equals: false, "and its hold released")

    interaction.toggleActions(request.sessionRowID)
    try expect(interaction.actions.sessionID, equals: nil, "not opened by a right click either")
    interaction.toggleActions("other")
    try expect(interaction.actions.sessionID, equals: "other", "another session's still open")

    interaction.reconcile(liveSessionIDs: sessions, liveRequests: [])
    interaction.toggleActions(request.sessionRowID)
    try expect(interaction.actions.sessionID, equals: request.sessionRowID, "back once it is answered")
}

func testARequestLetsANameBeingTypedFinish() throws {
    let request = makePanelRequest()
    var interaction = SessionMenuInteraction()
    interaction.toggleActions(request.sessionRowID)
    interaction.setRenaming(request.sessionRowID, isActive: true)

    interaction.reconcile(liveSessionIDs: [request.sessionRowID], liveRequests: [request])
    try expect(interaction.actions.sessionID, equals: request.sessionRowID, "the field stays")

    interaction.setRenaming(request.sessionRowID, isActive: false)
    try expect(interaction.actions.sessionID, equals: nil, "and leaves with the rename")
}

func testEscapeReleasesTheKeyboardWhicheverRequestHasIt() throws {
    var interaction = SessionMenuInteraction()
    interaction.takeKeyboard(for: UUID())

    interaction.releaseKeyboard()

    try expect(interaction.keyboardRequestID, equals: nil, "released without naming the request")
    try expect(interaction.needsKeyboard, equals: false, "keyboard released")
}

// MARK: - Misclick guard

private func arrangement(
    y: CGFloat = 0,
    sessionIDs: [String] = ["a"],
    requestIDs: [UUID] = []
) -> ApprovalClickGuard.Arrangement {
    ApprovalClickGuard.Arrangement(
        frame: CGRect(x: 0, y: y, width: 700, height: 90),
        sessionIDs: sessionIDs,
        requestIDs: requestIDs
    )
}

func testApprovalClickIsIgnoredUntilTheBlockHasStoodStill() throws {
    var clickGuard = ApprovalClickGuard()
    clickGuard.observe(arrangement())
    clickGuard.arrangementWasShown(at: 100)

    try expect(clickGuard.acceptsClick(at: 100.399), equals: false, "just appeared")
    try expect(clickGuard.acceptsClick(at: 100.401), equals: true, "settled")
}

func testApprovalClickIsIgnoredWhileTheArrangementIsNotOnScreen() throws {
    var clickGuard = ApprovalClickGuard()
    clickGuard.arrangementWasShown(at: 0)
    try expect(clickGuard.acceptsClick(at: 100), equals: false, "never laid out")

    clickGuard.observe(arrangement())
    try expect(clickGuard.acceptsClick(at: 200), equals: false, "laid out, not drawn yet")
}

func testApprovalClickGuardRestartsOnEveryKindOfShift() throws {
    let shifts: [(String, ApprovalClickGuard.Arrangement)] = [
        ("moved", arrangement(y: 52)),
        ("a session arrived", arrangement(sessionIDs: ["a", "b"])),
        ("a request arrived", arrangement(requestIDs: [UUID()])),
    ]
    for (name, shifted) in shifts {
        var clickGuard = ApprovalClickGuard()
        clickGuard.observe(arrangement())
        clickGuard.arrangementWasShown(at: 100)

        clickGuard.observe(shifted)
        clickGuard.arrangementWasShown(at: 110)

        try expect(clickGuard.acceptsClick(at: 110.2), equals: false, name)
        try expect(clickGuard.acceptsClick(at: 110.5), equals: true, "\(name), then settled")
    }
}

/// A click counts from when the button went down, and the block under it may
/// have arrived later than that.
func testApprovalClickThatBeganBeforeTheBlockSettledIsIgnored() throws {
    var clickGuard = ApprovalClickGuard()
    clickGuard.observe(arrangement())
    clickGuard.arrangementWasShown(at: 100)

    try expect(clickGuard.acceptsClick(at: 99.5), equals: false, "pressed before it appeared")
    try expect(clickGuard.acceptsClick(at: 100.15), equals: false, "pressed at once, however late it is released")
}

func testApprovalClickGuardIgnoresAnUnchangedArrangement() throws {
    var clickGuard = ApprovalClickGuard()
    clickGuard.observe(arrangement())
    clickGuard.arrangementWasShown(at: 100)

    clickGuard.observe(arrangement())
    clickGuard.arrangementWasShown(at: 110)

    try expect(clickGuard.acceptsClick(at: 110), equals: true, "a redraw in place moves nothing")
}

// MARK: - Keyboard

func testPermissionTabWrapsInBothDirections() throws {
    let controls: [PermissionControl] = [.content, .choice(.deny), .choice(.allowOnce)]
    try expect(PermissionControl.next(after: .content, in: controls, backwards: false), equals: .choice(.deny), "forward")
    try expect(PermissionControl.next(after: .choice(.allowOnce), in: controls, backwards: false), equals: .content, "past the end")
    try expect(PermissionControl.next(after: .content, in: controls, backwards: true), equals: .choice(.allowOnce), "past the start")
    try expect(PermissionControl.next(after: nil, in: controls, backwards: false), equals: .content, "from nowhere")
    try expect(PermissionControl.next(after: nil, in: [], backwards: false), equals: nil, "nothing to focus")
}

func testPermissionKeysNeverIncludeReturn() throws {
    func command(_ character: Character, shift: Bool = false, isRepeat: Bool = false) -> PermissionKeyCommand? {
        PermissionKeyCommand(character: character, hasShift: shift, isRepeat: isRepeat)
    }
    for key in ["\r", "\n", "\u{03}"] as [Character] {
        try expect(command(key), equals: nil, "Return, Enter and a line feed do nothing")
    }
    try expect(command(" "), equals: .press, "Space presses")
    try expect(command(" ", isRepeat: true), equals: .nothing, "once, however long it is held")
    try expect(command("\t"), equals: .moveFocus(backwards: false), "Tab")
    try expect(command("\t", shift: true), equals: .moveFocus(backwards: true), "Shift and Tab")
    try expect(command("\u{19}"), equals: .moveFocus(backwards: true), "Shift-Tab as a character")
    try expect(command("\u{1B}"), equals: .release, "Esc")
}

// MARK: - Layout

func testPermissionBlockIsAsTallAsWhatItAsks() throws {
    let plain = makePanelRequest()
    let suggesting = makePanelRequest(choices: [denyChoice, allowChoice, shortSuggestion, cutSuggestion])

    try expect(SessionMenuLayout.permissionBlockHeight(for: plain, contentHeight: nil), equals: 110, "one line until measured")
    try expect(SessionMenuLayout.permissionBlockHeight(for: plain, contentHeight: 71.2), equals: 152, "all of it, never a sliver less")
    try expect(SessionMenuLayout.permissionBlockHeight(for: plain, contentHeight: 900), equals: 280, "longer content is cut")
    try expect(SessionMenuLayout.permissionBlockHeight(for: suggesting, contentHeight: nil), equals: 174, "two suggestion rows")
    try expect(SessionMenuLayout.permissionBlockHeight(for: suggesting, contentHeight: 900), equals: 280, "no suggestions when it is cut")
}

func testSessionListReservesRoomForPermissionBlocks() throws {
    let first = makePanelRequest()
    let second = makePanelRequest(sessionID: "s2")
    let one = SessionMenuLayout.permissionBlocksHeight(for: [first], contentHeights: [:])
    let both = SessionMenuLayout.permissionBlocksHeight(for: [first, second], contentHeights: [second.id: 900])
    try expect(one, equals: 114, "one block and its card's margin")
    try expect(both, equals: 398, "two sessions asking, each with a card")

    try expect(
        SessionMenuLayout.sessionListHeight(sessionCount: 1, hasExpandedActions: false, permissionBlocksHeight: one),
        equals: 166,
        "row plus block"
    )
    try expect(
        SessionMenuLayout.sessionListHeight(sessionCount: 2, hasExpandedActions: false, permissionBlocksHeight: both),
        equals: 502,
        "every block whole"
    )
}

// MARK: - Spoken text

func testSessionRowLabelMentionsPendingPermissionRequests() throws {
    func label(_ count: Int) -> String {
        SessionAccessibility.rowLabel(
            tool: .claude, title: "my-repo", status: .blocked, elapsed: "5m",
            pendingPermissionRequests: count
        )
    }
    try expect(label(0), equals: "Claude Code, my-repo, blocked, 5m", "none")
    try expect(label(1), equals: "Claude Code, my-repo, blocked, 5m, 1 permission request pending", "one")
    try expect(label(3), equals: "Claude Code, my-repo, blocked, 5m, 3 permission requests pending", "several")
}

func testPermissionButtonLabelSaysActionToolAndSession() throws {
    try expect(
        SessionAccessibility.permissionButtonLabel(
            action: "Allow once",
            request: makePanelRequest(),
            sessionTitle: "my-repo"
        ),
        equals: "Allow once, Bash, ls, my-repo",
        "two commands of one session do not sound alike"
    )
}

func testPermissionDiffLinesCarryTheirSideWithoutColour() throws {
    let removed = InteractionContent.Section(kind: .removed, text: "a\n\nb")
    let added = InteractionContent.Section(kind: .added, text: "c")
    let plain = InteractionContent.Section(kind: .plain, text: "a\nb")

    try expect(removed.displayText, equals: "- a\n- \n- b", "every removed line, blank ones too")
    try expect(added.displayText, equals: "+ c", "added")
    try expect(plain.displayText, equals: "a\nb", "plain text is left alone")
    try expect(removed.spokenText, equals: "Removed: a\nRemoved: \nRemoved: b", "spoken removed")
    try expect(added.spokenText, equals: "Added: c", "spoken added")
}

// MARK: - Demo

func testDemoPermissionsVariantIsSeparateFromTheCaptureDemo() throws {
    let capture = ["MOONGLADE_DEMO": "1"]
    let permissions = ["MOONGLADE_DEMO": "permissions"]
    try expect(DemoWorkspace.showsPermissionRequests(in: capture), equals: false, "the published captures' demo is unchanged")
    try expect(DemoWorkspace.showsPermissionRequests(in: permissions), equals: true, "the variant asks for them")
    try expect(DemoWorkspace.isEnabled(in: permissions), equals: true, "and is still a demo")
}

func testDemoPermissionRequestsBelongToTheDemoClaudeRow() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let sessions = try DemoWorkspace(rootURL: root).seed(
        now: Date(timeIntervalSince1970: 1_800_000_000),
        showsPermissionRequests: true
    )
    let claude = try sessions.first { $0.tool == .claude }.unwrap(or: "no demo Claude session")

    let requests = DemoWorkspace.permissionRequests()

    try expect(requests.map(\.content.toolName), equals: ["Bash", "Edit"], "a command and an edit")
    try expect(requests.allSatisfy { $0.sessionRowID == claude.id }, equals: true, "both under the Claude row")
    try expect(claude.attentionReason, equals: .permission, "which is blocked on them, as a real one would be")
}
