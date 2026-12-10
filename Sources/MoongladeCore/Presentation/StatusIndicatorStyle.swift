/// Platform-neutral status-indicator semantics shared by the compact bar and
/// expanded session rows. The app target translates these styles into SwiftUI
/// views while the behavioral runner can verify the user-facing state mapping.
public enum StatusIndicatorStyle: Equatable, Sendable {
    case spinner
    case greenDot
    case redDot
    /// Blocked drawn as a shape of its own rather than only a colour, for
    /// users who asked macOS to differentiate without colour.
    case attentionGlyph
}

public extension SessionStatusSummary.StatusEntry.Kind {
    /// Waiting and blocked share a dot and differ only by green and red,
    /// which colour-blind users cannot rely on. When the system asks for
    /// differentiation without colour, blocked gets its own glyph.
    func indicatorStyle(differentiatingWithoutColor: Bool) -> StatusIndicatorStyle {
        switch self {
        case .running: .spinner
        case .waiting: .greenDot
        case .blocked: differentiatingWithoutColor ? .attentionGlyph : .redDot
        }
    }
}

/// One horizontal edge of a compact status wing.
public enum WingEdge: Equatable, Sendable {
    case leading
    case trailing
}

public extension NotchLayout.StatusWingSide {
    /// The edge that meets the screen's outer edge — the concave notch
    /// shoulder on a hardware notch, the rounded capsule end on a pill. The
    /// left wing hangs off the leading edge, the right wing off the trailing
    /// edge, so their outer edges are mirror opposites.
    var outerEdge: WingEdge {
        switch self {
        case .left: .leading
        case .right: .trailing
        }
    }
}

/// How a compact status indicator arranges its round dot and its count. The
/// dot always takes the wing's outer screen-edge slot so both wings present a
/// round glyph to the notch shoulder; a flat numeral pressed against the
/// concave shoulder read as cramped on the blocked (right) wing.
public struct StatusIndicatorLayout: Equatable, Sendable {
    /// Edge the round dot (or spinner glyph) sits on; the count takes the
    /// opposite edge.
    public let dotEdge: WingEdge

    public init(dotEdge: WingEdge) {
        self.dotEdge = dotEdge
    }

    /// Places the dot on the wing's outer edge, mirroring the two wings into
    /// symmetric bookends around the notch.
    public static func forWing(_ side: NotchLayout.StatusWingSide) -> StatusIndicatorLayout {
        StatusIndicatorLayout(dotEdge: side.outerEdge)
    }
}
