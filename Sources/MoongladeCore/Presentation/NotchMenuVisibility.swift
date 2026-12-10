/// The notch menu's open/closed state machine: hover expansion and
/// collapse, the row-interaction lock, and the count of open `NSMenu`s.
///
/// The view owns the timers, monitors and notifications; it reports each
/// event here and applies the returned effects. Keeping the transitions pure
/// makes the rules testable — a lock that is never released or a timer that
/// fires after the pointer left would otherwise leave the panel stuck open or
/// opening under a pointer that has gone.
public struct NotchMenuVisibility: Equatable, Sendable {
    public enum Event: Equatable, Sendable {
        /// The pointer rests on the compact bar.
        case hoverExpansionRequested
        case expansionDelayElapsed
        /// A click on the bar opens the menu at once.
        case opened
        /// An outside click, a finished focus, Settings, or no sessions left.
        case dismissed
        case pointerEntered
        case pointerExited
        case collapseDelayElapsed
        case menuTrackingBegan
        case menuTrackingEnded
        case rowInteractionChanged(isActive: Bool)
        /// The view re-read the pointer after a detached interaction ended.
        case detachedInteractionSettled
    }

    public struct Effects: OptionSet, Equatable, Sendable {
        public let rawValue: Int

        public init(rawValue: Int) {
            self.rawValue = rawValue
        }

        public static let cancelExpansion = Effects(rawValue: 1 << 0)
        public static let scheduleExpansion = Effects(rawValue: 1 << 1)
        public static let cancelCollapse = Effects(rawValue: 1 << 2)
        public static let scheduleCollapse = Effects(rawValue: 1 << 3)
        /// Refresh the pointer sample, then report `.detachedInteractionSettled`.
        public static let settleAfterPointerRefresh = Effects(rawValue: 1 << 4)
    }

    public private(set) var isExpanded = false
    public private(set) var isHoveringPanel = false
    public private(set) var openMenuTrackingCount = 0
    public private(set) var rowInteractionActive = false
    public private(set) var isExpansionPending = false
    public private(set) var isCollapsePending = false

    public init() {}

    public mutating func reduce(_ event: Event) -> Effects {
        switch event {
        case .hoverExpansionRequested: requestExpansion()
        case .expansionDelayElapsed: finishExpansion()
        case .opened: setExpanded(true)
        case .dismissed: setExpanded(false)
        case .pointerEntered: pointerEntered()
        case .pointerExited: pointerExited()
        case .collapseDelayElapsed: finishCollapse()
        case .menuTrackingBegan: menuTrackingBegan()
        case .menuTrackingEnded: menuTrackingEnded()
        case let .rowInteractionChanged(isActive): rowInteractionChanged(isActive)
        case .detachedInteractionSettled: settle()
        }
    }

    private var shouldCollapse: Bool {
        HoverInteraction.shouldCollapse(
            isExpanded: isExpanded,
            isHoveringPanel: isHoveringPanel,
            openMenuTrackingCount: openMenuTrackingCount,
            rowInteractionActive: rowInteractionActive
        )
    }

    private mutating func requestExpansion() -> Effects {
        guard !isExpanded, !isExpansionPending else { return [] }
        isExpansionPending = true
        return .scheduleExpansion
    }

    /// A delay the view failed to cancel must not open the menu.
    private mutating func finishExpansion() -> Effects {
        guard isExpansionPending else { return [] }
        isExpansionPending = false
        isExpanded = true
        return []
    }

    private mutating func setExpanded(_ expanded: Bool) -> Effects {
        isExpansionPending = false
        isCollapsePending = false
        isExpanded = expanded
        return [.cancelExpansion, .cancelCollapse]
    }

    private mutating func pointerEntered() -> Effects {
        isHoveringPanel = true
        return cancelCollapse()
    }

    private mutating func pointerExited() -> Effects {
        isHoveringPanel = false
        return collapseOnHoverExit()
    }

    /// Collapse shortly after the pointer leaves the panel, mirroring how
    /// notch utilities dismiss. Inline row interactions keep it open.
    private mutating func collapseOnHoverExit() -> Effects {
        isExpansionPending = false
        isCollapsePending = false
        guard shouldCollapse else { return [.cancelExpansion, .cancelCollapse] }
        isCollapsePending = true
        return [.cancelExpansion, .cancelCollapse, .scheduleCollapse]
    }

    /// The pointer can click an inline row after the delay was scheduled but
    /// before it expires, so the locks are re-checked when it fires.
    private mutating func finishCollapse() -> Effects {
        guard isCollapsePending else { return [] }
        isCollapsePending = false
        if shouldCollapse { isExpanded = false }
        return []
    }

    private mutating func menuTrackingBegan() -> Effects {
        openMenuTrackingCount += 1
        return cancelCollapse()
    }

    private mutating func menuTrackingEnded() -> Effects {
        openMenuTrackingCount = max(0, openMenuTrackingCount - 1)
        return settleAfterDetachedInteraction()
    }

    private mutating func rowInteractionChanged(_ isActive: Bool) -> Effects {
        rowInteractionActive = isActive
        return isActive ? cancelCollapse() : settleAfterDetachedInteraction()
    }

    private func settleAfterDetachedInteraction() -> Effects {
        rowInteractionActive ? [] : .settleAfterPointerRefresh
    }

    private mutating func settle() -> Effects {
        isHoveringPanel ? cancelCollapse() : collapseOnHoverExit()
    }

    private mutating func cancelCollapse() -> Effects {
        isCollapsePending = false
        return .cancelCollapse
    }
}
