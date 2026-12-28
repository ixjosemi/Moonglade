import Foundation

/// What is in use inside the session menu: a row's inline actions, its rename
/// field, and the permission request being answered from the keyboard.
///
/// The menu stays open, and the panel keeps the keyboard, for as long as any
/// of them needs it. Both answers are derived from what is open instead of
/// being switched by each part, so one closing cannot release what another
/// still holds, and a session or a request that disappears takes its hold
/// with it.
public struct SessionMenuInteraction: Equatable, Sendable {
    public private(set) var actions = SessionActionsSelection()
    /// The permission request that has the keyboard. At most one does.
    public private(set) var keyboardRequestID: UUID?
    private var renamingSessionID: String?
    private var askingSessionIDs: Set<String> = []

    public init() {}

    public var holdsMenuOpen: Bool { actions.isExpanded || keyboardRequestID != nil }

    public var needsKeyboard: Bool { renamingSessionID != nil || keyboardRequestID != nil }

    /// The request takes the typing focus on its own, except while a name is
    /// being typed: then it gets it once the rename ends.
    public func takesFocus(_ requestID: UUID) -> Bool {
        keyboardRequestID == requestID && renamingSessionID == nil
    }

    /// Switching or closing the actions also ends the rename living in them.
    public mutating func toggleActions(_ sessionID: String) {
        actions.toggle(sessionID)
        renamingSessionID = nil
        closeActionsOfAskingSession()
    }

    /// A session that asks for permission shows that and not its actions as
    /// well. A name being typed is let finish.
    private mutating func closeActionsOfAskingSession() {
        guard let sessionID = actions.sessionID, sessionID != renamingSessionID,
              askingSessionIDs.contains(sessionID) else { return }
        actions = SessionActionsSelection()
    }

    /// A late end from one row never ends a rename that began on another.
    public mutating func setRenaming(_ sessionID: String, isActive: Bool) {
        if isActive {
            renamingSessionID = sessionID
        } else if renamingSessionID == sessionID {
            renamingSessionID = nil
            closeActionsOfAskingSession()
        }
    }

    public mutating func takeKeyboard(for requestID: UUID) {
        keyboardRequestID = requestID
    }

    public mutating func releaseKeyboard() {
        keyboardRequestID = nil
    }

    /// Lets go of everything that belonged to a session or a request that is
    /// no longer in the menu.
    public mutating func reconcile(liveSessionIDs: [String], liveRequests: [InteractionRequest]) {
        let liveRequestIDs = liveRequests.map(\.id)
        _ = actions.reconcile(liveSessionIDs: liveSessionIDs)
        if let renamingSessionID, !liveSessionIDs.contains(renamingSessionID) {
            self.renamingSessionID = nil
        }
        if let keyboardRequestID, !liveRequestIDs.contains(keyboardRequestID) {
            self.keyboardRequestID = nil
        }
        askingSessionIDs = Set(liveRequests.map(\.sessionRowID))
        closeActionsOfAskingSession()
    }
}

public extension InteractionRequest {
    /// The same request with the options a button would cut also spelled out
    /// in full, for the content to show.
    func spellingOutOptions(where isCut: (String) -> Bool) -> InteractionRequest {
        InteractionRequest(
            id: id,
            tool: tool,
            sessionID: sessionID,
            agentProcessID: agentProcessID,
            agentID: agentID,
            agentType: agentType,
            fingerprint: fingerprint,
            content: content,
            choices: choices.map { choice in
                guard case .suggestion = choice.decision, isCut(choice.label) else { return choice }
                return InteractionChoice(
                    decision: choice.decision,
                    label: choice.label,
                    fullLabel: choice.fullLabel ?? choice.label
                )
            }
        )
    }

    /// Whether it can only be approved in the terminal: nothing is approved
    /// from here without all of it on screen.
    func needsTerminal(contentHeight: CGFloat?) -> Bool {
        SessionMenuLayout.permissionContentIsCut(measured: contentHeight)
            || !choices.contains { $0.decision == .allowOnce }
    }

    /// Deny and Allow once.
    var verdicts: [InteractionChoice] {
        choices.filter {
            if case .suggestion = $0.decision { false } else { true }
        }
    }

    /// The choices that change what the agent may do from now on, each with a
    /// row of its own under Deny and Allow once.
    var suggestions: [InteractionChoice] {
        choices.filter {
            if case .suggestion = $0.decision { true } else { false }
        }
    }
}
