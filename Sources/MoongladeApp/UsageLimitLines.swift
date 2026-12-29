import SwiftUI

import MoongladeCore

/// One quiet line under the session list per provider whose plan is nearly
/// used up. Text beside the provider's mark, so nothing rests on colour.
struct UsageLimitLines: View {
    let reports: [UsageLimitReport]
    let sessions: [AgentSession]

    var body: some View {
        // As in a session's row, the system wakes this view on minute
        // boundaries while the menu is open: a line leaves when its window
        // resets, and a closed menu keeps no countdown.
        TimelineView(.everyMinute) { context in
            VStack(alignment: .leading, spacing: 0) {
                // The timeline's date is the start of the minute, which a
                // report made since would be ahead of.
                ForEach(UsageLimitWarning.warnings(from: reports, for: sessions, at: max(context.date, Date()))) {
                    line(for: $0)
                }
            }
        }
    }

    private func line(for warning: UsageLimitWarning) -> some View {
        HStack(spacing: 0) {
            AgentIconView(tool: warning.tool)
                .opacity(0.6)
                .frame(
                    width: SessionMenuLayout.sessionTitleLeadingInset - SessionMenuLayout.sessionRowLeadingInset,
                    alignment: .leading
                )
            Text(warning.text)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.6))
                .lineLimit(1)
        }
        .padding(.leading, SessionMenuLayout.sessionRowLeadingInset)
        .padding(.trailing, SessionMenuLayout.sessionRowLeadingInset)
        .frame(height: SessionMenuLayout.usageLimitLineHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(warning.text)
        .accessibilityAddTraits(.isStaticText)
    }
}
