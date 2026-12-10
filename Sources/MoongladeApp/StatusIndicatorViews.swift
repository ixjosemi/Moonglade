import SwiftUI

import MoongladeCore

extension SessionStatusSummary.StatusEntry.Kind {
    var accessibilityName: String {
        switch self {
        case .running: "running"
        case .waiting: "waiting"
        case .blocked: "blocked"
        }
    }
}

/// User-facing status vocabulary shared by the bar and the session rows.
/// Mirrors the README "Session states" table so VoiceOver reads the same
/// words the compact indicators announce, instead of the snake-case rawValue.
extension SessionStatus {
    var accessibilityName: String {
        switch self {
        case .working: "running"
        case .idle: "waiting"
        case .needsAttention: "blocked"
        case .ended: "ended"
        }
    }
}

/// One compact status counter. Zero-count states never reach this view —
/// the summary filters them out — so every glyph on the bar earns its
/// space. Waiting and blocked share the same dot size: green marks an idle
/// session ready for input, while red remains reserved for attention.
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
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(count) \(kind.accessibilityName) sessions")
    }

    @ViewBuilder
    private var glyph: some View {
        switch kind.indicatorStyle {
        case .spinner:
            WorkingPixelSpinner()
        case .greenDot, .redDot, .mutedDot:
            Circle()
                .fill(indicatorColor(for: kind.indicatorStyle))
                .frame(width: 8, height: 8)
        }
    }

    private var countText: some View {
        Text(count, format: .number)
            .font(.system(size: 12, weight: .medium, design: .rounded))
            .monospacedDigit()
    }
}

/// Shared colors for compact and per-session status dots.
func indicatorColor(for style: StatusIndicatorStyle) -> Color {
    switch style {
    case .spinner: .white
    case .mutedDot: .gray
    case .greenDot: .green
    case .redDot: .red
    }
}
