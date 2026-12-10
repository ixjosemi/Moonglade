import AppKit
import Combine
import SwiftUI

import MoongladeCore

struct NotchWidgetView: View {
    @Bindable var store: StateStore
    @AppStorage("hideWhenEmpty") private var hideWhenEmpty = false
    @AppStorage("glassFrostRadiusNotch") private var notchFrostRadius = NotchGlassStyle.defaultFrostRadius
    @AppStorage("glassTintOpacityNotch") private var notchTintOpacity = NotchGlassStyle.defaultTintOpacity
    @AppStorage("glassFrostRadiusPill") private var pillFrostRadius = NotchGlassStyle.defaultFrostRadius
    @AppStorage("glassTintOpacityPill") private var pillTintOpacity = NotchGlassStyle.defaultTintOpacity
    @Environment(\.openSettings) private var openSettings
    let layout: NotchLayout
    @ObservedObject var pointerTracker: NotchPointerTracker
    let requestPointerRefresh: () -> Void
    let onInteractiveRegionChange: (HangingNotchInteractionRegion) -> Void
    let onKeyboardFocusChange: (Bool) -> Void
    let onMenuVisibilityChange: (Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded = false
    @State private var rippleTrigger = 0
    @State private var collapseWorkItem: DispatchWorkItem?
    @State private var hoverExpandWorkItem: DispatchWorkItem?
    @State private var isHoveringPanel = false
    @State private var openMenuTrackingCount = 0
    @State private var rowInteractionActive = false
    @State private var outsideClickMonitor: Any?
    @State private var latestMeasuredContentHeight: CGFloat = 0

    var body: some View {
        let summary = SessionStatusSummary(sessions: store.sessions)
        let shouldHide = summary.activeSessionCount == 0 && hideWhenEmpty
        let leftEntries = summary.visibleEntries.filter { $0.kind != .blocked }
        let rightEntries = summary.visibleEntries.filter { $0.kind == .blocked }
        let showsIdleMark = summary.activeSessionCount == 0
        let naturalLeftWidth = layout.statusWingWidth(
            side: .left,
            visibleIndicatorCount: leftEntries.count,
            showsIdleMark: showsIdleMark
        )
        let naturalRightWidth = layout.statusWingWidth(
            side: .right,
            visibleIndicatorCount: rightEntries.count,
            showsIdleMark: false
        )
        let wingWidths = layout.balancedStatusWingWidths(
            leftWidth: naturalLeftWidth,
            rightWidth: naturalRightWidth
        )
        let leftWidth = wingWidths.left
        let rightWidth = wingWidths.right
        let barWidth = leftWidth + layout.notchWidth + rightWidth
        let barLeadingOffset = layout.barLeadingOffset(
            leftWidth: leftWidth,
            rightWidth: rightWidth
        )
        let menuWidth = layout.width
        // The notch's straight sides sit a shoulder radius inside the panel,
        // so its card content narrows by the same amount per side to keep
        // the visual margin the bubble gets from its own edges.
        let menuContentWidth = NotchLayout.contentWidth(forExpandedPanelWidth: menuWidth)
            - 2 * layout.expandedContentSideInset
        let headerWings = layout.expandedHeaderWingWidths()
        let compactInteractiveFrame = DisplayFrame(
            minX: barLeadingOffset,
            minY: layout.topGap,
            width: barWidth,
            height: layout.height
        )

        // One view tree for both presentations: the bar never leaves the
        // hierarchy, so expanding animates the shared silhouette growing out
        // of the notch instead of cross-fading between two layouts. The bar
        // stays pinned to the camera housing the whole time: the outer offset
        // and the row's inner offset always sum to barLeadingOffset.
        ZStack(alignment: .topLeading) {
            if !shouldHide {
                VStack(alignment: .leading, spacing: 0) {
                    // The top row swaps between the compact status bar and the
                    // expanded header living in the wings beside the camera.
                    // Both layers stay resident: each inner offset cancels the
                    // outer animated offset, so every camera cutout remains
                    // pinned over the housing for the whole spring and the
                    // swap reads as a pure cross-fade. Opacity-0 views still
                    // hit-test, hence the explicit gates.
                    ZStack(alignment: .topLeading) {
                        Button(action: openMenu) {
                            barRow(
                                leftEntries: leftEntries,
                                rightEntries: rightEntries,
                                showsIdleMark: showsIdleMark,
                                leftWidth: leftWidth,
                                rightWidth: rightWidth
                            )
                            .contentShape(silhouette)
                        }
                        .buttonStyle(.plain)
                        // One element for the whole bar: the counts it draws
                        // are its name, and opening the menu is its action.
                        .accessibilityLabel(summary.accessibilityLabel)
                        .accessibilityHint("Shows the active sessions")
                        .frame(width: barWidth, height: layout.height)
                        .offset(x: isExpanded ? barLeadingOffset : 0)
                        .opacity(isExpanded ? 0 : 1)
                        .allowsHitTesting(!isExpanded)

                        expandedHeaderRow(
                            sessionCount: store.sessions.count,
                            wings: headerWings
                        )
                        .frame(width: menuWidth, height: layout.height)
                        .offset(x: isExpanded ? 0 : -barLeadingOffset)
                        .opacity(isExpanded ? 1 : 0)
                        .allowsHitTesting(isExpanded)
                    }
                    if isExpanded {
                        SessionMenuCard(
                            sessions: store.sessions,
                            stateDirectoryURL: store.stateDirectoryURL,
                            dismiss: collapseMenu,
                            sessionTitle: { store.displayName(for: $0) },
                            overrideName: { store.nameOverrides.displayName(for: $0) },
                            rename: { store.rename($0, to: $1) },
                            setKeyboardFocus: onKeyboardFocusChange,
                            onRowInteractionChange: { isActive in
                                rowInteractionActive = isActive
                                if isActive {
                                    cancelPendingCollapse()
                                } else {
                                    settleAfterDetachedInteraction()
                                }
                            }
                        )
                        .frame(width: menuContentWidth)
                        .frame(width: menuWidth, alignment: .center)
                        .transition(.opacity)
                    }
                }
                .frame(width: isExpanded ? menuWidth : barWidth, alignment: .topLeading)
                // The pill's expanded bubble has no camera band above the
                // header, so it gains breathing room between its rounded top
                // edge and the title, plus matching room under the last row;
                // collapsed keeps the tight capsule.
                .padding(.top, isExpanded ? layout.expandedHeaderTopPadding : 0)
                .padding(.bottom, isExpanded ? layout.expandedBottomPadding : 0)
                .background(
                    // The band beside the camera stays explicit pure black so
                    // the drop reads as part of the screen edge; below it the
                    // scrim fades into behind-window glass. Pill mode has no
                    // camera to hide and keeps a flat tint over the glass.
                    //
                    // The ripple warps only the scrim: it is pure vector, so
                    // it always rasterizes. The content above holds AppKit-
                    // backed views (the session list's scroll view) that a
                    // layer effect would render blank, and the glass below is
                    // window-server fed and must stay out of any effect.
                    NotchGlassScrim(
                        silhouette: silhouette,
                        barBandHeight: layout.height,
                        presentation: layout.presentation,
                        tintOpacity: layout.presentation == .pill
                            ? pillTintOpacity : notchTintOpacity
                    )
                    .modifier(ExpansionRippleEffect(trigger: rippleTrigger))
                )
                .background(
                    NotchGlassBackdrop(
                        presentation: layout.presentation,
                        frostRadius: layout.presentation == .pill
                            ? pillFrostRadius : notchFrostRadius
                    )
                )
                // Do not clip the compact counters to the curved silhouette:
                // the physical camera already owns the central cutout, while
                // clipping here shaves off the leading spinner before it can
                // reach the safe area beside that cutout.
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(
                            key: InteractiveHeightPreferenceKey.self,
                            value: geometry.size.height
                        )
                    }
                }
                // Gestures live on the silhouette, not the outer frame: the
                // panel is always expanded-height, so the outer frame covers
                // transparent dead space below the visible shape.
                .contentShape(silhouette)
                .contextMenu {
                    SettingsLink {
                        Label("Moonglade Settings", systemImage: "gearshape")
                    }
                    Divider()
                    Button {
                        NSApp.terminate(nil)
                    } label: {
                        Label("Quit Moonglade", systemImage: "power")
                    }
                }
                // A session row's context menu is an NSMenu window outside
                // this view: opening it fires a hover exit that would
                // collapse the panel — and the menu with it — mid-read.
                .onReceive(
                    NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)
                ) { _ in
                    openMenuTrackingCount += 1
                    cancelPendingCollapse()
                }
                .onReceive(
                    NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)
                ) { _ in
                    openMenuTrackingCount = max(0, openMenuTrackingCount - 1)
                    settleAfterDetachedInteraction()
                }
                // Offset the rendered surface *after* attaching its shape and
                // hover tracking. Applying offset first leaves those later
                // modifiers at the unshifted panel origin: pill
                // hover then misses entirely and notch hover lands in empty
                // space to the left of the visible bar. The vertical offset
                // floats the pill below the screen edge — further while the
                // bubble is open; the notch keeps zero gap in both states.
                .offset(
                    x: isExpanded ? 0 : barLeadingOffset,
                    y: isExpanded ? layout.expandedTopGap : layout.topGap
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(
            reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.86),
            value: isExpanded
        )
        .onChange(of: pointerTracker.snapshot) { _, snapshot in
            handlePointerContainmentChange(snapshot)
        }
        .onReceive(pointerTracker.hoverExpansionRequests) { location in
            handleHoverExpansionRequest(location, compactFrame: compactInteractiveFrame)
        }
        .onAppear {
            publishInteractiveRegion(
                compactFrame: compactInteractiveFrame,
                measuredContentHeight: latestMeasuredContentHeight,
                isExpanded: isExpanded,
                isHidden: shouldHide
            )
            requestPointerRefresh()
            onMenuVisibilityChange(isExpanded)
        }
        .onPreferenceChange(InteractiveHeightPreferenceKey.self) { measuredHeight in
            latestMeasuredContentHeight = measuredHeight
            publishInteractiveRegion(
                compactFrame: compactInteractiveFrame,
                measuredContentHeight: measuredHeight,
                isExpanded: isExpanded,
                isHidden: shouldHide
            )
        }
        .onChange(of: isExpanded) { _, isVisible in
            if isVisible, !reduceMotion {
                rippleTrigger += 1
            }
            publishInteractiveRegion(
                compactFrame: compactInteractiveFrame,
                measuredContentHeight: latestMeasuredContentHeight,
                isExpanded: isVisible,
                isHidden: shouldHide
            )
            updateOutsideClickMonitor(menuIsVisible: isVisible)
            onMenuVisibilityChange(isVisible)
        }
        .onChange(of: compactInteractiveFrame) { _, newFrame in
            publishInteractiveRegion(
                compactFrame: newFrame,
                measuredContentHeight: latestMeasuredContentHeight,
                isExpanded: isExpanded,
                isHidden: shouldHide
            )
            requestPointerRefresh()
        }
        .onChange(of: shouldHide) { _, isHidden in
            publishInteractiveRegion(
                compactFrame: compactInteractiveFrame,
                measuredContentHeight: latestMeasuredContentHeight,
                isExpanded: isExpanded,
                isHidden: isHidden
            )
        }
        .onDisappear {
            updateOutsideClickMonitor(menuIsVisible: false)
            onMenuVisibilityChange(false)
        }
        .onChange(of: store.sessions.isEmpty) { _, isNowEmpty in
            if isNowEmpty { collapseMenu() }
        }
    }

    // MARK: Bar

    private func barRow(
        leftEntries: [SessionStatusSummary.StatusEntry],
        rightEntries: [SessionStatusSummary.StatusEntry],
        showsIdleMark: Bool,
        leftWidth: CGFloat,
        rightWidth: CGFloat
    ) -> some View {
        // Wings span the full bar height so the click targets reach the top
        // edge of the screen — the natural place to slam the pointer. Only
        // states with a nonzero count take up a slot. Every indicator is a
        // fixed slot and wing widths add up exactly, so padding stays
        // symmetric on both pill and notch — no slack parked at either end.
        HStack(spacing: 0) {
            Group {
                if leftEntries.isEmpty {
                    if showsIdleMark {
                        // Quiet empty state: the app is awake but no agent
                        // is running.
                        Image(systemName: "moon.zzz.fill")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.32))
                            .frame(maxWidth: .infinity)
                    }
                } else {
                    HStack(spacing: 0) {
                        Spacer(minLength: layout.leftStatusWingLeadingPadding)
                        HStack(spacing: NotchLayout.statusIndicatorSpacing) {
                            ForEach(leftEntries) { entry in
                                StatusSummaryIndicator(
                                    kind: entry.kind,
                                    count: entry.count,
                                    indicatorLayout: .forWing(.left)
                                )
                            }
                        }
                        Spacer(minLength: layout.leftStatusWingTrailingPadding)
                    }
                    .frame(width: leftWidth, height: layout.height, alignment: .leading)
                }
            }
            .frame(width: leftWidth, height: layout.height, alignment: .leading)
            Color.clear
                .frame(width: layout.notchWidth, height: layout.height)
            Group {
                if !rightEntries.isEmpty {
                    HStack(spacing: 0) {
                        Spacer(minLength: layout.rightStatusWingLeadingPadding)
                        HStack(spacing: NotchLayout.statusIndicatorSpacing) {
                            ForEach(rightEntries) { entry in
                                StatusSummaryIndicator(
                                    kind: entry.kind,
                                    count: entry.count,
                                    indicatorLayout: .forWing(.right)
                                )
                            }
                        }
                        Spacer(minLength: layout.rightStatusWingTrailingPadding)
                    }
                    .frame(width: rightWidth, height: layout.height, alignment: .trailing)
                }
            }
            .frame(width: rightWidth, height: layout.height, alignment: .trailing)
        }
    }

    /// Expanded replacement for the compact bar row: the menu header claims
    /// the wings beside the camera cutout instead of a row below it, so the
    /// space flanking the housing carries information rather than padding.
    /// Fixed-height frames center the content vertically in both bar heights.
    private func expandedHeaderRow(
        sessionCount: Int,
        wings: (left: CGFloat, right: CGFloat)
    ) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Active sessions")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))
                Spacer(minLength: 0)
            }
            .padding(
                .leading,
                SessionMenuLayout.expandedHeaderLeadingInset + layout.expandedContentSideInset
            )
            .frame(width: wings.left, height: layout.height, alignment: .leading)
            Color.clear
                .frame(width: layout.notchWidth, height: layout.height)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Text(sessionCount, format: .number)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.35))
                SettingsGearButton {
                    // The settings window is a normal app window: activate
                    // first so it opens frontmost and key — the notch panel
                    // itself never takes that role.
                    NSApp.activate()
                    openSettings()
                    collapseMenu()
                }
            }
            .padding(
                .trailing,
                SessionMenuLayout.expandedHeaderTrailingInset + layout.expandedContentSideInset
            )
            .frame(width: wings.right, height: layout.height, alignment: .trailing)
        }
        .lineLimit(1)
    }

    /// Bar and menu share one silhouette. On a notched display the top
    /// shoulders curve inward from the screen edge while the lower corners
    /// remain circular; the detached pill instead rounds every corner — a
    /// capsule collapsed, a bubble expanded. Compact and expanded use
    /// identical radii; expansion only adds the straight sides between them.
    private var silhouette: HangingNotchShape {
        HangingNotchShape(
            style: layout.cornerStyle,
            topShoulderRadius: HangingNotchMetrics.topShoulderRadius,
            bottomCornerRadius: HangingNotchMetrics.bottomCornerRadius
        )
    }

    // MARK: Menu visibility

    private static let hoverExpandDelay: TimeInterval = 0.15

    private func scheduleExpansion() {
        guard !isExpanded, hoverExpandWorkItem == nil else { return }
        let workItem = DispatchWorkItem {
            isExpanded = true
            hoverExpandWorkItem = nil
        }
        hoverExpandWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hoverExpandDelay, execute: workItem)
    }

    private func openMenu() {
        hoverExpandWorkItem?.cancel()
        hoverExpandWorkItem = nil
        cancelPendingCollapse()
        isExpanded = true
    }

    private func publishInteractiveRegion(
        compactFrame: DisplayFrame,
        measuredContentHeight: CGFloat,
        isExpanded: Bool,
        isHidden: Bool
    ) {
        let frame = HoverInteraction.interactiveFrame(
            compactFrame: compactFrame,
            expandedPanelWidth: layout.width,
            expandedMaximumHeight: layout.expandedHeight,
            measuredContentHeight: measuredContentHeight,
            isExpanded: isExpanded,
            isHidden: isHidden,
            expandedTopInset: layout.expandedTopGap
        )
        let region = HangingNotchInteractionRegion(
            frame: frame,
            cornerStyle: layout.cornerStyle,
            topShoulderRadius: HangingNotchMetrics.topShoulderRadius,
            bottomCornerRadius: HangingNotchMetrics.bottomCornerRadius
        )
        onInteractiveRegionChange(region)
    }

    private func collapseMenu() {
        hoverExpandWorkItem?.cancel()
        hoverExpandWorkItem = nil
        cancelPendingCollapse()
        isExpanded = false
    }

    private func cancelPendingCollapse() {
        collapseWorkItem?.cancel()
        collapseWorkItem = nil
    }

    /// Collapse shortly after the pointer leaves the panel, mirroring how
    /// notch utilities dismiss. Inline row interactions keep it open.
    private func scheduleCollapseOnHoverExit() {
        cancelPendingCollapse()
        hoverExpandWorkItem?.cancel()
        hoverExpandWorkItem = nil
        guard HoverInteraction.shouldCollapse(
            isExpanded: isExpanded,
            isHoveringPanel: isHoveringPanel,
            openMenuTrackingCount: openMenuTrackingCount,
            rowInteractionActive: rowInteractionActive
        ) else { return }
        let workItem = DispatchWorkItem {
            guard HoverInteraction.shouldCollapse(
                isExpanded: isExpanded,
                isHoveringPanel: isHoveringPanel,
                openMenuTrackingCount: openMenuTrackingCount,
                rowInteractionActive: rowInteractionActive
            ) else { return }
            collapseWorkItem = nil
            isExpanded = false
        }
        collapseWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: workItem)
    }

    private func handlePointerContainmentChange(_ snapshot: NotchPointerSnapshot) {
        if snapshot.isInside {
            isHoveringPanel = true
            cancelPendingCollapse()
        } else {
            isHoveringPanel = false
            hoverExpandWorkItem?.cancel()
            hoverExpandWorkItem = nil
            scheduleCollapseOnHoverExit()
        }
    }

    private func handleHoverExpansionRequest(
        _ location: DisplayPoint,
        compactFrame: DisplayFrame
    ) {
        guard HoverInteraction.shouldScheduleExpansion(
            pointer: location,
            compactFrame: compactFrame,
            panelOriginX: layout.originX,
            panelTopY: layout.originY + layout.height,
            isExpanded: isExpanded,
            cornerStyle: layout.cornerStyle,
            topShoulderRadius: HangingNotchMetrics.topShoulderRadius,
            bottomCornerRadius: HangingNotchMetrics.bottomCornerRadius
        ) else { return }
        scheduleExpansion()
    }

    private func settleAfterDetachedInteraction() {
        guard !rowInteractionActive else { return }
        requestPointerRefresh()
        DispatchQueue.main.async {
            if isHoveringPanel {
                cancelPendingCollapse()
            } else {
                scheduleCollapseOnHoverExit()
            }
        }
    }

    private func updateOutsideClickMonitor(menuIsVisible: Bool) {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        guard menuIsVisible else { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { _ in
            collapseMenu()
        }
    }

}

struct HangingNotchShape: Shape {
    var style: HangingNotchCornerStyle = .hangingNotch
    var topShoulderRadius: CGFloat
    var bottomCornerRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topShoulderRadius, bottomCornerRadius) }
        set {
            topShoulderRadius = newValue.first
            bottomCornerRadius = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        Path(HangingNotchGeometry.path(
            in: rect,
            style: style,
            topShoulderRadius: topShoulderRadius,
            bottomCornerRadius: bottomCornerRadius
        ))
    }
}

private struct InteractiveHeightPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// The visible route into the native Settings window, living in the expanded
/// bar's right wing; the silhouette's right-click menu stays as the fallback
/// for when no sessions exist and no menu can open.
private struct SettingsGearButton: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "gearshape")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(isHovered ? 0.75 : 0.35))
                .frame(width: 22, height: 22)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel("Moonglade settings")
    }
}
