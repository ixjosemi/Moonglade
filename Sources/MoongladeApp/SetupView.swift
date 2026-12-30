import AppKit
import SwiftUI

import MoongladeCore

/// The setup window: three steps that slide past under one moon, which waxes
/// with each. What the steps say and do is `SetupController`'s; this draws
/// it. Every colour comes from the landing page's palette, and the sky is its
/// photograph.
struct SetupView: View {
    static let size = CGSize(width: 780, height: 540)

    let setup: SetupController
    /// Called as the window starts to leave, with how long that takes.
    let leave: (TimeInterval) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        SetupScene(setup: setup, isCalm: reduceMotion, leave: leave)
    }
}

private extension Color {
    static let night = Color(red: 0x0b / 255, green: 0x10 / 255, blue: 0x38 / 255)
    static let frost = Color(red: 0xec / 255, green: 0xe9 / 255, blue: 0xff / 255)
    static let amber = Color(red: 0xff / 255, green: 0xbe / 255, blue: 0x55 / 255)
    static let tile = Color(red: 0x1b / 255, green: 0x22 / 255, blue: 0x58 / 255)
    static let pickedTile = Color(red: 0x34 / 255, green: 0x3c / 255, blue: 0x8f / 255)
}

private extension Animation {
    static func slide(_ duration: TimeInterval) -> Animation {
        .timingCurve(0.22, 1, 0.36, 1, duration: duration)
    }
}

/// `isCalm` is Reduce Motion: everything that would move changes at once.
struct SetupScene: View {
    let setup: SetupController
    let isCalm: Bool
    let leave: (TimeInterval) -> Void

    @State private var isLeaving = false
    @AccessibilityFocusState private var focusedHeading: SetupController.Step?

    private static let leavingDuration: TimeInterval = 0.62

    var body: some View {
        ZStack(alignment: .top) {
            SetupSky(step: setup.step, moonlight: setup.moonlight, glade: setup.glade, isCalm: isCalm)
            if setup.step == .practice, !setup.isPracticeDone {
                WayUp(isCalm: isCalm)
                    .padding(.top, 14)
                    .transition(.opacity)
            }
            ForEach(SetupController.Step.allCases, id: \.self) { step in
                pane(step)
            }
            footer
        }
        .animation(isCalm ? nil : .easeOut(duration: 0.4), value: setup.isPracticeDone)
        .frame(width: SetupView.size.width, height: SetupView.size.height)
        .background(Color.night)
        .clipped()
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .background { arrowKeys }
        // Into the notch: the window travels up while its content shrinks
        // towards the top edge.
        .scaleEffect(x: isLeaving ? 0.12 : 1, y: isLeaving ? 0.04 : 1, anchor: .top)
        .opacity(isLeaving ? 0 : 1)
        .onChange(of: setup.step) { _, step in focusedHeading = step }
        .onChange(of: setup.isPracticeDone) { _, isDone in
            if isDone { announce("\(setup.heading). \(setup.explanation)") }
        }
        .onChange(of: setup.note) { _, note in
            if let note, setup.step == .agents { announce(note.text) }
        }
    }

    // MARK: Steps

    private func pane(_ step: SetupController.Step) -> some View {
        let position = step.rawValue - setup.step.rawValue
        let slide = PaneSlide(position: position.signum(), isCalm: isCalm)
        return VStack(spacing: 0) {
            Text(setup.heading(of: step))
                .font(.system(size: 30, weight: .semibold))
                .tracking(-0.66)
                .shadow(color: .black.opacity(0.65), radius: 8, y: 2)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($focusedHeading, equals: step)
                .modifier(slide)
            Text(setup.explanation(of: step))
                .font(.system(size: 15))
                .foregroundStyle(Color(red: 0.886, green: 0.882, blue: 0.969))
                .shadow(color: .black.opacity(0.65), radius: 5, y: 1)
                .frame(maxWidth: 560)
                .padding(.top, 9)
                .modifier(slide.delayed(by: 0.04))
            Group {
                switch step {
                case .notch:
                    states.padding(.top, 34)
                case .agents:
                    tiles.padding(.top, 30)
                case .practice:
                    note(of: step).padding(.top, 14)
                }
            }
            .modifier(slide.delayed(by: 0.09))
            if step == .agents {
                note(of: step)
                    .padding(.top, 18)
                    .modifier(slide.delayed(by: 0.13))
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 60)
        .padding(.top, step == .agents ? 136 : 232)
        .frame(width: SetupView.size.width, height: SetupView.size.height, alignment: .top)
        .allowsHitTesting(position == 0)
        .disabled(position != 0)
        .accessibilityHidden(position != 0)
    }

    /// The three marks the bar counts with, named.
    private var states: some View {
        HStack(spacing: 44) {
            HStack(spacing: 10) {
                SetupSpinner(isCalm: isCalm)
                Text("Running")
            }
            HStack(spacing: 10) {
                StatusGlyph(kind: .waiting, dotDiameter: 13)
                Text("Waiting for you")
            }
            HStack(spacing: 10) {
                StatusGlyph(kind: .blocked, dotDiameter: 13)
                Text("Blocked")
            }
        }
        .font(.system(size: 14, weight: .semibold, design: .rounded))
        .foregroundStyle(.white.opacity(0.92))
        .shadow(color: .black.opacity(0.65), radius: 5, y: 1)
    }

    private var tiles: some View {
        HStack(alignment: .top, spacing: 18) {
            ForEach(setup.agents) { agent in
                AgentTile(agent: agent, isCalm: isCalm) { setup.toggle(agent.agent) }
            }
        }
        // So the note below does not jump when the first look comes back.
        .frame(height: 128, alignment: .top)
    }

    @ViewBuilder
    private func note(of step: SetupController.Step) -> some View {
        if let note = setup.note(of: step) {
            // Several failures can say more than fits above the footer.
            ViewThatFits(in: .vertical) {
                noteRow(note) { noteText(note) }
                noteRow(note) { ScrollView { noteText(note) } }
            }
            .frame(maxHeight: 96, alignment: .top)
        }
    }

    private func noteRow(_ note: SetupNote, @ViewBuilder text: () -> some View) -> some View {
        HStack(spacing: 12) {
            text()
            if note.isProblem {
                Button(setup.withoutFailedTitle, action: setup.goOnWithoutFailed)
                    .buttonStyle(QuietButtonStyle())
            }
        }
        .font(.system(size: 13))
        .frame(minHeight: 40)
    }

    private func noteText(_ note: SetupNote) -> some View {
        Text(note.text)
            .foregroundStyle(note.isProblem ? Color.amber : Color(red: 0.812, green: 0.812, blue: 0.925))
            .fixedSize(horizontal: false, vertical: true)
            .shadow(color: .black.opacity(0.5), radius: 4, y: 1)
    }

    // MARK: Footer

    private var footer: some View {
        ZStack {
            HStack(spacing: 0) {
                Button(setup.backTitle) {
                    setup.step == .notch ? close() : setup.goBack()
                }
                .buttonStyle(QuietButtonStyle())
                .disabled(setup.isConnecting)
                .opacity(setup.isPracticeDone ? 0 : 1)
                .disabled(setup.isPracticeDone)
                .accessibilityHidden(setup.isPracticeDone)
                Spacer()
                Button(setup.mainTitle, action: goForward)
                    .buttonStyle(MainButtonStyle(
                        isQuiet: setup.step == .practice && !setup.isPracticeDone,
                        isCalm: isCalm
                    ))
                    .keyboardShortcut(.defaultAction)
                    .disabled(setup.isConnecting)
            }
            HStack(spacing: 0) {
                ForEach(SetupController.Step.allCases, id: \.self) { step in
                    Button {
                        setup.go(to: step)
                    } label: {
                        Circle()
                            .fill(.white.opacity(step == setup.step ? 1 : 0.35))
                            .frame(width: 7, height: 7)
                            .shadow(color: .black.opacity(0.5), radius: 3)
                            .frame(width: 20, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(DotButtonStyle())
                    .accessibilityLabel("Step \(step.rawValue + 1) of \(SetupController.Step.allCases.count)")
                    .accessibilityAddTraits(step == setup.step ? .isSelected : [])
                }
            }
            .disabled(setup.isConnecting || setup.isPracticeDone)
        }
        .frame(height: 36)
        .padding(.horizontal, 20)
        .padding(.bottom, 18)
        .frame(maxHeight: .infinity, alignment: .bottom)
    }

    private func goForward() {
        if setup.step == .practice {
            close()
        } else {
            Task { await setup.advance() }
        }
    }

    private func close() {
        guard !isLeaving else { return }
        guard !isCalm else { return leave(0) }
        withAnimation(.timingCurve(0.6, 0, 0.3, 1, duration: Self.leavingDuration)) { isLeaving = true }
        leave(Self.leavingDuration)
    }

    /// The arrow keys look through the steps, like the dots, whatever has the
    /// focus. Only the main button connects anything.
    private var arrowKeys: some View {
        Group {
            Button("Previous step", action: setup.goBack)
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button("Next step", action: setup.goNext)
                .keyboardShortcut(.rightArrow, modifiers: [])
        }
        .disabled(setup.isConnecting)
        .opacity(0)
        .accessibilityHidden(true)
    }

    private func announce(_ message: String) {
        AccessibilityNotification.Announcement(message).post()
    }
}

/// Slides one element of a pane in from the side its step waits on.
private struct PaneSlide: ViewModifier {
    /// -1 for a step already passed, 0 for the one showing, 1 for one to come.
    let position: Int
    let isCalm: Bool
    var delay: TimeInterval = 0

    func delayed(by delay: TimeInterval) -> PaneSlide {
        PaneSlide(position: position, isCalm: isCalm, delay: delay)
    }

    func body(content: Content) -> some View {
        content
            .opacity(position == 0 ? 1 : 0)
            .animation(isCalm ? nil : .easeOut(duration: 0.4).delay(delay), value: position)
            .blur(radius: isCalm || position == 0 ? 0 : 5)
            .offset(x: isCalm ? 0 : CGFloat(position) * SetupView.size.width)
            .animation(isCalm ? nil : .slide(0.72).delay(delay), value: position)
    }
}

// MARK: - Sky

/// The landing page's photograph, with the moon in it shaded to its phase and
/// the water below lit as far as the glade reaches.
private struct SetupSky: View {
    let step: SetupController.Step
    let moonlight: CGFloat
    let glade: CGFloat
    let isCalm: Bool

    /// The photograph is wider and taller than the window, so that its moon
    /// lands on the window's middle and the camera has somewhere to go.
    private static let photographSize = CGSize(width: 975, height: 663)
    private static let photographOffset: CGFloat = -97
    private static let horizon: CGFloat = 381
    private static let moonCenter = CGPoint(x: 487, y: 138)

    private static let photograph: NSImage? = {
        guard let url = BundledResources.appResourceURL(named: "hero-moonglade", withExtension: "webp") else {
            NSLog("Moonglade setup: no hero-moonglade.webp in %@", BundledResources.appBundleName)
            return nil
        }
        return NSImage(contentsOf: url)
    }()

    var body: some View {
        ZStack {
            ZStack(alignment: .topLeading) {
                if let photograph = Self.photograph {
                    Image(nsImage: photograph)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: Self.photographSize.width, height: Self.photographSize.height)
                }
                DarkWater(glade: glade)
                    .frame(height: Self.photographSize.height - Self.horizon)
                    .offset(y: Self.horizon)
                    .animation(isCalm ? nil : .slide(1.5), value: glade)
                MoonShade(lit: moonlight)
                    .position(Self.moonCenter)
                    .animation(isCalm ? nil : .timingCurve(0.165, 0.84, 0.44, 1, duration: 1.3), value: moonlight)
            }
            .frame(width: Self.photographSize.width, height: Self.photographSize.height)
            .offset(y: step == .agents ? -104 : 0)
            .animation(isCalm ? nil : .slide(1.1), value: step)
            .position(
                x: Self.photographOffset + Self.photographSize.width / 2,
                y: Self.photographSize.height / 2
            )

            // Behind the tiles, which land on the brightest of the water.
            Ellipse()
                .fill(EllipticalGradient(colors: [
                    Color(red: 0.031, green: 0.047, blue: 0.2).opacity(0.78),
                    Color(red: 0.031, green: 0.047, blue: 0.2).opacity(0),
                ]))
                .frame(width: SetupView.size.width * 1.5, height: SetupView.size.height * 0.92)
                .position(x: SetupView.size.width / 2, y: SetupView.size.height * 0.6)
                .opacity(step == .agents ? 1 : 0)
                .animation(isCalm ? nil : .easeInOut(duration: 0.8), value: step)
        }
        .frame(width: SetupView.size.width, height: SetupView.size.height)
        .accessibilityHidden(true)
    }
}

/// The night over the water, starting where the glade ends.
private struct DarkWater: View, Animatable {
    var glade: CGFloat

    var animatableData: CGFloat {
        get { glade }
        set { glade = newValue }
    }

    var body: some View {
        let start = glade - 0.14, end = glade + 0.16
        // Gradient stops live inside the view, and at both ends of its travel
        // the fade does not.
        let stops = [0, min(max(start, 0), 1), min(max(end, 0), 1), 1].map { location in
            let darkness = min(max((location - start) / (end - start), 0), 1)
            return Gradient.Stop(
                color: Color(red: 0.02, green: 0.039, blue: 0.176).opacity(0.93 * darkness),
                location: location
            )
        }
        LinearGradient(stops: stops, startPoint: .top, endPoint: .bottom)
    }
}

private struct MoonShade: View, Animatable {
    var lit: CGFloat

    private static let radius: CGFloat = 76.5
    private static let haloRadius: CGFloat = 195

    var animatableData: CGFloat {
        get { lit }
        set { lit = newValue }
    }

    var body: some View {
        ZStack {
            // The photograph's moon is full, and so is the glow around it.
            Circle()
                .fill(RadialGradient(
                    stops: [
                        .init(color: Color(red: 0.039, green: 0.059, blue: 0.239).opacity(0), location: 0.37),
                        .init(color: Color(red: 0.039, green: 0.059, blue: 0.239), location: 0.41),
                        .init(color: Color(red: 0.039, green: 0.059, blue: 0.239).opacity(0), location: 1),
                    ],
                    center: .center,
                    startRadius: 0,
                    endRadius: Self.haloRadius
                ))
                .frame(width: Self.haloRadius * 2, height: Self.haloRadius * 2)
                .opacity((1 - lit) * 0.92)
            // A full moon has no shade, only a hairline of it at the limb.
            if lit < 0.985 {
                Path(MoonPhase.shade(lit: lit, radius: Self.radius))
                    .offsetBy(dx: Self.haloRadius, dy: Self.haloRadius)
                    .fill(Color(red: 0.043, green: 0.063, blue: 0.251).opacity(0.95))
                    .blur(radius: 2.6)
            }
        }
        .frame(width: Self.haloRadius * 2, height: Self.haloRadius * 2)
    }
}

// MARK: - Pieces

/// The bar's spinner at the size of a legend. Text rather than the bar's own
/// layer animation, which is drawn for one size: this window is open for a
/// minute, not all day.
private struct SetupSpinner: View {
    let isCalm: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: BrailleSpinner.stepInterval, paused: isCalm)) { context in
            let step = isCalm ? 0 : Int(context.date.timeIntervalSinceReferenceDate / BrailleSpinner.stepInterval)
            Text(String(BrailleSpinner.frames[step % BrailleSpinner.frames.count]))
                .font(.system(size: 21, weight: .medium, design: .monospaced))
        }
        .accessibilityHidden(true)
    }
}

/// Three chevrons on the way from the window to the notch above it.
private struct WayUp: View {
    let isCalm: Bool
    @State private var isPulsing = false

    var body: some View {
        VStack(spacing: 3) {
            ForEach(0..<3) { index in
                Image(systemName: "chevron.compact.up")
                    .font(.system(size: 22, weight: .semibold))
                    .frame(height: 9)
                    .opacity(isCalm ? 0.8 : isPulsing ? 1 : 0.15)
                    .offset(y: isPulsing ? -3 : 0)
                    // From the lowest up.
                    .animation(
                        isCalm ? nil : .easeInOut(duration: 0.75).repeatForever().delay(Double(2 - index) * 0.16),
                        value: isPulsing
                    )
            }
        }
        .foregroundStyle(Color.frost)
        .shadow(color: Color.night, radius: 3, y: 2)
        .onAppear { isPulsing = !isCalm }
        .accessibilityHidden(true)
    }
}

private struct AgentTile: View {
    let agent: SetupAgent
    let isCalm: Bool
    let toggle: () -> Void
    @State private var isHovered = false

    private var isInstalled: Bool { agent.state != .notInstalled }
    private var canToggle: Bool { agent.state == .available || agent.problem != nil }

    var body: some View {
        Button(action: toggle) {
            VStack(spacing: 0) {
                face
                    .opacity(isInstalled ? 1 : 0.55)
                    .padding(.bottom, 9)
                Text(agent.agent.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(agent.isPicked ? 1 : isInstalled ? 0.85 : 0.7))
                if !isInstalled {
                    Text("Not installed")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(red: 0.765, green: 0.765, blue: 0.894).opacity(0.85))
                        .padding(.top, 1)
                }
            }
            .frame(width: 108)
            .contentShape(Rectangle())
        }
        .buttonStyle(TileButtonStyle(isCalm: isCalm))
        .disabled(!isInstalled)
        .allowsHitTesting(canToggle)
        .onHover { isHovered = $0 && canToggle }
        .animation(isCalm ? nil : .easeOut(duration: 0.25), value: agent)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(agent.agent.name)
        .accessibilityValue(agent.spokenState)
        .accessibilityAddTraits(agent.isPicked ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, toggle)
    }

    private var face: some View {
        let outline = RoundedRectangle(cornerRadius: 21, style: .continuous)
        return AgentIconView(tool: agent.agent.tool, side: 42)
            .saturation(agent.isPicked ? 1 : 0.3)
            .opacity(agent.isPicked ? 1 : 0.5)
            .frame(width: 84, height: 84)
            .background {
                outline
                    .fill(agent.isPicked ? Color.pickedTile.opacity(0.85) : Color.tile.opacity(0.72))
                    .shadow(color: .black.opacity(agent.isPicked ? 0.5 : 0), radius: 13, y: 10)
            }
            .overlay {
                switch agent.state {
                case .connecting: Orbit(isCalm: isCalm)
                case .failed: outline.strokeBorder(Color.amber, lineWidth: 2)
                default:
                    outline.strokeBorder(
                        agent.isPicked ? Color.frost : .white.opacity(0.12),
                        lineWidth: agent.isPicked ? 2 : 1
                    )
                }
            }
            .overlay(alignment: .topTrailing) {
                badge.offset(x: 6, y: -6)
            }
            .offset(y: isHovered && !isCalm ? -4 : 0)
            .animation(isCalm ? nil : .slide(0.35), value: isHovered)
    }

    private var badge: some View {
        let isShown = agent.state == .connected || agent.problem != nil
        return Image(systemName: agent.problem == nil ? "checkmark" : "exclamationmark")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(Color.night)
            .frame(width: 24, height: 24)
            .background(Circle().fill(agent.problem == nil ? Color.frost : Color.amber))
            .scaleEffect(isShown ? 1 : isCalm ? 1 : 0.01)
            .opacity(isShown ? 1 : 0)
            .animation(isCalm ? nil : .spring(response: 0.35, dampingFraction: 0.6), value: isShown)
    }
}

/// A short arc running around a tile while its agent is being connected.
private struct Orbit: View {
    let isCalm: Bool
    @State private var isRunning = false

    var body: some View {
        RoundedRectangle(cornerRadius: 25, style: .continuous)
            .stroke(
                Color.frost,
                style: StrokeStyle(lineWidth: 2.5, lineCap: .round, dash: [70, 260], dashPhase: isRunning ? -330 : 0)
            )
            .padding(-3)
            .onAppear {
                guard !isCalm else { return }
                withAnimation(.linear(duration: 1).repeatForever(autoreverses: false)) { isRunning = true }
            }
    }
}

/// Nothing but the dot: the plain style greys a disabled one, and the dots
/// still say which step this is when they cannot be clicked.
private struct DotButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

private struct TileButtonStyle: ButtonStyle {
    let isCalm: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !isCalm ? 0.95 : 1)
            .animation(isCalm ? nil : .slide(0.35), value: configuration.isPressed)
    }
}

private struct MainButtonStyle: ButtonStyle {
    /// For a way out that is not the point of the step.
    let isQuiet: Bool
    let isCalm: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(isQuiet ? Color.white : .night)
            .padding(.horizontal, 20)
            .frame(minWidth: 112, minHeight: 36)
            .background {
                Capsule()
                    .fill(isQuiet
                        ? Color(red: 0.149, green: 0.176, blue: 0.42).opacity(isHovered ? 1 : 0.9)
                        : isHovered ? .white : .frost)
                    .shadow(color: .black.opacity(0.5), radius: 9, y: 6)
            }
            .overlay {
                if isQuiet { Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 1) }
            }
            .opacity(isEnabled ? 1 : 0.55)
            .scaleEffect(configuration.isPressed && !isCalm ? 0.97 : 1)
            .onHover { isHovered = $0 }
    }
}

private struct QuietButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white.opacity(isHovered ? 1 : 0.85))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(.white.opacity(configuration.isPressed ? 0.18 : isHovered ? 0.12 : 0))
            )
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.55)
            .onHover { isHovered = $0 }
    }
}
