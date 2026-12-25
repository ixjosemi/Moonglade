import SwiftUI

import MoongladeCore

/// The open menu's own marks, a session's inline actions and the header's
/// Settings button, drawn by hand on the 20-point grid the pane icons use. Each is a rounded outline over a faint
/// wash of the same colour, so it reads as a piece of the panel's glass and
/// keeps its silhouette over a bright wallpaper. Both layers take the
/// foreground style in force, so a control colours its glyph and label together.
struct MenuGlyph: View {
    enum Kind {
        case rename
        case copyPath
        case reveal
        case kill
        case settings
    }

    let kind: Kind
    var size: CGFloat = SessionMenuLayout.actionGlyphSize

    /// Outline weight in grid units: 1.4pt at the menu's size, the stem
    /// weight of the label beside it.
    private static let lineWidth: CGFloat = 1.6

    var body: some View {
        ZStack {
            GridPath(grid: kind.wash)
                .fill()
                .opacity(0.22)
            GridPath(grid: kind.outline)
                .stroke(style: StrokeStyle(
                    lineWidth: Self.lineWidth * size / GridPath.side,
                    lineCap: .round,
                    lineJoin: .round
                ))
        }
        .frame(width: size, height: size)
        // The control that wears it already names the action.
        .accessibilityHidden(true)
    }
}

/// A path drawn on the 20-point grid, scaled to its frame.
private struct GridPath: Shape {
    static let side: CGFloat = 20

    let grid: Path

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / Self.side
        return grid.applying(CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)))
    }
}

private extension MenuGlyph.Kind {
    /// The silhouette the wash fills.
    var wash: Path {
        switch self {
        case .rename: Self.pencil
        case .copyPath: Self.frontSheet
        case .reveal: Self.folder
        case .kill: Self.octagon
        case .settings: Self.gear
        }
    }

    /// The silhouette plus the detail that tells the action.
    var outline: Path {
        var path = wash
        switch self {
        case .rename:
            // The ferrule, and the line being written.
            path.move(to: CGPoint(x: 10.9, y: 5.9))
            path.addLine(to: CGPoint(x: 14.1, y: 9.1))
            path.move(to: CGPoint(x: 11.8, y: 16.9))
            path.addLine(to: CGPoint(x: 17.0, y: 16.9))
        case .copyPath:
            // The sheet behind, open where the front one covers it.
            path.move(to: CGPoint(x: 4.9, y: 12.8))
            path.addArc(tangent1End: CGPoint(x: 2.8, y: 12.8), tangent2End: CGPoint(x: 2.8, y: 10.4), radius: 2.1)
            path.addArc(tangent1End: CGPoint(x: 2.8, y: 2.8), tangent2End: CGPoint(x: 5.6, y: 2.8), radius: 2.6)
            path.addArc(tangent1End: CGPoint(x: 12.8, y: 2.8), tangent2End: CGPoint(x: 12.8, y: 4.9), radius: 2.1)
            path.addLine(to: CGPoint(x: 12.8, y: 4.9))
        case .reveal:
            // The lip of the front pocket.
            path.move(to: CGPoint(x: 2.4, y: 9.0))
            path.addLine(to: CGPoint(x: 17.6, y: 9.0))
        case .kill:
            path.move(to: CGPoint(x: 7.4, y: 7.4))
            path.addLine(to: CGPoint(x: 12.6, y: 12.6))
            path.move(to: CGPoint(x: 12.6, y: 7.4))
            path.addLine(to: CGPoint(x: 7.4, y: 12.6))
        case .settings:
            path.addEllipse(in: CGRect(x: 7.4, y: 7.4, width: 5.2, height: 5.2))
        }
        return path
    }

    static let pencil: Path = {
        var path = Path()
        path.move(to: CGPoint(x: 3.0, y: 17.0))
        path.addLine(to: CGPoint(x: 4.0, y: 12.8))
        path.addLine(to: CGPoint(x: 12.7, y: 4.1))
        path.addArc(tangent1End: CGPoint(x: 14.3, y: 2.5), tangent2End: CGPoint(x: 15.9, y: 4.1), radius: 1.6)
        path.addArc(tangent1End: CGPoint(x: 17.5, y: 5.7), tangent2End: CGPoint(x: 15.9, y: 7.3), radius: 1.6)
        path.addLine(to: CGPoint(x: 7.2, y: 16.0))
        path.closeSubpath()
        return path
    }()

    static let frontSheet = Path(
        roundedRect: CGRect(x: 7.2, y: 7.2, width: 10, height: 10),
        cornerRadius: 2.6
    )

    static let folder: Path = {
        let right: CGFloat = 17.6
        let bottom: CGFloat = 16.4
        var path = Path()
        path.move(to: CGPoint(x: 2.4, y: 10))
        path.addArc(tangent1End: CGPoint(x: 2.4, y: 3.6), tangent2End: CGPoint(x: 5, y: 3.6), radius: 2.2)
        path.addLine(to: CGPoint(x: 7.4, y: 3.6))
        path.addLine(to: CGPoint(x: 9.4, y: 5.8))
        path.addArc(tangent1End: CGPoint(x: right, y: 5.8), tangent2End: CGPoint(x: right, y: 10), radius: 2.2)
        path.addArc(tangent1End: CGPoint(x: right, y: bottom), tangent2End: CGPoint(x: 10, y: bottom), radius: 2.2)
        path.addArc(tangent1End: CGPoint(x: 2.4, y: bottom), tangent2End: CGPoint(x: 2.4, y: 10), radius: 2.2)
        path.closeSubpath()
        return path
    }()

    static let octagon: Path = {
        let corners = (0..<8).map { corner -> CGPoint in
            let angle = (CGFloat(corner) + 0.5) * .pi / 4
            return CGPoint(x: 10 + cos(angle) * 8.4, y: 10 + sin(angle) * 8.4)
        }
        return rounded(corners, by: 2.6)
    }()

    static let gear: Path = {
        let step = CGFloat.pi / 4
        let tooth: [(radius: CGFloat, turn: CGFloat)] = [(6.5, -0.33), (8.2, -0.21), (8.2, 0.21), (6.5, 0.33)]
        let corners = (0..<8).flatMap { index in
            tooth.map { point -> CGPoint in
                let angle = (CGFloat(index) + point.turn) * step
                return CGPoint(x: 10 + cos(angle) * point.radius, y: 10 + sin(angle) * point.radius)
            }
        }
        return rounded(corners, by: 0.9)
    }()

    /// A closed polygon with every corner rounded alike.
    private static func rounded(_ corners: [CGPoint], by radius: CGFloat) -> Path {
        guard let first = corners.first, let last = corners.last else { return Path() }
        var path = Path()
        // Start mid-edge, so the first corner has a full edge to round into.
        path.move(to: CGPoint(x: (first.x + last.x) / 2, y: (first.y + last.y) / 2))
        for (index, corner) in corners.enumerated() {
            path.addArc(tangent1End: corner, tangent2End: corners[(index + 1) % corners.count], radius: radius)
        }
        path.closeSubpath()
        return path
    }
}
