import Foundation

public enum PanelSynchronizationResource: Hashable, Sendable {
    case pointerEventMonitor
    case focusedWindowFallbackTimer
}

public struct PanelSynchronizationSchedule: Equatable, Sendable {
    public let resources: Set<PanelSynchronizationResource>
    public let idlePollInterval: TimeInterval?

    public init(
        resources: Set<PanelSynchronizationResource>,
        idlePollInterval: TimeInterval?
    ) {
        self.resources = resources
        self.idlePollInterval = idlePollInterval
    }
}

public struct PanelSynchronizationResourceTransition: Equatable, Sendable {
    public let installed: Set<PanelSynchronizationResource>
    public let removed: Set<PanelSynchronizationResource>
}

/// Describes the mode-owned resources used by the AppKit panel controller.
/// Focus changes are delivered immediately by workspace notifications; the
/// slow fallback only covers moving a focused window within one application.
public struct PanelSynchronizationPolicy: Sendable {
    public static let focusedWindowFallbackInterval: TimeInterval = 2

    private var resources: Set<PanelSynchronizationResource> = []

    public init() {}

    public static func schedule(for mode: ScreenSelectionMode) -> PanelSynchronizationSchedule {
        switch mode {
        case .pointer:
            return PanelSynchronizationSchedule(
                resources: [.pointerEventMonitor],
                idlePollInterval: nil
            )
        case .focusedWindow:
            return PanelSynchronizationSchedule(
                resources: [.focusedWindowFallbackTimer],
                idlePollInterval: focusedWindowFallbackInterval
            )
        case .allDisplays:
            return PanelSynchronizationSchedule(resources: [], idlePollInterval: nil)
        }
    }

    public static func shouldDeferSelection(
        current: UInt32?,
        desired: UInt32?,
        available: Set<UInt32>,
        menuIsVisible: Bool
    ) -> Bool {
        guard menuIsVisible,
              let current,
              let desired,
              current != desired,
              available.contains(current) else { return false }
        return true
    }

    /// Pointer monitors and the focused-window fallback timer exist only to
    /// choose between displays; with one display there is nothing to choose.
    public static func needsSelectionTracking(displayCount: Int) -> Bool {
        displayCount > 1
    }

    /// Whether a synchronization must read the frontmost window from the
    /// Quartz window list: focused mode always would, pointer mode only when
    /// the pointer sits on no display, and neither when one display is all
    /// there is to choose from.
    public static func needsFocusedWindowQuery(
        mode: ScreenSelectionMode,
        pointerIsOnDisplay: Bool,
        displayCount: Int
    ) -> Bool {
        guard needsSelectionTracking(displayCount: displayCount) else { return false }
        switch mode {
        case .focusedWindow: return true
        case .pointer: return !pointerIsOnDisplay
        case .allDisplays: return false
        }
    }

    public mutating func transition(
        to mode: ScreenSelectionMode
    ) -> PanelSynchronizationResourceTransition {
        let nextResources = Self.schedule(for: mode).resources
        let transition = PanelSynchronizationResourceTransition(
            installed: nextResources.subtracting(resources),
            removed: resources.subtracting(nextResources)
        )
        resources = nextResources
        return transition
    }
}

/// Converts high-frequency pointer samples into display-boundary transitions.
public struct PointerDisplayChangeReducer: Equatable, Sendable {
    public private(set) var displayID: UInt32?

    public init(initialDisplayID: UInt32?) {
        displayID = initialDisplayID
    }

    public mutating func update(displayID: UInt32?) -> Bool {
        guard displayID != self.displayID else { return false }
        self.displayID = displayID
        return true
    }
}
