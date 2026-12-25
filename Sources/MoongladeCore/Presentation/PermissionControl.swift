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
