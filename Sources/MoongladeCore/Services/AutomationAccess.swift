import CoreServices
import Foundation

/// Whether macOS lets Moonglade control an application through Apple Events:
/// the Automation permission a jump depends on.
public enum AutomationAccess: Equatable, Sendable {
    case granted
    /// macOS has not asked the user yet; the first event would make it ask.
    case notRequested
    case denied
    /// macOS answers only for a running application.
    case notRunning
    case unknown(OSStatus)
    /// The jump only raises the app, which macOS allows without asking.
    /// `check` never answers this: it asks about every event there is, so it
    /// would report a permission the jump does not use.
    case notNeeded

    /// The results `AppleEvents.h` documents for
    /// `AEDeterminePermissionToAutomateTarget`.
    public init(status: OSStatus) {
        switch Int(status) {
        case Int(noErr): self = .granted
        case errAEEventWouldRequireUserConsent: self = .notRequested
        case errAEEventNotPermitted: self = .denied
        case procNotFound: self = .notRunning
        default: self = .unknown(status)
        }
    }

    var allowsJump: Bool {
        self == .granted || self == .notNeeded
    }

    /// `AEDeterminePermissionToAutomateTarget`, or what a test puts in its place.
    package typealias Determination = @Sendable (
        UnsafePointer<AEAddressDesc>?, AEEventClass, AEEventID, _ askUserIfNeeded: Bool
    ) -> OSStatus

    /// Never call this on the main thread: with `askingUser` it returns only
    /// once the user has answered the macOS dialog. Without it, it shows
    /// nothing. No event is sent to the application either way.
    package static func check(
        _ app: TerminalApp, askingUser: Bool, determine: Determination
    ) -> AutomationAccess {
        let target = NSAppleEventDescriptor(bundleIdentifier: app.bundleIdentifier)
        return withExtendedLifetime(target) {
            guard let address = target.aeDesc else { return .unknown(OSStatus(paramErr)) }
            return AutomationAccess(status: determine(address, typeWildCard, typeWildCard, askingUser))
        }
    }
}
