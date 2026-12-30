import AppKit

import MoongladeCore

/// The apps this Mac runs, as AppKit sees them. Both the list and the
/// frontmost app are safe to read off the main thread, where focusing runs.
struct WorkspaceHostApplications: HostApplications {
    func runningApplications() -> [HostApplication] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy != .prohibited && !$0.isTerminated }
            .map {
                HostApplication(
                    processID: $0.processIdentifier,
                    bundleIdentifier: $0.bundleIdentifier,
                    bundleURL: $0.bundleURL,
                    name: $0.localizedName ?? $0.bundleIdentifier ?? "the app",
                    isAccessory: $0.activationPolicy == .accessory
                )
            }
    }

    func frontmostProcessID() -> pid_t? {
        NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    func reopen(_ host: HostApplication) {
        guard let bundleURL = host.bundleURL else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration)
    }

    func activate(_ host: HostApplication) {
        NSRunningApplication(processIdentifier: host.processID)?.activate()
    }
}
