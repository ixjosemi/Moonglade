import AppKit
import SwiftUI

import MoongladeCore

struct SessionRow: View {
    let session: AgentSession
    /// The live status in the bar's vocabulary. The card hands over only
    /// sessions that have one; an ended session never becomes a row.
    let statusKind: SessionStatusSummary.StatusEntry.Kind
    let title: String
    let renamePrefill: String
    let pendingPermissionRequests: Int
    /// The setup window's example, with nothing behind it to act on.
    let isPractice: Bool
    let isActionsExpanded: Bool
    let toggleActions: () -> Void
    let focus: (AgentSession) -> Void
    let rename: (AgentSession, String) -> Void
    let kill: (AgentSession) -> Void
    let setKeyboardFocus: (Bool) -> Void
    let branchCoordinator: GitBranchResolutionCoordinator

    /// Sub-modes of the inline action area: the button strip, the rename
    /// field, or the kill confirmation. All live inside the row itself so
    /// nothing ever floats outside the notch silhouette.
    private enum ActionMode { case menu, renaming, confirmingKill }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var branchName: String?
    @State private var mode: ActionMode = .menu
    @State private var renameDraft = ""
    /// Which action entry the pointer is on, keyed by label. One selection for
    /// the whole list, so an exit that arrives late cannot unlight the entry
    /// the pointer actually reached.
    @State private var hoveredAction = HoverSelection<String>()
    /// Measured width of the inline menu list, fed to the geometric hover
    /// resolver. Zero until the first layout pass; the per-row fallback
    /// covers that window.
    @State private var actionListWidth: CGFloat = 0
    @FocusState private var renameFieldIsFocused: Bool

    /// The answer comes first: until it is given, the row offers no other
    /// actions.
    private var isAsking: Bool { pendingPermissionRequests > 0 }

    private var offersActions: Bool { !isAsking && !isPractice }

    private var isOpen: Bool { isAsking || isActionsExpanded }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                // The system wakes this view on minute boundaries while the
                // row is on screen — no timers, no polling while collapsed.
                // The elapsed time and the spoken label both read from it.
                TimelineView(.everyMinute) { context in
                    let elapsed = SessionDurationFormatter.string(
                        from: session.startedAt,
                        to: context.date
                    )
                    Button {
                        focus(session)
                    } label: {
                        mainRow(elapsed: elapsed).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    // The label lives on this button alone: on the row's
                    // container it would be inherited by every control in
                    // it, and Kill would read as the session's name.
                    .accessibilityLabel(SessionAccessibility.rowLabel(
                        tool: session.tool,
                        title: title,
                        status: statusKind,
                        elapsed: elapsed,
                        runningSubagents: session.runningSubagentCount,
                        pendingPermissionRequests: pendingPermissionRequests
                    ))
                    .accessibilityHint(isPractice ? "Finishes the practice" : "Opens the app running this session")
                }
                // The chevron sits beside — not inside — the focus button,
                // so each click has exactly one unambiguous target.
                chevronButton
                    .opacity(offersActions ? 1 : 0)
                    .disabled(!offersActions)
                    .accessibilityHidden(!offersActions)
                    .padding(.trailing, 12)
            }
            // A right (or control) click also expands the actions inline;
            // the catcher passes every other event through.
            .overlay(RightClickCatcher(onRightClick: { if !isPractice { toggleActions() } }))
            if isActionsExpanded {
                // The entries' own 10pt inset lands their icons under the
                // row's title.
                actionArea
                    .padding(.leading, SessionMenuLayout.sessionTitleLeadingInset - 11)
                    .padding(.trailing, 8)
                    .padding(.bottom, 8)
                    .transition(.opacity)
            }
        }
        .background(
            // Hover reads on both extremes of the background — near-solid
            // black at the top, translucent glass below — via a hairline
            // border plus a whisper of light fill; a heavy wash in either
            // direction fails on one of the two. An open row is already on
            // the card the menu draws, and a highlight inside it would read
            // as a second one.
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.white.opacity(isHovered && !isOpen ? 0.05 : 0))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.white.opacity(isHovered && !isOpen ? 0.12 : 0), lineWidth: 0.5)
                )
                .padding(.horizontal, SessionMenuLayout.sessionCardHorizontalMargin)
        )
        .onHover { isHovered = $0 }
        .onChange(of: isActionsExpanded) { _, _ in
            endRenameKeyboard()
            mode = .menu
        }
        // Each mode shows a different set of entries. The ones leaving cannot
        // be relied on to report their exit, so the selection starts empty and
        // the entry under the pointer re-announces itself as it appears.
        .onChange(of: mode) { _, _ in hoveredAction.clear() }
        .onDisappear { endRenameKeyboard() }
        // Lazy rows request branch data only while visible. Disappearance
        // cancels queued work through the coordinator; the menu-scoped cache
        // is discarded on close so a later open sees branch switches.
        .task(id: session.currentStep == nil ? session.cwd : nil) { [cwd = session.cwd] in
            branchName = nil
            guard session.currentStep == nil else { return }
            let resolved = await branchCoordinator.branchName(forWorkingDirectory: cwd)
            guard !Task.isCancelled else { return }
            branchName = resolved
        }
    }

    private func mainRow(elapsed: String) -> some View {
        HStack(spacing: 12) {
            AgentIconView(tool: session.tool)
            StatusGlyph(kind: statusKind, dotDiameter: 9)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.94))
                    .lineLimit(1)
                // The title belongs to the tab now, so the directory keeps
                // the project context here, followed by the pipeline step —
                // which outranks the branch: convoy targets worktrees whose
                // directory name already carries it — or the git branch, and
                // by how many subagents run, whatever the session's own state.
                HStack(spacing: 3) {
                    Image(systemName: "folder")
                        .font(.system(size: 9, weight: .semibold))
                    Text(SessionTitleFormatter.truncate(session.projectName, to: 30))
                        .font(.system(size: 11, design: .monospaced))
                    if let currentStep = session.currentStep {
                        Text("·")
                        Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                            .font(.system(size: 9, weight: .semibold))
                        Text(currentStep)
                            .font(.system(size: 11, design: .monospaced))
                    } else if let branch = branchName {
                        Text("·")
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 9, weight: .semibold))
                        Text(branch)
                            .font(.system(size: 11, design: .monospaced))
                    }
                    if session.runningSubagentCount > 0 {
                        // Never shortened: a long branch gives way to it.
                        HStack(spacing: 3) {
                            Text("·")
                            MenuGlyph(kind: .subagent, size: 12)
                            Text(SubagentCountFormatter.string(for: session.runningSubagentCount))
                                .font(.system(size: 11, design: .monospaced))
                        }
                        .fixedSize()
                    }
                }
                // An open row has no highlight to answer the pointer with.
                .foregroundStyle(.white.opacity(isOpen && isHovered ? 0.8 : 0.55))
                .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(elapsed)
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.45))
        }
        .padding(.leading, SessionMenuLayout.sessionRowLeadingInset)
        .padding(.trailing, 10)
        .frame(height: SessionMenuLayout.sessionRowHeight)
    }

    private var chevronButton: some View {
        Button(action: toggleActions) {
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white.opacity(isHovered || isActionsExpanded ? 0.65 : 0.3))
                .rotationEffect(.degrees(isActionsExpanded ? 180 : 0))
                .frame(width: 24, height: 24)
                .background(Circle().fill(.white.opacity(isActionsExpanded ? 0.1 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Actions for \(title)")
    }

    /// Binds one action entry to the row's single hover selection. Every entry
    /// goes through here so the binding is written once.
    private func actionRow(
        _ label: String,
        glyph: MenuGlyph.Kind,
        isDestructive: Bool = false,
        action: @escaping () -> Void
    ) -> ActionListRow {
        ActionListRow(
            label: label,
            glyph: glyph,
            isDestructive: isDestructive,
            isHovered: hoveredAction.hovered == label,
            setHovered: { hoveredAction.update(label, isHovered: $0) },
            action: action
        )
    }

    /// One source of order for the inline menu: the rows render from this
    /// array and the continuous-hover resolver indexes back into it, so the
    /// highlight can never disagree with the visible order.
    private var menuActions: [InlineMenuAction] {
        [
            InlineMenuAction(label: "Rename Session", glyph: .rename, perform: beginRename),
            InlineMenuAction(label: "Copy Project Path", glyph: .copyPath) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(session.cwd, forType: .string)
                toggleActions()
            },
            InlineMenuAction(label: "Reveal in Finder", glyph: .reveal) {
                NSWorkspace.shared.activateFileViewerSelecting(
                    [URL(fileURLWithPath: session.cwd)]
                )
                toggleActions()
            },
            InlineMenuAction(label: "Kill Session", glyph: .kill, isDestructive: true) {
                switchMode(to: .confirmingKill)
            },
        ]
    }

    @ViewBuilder
    private var actionArea: some View {
        switch mode {
        case .menu:
            menuActionList
                .transition(.opacity)
        case .renaming:
            // The field wears the same glass as the action rows — hairline
            // border over a whisper of light — and answers focus by waking
            // the hairline rather than growing chrome.
            HStack(spacing: 8) {
                HStack(spacing: SessionMenuLayout.actionGlyphSpacing) {
                    MenuGlyph(kind: .rename)
                        .foregroundStyle(.white.opacity(0.5))
                    ZStack(alignment: .leading) {
                        // macOS does not honour styling on a TextField
                        // prompt, and the system placeholder colour sinks
                        // into the glass, so the prompt is drawn by hand
                        // and the field's own prompt is suppressed.
                        if renameDraft.isEmpty {
                            Text(session.projectName)
                                .foregroundStyle(.white.opacity(0.45))
                                .allowsHitTesting(false)
                        }
                        TextField(
                            "Session name",
                            text: $renameDraft,
                            prompt: Text(verbatim: "")
                        )
                        .textFieldStyle(.plain)
                        .foregroundStyle(.white.opacity(0.94))
                        .focused($renameFieldIsFocused)
                        .onSubmit(commitRename)
                        .onExitCommand(perform: cancelRename)
                    }
                    .font(.system(size: 12.5, weight: .medium))
                }
                .padding(.horizontal, 10)
                .frame(height: SessionMenuLayout.actionRowHeight)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(.white.opacity(renameFieldIsFocused ? 0.08 : 0.05))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(
                                    .white.opacity(renameFieldIsFocused ? 0.22 : 0.1),
                                    lineWidth: 0.5
                                )
                        )
                )
                iconButton("checkmark", accessibilityLabel: "Save name", action: commitRename)
                iconButton("xmark", accessibilityLabel: "Cancel rename", action: cancelRename)
            }
            .padding(.horizontal, 2)
            .transition(.opacity)
        case .confirmingKill:
            // One calm line: the question breathes at the leading edge and
            // the verdict waits at the trailing one — capsules echoing the
            // pill silhouette, with the destructive one in red glass.
            HStack(spacing: SessionMenuLayout.actionGlyphSpacing) {
                MenuGlyph(kind: .killWarning)
                    .foregroundStyle(Color.red.opacity(0.85))
                Text("Kill the process and close its pane?")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.78))
                    .lineLimit(1)
                Spacer(minLength: 8)
                confirmCapsule("Cancel", isDestructive: false) {
                    switchMode(to: .menu)
                }
                confirmCapsule("Kill", isDestructive: true) {
                    kill(session)
                    toggleActions()
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, 4)
            .frame(height: SessionMenuLayout.actionRowHeight)
            .transition(.opacity)
        }
    }

    /// The list resolves its highlight geometrically on every pointer sample:
    /// per-row `.onHover` still runs as the fallback for a pointer that is
    /// already resting where a row appears, but any movement recomputes the
    /// selection from the pointer's position, so the highlight can never trail
    /// the pointer while the expansion spring is replacing tracking areas.
    private var menuActionList: some View {
        let actions = menuActions
        return VStack(spacing: SessionMenuLayout.actionRowSpacing) {
            ForEach(actions) { entry in
                actionRow(
                    entry.label,
                    glyph: entry.glyph,
                    isDestructive: entry.isDestructive,
                    action: entry.perform
                )
            }
        }
        .background(
            GeometryReader { geometry in
                Color.clear
                    .onAppear { actionListWidth = geometry.size.width }
                    .onChange(of: geometry.size.width) { _, width in
                        actionListWidth = width
                    }
            }
        )
        .onContinuousHover(coordinateSpace: .local) { phase in
            switch phase {
            case let .active(location):
                guard let index = SessionMenuLayout.actionRowIndex(
                    x: location.x,
                    y: location.y,
                    listWidth: actionListWidth,
                    rowCount: actions.count
                ) else { return }
                // Samples arrive at pointer frequency; only a change in the
                // resolved entry may invalidate the view.
                let label = actions[index].label
                guard hoveredAction.hovered != label else { return }
                hoveredAction.update(label, isHovered: true)
            case .ended:
                guard hoveredAction.hovered != nil else { return }
                hoveredAction.clear()
            }
        }
    }

    /// Rename's confirm/cancel: circles cut from the same glass as the rows,
    /// sized against the field so the trio reads as one control.
    private func iconButton(
        _ systemImage: String,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        let isHovered = hoveredAction.hovered == accessibilityLabel
        return Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white.opacity(isHovered ? 0.95 : 0.7))
                .frame(width: 28, height: 28)
        }
        .buttonStyle(HairlineGlassButtonStyle(shape: Circle(), isHovered: isHovered))
        .onHover { hoveredAction.update(accessibilityLabel, isHovered: $0) }
        .accessibilityLabel(accessibilityLabel)
    }

    /// Kill confirmation verdicts: capsules matching the app's pill
    /// silhouette. The destructive one wears red glass; the neutral one the
    /// standard hairline treatment.
    private func confirmCapsule(
        _ label: String,
        isDestructive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let isHovered = hoveredAction.hovered == label
        return Button(action: action) {
            Text(label)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(
                    isDestructive
                        ? Color.red.opacity(isHovered ? 1 : 0.9)
                        : Color.white.opacity(isHovered ? 0.95 : 0.8)
                )
                .padding(.horizontal, 13)
                .frame(height: 26)
        }
        .buttonStyle(HairlineGlassButtonStyle(
            shape: Capsule(style: .continuous),
            isHovered: isHovered,
            tint: isDestructive ? .red : nil
        ))
        .onHover { hoveredAction.update(label, isHovered: $0) }
        .accessibilityLabel(label)
    }

    /// Sub-mode swaps cross-fade with the same spring the row opened with,
    /// so the area reads as one surface changing its mind rather than a
    /// hard cut between unrelated panels.
    private func switchMode(to newMode: ActionMode) {
        withAnimation(
            reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.9)
        ) {
            mode = newMode
        }
    }

    private func beginRename() {
        renameDraft = renamePrefill
        switchMode(to: .renaming)
        // The panel refuses key status except during this edit; grant it
        // first, then focus the field once the window can accept it.
        setKeyboardFocus(true)
        DispatchQueue.main.async { renameFieldIsFocused = true }
    }

    private func commitRename() {
        rename(session, renameDraft)
        endRenameKeyboard()
        toggleActions()
    }

    private func cancelRename() {
        endRenameKeyboard()
        switchMode(to: .menu)
    }

    private func endRenameKeyboard() {
        guard mode == .renaming else { return }
        renameFieldIsFocused = false
        setKeyboardFocus(false)
    }
}
