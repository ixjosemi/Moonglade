/// Which session row shows its inline actions. At most one does: opening
/// another closes it.
public struct SessionActionsSelection: Equatable, Sendable {
    public private(set) var sessionID: String?

    public init() {}

    public var isExpanded: Bool { sessionID != nil }

    public mutating func toggle(_ sessionID: String) {
        self.sessionID = self.sessionID == sessionID ? nil : sessionID
    }

    /// Closes the actions of a session that left the list — its agent exited
    /// or was reaped. Returns whether it did, so the caller can release the
    /// row-interaction lock the open actions were holding; otherwise the
    /// list keeps a blank band reserved and hover exit never collapses.
    public mutating func reconcile(liveSessionIDs: some Sequence<String>) -> Bool {
        guard let sessionID, !liveSessionIDs.contains(sessionID) else { return false }
        self.sessionID = nil
        return true
    }
}
