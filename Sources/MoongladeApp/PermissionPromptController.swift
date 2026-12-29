import Foundation
import Observation

import MoongladeCore

/// The "Answer Claude Code permission prompts" setting: it listens while the
/// setting is on, and the setting is on only while it can listen.
@MainActor
@Observable
final class PermissionPromptController {
    private static let defaultsKey = "answerClaudePermissionsEnabled"

    private(set) var isEnabled = UserDefaults.standard.bool(forKey: PermissionPromptController.defaultsKey)
    private(set) var errorMessage: String?
    @ObservationIgnored private let service: PermissionPromptService

    init(service: PermissionPromptService) {
        self.service = service
    }

    func startIfEnabled() {
        guard isEnabled, !service.isListening else { return }
        setEnabled(true)
    }

    func setEnabled(_ enabled: Bool) {
        errorMessage = nil
        isEnabled = enabled
        if enabled {
            do {
                try service.start()
            } catch {
                // The error is not logged: messages about permission requests
                // are fixed text.
                NSLog("Moonglade failed to start listening for permission prompts.")
                isEnabled = false
                errorMessage = "Could not start answering permission prompts. Claude Code keeps asking in the terminal."
            }
        } else {
            service.stop()
        }
        UserDefaults.standard.set(isEnabled, forKey: Self.defaultsKey)
    }

    /// Quitting is not turning the setting off.
    func stop() {
        service.stop()
    }
}
