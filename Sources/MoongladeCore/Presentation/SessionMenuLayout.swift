import Foundation

/// Shared expanded-menu spacing. Keeping these values outside the SwiftUI
/// tree makes the compact horizontal layout explicit and testable.
public enum SessionMenuLayout {
    public static let errorRowHeight: CGFloat = 25
    public static let contentHorizontalInset: CGFloat = 4
    /// Gap between the notch bar — whose wings now hold the header — and the
    /// first session row.
    public static let listTopPadding: CGFloat = 6
    /// Leading inset for the session rows' own content, shared with the
    /// header math below so both columns stay aligned.
    public static let sessionRowLeadingInset: CGFloat = 12
    /// Outer insets for header content living in the expanded bar wings,
    /// chosen so the header columns line up with the session rows below:
    /// leading matches the row's agent icon (8pt centering gutter + 4pt card
    /// inset + 12pt row leading), trailing matches the row's chevron button
    /// (8 + 4 + 12pt chevron trailing).
    public static let expandedHeaderLeadingInset: CGFloat = 24
    public static let expandedHeaderTrailingInset: CGFloat = 24
    public static let cardStackSpacing: CGFloat = 2
    public static let cardBottomPadding: CGFloat = 6
    public static let sessionListBottomPadding: CGFloat = 4
    public static let sessionRowHeight: CGFloat = 52
    /// Four 32pt action rows, their three hairline separators, the area's
    /// bottom inset and the margin under the open card. The list reserves this whenever a row's
    /// actions are open; the rename and kill sub-modes render shorter
    /// content inside the same reservation rather than resizing the list.
    public static let expandedActionsHeight: CGFloat = 144

    /// The card around a list of this height, with every vertical inset
    /// rendered by `SessionMenuCard`. The header lives in the bar wings, so it
    /// adds no card height.
    public static func cardHeight(listHeight: CGFloat, hasError: Bool = false) -> CGFloat {
        listTopPadding
            + listHeight
            + sessionListBottomPadding
            + cardBottomPadding
            + (hasError ? errorRowHeight : 0)
    }

    /// Metrics for the inline action list (Rename, Copy, Reveal, Kill).
    /// The hover resolver below depends on them, so they live here rather
    /// than as literals inside the SwiftUI tree.
    public static let actionRowHeight: CGFloat = 32
    public static let actionRowSpacing: CGFloat = 1
    /// The action glyph's square and its gap to the label, shared by the menu
    /// rows, the rename field and the kill question that replace them.
    public static let actionGlyphSize: CGFloat = 18
    public static let actionGlyphSpacing: CGFloat = 8

    /// Which action entry sits under a pointer at a list-local position.
    ///
    /// Per-row `.onHover` enter/exit pairs come from AppKit tracking areas
    /// that are replaced while the row's expansion spring animates, so the
    /// highlight could trail the pointer or skip an entry. Deriving the index
    /// from the pointer position on every continuous-hover sample makes the
    /// highlight exactly as current as the last mouse event. The hairline gap
    /// between entries counts toward the row above it, so the pointer never
    /// crosses a dead zone inside the list.
    public static func actionRowIndex(
        x: CGFloat,
        y: CGFloat,
        listWidth: CGFloat,
        rowCount: Int
    ) -> Int? {
        guard rowCount > 0, x >= 0, x < listWidth, y >= 0 else { return nil }
        let rowStride = actionRowHeight + actionRowSpacing
        let listHeight = CGFloat(rowCount) * rowStride - actionRowSpacing
        guard y < listHeight else { return nil }
        return min(Int(y / rowStride), rowCount - 1)
    }

    /// The whole list. Only one taller than its display has room for scrolls.
    public static func sessionListHeight(
        sessionCount: Int,
        hasExpandedActions: Bool,
        permissionBlocksHeight: CGFloat = 0
    ) -> CGFloat {
        let count = max(0, sessionCount)
        let rowsHeight = CGFloat(count) * sessionRowHeight
        let actionsHeight = hasExpandedActions ? expandedActionsHeight : 0
        return rowsHeight + actionsHeight + permissionBlocksHeight
    }

    /// The plan limits open over the list and outside its scrolling: each
    /// agent's name, a line for each of its two limits, and the margin and
    /// hairline that close them.
    public static let usageLimitLineHeight: CGFloat = 22
    public static let usageLimitsBottomPadding: CGFloat = 12
    public static let usageLimitsHeight: CGFloat = 3 * usageLimitLineHeight + usageLimitsBottomPadding

    /// What is left for the list, of the height a display has room for, once
    /// the plan limits have theirs.
    public static func maximumListHeight(within available: CGFloat, showsUsageLimits: Bool) -> CGFloat {
        max(sessionRowHeight, available - (showsUsageLimits ? usageLimitsHeight + cardStackSpacing : 0))
    }

    /// Metrics of a permission block. The view frames each part with these
    /// same values, so the height the list reserves is the height it draws.
    public static let permissionBlockBottomPadding: CGFloat = 12
    public static let permissionBlockSpacing: CGFloat = 8
    /// Under the card of a session that shows its actions or a request.
    public static let openCardBottomMargin: CGFloat = 4
    public static let sessionCardHorizontalMargin: CGFloat = 2
    /// The column the row's title starts at: its leading inset, a 16pt icon, a
    /// 9pt status dot, and the 12pt after each.
    public static let sessionTitleLeadingInset: CGFloat = sessionRowLeadingInset + 16 + 12 + 9 + 12
    public static let permissionContentTrailingInset: CGFloat = 18
    public static let permissionHeaderHeight: CGFloat = 20
    /// Shorter content takes only the height it needs. Longer content is cut
    /// and approved in the terminal: a request never scrolls.
    public static let maximumPermissionContentHeight: CGFloat = 200
    /// One line, until the view has measured the content.
    public static let minimumPermissionContentHeight: CGFloat = 30
    /// Deny and Allow once, and below them one row per suggestion.
    public static let permissionButtonsHeight: CGFloat = 32
    public static let permissionSuggestionHeight: CGFloat = 26
    public static let permissionSuggestionSpacing: CGFloat = 4

    public static func permissionContentHeight(measured: CGFloat?) -> CGFloat {
        min(max(measured?.rounded(.up) ?? 0, minimumPermissionContentHeight), maximumPermissionContentHeight)
    }

    public static func permissionContentIsCut(measured: CGFloat?) -> Bool {
        (measured ?? 0) > maximumPermissionContentHeight
    }

    public static func permissionBlockHeight(for request: InteractionRequest, contentHeight: CGFloat?) -> CGFloat {
        let suggestions = request.needsTerminal(contentHeight: contentHeight) ? 0 : CGFloat(request.suggestions.count)
        return permissionHeaderHeight
            + permissionBlockSpacing + permissionContentHeight(measured: contentHeight)
            + permissionBlockSpacing + permissionButtonsHeight
            + (suggestions > 0
                ? permissionBlockSpacing + suggestions * permissionSuggestionHeight
                    + (suggestions - 1) * permissionSuggestionSpacing
                : 0)
            + permissionBlockBottomPadding
    }

    /// What the requests on screen, one per session, add to the list.
    public static func permissionBlocksHeight(
        for requests: [InteractionRequest],
        contentHeights: [UUID: CGFloat]
    ) -> CGFloat {
        requests.reduce(0) { height, request in
            height + permissionBlockHeight(for: request, contentHeight: contentHeights[request.id])
                + openCardBottomMargin
        }
    }
}
