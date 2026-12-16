import Foundation
import Observation

/// What Settings shows about updates, and the two things it can do: check
/// for a newer release and install it. Nothing here touches the network on
/// its own; the app asks for a check at launch and once a day, and only
/// when the user turned automatic checks on.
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
    nonisolated public static let checkInterval: TimeInterval = 24 * 60 * 60

    public private(set) var status: Status = .idle
    /// False for source builds: updating would replace them with the
    /// published build, a different app with a different signer.
    public let isSupported: Bool

    @ObservationIgnored private let installedVersionText: String
    @ObservationIgnored private let checker: UpdateChecker
    @ObservationIgnored private let launchInstaller: (@escaping @Sendable (Int32) -> Void) throws -> Void
    @ObservationIgnored private let logPath: String

    public init(
        installedVersion: String,
        isSupported: Bool,
        checker: UpdateChecker,
        logPath: String,
        launchInstaller: @escaping (@escaping @Sendable (Int32) -> Void) throws -> Void
    ) {
        self.installedVersionText = installedVersion
        self.isSupported = isSupported
        self.checker = checker
        self.logPath = logPath
        self.launchInstaller = launchInstaller
    }

    /// The controller for this process: its own bundle's version, signer
    /// and bundled installer, logging to `~/.moonglade/update.log`.
    public static func forRunningApp(
        bundle: Bundle = .main,
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> UpdateController {
        let logURL = homeDirectoryURL.appendingPathComponent(".moonglade/update.log")
        let installer = UpdateInstaller(bundleURL: bundle.bundleURL, logURL: logURL)
        return UpdateController(
            installedVersion: bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "development",
            isSupported: UpdateInstaller.isPublishedBuild(at: bundle.bundleURL),
            checker: UpdateChecker(),
            logPath: "~/.moonglade/update.log",
            launchInstaller: installer.launch
        )
    }

    public var installedVersion: String { installedVersionText }

    public var availableUpdate: AvailableUpdate? {
        if case let .available(update) = status { return update }
        return nil
    }

    public func check() async {
        guard isSupported, status != .checking, status != .installing else { return }
        status = .checking
        do {
            if let update = try await checker.availableUpdate(installedVersion: installedVersionText) {
                status = .available(update)
            } else {
                status = .upToDate
            }
        } catch {
            status = .failed("Could not reach GitHub to check for updates.")
        }
    }

    /// The scheduled check: nothing leaves the Mac unless the user turned
    /// automatic checks on, and a found update is not checked over again.
    public func checkIfAutomatic(defaults: UserDefaults = .standard) async {
        guard defaults.bool(forKey: Self.automaticChecksDefaultsKey), availableUpdate == nil else { return }
        await check()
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
            status = .failed("Could not start the update.")
        }
    }
}
