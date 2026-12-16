import AppKit
import SwiftUI

import MoongladeCore

struct SessionMenuCard: View {
    private static let terminalActionQueue = DispatchQueue(
        label: "com.moonglade.session-actions",
        qos: .userInitiated
    )
    let store: StateStore
    let dismiss: () -> Void
    let setKeyboardFocus: (Bool) -> Void
    let onRowInteractionChange: (Bool) -> Void
    @State private var errorMessage: String?
    @State private var actionsSelection = SessionActionsSelection()
    @State private var branchCoordinator = GitBranchResolutionCoordinator()
    /// The row order this menu opened with, held for as long as it is on
    /// screen so no row can slide out from under the pointer mid-reach.
    @State private var pinnedOrder = PinnedSessionOrder()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Read here rather than handed in, so a change to any row invalidates
    /// this card alone and not the bar above it.
    private var sessions: [AgentSession] { store.sessions }

    var body: some View {
        VStack(alignment: .leading, spacing: SessionMenuLayout.cardStackSpacing) {
            if sessions.isEmpty {
                Text("No active sessions")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.45))
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
            } else {
                // The list owns the extra height from inline actions. Once
                // several sessions are visible it scrolls instead of growing
                // past the panel and clipping the lower controls.
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(spacing: 0) {
                            ForEach(pinnedOrder.ordered(sessions)) { session in
                                if let statusKind = session.status.summaryKind {
                                    row(for: session, statusKind: statusKind)
                                        .id(session.id)
                                }
                            }
                        }
                    }
                    .frame(height: SessionMenuLayout.sessionListHeight(
                        sessionCount: sessions.count,
                        hasExpandedActions: actionsSelection.isExpanded
                    ))
                    .onChange(of: actionsSelection.sessionID) { _, sessionID in
                        guard let sessionID else { return }
                        DispatchQueue.main.async {
                            withAnimation(
                                reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.9)
                            ) {
                                proxy.scrollTo(sessionID, anchor: .bottom)
                            }
                        }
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
        // the interaction lock must not outlive the card.
        .onDisappear { onRowInteractionChange(false) }
        .onAppear { pinnedOrder.record(sessions) }
        // Only appearances and departures need learning; a status or timestamp
        // change redraws a row in place, and the pin absorbs the reordering.
        // A departure can take the row whose actions are open with it.
        .onChange(of: sessions.map(\.id)) { _, sessionIDs in
            pinnedOrder.record(sessions)
            if actionsSelection.reconcile(liveSessionIDs: sessionIDs) {
                onRowInteractionChange(false)
            }
        }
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
            isActionsExpanded: actionsSelection.sessionID == session.id,
            toggleActions: { toggleActions(for: session) },
            focus: focusSession,
            rename: { store.rename($0, to: $1) },
            kill: killSession,
            setKeyboardFocus: setKeyboardFocus,
            branchCoordinator: branchCoordinator
        )
    }

    private func toggleActions(for session: AgentSession) {
        errorMessage = nil
        withAnimation(
            reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.9)
        ) {
            actionsSelection.toggle(session.id)
        }
        onRowInteractionChange(actionsSelection.isExpanded)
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
        // FocusService shells out to osascript/tmux, which can take
        // hundreds of milliseconds; keep it off the main thread so the
        // menu stays responsive.
        errorMessage = nil
        let stateDirectoryURL = store.stateDirectoryURL
        Self.terminalActionQueue.async {
            do {
                let latest = try StateRepository(directoryURL: stateDirectoryURL)
                    .loadSessions()
                    .first { $0.id == session.id }
                guard let latest else { throw FocusError.sessionUnavailable }
                try FocusService.focus(latest)
                DispatchQueue.main.async {
                    dismiss()
                }
            } catch {
                DispatchQueue.main.async {
                    errorMessage = SessionActionMessage.focusFailure(error)
                }
            }
        }
    }
}
