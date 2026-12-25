import Foundation

/// The controls of a permission block, in the order Tab visits them.
public enum PermissionControl: Hashable, Sendable {
    /// What is asked. Pressing it does nothing, so a stray Space is harmless.
    case content
    case choice(InteractionDecision)
    /// Takes the place of everything that approves when the request cannot be
    /// shown whole.
    case terminal

    /// Only what can be pressed right now: focus never rests on a button that
    /// would do nothing. Until the content has been measured nobody knows
    /// whether all of it shows, so nothing approves yet.
    public static func enabled(for request: InteractionRequest, contentHeight: CGFloat?) -> [PermissionControl] {
        if request.needsTerminal(contentHeight: contentHeight) {
            return [.content, .choice(.deny), .terminal]
        }
        return [.content] + request.choices
            .filter { $0.decision == .deny || contentHeight != nil }
            .map { .choice($0.decision) }
    }

    /// Wraps at both ends, and starts from the near end when nothing in the
    /// list has focus.
    public static func next(
        after current: PermissionControl?,
        in controls: [PermissionControl],
        backwards: Bool
    ) -> PermissionControl? {
        guard !controls.isEmpty else { return nil }
        guard let current, let index = controls.firstIndex(of: current) else {
            return backwards ? controls.last : controls.first
        }
        let step = backwards ? controls.count - 1 : 1
        return controls[(index + step) % controls.count]
    }
}

/// What a key does while a request has the keyboard.
public enum PermissionKeyCommand: Equatable, Sendable {
    case moveFocus(backwards: Bool)
    case press
    case release
    /// Taken, so nothing else reacts to it, but without effect.
    case nothing

    /// Nil for every other key. Return is one of them: nothing is approved by
    /// the key that also ends a line in the terminal.
    public init?(character: Character, hasShift: Bool, isRepeat: Bool) {
        switch character {
        case "\t": self = .moveFocus(backwards: hasShift)
        // Shift-Tab arrives as its own character.
        case "\u{19}": self = .moveFocus(backwards: true)
        // A held key must not press the button again and again.
        case " ": self = isRepeat ? .nothing : .press
        case "\u{1B}": self = .release
        default: return nil
        }
    }
}
