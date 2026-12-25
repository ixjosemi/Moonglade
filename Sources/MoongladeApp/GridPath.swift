import SwiftUI

/// A path drawn on the 20-point grid every hand-made glyph shares, scaled to
/// its frame.
struct GridPath: Shape {
    static let side: CGFloat = 20

    let grid: Path

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / Self.side
        return grid.applying(CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)))
    }

    /// The gear's eight teeth, as a sharp polygon each glyph rounds with its
    /// own stroke. The hub is left to the caller.
    static let gearTeeth: Path = {
        let center = CGPoint(x: 10, y: 10)
        let teeth = 8
        let step = 2 * CGFloat.pi / CGFloat(teeth)
        let profile: [(radius: CGFloat, turn: CGFloat)] = [(6.3, -0.31), (8.0, -0.16), (8.0, 0.16), (6.3, 0.31)]
        var outline = Path()
        for tooth in 0..<teeth {
            for (index, point) in profile.enumerated() {
                let angle = CGFloat(tooth) * step - .pi / 2 + step * point.turn
                let position = CGPoint(x: center.x + cos(angle) * point.radius, y: center.y + sin(angle) * point.radius)
                if tooth == 0 && index == 0 { outline.move(to: position) } else { outline.addLine(to: position) }
            }
        }
        outline.closeSubpath()
        return outline
    }()
}
