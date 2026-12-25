import AppKit
import SwiftUI

import MoongladeCore

/// A menu entry of the inline action list, held as data so the rendered
/// order and the geometric hover resolver share one definition.
struct InlineMenuAction: Identifiable {
    let label: String
    let systemImage: String
    var isDestructive = false
    let perform: () -> Void
    var id: String { label }
}

/// One entry of the inline action list: icon, label, hover highlight — the
/// look of a menu item, rendered inside the row instead of a floating menu.
/// The metrics line up optically with the roomier session row above while
/// preserving a broad click target and rounded hover treatment.
struct ActionListRow: View {
    let label: String
    let systemImage: String
    var isDestructive = false
    /// Hover is owned by the enclosing row's `HoverSelection`, not by a flag
    /// per entry: sibling flags disagree when a fast pointer makes AppKit
    /// deliver the hand-off out of order. `SessionRow.actionRow` binds these,
    /// and the list-level continuous hover overwrites them from geometry.
    let isHovered: Bool
    let setHovered: (Bool) -> Void
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 14)
                Text(label)
                    .font(.system(size: 12.5, weight: .medium))
                Spacer(minLength: 0)
            }
            .foregroundStyle(
                isDestructive
                    ? Color.red.opacity(isHovered ? 1 : 0.85)
                    : Color.white.opacity(isHovered ? 0.95 : 0.8)
            )
            .padding(.horizontal, 10)
            // The height feeds `SessionMenuLayout.actionRowIndex`; a literal
            // here would silently desynchronize the hover resolver.
            .frame(height: SessionMenuLayout.actionRowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(backgroundFill)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover(perform: setHovered)
    }

    private var backgroundFill: Color {
        if isDestructive && isHovered {
            return .red.opacity(0.18)
        }
        return .white.opacity(isHovered ? 0.1 : 0)
    }
}

/// The hairline glass the inline action buttons wear: a whisper of light
/// fill that brightens under the pointer, edged by a 0.5 pt hairline, so the
/// controls read on both the black band and the translucent glass below it.
/// A tint swaps the white glass for that colour: red ends or refuses, green
/// allows, yellow allows more than this once.
struct HairlineGlassButtonStyle<Outline: InsettableShape>: ButtonStyle {
    let shape: Outline
    let isHovered: Bool
    var tint: Color?
    /// Deeper colour, for a tinted button that has to be found at a glance.
    var isProminent = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                shape
                    .fill(fill)
                    .overlay(shape.strokeBorder(stroke, lineWidth: 0.5))
            )
            .contentShape(shape)
            .opacity(configuration.isPressed ? 0.8 : 1)
    }

    private var fill: Color {
        tint?.opacity((isHovered ? 0.28 : 0.16) + (isProminent ? 0.14 : 0)) ?? .white.opacity(isHovered ? 0.13 : 0.06)
    }

    private var stroke: Color {
        tint?.opacity(isProminent ? 0.55 : 0.35) ?? .white.opacity(0.1)
    }
}

/// Claims right and control clicks for the inline action toggle and lets
/// every other event — left clicks, hover, scroll — fall through to the
/// SwiftUI row underneath.
struct RightClickCatcher: NSViewRepresentable {
    let onRightClick: () -> Void

    func makeNSView(context: Context) -> RightClickForwardingView {
        let view = RightClickForwardingView()
        view.onRightClick = onRightClick
        return view
    }

    func updateNSView(_ view: RightClickForwardingView, context: Context) {
        view.onRightClick = onRightClick
    }
}

final class RightClickForwardingView: NSView {
    var onRightClick: (() -> Void)?

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?()
    }

    override func mouseDown(with event: NSEvent) {
        // Control-click is the trackpad spelling of a right click.
        if event.modifierFlags.contains(.control) {
            onRightClick?()
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.contains(convert(point, from: superview)),
              InlineActionsClickGate.claimsPointer(
                  pressedMouseButtons: NSEvent.pressedMouseButtons,
                  controlKeyIsDown: NSEvent.modifierFlags.contains(.control)
              ) else {
            return nil
        }
        return self
    }
}
