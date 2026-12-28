import Foundation

/// Keeps a click meant for something else from approving a request.
///
/// A block appears, or moves, because an agent asked something: the user did
/// not choose the moment, and the pointer may already be on its way down. So a
/// button that approves does nothing until everything around it has held still
/// for a moment. The caller supplies a monotonic clock.
public struct ApprovalClickGuard: Equatable, Sendable {
    /// Everything that can put a different button under a still pointer.
    public struct Arrangement: Equatable, Sendable {
        public let frame: CGRect
        public let sessionIDs: [String]
        public let requestIDs: [UUID]

        public init(frame: CGRect, sessionIDs: [String], requestIDs: [UUID]) {
            self.frame = frame
            self.sessionIDs = sessionIDs
            self.requestIDs = requestIDs
        }
    }

    public static let settlingInterval: TimeInterval = 0.4

    private var arrangement: Arrangement?
    private var shownAt: TimeInterval?

    public init() {}

    public mutating func observe(_ arrangement: Arrangement) {
        guard arrangement != self.arrangement else { return }
        self.arrangement = arrangement
        shownAt = nil
    }

    /// The arrangement last observed has reached the screen. Reported apart
    /// from `observe` because a busy main thread can leave a long gap between
    /// laying a button out and drawing it, and the user reacts to what is
    /// drawn.
    public mutating func arrangementWasShown(at now: TimeInterval) {
        guard arrangement != nil, shownAt == nil else { return }
        shownAt = now
    }

    public func acceptsClick(at now: TimeInterval) -> Bool {
        guard let shownAt else { return false }
        return now - shownAt >= Self.settlingInterval
    }
}
