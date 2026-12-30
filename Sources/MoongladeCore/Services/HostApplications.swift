import Foundation

/// A running app a session is looked at in. It need not be a terminal: an
/// editor, a desktop app and one Moonglade has never heard of are all hosts.
public struct HostApplication: Equatable, Sendable {
    public let processID: pid_t
    public let bundleIdentifier: String?
    public let bundleURL: URL?
    public let name: String
    /// Runs without a Dock icon, by its own setting or because it is only a
    /// helper: nothing tells a hidden terminal from a windowless copy of one.
    public let isAccessory: Bool

    public init(processID: pid_t, bundleIdentifier: String?, bundleURL: URL?, name: String, isAccessory: Bool) {
        self.processID = processID
        self.bundleIdentifier = bundleIdentifier
        self.bundleURL = bundleURL
        self.name = name
        self.isAccessory = isAccessory
    }
}

/// The apps running now, and the two ways to ask one to come forward. The app
/// target answers with AppKit; it stays out of this module because the hook
/// CLI links it and starts on every agent event.
public protocol HostApplications: Sendable {
    /// Every app that may own a window, those without a Dock icon included.
    func runningApplications() -> [HostApplication]
    func frontmostProcessID() -> pid_t?
    /// Opens the running app again, as a click in the Dock does, which also
    /// restores a window when every one is minimized.
    func reopen(_ host: HostApplication)
    /// Activates this exact process and nothing more.
    func activate(_ host: HostApplication)
}

extension HostApplications {
    /// Brings a running app forward. macOS treats both calls as requests and
    /// neither answer proves anything, so the frontmost app is what counts:
    /// each call gets `patience` to take effect before the other is tried.
    package func raise(_ host: HostApplication, patience: TimeInterval = 1) throws {
        // Reopening goes through the bundle, which cannot tell copies apart.
        // A hidden one is no rival to an app in the Dock: it is its helper.
        let copies = runningApplications().filter {
            $0.bundleIdentifier == host.bundleIdentifier && (host.isAccessory || !$0.isAccessory)
        }
        let requests = copies.count == 1 && host.bundleURL != nil ? [reopen, activate] : [activate, reopen]
        for request in requests {
            // Reopening an app that has quit would launch it. One may enter
            // or leave the Dock meanwhile and is still the same app.
            guard runningApplications().contains(where: {
                $0.processID == host.processID && $0.bundleURL == host.bundleURL
            }) else { break }
            request(host)
            if isFrontmost(host, within: patience) { return }
        }
        throw FocusError.hostNotRaised(host.name)
    }

    private func isFrontmost(_ host: HostApplication, within patience: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(patience)
        while frontmostProcessID() != host.processID {
            guard Date() < deadline else { return false }
            usleep(50_000)
        }
        return true
    }
}

/// Finds the app a session is looked at in, when it is needed: hosts come
/// from the running apps, never from a list of known ones.
package struct HostLocator {
    package let applications: any HostApplications
    private let ancestors: (pid_t) -> [pid_t]
    private let executablePath: (pid_t) -> String?
    private let bundleIdentifier: (URL) -> String?

    package init(
        applications: any HostApplications,
        ancestors: @escaping (pid_t) -> [pid_t] = { Array(SystemProcessScanner.processLineage(of: $0).dropFirst()) },
        executablePath: @escaping (pid_t) -> String? = SystemProcessScanner.executablePath(processID:),
        bundleIdentifier: @escaping (URL) -> String? = { Bundle(url: $0)?.bundleIdentifier }
    ) {
        self.applications = applications
        self.ancestors = ancestors
        self.executablePath = executablePath
        self.bundleIdentifier = bundleIdentifier
    }

    /// The recorded identifier comes last because it is inherited: a server
    /// keeps the one of whatever started it. It is all there is when the
    /// agent belongs to such a server and no app is among its ancestors.
    package func host(of session: AgentSession) -> HostApplication? {
        host(above: session.pid) ?? recordedHost(of: session)
    }

    /// The walk starts at the parent: an agent may ship in a bundle of its
    /// own, as Claude for Desktop's does, and that is not where it is seen.
    /// Apps without a Dock icon get a walk of their own afterwards: one may be
    /// a terminal, or the windowless helper of an app the first walk finds.
    package func host(above processID: pid_t) -> HostApplication? {
        let ancestors = ancestors(processID)
        let running = applications.runningApplications()
        return host(among: ancestors, in: running.filter { !$0.isAccessory })
            ?? host(among: ancestors, in: running.filter(\.isAccessory))
    }

    private func host(among ancestors: [pid_t], in running: [HostApplication]) -> HostApplication? {
        for ancestor in ancestors {
            if let exact = running.first(where: { $0.processID == ancestor }) { return exact }
            guard let bundle = executablePath(ancestor).flatMap(Self.outermostBundle) else { continue }
            // Several copies are no answer here, but the walk may still
            // reach the very process of one of them.
            if let host = app(of: bundle, among: running) { return host }
        }
        return nil
    }

    private func recordedHost(of session: AgentSession) -> HostApplication? {
        guard let identifier = session.terminal.hostBundleIdentifier,
              Self.isBundleIdentifier(identifier) else { return nil }
        return runningApplication(identifier)
    }

    package func isProcess(_ processID: pid_t, orBelow ancestor: pid_t) -> Bool {
        processID == ancestor || ancestors(processID).contains(ancestor)
    }

    package func runningApplication(_ identifier: String) -> HostApplication? {
        let named = applications.runningApplications().filter { $0.bundleIdentifier == identifier }
        let inDock = named.filter { !$0.isAccessory }
        return Self.only(inDock.isEmpty ? named : inDock)
    }

    /// By path first. A process can also run from a copy of the app that has
    /// no windows, as Orca's daemon does, and then shares only its identifier,
    /// or from a background app of its own, which only its owner's names.
    private func app(of bundle: URL, among running: [HostApplication]) -> HostApplication? {
        let atPath = running.filter { $0.bundleURL?.resolvingSymlinksInPath().path == bundle.path }
        guard atPath.isEmpty else { return Self.only(atPath) }
        guard let identifier = bundleIdentifier(bundle) else { return nil }
        let copies = running.filter { $0.bundleIdentifier == identifier }
        guard copies.isEmpty else { return Self.only(copies) }
        return Self.owner(of: identifier, among: running)
    }

    /// `com.example.app` owns `com.example.app.server`: an app that keeps its
    /// panes in a server of its own ships it as a separate app under launchd,
    /// and the identifier is all that ties the two. The closest owner wins,
    /// and two components never own anything: they name a vendor, not an app.
    /// Only an app in the Dock owns one: a name is too little for a hidden app.
    private static func owner(of identifier: String, among running: [HostApplication]) -> HostApplication? {
        var components = identifier.split(separator: ".", omittingEmptySubsequences: false)
        while components.count > 3 {
            components.removeLast()
            let prefix = components.joined(separator: ".")
            let owners = running.filter { !$0.isAccessory && $0.bundleIdentifier == prefix }
            guard owners.isEmpty else { return only(owners) }
        }
        return nil
    }

    private static func only(_ hosts: [HostApplication]) -> HostApplication? {
        hosts.count == 1 ? hosts[0] : nil
    }

    /// Helpers live in bundles nested inside their app's, so the outermost
    /// one is the app.
    private static func outermostBundle(of executablePath: String) -> URL? {
        let components = executablePath.split(separator: "/")
        guard let index = components.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        return URL(fileURLWithPath: "/" + components[...index].joined(separator: "/"), isDirectory: true)
            .resolvingSymlinksInPath()
    }

    /// State documents are untrusted: what they carry is compared with the
    /// running apps only when it has the shape of a bundle identifier.
    private static func isBundleIdentifier(_ value: String) -> Bool {
        (1...255).contains(value.utf8.count) && value.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "."), UInt8(ascii: "-"), UInt8(ascii: "_"):
                true
            default:
                false
            }
        }
    }
}
