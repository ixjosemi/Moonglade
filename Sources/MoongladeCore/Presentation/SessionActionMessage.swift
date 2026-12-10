import Foundation

/// The line the session menu shows when a row action fails. Each names what
/// went wrong in terms the user can act on; anything unrecognised keeps the
/// general line rather than guessing.
public enum SessionActionMessage {
    public static let killFailure = "Could not kill this session."

    public static func focusFailure(_ error: Error) -> String {
        switch error as? FocusError {
        case let .commandFailed(executablePath, _)
            where URL(fileURLWithPath: executablePath).lastPathComponent == "osascript":
            // macOS answers a missing Automation grant with a failing
            // osascript; nothing else Moonglade runs needs that permission.
            "Could not reach the terminal. Check Moonglade in System Settings › Privacy & Security › Automation."
        case .sessionUnavailable:
            "This session has already ended."
        case .missingTerminalTarget:
            "Moonglade does not know which terminal runs this session."
        default:
            "Could not focus this terminal session."
        }
    }
}
