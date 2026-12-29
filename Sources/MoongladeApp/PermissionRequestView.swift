import AppKit
import SwiftUI

import MoongladeCore

/// The permission request a session is waiting on, inside that session's card
/// and lined up with its title: the tool, what it would do, and the answers.
/// Every part is framed with `SessionMenuLayout`'s own metrics, which the list
/// also uses to reserve the block's height.
struct PermissionRequestView: View {
    private static let optionFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    private static let buttonPadding: CGFloat = 14

    /// Whether a list this wide shows the whole option on its button.
    /// Measured, because no count of characters tells how much of a line a
    /// proportional font takes. Rounded up, with a point to spare for the
    /// difference between AppKit's layout and SwiftUI's.
    static func optionFits(_ label: String, width: CGFloat) -> Bool {
        let button = width - SessionMenuLayout.sessionTitleLeadingInset
            - SessionMenuLayout.permissionContentTrailingInset
        let text = (label as NSString).size(withAttributes: [.font: optionFont]).width.rounded(.up) + 1
        return text <= button - 2 * buttonPadding
    }

    let request: InteractionRequest
    /// Other requests of this session, shown once this one is answered.
    let waitingCount: Int
    let sessionTitle: String
    let interaction: SessionMenuInteraction
    /// How tall the whole content is, once the view has measured it.
    let contentHeight: CGFloat?
    /// What else is in the list: an arrival or a departure restarts the
    /// misclick guard just as a move does.
    let sessionIDs: [String]
    let requestIDs: [UUID]
    let contentWasMeasured: (CGFloat) -> Void
    let takeKeyboard: () -> Void
    /// Whichever request has it: a click can move the focus to another block,
    /// and Esc has to work from there too.
    let releaseKeyboard: () -> Void
    let answer: (InteractionDecision) -> Void
    let openTerminal: () -> Void
    let scrollIntoView: () -> Void

    @State private var clickGuard = ApprovalClickGuard()
    @State private var hoveredControl = HoverSelection<PermissionControl>()
    @State private var blockAnchor = ViewAnchor()
    /// The tool and what it would do.
    @State private var questionAnchor = ViewAnchor()
    @FocusState private var focusedControl: PermissionControl?

    /// It cannot be approved from here, so the terminal is offered instead.
    private var needsTerminal: Bool { request.needsTerminal(contentHeight: contentHeight) }

    private var enabledControls: [PermissionControl] {
        PermissionControl.enabled(for: request, contentHeight: contentHeight)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SessionMenuLayout.permissionBlockSpacing) {
            VStack(alignment: .leading, spacing: SessionMenuLayout.permissionBlockSpacing) {
                header
                content
            }
            .background(ViewAnchorReader(anchor: questionAnchor))
            verdictRow
            if !needsTerminal, !request.suggestions.isEmpty {
                suggestionRows
            }
        }
        .padding(.bottom, SessionMenuLayout.permissionBlockBottomPadding)
        .padding(.leading, SessionMenuLayout.sessionTitleLeadingInset)
        .padding(.trailing, SessionMenuLayout.permissionContentTrailingInset)
        .frame(
            height: SessionMenuLayout.permissionBlockHeight(for: request, contentHeight: contentHeight),
            alignment: .top
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ViewAnchorReader(anchor: blockAnchor))
        .background(
            GeometryReader { geometry in
                Color.clear.onChange(
                    of: ApprovalClickGuard.Arrangement(
                        frame: geometry.frame(in: .global).integral,
                        sessionIDs: sessionIDs,
                        requestIDs: requestIDs
                    ),
                    initial: true
                ) { _, arrangement in
                    clickGuard.observe(arrangement)
                    // Runs once this update has been committed.
                    DispatchQueue.main.async {
                        clickGuard.arrangementWasShown(at: ProcessInfo.processInfo.systemUptime)
                    }
                }
            }
        )
        .accessibilityElement(children: .contain)
        .onKeyPress(phases: [.down, .repeat], action: handleKey)
        .onExitCommand(perform: releaseKeyboard)
        // Covers taking the keyboard, the block coming back into the list, and a
        // rename on another row giving the keyboard back. The hop lets the
        // panel become key first, as the rename field does.
        .onChange(of: interaction.takesFocus(request.id), initial: true) { _, takesFocus in
            if takesFocus {
                focusContent()
            } else if focusedControl != nil {
                focusedControl = nil
            }
        }
        // A click may have moved the focus to another block, and it leaves
        // with that block; this one takes it back.
        .onChange(of: requestIDs) { _, _ in
            guard interaction.takesFocus(request.id), focusedControl == nil else { return }
            focusContent()
        }
    }

    private func focusContent() {
        DispatchQueue.main.async { focusedControl = .content }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text(request.content.toolName)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.94))
                .layoutPriority(1)
            if let agentType = request.agentType {
                Text("by subagent \(agentType)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.55))
            }
            Spacer(minLength: 8)
            if waitingCount > 0 {
                Text("\(waitingCount) more waiting")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.55))
                    .fixedSize()
            }
        }
        .lineLimit(1)
        .truncationMode(.middle)
        .frame(height: SessionMenuLayout.permissionHeaderHeight)
    }

    /// All of it when it fits, and only its beginning when it does not: it
    /// never scrolls. A click here hands the panel the keyboard.
    private var content: some View {
        let outline = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(request.content.sections.enumerated()), id: \.offset) { _, section in
                sectionView(section)
            }
            // Last, so what is being asked reads first. Numbered as the
            // buttons are ordered: two can be cut to the same words.
            ForEach(Array(request.suggestions.enumerated()), id: \.offset) { index, choice in
                if let fullLabel = choice.fullLabel {
                    sectionView(.init(kind: .plain, title: "Option \(index + 1) in full", text: fullLabel))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            GeometryReader { geometry in
                Color.clear.onChange(of: geometry.size.height, initial: true) { _, height in
                    contentWasMeasured(height)
                }
            }
        )
        .frame(height: SessionMenuLayout.permissionContentHeight(measured: contentHeight), alignment: .top)
        .mask {
            // Fades out where it goes on, so a cut line does not look whole.
            LinearGradient(
                stops: [
                    .init(color: .black, location: 0.7),
                    .init(color: .black.opacity(contentIsCut ? 0 : 1), location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .background(outline.fill(.black.opacity(0.28)))
        .clipShape(outline)
        .contentShape(outline)
        .onTapGesture(perform: takeKeyboard)
        .modifier(PermissionControlBehavior(
            control: .content,
            isEnabled: true,
            outline: outline,
            focusedControl: $focusedControl,
            showsFocus: interaction.needsKeyboard
        ))
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Answer with the keyboard", takeKeyboard)
    }

    private var contentIsCut: Bool { SessionMenuLayout.permissionContentIsCut(measured: contentHeight) }

    @ViewBuilder
    private func sectionView(_ section: InteractionContent.Section) -> some View {
        if let title = section.title {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.55))
        }
        // Verbatim: a request's text is data, never markup.
        Text(verbatim: section.displayText)
            // A command cannot imitate a note: only notes are proportional.
            .font(.system(size: 11, design: section.kind == .note ? .default : .monospaced))
            .foregroundStyle(color(for: section.kind))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(Text(verbatim: section.spokenText))
    }

    private func color(for kind: InteractionContent.Section.Kind) -> Color {
        switch kind {
        case .plain: .white.opacity(0.94)
        case .note: .white.opacity(0.6)
        case .removed: .red.opacity(0.9)
        case .added: .green.opacity(0.9)
        }
    }

    /// The answer to this one request, and the only filled buttons.
    private var verdictRow: some View {
        HStack(spacing: 8) {
            ForEach(request.verdicts.filter { !needsTerminal || $0.decision == .deny }, id: \.self) { choice in
                verdictButton(.choice(choice.decision), choice.label, tint: choice.decision == .deny ? .red : .green) {
                    take(choice)
                }
            }
            if needsTerminal {
                verdictButton(
                    .terminal,
                    contentIsCut ? "Read the rest in the terminal" : "Review in the terminal",
                    tint: .yellow,
                    action: openTerminal
                )
            }
        }
    }

    private func verdictButton(
        _ control: PermissionControl,
        _ label: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        button(control, spoken: label, tint: tint, action: action) { isHovered in
            Text(label)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white.opacity(isHovered ? 1 : 0.94))
                .frame(height: SessionMenuLayout.permissionButtonsHeight)
        }
    }

    /// What reaches past this request comes second, and in yellow.
    private var suggestionRows: some View {
        VStack(spacing: SessionMenuLayout.permissionSuggestionSpacing) {
            ForEach(request.suggestions, id: \.self) { choice in
                button(
                    .choice(choice.decision),
                    spoken: choice.fullLabel ?? choice.label,
                    tint: nil,
                    action: { take(choice) }
                ) { isHovered in
                    Text(choice.label)
                        .font(Font(Self.optionFont))
                        .foregroundStyle(.yellow.opacity(isHovered ? 1 : 0.85))
                        .padding(.horizontal, Self.buttonPadding)
                        .frame(height: SessionMenuLayout.permissionSuggestionHeight)
                }
            }
        }
    }

    private func button(
        _ control: PermissionControl,
        spoken: String,
        tint: Color?,
        action: @escaping () -> Void,
        @ViewBuilder label: (_ isHovered: Bool) -> some View
    ) -> some View {
        let isEnabled = enabledControls.contains(control)
        let isHovered = isEnabled && hoveredControl.hovered == control
        let outline = Capsule(style: .continuous)
        let text = label(isHovered).lineLimit(1).frame(maxWidth: .infinity)
        return Button(action: action) { text }
            .buttonStyle(HairlineGlassButtonStyle(
                shape: outline,
                isHovered: isHovered,
                tint: tint,
                isProminent: true
            ))
            .onHover { hoveredControl.update(control, isHovered: $0) }
            .modifier(PermissionControlBehavior(
                control: control,
                isEnabled: isEnabled,
                outline: outline,
                focusedControl: $focusedControl,
                showsFocus: interaction.needsKeyboard
            ))
            .accessibilityLabel(accessibilityLabel(for: spoken))
    }

    private func accessibilityLabel(for action: String) -> String {
        SessionAccessibility.permissionButtonLabel(
            action: action,
            request: request,
            sessionTitle: sessionTitle
        )
    }

    // MARK: Acting

    private func take(_ choice: InteractionChoice) {
        // A click counts from when the button went down; a key or VoiceOver
        // has no such moment. Denying is guarded as well: the next request
        // comes up with its buttons under the pointer that answered this one.
        let pressedAt = (blockAnchor.view?.window as? NotchPanel)?.pressStartedAt
            ?? ProcessInfo.processInfo.systemUptime
        guard enabledControls.contains(.choice(choice.decision)), clickGuard.acceptsClick(at: pressedAt) else { return }
        // A list too long for its display can have scrolled the question away
        // and left the buttons. Then approving shows it instead.
        guard choice.decision == .deny || questionAnchor.isWhollyInView else { return scrollIntoView() }
        answer(choice.decision)
    }

    /// Tab is handled here rather than left to the system, which skips buttons
    /// unless keyboard navigation is on.
    private func handleKey(_ event: KeyPress) -> KeyPress.Result {
        // Keys act only where the focus ring shows.
        guard interaction.needsKeyboard, let command = PermissionKeyCommand(
            character: event.key.character,
            hasShift: event.modifiers.contains(.shift),
            isRepeat: event.phase == .repeat
        ) else { return .ignored }
        switch command {
        case let .moveFocus(backwards):
            focusedControl = PermissionControl.next(
                after: focusedControl,
                in: enabledControls,
                backwards: backwards
            )
        case .press:
            if let focusedControl { press(focusedControl) }
        case .release: releaseKeyboard()
        case .nothing: break
        }
        return .handled
    }

    private func press(_ control: PermissionControl) {
        switch control {
        case .content: break
        case .terminal: openTerminal()
        case let .choice(decision):
            guard let choice = request.choices.first(where: { $0.decision == decision }) else { return }
            take(choice)
        }
    }
}

/// What every control of the block shares: it takes the keyboard whatever the
/// system's keyboard navigation setting says, shows that it has it, and dims
/// when it cannot act.
private struct PermissionControlBehavior<Outline: InsettableShape>: ViewModifier {
    let control: PermissionControl
    let isEnabled: Bool
    let outline: Outline
    let focusedControl: FocusState<PermissionControl?>.Binding
    /// A click focuses a button too, but the panel rarely has the keyboard; a
    /// ring without it would promise keys that do nothing.
    let showsFocus: Bool

    func body(content: Content) -> some View {
        content
            .disabled(!isEnabled)
            .opacity(isEnabled ? 1 : 0.45)
            .overlay(
                outline.strokeBorder(
                    .white.opacity(showsFocus && focusedControl.wrappedValue == control ? 0.75 : 0),
                    lineWidth: 1.5
                )
                .allowsHitTesting(false)
            )
            .focusable(isEnabled, interactions: .edit)
            .focused(focusedControl, equals: control)
            .focusEffectDisabled()
    }
}

/// The AppKit side of the block, which knows its window.
@MainActor
private final class ViewAnchor {
    weak var view: NSView?

    /// Asked when it matters rather than tracked, so it is never out of date.
    var isWhollyInView: Bool {
        guard let view, let visible = view.enclosingScrollView?.contentView else { return false }
        return visible.bounds.insetBy(dx: -0.5, dy: -0.5).contains(visible.convert(view.bounds, from: view))
    }
}

private struct ViewAnchorReader: NSViewRepresentable {
    let anchor: ViewAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
