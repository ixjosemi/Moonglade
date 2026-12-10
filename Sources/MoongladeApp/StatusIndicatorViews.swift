import SwiftUI

import MoongladeCore

/// One compact status counter. Zero-count states never reach this view —
/// the summary filters them out — so every glyph on the bar earns its
/// space. Waiting and blocked share the same dot size: green marks an idle
/// session ready for input, while red remains reserved for attention.
/// VoiceOver hears the counts from the bar button's own label, built from
/// the same summary.
struct StatusSummaryIndicator: View {
    let kind: SessionStatusSummary.StatusEntry.Kind
    let count: Int
    /// Which edge the dot rides. The right wing mirrors the pair so the round
    /// dot — not the flat numeral — meets the notch shoulder, matching the
    /// left wing and reading as symmetric bookends.
    var indicatorLayout: StatusIndicatorLayout = .forWing(.left)

    var body: some View {
        HStack(spacing: 3) {
            if indicatorLayout.dotEdge == .leading {
                glyph
                countText
            } else {
                countText
                glyph
            }
        }
        .foregroundStyle(.white.opacity(0.94))
        // Fixed slot: the wing-width formula in NotchLayout adds up to
        // exactly the rendered bar, preserving each side's intended padding.
        .frame(width: NotchLayout.statusIndicatorSlotWidth)
    }

    private var glyph: some View {
        StatusGlyph(kind: kind, dotDiameter: 8)
    }

    private var countText: some View {
        Text(count, format: .number)
            .font(.system(size: 12, weight: .medium, design: .rounded))
            .monospacedDigit()
    }
}

/// The status mark shared by the compact bar and the session rows: the
/// spinner, a green or red dot, or — when macOS is asked to differentiate
/// without colour — a blocked mark with a shape of its own.
struct StatusGlyph: View {
    let kind: SessionStatusSummary.StatusEntry.Kind
    let dotDiameter: CGFloat
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        switch kind.indicatorStyle(differentiatingWithoutColor: differentiateWithoutColor) {
        case .spinner:
            WorkingPixelSpinner()
        case .greenDot:
            dot(.green)
        case .redDot:
            dot(.red)
        case .attentionGlyph:
            Image(systemName: "exclamationmark.circle.fill")
                .resizable()
                .scaledToFit()
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .red)
                .frame(width: dotDiameter + 3, height: dotDiameter + 3)
        }
    }

    private func dot(_ color: Color) -> some View {
        Circle()
            .fill(color)
            .frame(width: dotDiameter, height: dotDiameter)
    }
}
