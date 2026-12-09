import SwiftUI

/// The Settings sidebar's pane icons: each pane's hue sits behind milky
/// frost as two soft blooms over the app icon's night, so every tile reads
/// as a translucent pane laid over light. The glyphs are drawn by hand on
/// one 20-point grid, in white.

struct SettingsPaneIcon: View {
    let pane: SettingsPane
    var size: CGFloat = 20

    var body: some View {
        GlassTile(tint: PaneTint(pane), size: size) {
            ZStack(alignment: .topLeading) {
                GridGlyph(pane: pane)
                    .fill(LinearGradient(
                        colors: [.white, Color(red: 0.90, green: 0.92, blue: 1.0)],
                        startPoint: .top, endPoint: .bottom
                    ))
                if pane == .sessions {
                    let unit = size * 0.66 / 20
                    ForEach(Array(GridGlyph.sessionDots.enumerated()), id: \.offset) { index, dot in
                        Circle()
                            .fill(.white.opacity(index == 0 ? 1 : 0.55))
                            .frame(width: dot.width * unit, height: dot.height * unit)
                            .shadow(color: .white.opacity(index == 0 ? 0.95 : 0), radius: size * 0.045)
                            .offset(x: dot.minX * unit, y: dot.minY * unit)
                    }
                }
            }
            .frame(width: size * 0.66, height: size * 0.66)
        }
        .accessibilityHidden(true)
    }
}

/// A pane's colour: the glass body in each appearance, the second hue the
/// glass shows through from behind, and the deep shade its shadow falls in.
private struct PaneTint {
    let light: (top: Color, bottom: Color)
    let dark: (top: Color, bottom: Color)
    let bloom: Color
    let shade: Color

    init(_ pane: SettingsPane) {
        switch pane {
        case .general:
            light = (Color(hex: 0x8C9AFF), Color(hex: 0x3F48DA))
            dark = (Color(hex: 0x6E7BF4), Color(hex: 0x262B9E))
            bloom = Color(hex: 0xB27DFF)
            shade = Color(hex: 0x1C2280)
        case .sounds:
            light = (Color(hex: 0xCB8DFF), Color(hex: 0x7A2EE0))
            dark = (Color(hex: 0xA96CF3), Color(hex: 0x4E1BA8))
            bloom = Color(hex: 0xD47CFF)
            shade = Color(hex: 0x3A0F7A)
        case .appearance:
            light = (Color(hex: 0x6FCBFF), Color(hex: 0x1F6FEA))
            dark = (Color(hex: 0x4FAEF5), Color(hex: 0x1446B0))
            bloom = Color(hex: 0x8C7CFF)
            shade = Color(hex: 0x0B2D80)
        case .sessions:
            light = (Color(hex: 0x62EBD6), Color(hex: 0x0E98A8))
            dark = (Color(hex: 0x3ECFC0), Color(hex: 0x0A6C86))
            bloom = Color(hex: 0x3FA4FF)
            shade = Color(hex: 0x04475A)
        }
    }

    func body(dark isDark: Bool) -> (top: Color, bottom: Color) { isDark ? dark : light }
}

private extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}

/// Liquid glass, frosted: a translucent pane over a field of its own
/// colour. The hue sits as two soft blooms behind milky frost, as if the
/// glass were laid over light, with a sheen across the top and a rim that
/// catches the light on its upper edge.
private struct GlassTile<Glyph: View>: View {
    let tint: PaneTint
    let size: CGFloat
    @ViewBuilder let glyph: Glyph
    @Environment(\.colorScheme) private var colorScheme

    private var dark: Bool { colorScheme == .dark }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: size * 0.235, style: .continuous) }
    private var hairline: CGFloat { max(0.5, size / 64) }

    var body: some View {
        ZStack {
            tinted
            frost
            glyph
                .shadow(color: tint.shade.opacity(0.65), radius: size * 0.03, y: size * 0.022)
            sheen
            rim
        }
        .frame(width: size, height: size)
        .compositingGroup()
        .overlay(shape.stroke(tint.shade.opacity(dark ? 0.8 : 0.22), lineWidth: hairline / 2))
        .shadow(color: tint.shade.opacity(dark ? 0.6 : 0.3), radius: size * 0.06, y: size * 0.04)
    }

    /// The pane's hue: its body, the second hue blooming from behind, and in
    /// dark appearance the top colour lit over the icon's navy.
    @ViewBuilder private var tinted: some View {
        let body = tint.body(dark: dark)
        shape.fill(dark ? Color(hex: 0x111833) : body.top)
        shape.fill(RadialGradient(
            colors: [body.bottom, body.bottom.opacity(0)],
            center: UnitPoint(x: 0.22, y: 0.92), startRadius: 0, endRadius: size * 0.95
        ))
        shape.fill(RadialGradient(
            colors: [tint.bloom.opacity(dark ? 0.85 : 0.75), tint.bloom.opacity(0)],
            center: UnitPoint(x: 0.9, y: 0.18), startRadius: 0, endRadius: size * 0.7
        ))
        if dark {
            shape.fill(RadialGradient(
                colors: [body.top.opacity(0.9), body.top.opacity(0)],
                center: UnitPoint(x: 0.3, y: 0.15), startRadius: 0, endRadius: size * 0.7
            ))
        }
    }

    /// The milky layer the colour sits behind, brightest behind the glyph.
    @ViewBuilder private var frost: some View {
        shape.fill(LinearGradient(
            colors: [.white.opacity(dark ? 0.16 : 0.3), .white.opacity(dark ? 0.04 : 0.08)],
            startPoint: .top, endPoint: .bottom
        ))
        shape.fill(RadialGradient(
            colors: [.white.opacity(0.32), .white.opacity(0)],
            center: UnitPoint(x: 0.5, y: 0.5), startRadius: 0, endRadius: size * 0.42
        ))
    }

    private var sheen: some View {
        Color.clear
            .overlay(alignment: .top) {
                Ellipse()
                    .fill(LinearGradient(
                        colors: [.white.opacity(0.32), .white.opacity(0)],
                        startPoint: .top, endPoint: .bottom
                    ))
                    .frame(width: size * 1.3, height: size * 0.66)
                    .offset(y: -size * 0.34)
            }
            .clipShape(shape)
    }

    /// Bright along the top edge, catching light again at the bottom.
    private var rim: some View {
        shape.strokeBorder(LinearGradient(
            stops: [
                .init(color: .white.opacity(0.95), location: 0),
                .init(color: .white.opacity(0.35), location: 0.2),
                .init(color: .white.opacity(0.14), location: 0.65),
                .init(color: .white.opacity(0.3), location: 1),
            ],
            startPoint: .top, endPoint: .bottom
        ), lineWidth: hairline * 1.4)
    }
}

// MARK: - Glyphs, drawn on a 20-point grid

/// Every glyph is one filled path on a 20-point grid, scaled to its frame,
/// so the four share a single construction and weight.
private struct GridGlyph: Shape {
    let pane: SettingsPane

    func path(in rect: CGRect) -> Path {
        let grid: Path
        switch pane {
        case .general: grid = Self.gear
        case .sounds: grid = Self.speaker
        case .appearance: grid = Self.moonGlade
        case .sessions: grid = Self.sessionRows
        }
        let scale = min(rect.width, rect.height) / 20
        return grid.applying(CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)))
    }

    /// Rounds a polygon's corners by growing it with a round-joined stroke.
    private static func softened(_ polygon: Path, by radius: CGFloat) -> Path {
        polygon.union(polygon.strokedPath(StrokeStyle(lineWidth: radius * 2, lineJoin: .round)))
    }

    static let gear: Path = {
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
        let hub = Path(ellipseIn: CGRect(x: 7.1, y: 7.1, width: 5.8, height: 5.8))
        return softened(outline, by: 0.6).subtracting(hub)
    }()

    static let speaker: Path = {
        var body = Path()
        body.move(to: CGPoint(x: 2.6, y: 7.6))
        body.addLine(to: CGPoint(x: 5.4, y: 7.6))
        body.addLine(to: CGPoint(x: 9.2, y: 4.3))
        body.addLine(to: CGPoint(x: 9.2, y: 15.7))
        body.addLine(to: CGPoint(x: 5.4, y: 12.4))
        body.addLine(to: CGPoint(x: 2.6, y: 12.4))
        body.closeSubpath()
        var glyph = softened(body, by: 0.7)
        for radius in [3.5 as CGFloat, 6.7] {
            var wave = Path()
            wave.addArc(center: CGPoint(x: 10.2, y: 10), radius: radius,
                        startAngle: .degrees(-46), endAngle: .degrees(46), clockwise: false)
            glyph = glyph.union(wave.strokedPath(StrokeStyle(lineWidth: 1.8, lineCap: .round)))
        }
        return glyph
    }()

    /// The moon and its glade: one half the lit disc, the other the ripples
    /// the water throws back.
    static let moonGlade: Path = {
        let disc = Path(ellipseIn: CGRect(x: 2.4, y: 2.4, width: 15.2, height: 15.2))
        let ring = disc.strokedPath(StrokeStyle(lineWidth: 1.6))
        let lit = disc.intersection(Path(CGRect(x: 0, y: 0, width: 10, height: 20)))
        var ripples = Path()
        for y in [6.3 as CGFloat, 10, 13.7] {
            ripples.addRect(CGRect(x: 11.5, y: y - 1.0, width: 9, height: 2.0))
        }
        return ring.union(lit).union(ripples.intersection(disc))
    }()

    /// The titles of the notch's rows. Their status dots are drawn by the
    /// icon, because the first one is lit: it is the session asking for you.
    static let sessionRows: Path = {
        var rows = Path()
        for (y, end) in [(5.0 as CGFloat, 17.6 as CGFloat), (10, 14.4), (15, 16.2)] {
            rows.addRoundedRect(in: CGRect(x: 7.6, y: y - 1.05, width: end - 7.6, height: 2.1),
                                cornerSize: CGSize(width: 1.05, height: 1.05))
        }
        return rows
    }()

    static let sessionDots = [5.0 as CGFloat, 10, 15].map { CGRect(x: 2.4, y: $0 - 1.8, width: 3.6, height: 3.6) }
}
