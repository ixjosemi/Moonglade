import Foundation
import Observation
import os

/// What Settings shows about updates, and the two things it can do: check
/// for a newer release and install it. Nothing here touches the network on
/// its own; the app asks for a check at launch and every hour, and a check
/// runs only when the user turned automatic checks on and none has
/// completed in the past day.
@MainActor
@Observable
public final class UpdateController {
    public enum Status: Equatable, Sendable {
        case idle
        case checking
        case upToDate
        case available(AvailableUpdate)
        case installing
        case failed(String)
    }

    nonisolated public static let automaticChecksDefaultsKey = "automaticUpdateChecksEnabled"
    /// How long a completed check holds.
    nonisolated public static let checkInterval: TimeInterval = 24 * 60 * 60
    /// How often the app asks. A check that failed — at login the network
    /// is often not up yet — is retried at the next poll, not the next day.
    nonisolated public static let automaticCheckPollInterval: TimeInterval = 60 * 60
    nonisolated static let logPathInHome = ".moonglade/update.log"

    public private(set) var status: Status = .idle
    /// Why this copy cannot update itself, or nil when it can.
    public let unsupportedReason: String?
    public var isSupported: Bool { unsupportedReason == nil }

    @ObservationIgnored private let installedVersionText: String
    @ObservationIgnored private let checker: UpdateChecker
    @ObservationIgnored private let launchInstaller: (@escaping @Sendable (Int32) -> Void) throws -> Void
    @ObservationIgnored private let logPath: String
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var lastCompletedCheck: Date?
    @ObservationIgnored private let logger = Logger(subsystem: "com.moonglade.app", category: "updates")

    public init(
        installedVersion: String,
        unsupportedReason: String?,
        checker: UpdateChecker,
        logPath: String,
        now: @escaping () -> Date = Date.init,
        launchInstaller: @escaping (@escaping @Sendable (Int32) -> Void) throws -> Void
    ) {
        self.installedVersionText = installedVersion
        self.unsupportedReason = unsupportedReason
        self.checker = checker
        self.logPath = logPath
        self.now = now
        self.launchInstaller = launchInstaller
    }

    /// The controller for this process: its own bundle's version, signer,
    /// location and bundled installer, logging to `~/.moonglade/update.log`.
    public static func forRunningApp(
        bundle: Bundle = .main,
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> UpdateController {
        let installer = UpdateInstaller(
            bundleURL: bundle.bundleURL,
            logURL: homeDirectoryURL.appendingPathComponent(logPathInHome)
        )
        return UpdateController(
            installedVersion: bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "development",
            unsupportedReason: unsupportedReason(
                bundleURL: bundle.bundleURL,
                isPublishedBuild: UpdateInstaller.isPublishedBuild(at: bundle.bundleURL),
                installDestination: UpdateInstaller.installDestination(homeDirectoryURL: homeDirectoryURL),
                homeDirectoryURL: homeDirectoryURL
            ),
            checker: UpdateChecker(),
            logPath: "~/\(logPathInHome)",
            launchInstaller: installer.launch
        )
    }

    /// A source build would be replaced by the published one, a different
    /// app with a different signer; a copy away from where the installer
    /// puts the app would stay behind beside the update.
    nonisolated public static func unsupportedReason(
        bundleURL: URL,
        isPublishedBuild: Bool,
        installDestination: URL,
        homeDirectoryURL: URL
    ) -> String? {
        guard isPublishedBuild else {
            return "Only the published build updates itself. This copy was built from source: pull the repository and run ./scripts/install.sh."
        }
        let running = bundleURL.resolvingSymlinksInPath().standardizedFileURL
        let destination = installDestination.resolvingSymlinksInPath().standardizedFileURL
        guard running.path != destination.path else { return nil }
        let display = { (url: URL) -> String in
            let path = url.deletingLastPathComponent().path
            let home = homeDirectoryURL.standardizedFileURL.path
            return path == home || path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
        }
        return "Updates install Moonglade in \(display(destination)), but this copy runs from \(display(running)), so updating would leave two copies. Move it to \(display(destination)) to update it from here."
    }

    public var installedVersion: String { installedVersionText }

    public var availableUpdate: AvailableUpdate? {
        if case let .available(update) = status { return update }
        return nil
    }

    /// The check the user asked for: its failure is shown.
    public func check() async {
        await check(showingFailure: true)
    }

    /// The scheduled check: nothing leaves the Mac unless the user turned
    /// automatic checks on, at most one completes a day, and a failure
    /// leaves Settings as it was — the user did not ask for this one.
    public func checkIfAutomatic(defaults: UserDefaults = .standard) async {
        guard defaults.bool(forKey: Self.automaticChecksDefaultsKey) else { return }
        if let lastCompletedCheck, now().timeIntervalSince(lastCompletedCheck) < Self.checkInterval { return }
        await check(showingFailure: false)
    }

    private func check(showingFailure: Bool) async {
        guard isSupported, status != .checking, status != .installing else { return }
        let previous = status
        status = .checking
        do {
            let update = try await checker.availableUpdate(installedVersion: installedVersionText)
            lastCompletedCheck = now()
            status = update.map(Status.available) ?? .upToDate
        } catch {
            logger.error("Update check failed: \(String(describing: error), privacy: .public)")
            status = showingFailure ? .failed(Self.message(for: error)) : previous
        }
    }

    private static func message(for error: Error) -> String {
        switch error {
        case UpdateCheckError.unexpectedStatus(403), UpdateCheckError.unexpectedStatus(429):
            return "GitHub is limiting update checks from this network. Try again later."
        case UpdateCheckError.unexpectedStatus(let code) where code != 0:
            return "GitHub answered the update check with an error (HTTP \(code)). Try again later."
        case UpdateCheckError.oversizedResponse, UpdateCheckError.malformedResponse, UpdateCheckError.invalidTag:
            return "GitHub's answer did not name a release Moonglade can install."
        default:
            return "Could not reach GitHub to check for updates."
        }
    }

    public func install() {
        guard isSupported, availableUpdate != nil else { return }
        status = .installing
        let failureMessage = "The update did not install. Details are in \(logPath)."
        do {
            try launchInstaller { [weak self] _ in
                Task { @MainActor in self?.status = .failed(failureMessage) }
            }
        } catch {
            logger.error("Update did not start: \(String(describing: error), privacy: .public)")
            status = .failed("Could not start the update.")
        }
    }
}
