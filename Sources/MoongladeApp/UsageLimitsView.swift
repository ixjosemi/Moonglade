import SwiftUI

import MoongladeCore

/// What Settings > Usage says about reading plan limits, shared by the pane,
/// the button and the meters.
struct UsageLimitSettings: DynamicProperty {
    @AppStorage("usageLimitsShowClaude") var showsClaude = true
    @AppStorage("usageLimitsShowCodex") var showsCodex = true
    @AppStorage("usageLimitsHeadline") var headline = UsageLimitDisplay.Headline.fiveHours
    @AppStorage("usageLimitsShowRemaining") var showsRemaining = false

    var tools: [AgentTool] {
        UsageLimitSummary.tools.filter { $0 == .claude ? showsClaude : showsCodex }
    }

    func summaries(of reports: [UsageLimitReport], at date: Date) -> [UsageLimitSummary] {
        let display = UsageLimitDisplay(headline: headline, showsRemaining: showsRemaining)
        // A timeline's date is the start of the minute, which a report made
        // since would be ahead of.
        let now = max(date, Date())
        return tools.map { UsageLimitSummary(tool: $0, reports: reports, display: display, at: now) }
    }
}

private enum UsageLimitColor {
    static let nearlyOut = Color(hex: 0xFFBE55)

    static func bar(of tool: AgentTool) -> Color {
        tool == .claude ? Color(hex: 0xE08562) : Color(hex: 0x6DB3F2)
    }
}

/// Each agent's mark and one figure, beside the Settings button. It opens the
/// meters under the header. Built only while the menu is open, so a closed one
/// keeps no countdown.
struct UsageLimitsButton: View {
    let store: StateStore
    @Binding var isOpen: Bool
    private var settings = UsageLimitSettings()
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(store: StateStore, isOpen: Binding<Bool>) {
        self.store = store
        _isOpen = isOpen
    }

    var body: some View {
        if let reports = store.usageLimitReports, !settings.tools.isEmpty {
            TimelineView(.everyMinute) { context in
                button(for: settings.summaries(of: reports, at: context.date).filter { $0.headline != nil })
            }
        }
    }

    private func button(for summaries: [UsageLimitSummary]) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.86)) { isOpen.toggle() }
        } label: {
            HStack(spacing: 11) {
                if summaries.isEmpty {
                    Text("Usage")
                }
                ForEach(summaries) { summary in
                    if let headline = summary.headline {
                        HStack(spacing: 5) {
                            AgentIconView(tool: summary.tool, size: 13)
                            Text(headline.text)
                                .monospacedDigit()
                                .foregroundStyle(headline.isNearlyOut ? UsageLimitColor.nearlyOut : .white.opacity(0.88))
                        }
                    }
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white.opacity(0.5))
                    .rotationEffect(.degrees(isOpen ? 180 : 0))
            }
            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
            .foregroundStyle(.white.opacity(0.88))
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(.white.opacity(isOpen || isHovered ? 0.12 : 0), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Plan limits")
        .accessibilityValue(summaries.compactMap { summary in
            summary.headline.map { "\(summary.name): \($0.accessibilityLabel)" }
        }.joined(separator: "; "))
        .accessibilityHint(isOpen ? "Hides both limits of each agent" : "Shows both limits of each agent")
    }
}

/// Both limits of each agent, over the session list.
struct UsageLimitsView: View {
    let reports: [UsageLimitReport]
    let openUsageSettings: () -> Void
    private var settings = UsageLimitSettings()

    init(reports: [UsageLimitReport], openUsageSettings: @escaping () -> Void) {
        self.reports = reports
        self.openUsageSettings = openUsageSettings
    }

    var body: some View {
        TimelineView(.everyMinute) { context in
            let summaries = settings.summaries(of: reports, at: context.date)
            HStack(alignment: .top, spacing: 48) {
                ForEach(summaries) { summary in
                    column(for: summary)
                }
                // One agent keeps to its half, so its bars are as long as they
                // are with two.
                if summaries.count == 1 {
                    Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                }
            }
        }
        .frame(
            height: SessionMenuLayout.usageLimitsHeight - SessionMenuLayout.usageLimitsBottomPadding,
            alignment: .top
        )
        .padding(.bottom, SessionMenuLayout.usageLimitsBottomPadding)
        .overlay(alignment: .bottom) {
            Rectangle().fill(.white.opacity(0.16)).frame(height: 1)
        }
        .padding(.horizontal, SessionMenuLayout.sessionRowLeadingInset)
    }

    private func column(for summary: UsageLimitSummary) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(summary.name)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.94))
                .frame(height: SessionMenuLayout.usageLimitLineHeight)
                .help(summary.age.map { "Reported \($0) ago" } ?? "")
                .accessibilityAddTraits(.isHeader)
                .accessibilityValue(summary.age.map { "Reported \($0) ago" } ?? "")
            if summary.meters.isEmpty {
                empty(for: summary)
            }
            ForEach(summary.meters) { meter in
                line(for: meter, tint: UsageLimitColor.bar(of: summary.tool))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(summary.name), \(meter.accessibilityLabel)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func line(for meter: UsageLimitSummary.Meter, tint: Color) -> some View {
        HStack(spacing: 9) {
            Text(meter.name)
                .foregroundStyle(.white.opacity(0.7))
                .frame(width: 46, alignment: .leading)
            GeometryReader { geometry in
                Capsule()
                    .fill(.white.opacity(0.14))
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(meter.isNearlyOut ? UsageLimitColor.nearlyOut : tint)
                            .frame(width: geometry.size.width * meter.fraction)
                    }
            }
            .frame(height: 4)
            Text(meter.percentage)
                .fontWeight(.semibold)
                .monospacedDigit()
                .foregroundStyle(meter.isNearlyOut ? UsageLimitColor.nearlyOut : .white)
                .frame(width: 36, alignment: .trailing)
            Text(meter.reset)
                .font(.system(size: 11.5))
                .foregroundStyle(meter.isNearlyOut ? UsageLimitColor.nearlyOut : .white.opacity(0.58))
                .frame(width: 92, alignment: .leading)
        }
        .font(.system(size: 12))
        .lineLimit(1)
        .frame(height: SessionMenuLayout.usageLimitLineHeight)
    }

    private func empty(for summary: UsageLimitSummary) -> some View {
        HStack(spacing: 8) {
            Text("No figures yet")
                .foregroundStyle(.white.opacity(0.58))
            if summary.tool == .claude {
                Button("Set up in Settings", action: openUsageSettings)
                    .buttonStyle(.plain)
                    .underline()
                    .foregroundStyle(.white.opacity(0.8))
            }
        }
        .font(.system(size: 12))
        .frame(height: SessionMenuLayout.usageLimitLineHeight)
    }
}
