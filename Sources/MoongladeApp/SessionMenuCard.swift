import AppKit
import SwiftUI

import MoongladeCore

struct SessionMenuCard: View {
    private static let terminalActionQueue = DispatchQueue(
        label: "com.moonglade.session-actions",
        qos: .userInitiated
    )
    let store: StateStore
    let coordinator: InteractionCoordinator
    /// How wide the card is laid out.
    let width: CGFloat
    /// How tall the list may grow before it has to scroll.
    let maximumListHeight: CGFloat
    /// Opens the plan limits over the list, when they are shown at all.
    let showsUsageLimits: Bool
    let openUsageSettings: () -> Void
    let dismiss: () -> Void
    let setKeyboardFocus: (Bool) -> Void
    let onRowInteractionChange: (Bool) -> Void
    @State private var errorMessage: String?
    @State private var interaction = SessionMenuInteraction()
    @State private var branchCoordinator = GitBranchResolutionCoordinator()
    /// The row order this menu opened with, held for as long as it is on
    /// screen so no row can slide out from under the pointer mid-reach.
    @State private var pinnedOrder = PinnedSessionOrder()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let usageLimits = UsageLimitSettings()

    /// Read here rather than handed in, so a change to any row invalidates
    /// this card alone and not the bar above it.
    private var sessions: [AgentSession] { store.listedSessions }

    /// How tall each request's content turned out to be.
    @State private var contentHeights: [UUID: CGFloat] = [:]

    /// The oldest request of each session that has a row here. The rest wait
    /// their turn: one question at a time, as the terminal asks them.
    private var requests: [InteractionRequest] {
        let rowIDs = Set(sessions.map(\.id))
        let blockWidth = width - 2 * SessionMenuLayout.contentHorizontalInset
        var askingRowIDs: Set<String> = []
        return coordinator.requests
            .filter { rowIDs.contains($0.sessionRowID) && askingRowIDs.insert($0.sessionRowID).inserted }
            .map { request in
                request.spellingOutOptions { !PermissionRequestView.optionFits($0, width: blockWidth) }
            }
    }

    private func pendingCount(for session: AgentSession) -> Int {
        coordinator.requests.count { $0.sessionRowID == session.id }
    }

    /// As laid out, which is not the store's order while the pin holds.
    private var orderedSessions: [AgentSession] { pinnedOrder.ordered(sessions) }

    private var fullListHeight: CGFloat {
        SessionMenuLayout.sessionListHeight(
            sessionCount: sessions.count,
            hasExpandedActions: interaction.actions.isExpanded,
            permissionBlocksHeight: SessionMenuLayout.permissionBlocksHeight(
                for: requests,
                contentHeights: contentHeights
            )
        )
    }

    /// A row and the request under it scroll apart from each other.
    private enum ScrollTarget: Hashable {
        case row(String)
        case request(UUID)
    }

    var body: some View {
        let requests = requests
        let usageLimitReports = showsUsageLimits && !usageLimits.tools.isEmpty ? store.usageLimitReports : nil
        VStack(alignment: .leading, spacing: SessionMenuLayout.cardStackSpacing) {
            if let usageLimitReports {
                UsageLimitsView(reports: usageLimitReports, openUsageSettings: openUsageSettings)
                    .transition(.opacity)
            }

            if sessions.isEmpty {
                Text("No active sessions")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.45))
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
            } else {
                // The list owns the extra height from inline actions and
                // requests, and shows all of it. It scrolls only when the
                // display has no room for more.
                let maximumListHeight = SessionMenuLayout.maximumListHeight(
                    within: maximumListHeight, showsUsageLimits: usageLimitReports != nil
                )
                let scrolls = fullListHeight > maximumListHeight
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(spacing: 0) {
                            ForEach(orderedSessions) { session in
                                if let statusKind = session.status.summaryKind {
                                    let request = requests.first { $0.sessionRowID == session.id }
                                    let isOpen = request != nil || interaction.actions.sessionID == session.id
                                    // One card around the row and whatever is
                                    // open under it, so nothing floats free
                                    // of the session it belongs to.
                                    VStack(spacing: 0) {
                                        row(for: session, statusKind: statusKind)
                                            .id(ScrollTarget.row(session.id))
                                        // By identity, so the next request
                                        // starts with a misclick guard of
                                        // its own.
                                        ForEach(request.map { [$0] } ?? []) { request in
                                            block(for: request, of: session, among: requests) {
                                                scroll(proxy, to: .request(request.id))
                                            }
                                                .id(ScrollTarget.request(request.id))
                                        }
                                    }
                                    .background {
                                        if isOpen { openCard }
                                    }
                                    .padding(.bottom, isOpen ? SessionMenuLayout.openCardBottomMargin : 0)
                                }
                            }
                        }
                    }
                    .scrollDisabled(!scrolls)
                    .frame(height: min(fullListHeight, maximumListHeight))
                    .onChange(of: interaction.actions.sessionID) { _, sessionID in
                        guard scrolls, let sessionID else { return }
                        scroll(proxy, to: .row(sessionID), anchor: .bottom)
                    }
                    .onChange(of: interaction.keyboardRequestID) { _, requestID in
                        // Without an anchor it only moves what is not whole on
                        // screen: keys must not act on what cannot be seen.
                        guard scrolls, let requestID else { return }
                        scroll(proxy, to: .request(requestID))
                    }
                }
                .padding(.bottom, SessionMenuLayout.sessionListBottomPadding)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
            }
        }
        .padding(.horizontal, SessionMenuLayout.contentHorizontalInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, SessionMenuLayout.listTopPadding)
        .padding(.bottom, SessionMenuLayout.cardBottomPadding)
        // The whole panel can collapse while a row interaction is open;
        // neither the interaction lock nor the keyboard may outlive the card.
        .onDisappear {
            onRowInteractionChange(false)
            setKeyboardFocus(false)
        }
        .onAppear {
            pinnedOrder.record(sessions)
            reconcileInteraction()
        }
        // Only appearances and departures need learning; a status or timestamp
        // change redraws a row in place, and the pin absorbs the reordering.
        // A departure can take the row whose actions are open with it.
        .onChange(of: sessions.map(\.id)) { _, _ in
            pinnedOrder.record(sessions)
            reconcileInteraction()
        }
        // An answer, a withdrawal or the terminal can end a request that has
        // the keyboard.
        .onChange(of: requests.map(\.id)) { _, _ in reconcileInteraction() }
    }

    /// Every change to what is open goes through here, so the menu's hold and
    /// the panel's keyboard always follow the combined state, and only when it
    /// changes. Called directly rather than from `onChange`: a field can take
    /// the focus only once the panel may be key.
    private func updateInteraction(_ change: (inout SessionMenuInteraction) -> Void) {
        let previous = interaction
        var next = previous
        change(&next)
        guard next != previous else { return }
        interaction = next
        if next.needsKeyboard != previous.needsKeyboard {
            setKeyboardFocus(next.needsKeyboard)
        }
        if next.holdsMenuOpen != previous.holdsMenuOpen {
            onRowInteractionChange(next.holdsMenuOpen)
        }
    }

    private func reconcileInteraction() {
        updateInteraction {
            $0.reconcile(liveSessionIDs: sessions.map(\.id), liveRequests: requests)
        }
        let liveIDs = Set(requests.map(\.id))
        contentHeights = contentHeights.filter { liveIDs.contains($0.key) }
    }

    private func scroll(_ proxy: ScrollViewProxy, to target: ScrollTarget, anchor: UnitPoint? = nil) {
        DispatchQueue.main.async {
            withAnimation(
                reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.9)
            ) {
                proxy.scrollTo(target, anchor: anchor)
            }
        }
    }

    /// The panel's hairline glass at the size of a session, the same whether it
    /// shows actions or a request. The wallpaper's light still comes through.
    private var openCard: some View {
        let outline = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return outline
            .fill(.white.opacity(0.07))
            .overlay(outline.strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
            .padding(.horizontal, SessionMenuLayout.sessionCardHorizontalMargin)
    }

    private func block(
        for request: InteractionRequest,
        of session: AgentSession,
        among requests: [InteractionRequest],
        scrollIntoView: @escaping () -> Void
    ) -> some View {
        PermissionRequestView(
            request: request,
            waitingCount: pendingCount(for: session) - 1,
            sessionTitle: store.displayName(for: session),
            interaction: interaction,
            contentHeight: contentHeights[request.id],
            sessionIDs: orderedSessions.map(\.id),
            requestIDs: requests.map(\.id),
            contentWasMeasured: { contentHeights[request.id] = $0 },
            takeKeyboard: { updateInteraction { $0.takeKeyboard(for: request.id) } },
            releaseKeyboard: { updateInteraction { $0.releaseKeyboard() } },
            answer: { coordinator.answer(request.id, with: $0) },
            openTerminal: { focusSession(session) },
            scrollIntoView: scrollIntoView
        )
    }

    private func row(
        for session: AgentSession,
        statusKind: SessionStatusSummary.StatusEntry.Kind
    ) -> some View {
        SessionRow(
            session: session,
            statusKind: statusKind,
            title: store.displayName(for: session),
            renamePrefill: store.nameOverrides.displayName(for: session) ?? "",
            pendingPermissionRequests: pendingCount(for: session),
            isPractice: session.id == store.practiceSession?.id,
            isActionsExpanded: interaction.actions.sessionID == session.id,
            toggleActions: { toggleActions(for: session) },
            focus: focusSession,
            rename: { store.rename($0, to: $1) },
            kill: killSession,
            setKeyboardFocus: { isActive in
                updateInteraction { $0.setRenaming(session.id, isActive: isActive) }
            },
            branchCoordinator: branchCoordinator
        )
    }

    private func toggleActions(for session: AgentSession) {
        errorMessage = nil
        withAnimation(
            reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.9)
        ) {
            updateInteraction { $0.toggleActions(session.id) }
        }
    }

    /// The kill waits up to two grace periods; keep it off the main thread.
    /// The state document needs no cleanup here: the scheduler's exit
    /// watcher sees the death and the reaper removes it on its tick.
    private func killSession(_ session: AgentSession) {
        errorMessage = nil
        Self.terminalActionQueue.async {
            do {
                try TerminationService.terminate(session)
            } catch {
                DispatchQueue.main.async {
                    errorMessage = SessionActionMessage.killFailure
                }
            }
        }
    }

    private func focusSession(_ session: AgentSession) {
        guard !store.openPractice(session) else {
            dismiss()
            return
        }
        // FocusService shells out to osascript/tmux and waits for the app to
        // come forward, which can take seconds; keep it off the main thread
        // so the menu stays responsive.
        errorMessage = nil
        let stateDirectoryURL = store.stateDirectoryURL
        Self.terminalActionQueue.async {
            do {
                let latest = try StateRepository(directoryURL: stateDirectoryURL)
                    .loadSessions()
                    .first { $0.id == session.id }
                guard let latest else { throw FocusError.sessionUnavailable }
                let searches = UserDefaults.standard.bool(forKey: AccessibilityWindows.enabledDefaultsKey)
                let outcome = try FocusService.focus(
                    latest, in: WorkspaceHostApplications(),
                    searching: searches ? { AccessibilityWindows(of: $0) } : nil
                )
                DispatchQueue.main.async {
                    if let message = SessionActionMessage.focusResult(outcome) {
                        errorMessage = message
                    } else {
                        dismiss()
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    errorMessage = SessionActionMessage.focusFailure(error)
                }
            }
        }
    }
}
