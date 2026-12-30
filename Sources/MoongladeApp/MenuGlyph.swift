import SwiftUI

import MoongladeCore

/// The open menu's own marks, a session's inline actions, the header's
/// Settings button and a row's subagent count, drawn by hand on the 20-point
/// grid the pane icons use.
/// Each is a rounded outline over a faint wash of the same colour, so it
/// reads as a piece of the panel's glass and keeps its silhouette over a
/// bright wallpaper. Both layers take the foreground style in force, so a
/// control colours its glyph and label together.
struct MenuGlyph: View {
    enum Kind: CaseIterable {
        case rename
        case copyPath
        case reveal
        case kill
        /// The kill question's own mark: solid, so the step that asks weighs
        /// more than the row that led to it.
        case killWarning
        case settings
        /// Beside a row's subagent count, among symbols half the size of the
        /// controls' own.
        case subagent
    }

    let kind: Kind
    var size: CGFloat = SessionMenuLayout.actionGlyphSize

    var body: some View {
        ZStack {
            if let drawing = Self.drawings[kind] {
                GridPath(grid: drawing.wash)
                    .fill()
                    .opacity(0.22)
                GridPath(grid: drawing.ink)
                    .fill()
            }
        }
        .frame(width: size, height: size)
        // The control or the count that wears it already says what it is.
        .accessibilityHidden(true)
    }

    /// Drawn once: hover redraws the glyphs, and their paths never change.
    private static let drawings = Dictionary(
        uniqueKeysWithValues: Kind.allCases.map { ($0, $0.drawing) }
    )
}

/// A glyph's two layers. They never overlap: under a translucent style, a
/// wash reaching beneath the ink would brighten its inner edge.
private struct GlyphDrawing {
    let ink: Path
    let wash: Path
}

private extension MenuGlyph.Kind {
    var drawing: GlyphDrawing {
        if self == .killWarning {
            return GlyphDrawing(ink: Self.warningSign, wash: Path())
        }
        let ink = Self.inked(outline, lineWidth: self == .subagent ? 2 : 1.6)
        return GlyphDrawing(ink: ink, wash: silhouette.subtracting(ink))
    }

    /// An outline at the glyphs' one weight: 1.4pt at the menu's size, the
    /// stem weight of the label beside it. The subagent's is drawn smaller, so
    /// it needs a wider line to match the symbols on its own line.
    static func inked(_ outline: Path, lineWidth: CGFloat = 1.6) -> Path {
        outline.strokedPath(StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
    }

    /// The closed shape the wash fills.
    var silhouette: Path {
        switch self {
        case .rename: Self.pencil
        case .copyPath: Self.frontSheet
        case .reveal: Self.folder
        case .kill, .killWarning: Self.octagon
        case .settings: GridPath.gearTeeth
        case .subagent: Self.robotHead
        }
    }

    /// The silhouette plus the detail that tells the action.
    var outline: Path {
        var path = silhouette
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
        case .killWarning:
            break
        case .settings:
            path.addEllipse(in: CGRect(x: 7.4, y: 7.4, width: 5.2, height: 5.2))
        case .subagent:
            // The antenna and the eyes.
            path.move(to: CGPoint(x: 10, y: 6.6))
            path.addLine(to: CGPoint(x: 10, y: 3.2))
            path.move(to: CGPoint(x: 7.2, y: 11.2))
            path.addLine(to: CGPoint(x: 7.2, y: 12.8))
            path.move(to: CGPoint(x: 12.8, y: 11.2))
            path.addLine(to: CGPoint(x: 12.8, y: 12.8))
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

    static let robotHead = Path(
        roundedRect: CGRect(x: 2.4, y: 6.6, width: 15.2, height: 10.8),
        cornerRadius: 3.8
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
        var path = Path()
        // Start mid-edge, so all eight corners are rounded alike.
        path.move(to: CGPoint(x: corners[0].x, y: 10))
        for (index, corner) in corners.enumerated() {
            path.addArc(tangent1End: corner, tangent2End: corners[(index + 1) % 8], radius: 2.6)
        }
        path.closeSubpath()
        return path
    }()

    /// The solid octagon with its exclamation mark cut out.
    static let warningSign: Path = {
        var stem = Path()
        stem.move(to: CGPoint(x: 10, y: 5.9))
        stem.addLine(to: CGPoint(x: 10, y: 10.6))
        let mark = stem
            .strokedPath(StrokeStyle(lineWidth: 2, lineCap: .round))
            .union(Path(ellipseIn: CGRect(x: 8.8, y: 12.7, width: 2.4, height: 2.4)))
        return octagon.union(inked(octagon)).subtracting(mark)
    }()
}
