import Foundation

/// The line the session menu shows when a row action fails. Each names what
/// went wrong in terms the user can act on; anything unrecognised keeps the
/// general line rather than guessing.
public enum SessionActionMessage {
    public static let killFailure = "Could not kill this session."

    /// Nil when the click did all it could and the menu can close. An app
    /// brought forward in place of the session keeps the menu open: raising
    /// it never passes for having found the session.
    public static func focusResult(_ outcome: FocusOutcome) -> String? {
        guard case let .raised(host, failure?) = outcome else { return nil }
        let message = "Opened \(host.name), but could not find this session in it."
        guard failedInAppleScript(failure) else { return message }
        // A refused Automation grant and a focus script's own `error` both
        // exit osascript with status 1, and its stderr is not kept, so the
        // permission is offered as a possibility, not a diagnosis.
        return message
            + " If this keeps happening, check Moonglade in System Settings › Privacy & Security › Automation."
    }

    public static func focusFailure(_ error: Error) -> String {
        switch error as? FocusError {
        case .sessionUnavailable:
            "This session has already ended."
        case .missingHost:
            "Moonglade does not know which app runs this session."
        case .paneWithoutHost:
            "Selected this session's pane, but Moonglade does not know which app shows it."
        case .tmuxHasNoClient:
            "No window is attached to this session's tmux server."
        case let .hostNotRaised(name):
            "Could not bring \(name) to the front."
        default:
            "Could not open this session."
        }
    }

    private static func failedInAppleScript(_ error: Error) -> Bool {
        switch error as? FocusError {
        case let .commandFailed(executablePath, _), let .commandTimedOut(executablePath):
            URL(fileURLWithPath: executablePath).lastPathComponent == "osascript"
        default:
            false
        }
    }
}
