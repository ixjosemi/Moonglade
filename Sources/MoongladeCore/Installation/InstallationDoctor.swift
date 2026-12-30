import Foundation
import Darwin

public struct DoctorCheck: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case passed
        case failed
        /// Nothing of Moonglade's is in that agent's configuration, which is
        /// what not choosing it looks like. Worth saying, but not a fault.
        case notConnected
    }

    public let title: String
    public let outcome: Outcome
    public let detail: String

    public var passed: Bool { outcome == .passed }

    init(title: String, outcome: Outcome, detail: String) {
        self.title = title
        self.outcome = outcome
        self.detail = detail
    }

    init(title: String, passed: Bool, detail: String) {
        self.init(title: title, outcome: passed ? .passed : .failed, detail: detail)
    }
}

/// Read-only diagnosis of an Moonglade installation. Every check inspects
/// the same files the Installer writes — binaries, Claude hooks, OpenCode
/// plugin, Codex notify — without mutating anything, so it is safe to run
/// at any time.
public struct InstallationDoctor {
    private static let hookBinaryNames = [
        "moonglade",
        "claude-hook.sh",
        "codex-notify.sh",
    ]
    private static let refresh = "run: \(InstallationPaths.refreshCommand)"

    private static func install(_ agent: AgentIntegration) -> String {
        "run: \(InstallationPaths.installCommand(for: agent))"
    }

    private let homeDirectoryURL: URL
    private let paths: InstallationPaths

    public init(homeDirectoryURL: URL) {
        self.homeDirectoryURL = homeDirectoryURL
        self.paths = InstallationPaths(homeDirectoryURL: homeDirectoryURL)
    }

    public func diagnose() -> [DoctorCheck] {
        hookSupportChecks()
            + [stateFreshnessCheck(), stateDocumentsCheck()]
            + AgentIntegration.allCases.map(integrationCheck)
    }

    /// Whether the agent's sessions reach the notch: it is wired, and what its
    /// hooks run and write to is in place.
    public func isConnected(_ agent: AgentIntegration) -> Bool {
        integrationCheck(agent).passed && hookSupportChecks().allSatisfy(\.passed)
    }

    /// The agents an update has to refresh. One whose configuration cannot be
    /// read counts: whether it is connected cannot be told, and the installer
    /// says what is wrong with the file.
    public func connectedAgents() -> [AgentIntegration] {
        AgentIntegration.allCases.filter { integrationCheck($0).outcome != .notConnected }
    }

    /// Moonglade's own files, which every hook relies on.
    private func hookSupportChecks() -> [DoctorCheck] {
        [hookBinariesCheck(), resourceBundleCheck(), stateDirectoryCheck(), stateWritableCheck()]
    }

    private func integrationCheck(_ agent: AgentIntegration) -> DoctorCheck {
        switch agent {
        case .claude: claudeHooksCheck()
        case .codex: codexNotifyCheck()
        case .opencode: openCodePluginCheck()
        case .pi: piExtensionCheck()
        }
    }

    private var binDirectory: URL {
        paths.binaryDirectory
    }

    private func hookBinariesCheck() -> DoctorCheck {
        let missing = Self.hookBinaryNames.filter { name in
            Darwin.access(binDirectory.appendingPathComponent(name).path, X_OK) != 0
        }
        return DoctorCheck(
            title: "hook binaries",
            passed: missing.isEmpty,
            detail: missing.isEmpty
                ? "all executables present in \(display(binDirectory))"
                : "missing or not executable: \(missing.joined(separator: ", "))"
        )
    }

    /// The binaries check reports presence, which is not usability: the
    /// installed `moonglade` reads its hook scripts and agent icons from the
    /// resource bundle beside it, so without that bundle every install and
    /// doctor run dies before printing anything.
    private func resourceBundleCheck() -> DoctorCheck {
        let bundleURL = binDirectory.appendingPathComponent(BundledResources.bundleName)
        let usable = BundledResources.containsResource(
            named: "claude-hook",
            withExtension: "sh",
            subdirectory: "Resources/hooks",
            inBundleAt: bundleURL.path
        )
        return DoctorCheck(
            title: "resource bundle",
            passed: usable,
            detail: usable
                ? "\(display(bundleURL)) sits beside the installed binary"
                : "\(display(bundleURL)) is missing or incomplete — \(Self.refresh)"
        )
    }

    private func stateDirectoryCheck() -> DoctorCheck {
        let stateDirectory = paths.stateDirectory
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(
            atPath: stateDirectory.path,
            isDirectory: &isDirectory
        )
        return DoctorCheck(
            title: "state directory",
            passed: exists && isDirectory.boolValue,
            detail: exists && isDirectory.boolValue
                ? "\(display(stateDirectory)) exists"
                : "\(display(stateDirectory)) is missing — \(Self.refresh)"
        )
    }

    private func claudeHooksCheck() -> DoctorCheck {
        let settingsURL = paths.claudeSettings
        let settingsData: Data
        do {
            settingsData = try SecureFileReader.read(at: settingsURL)
        } catch {
            return unreadableFileCheck(title: "Claude Code hooks", agent: .claude, fileURL: settingsURL, error: error)
        }
        let hookCommand = paths.claudeHookScript.path
        let installed: Bool
        let hasAnyHook: Bool
        do {
            installed = try ClaudeSettingsMerger.isInstalled(settingsData: settingsData, hookCommand: hookCommand)
            hasAnyHook = try ClaudeSettingsMerger.containsAnyHook(settingsData: settingsData, hookCommand: hookCommand)
        } catch {
            // Install refuses the same file, so offering it would be a dead end.
            return DoctorCheck(
                title: "Claude Code hooks",
                passed: false,
                detail: "\(display(settingsURL)) is not valid Claude Code settings: \(error) — fix the file, then \(Self.install(.claude))"
            )
        }
        guard hasAnyHook else {
            return notConnectedCheck(title: "Claude Code hooks", agent: .claude, fileURL: settingsURL)
        }
        return DoctorCheck(
            title: "Claude Code hooks",
            passed: installed,
            detail: installed
                ? "all lifecycle hooks registered in \(display(settingsURL))"
                : "hooks missing from \(display(settingsURL)) — \(Self.install(.claude))"
        )
    }

    private func openCodePluginCheck() -> DoctorCheck {
        integrationFileCheck(
            title: "OpenCode plugin",
            agent: .opencode,
            destination: paths.openCodePlugin,
            bundled: try BundledResources.opencodePluginURL
        )
    }

    private func piExtensionCheck() -> DoctorCheck {
        integrationFileCheck(
            title: "Pi extension",
            agent: .pi,
            destination: paths.piExtension,
            bundled: try BundledResources.piExtensionURL
        )
    }

    private func integrationFileCheck(
        title: String,
        agent: AgentIntegration,
        destination: URL,
        bundled bundledResource: @autoclosure () throws -> URL
    ) -> DoctorCheck {
        let bundled: URL
        do {
            bundled = try bundledResource()
        } catch {
            // This is the running binary's own bundle, which need not be the
            // installed one the resource bundle check inspects.
            return DoctorCheck(
                title: title,
                passed: false,
                detail: "this moonglade binary cannot read its own resources to compare against: \(error)"
            )
        }
        let installed: Data
        do {
            installed = try SecureFileReader.read(at: destination)
        } catch {
            return unreadableFileCheck(title: title, agent: agent, fileURL: destination, error: error)
        }
        let matchesBundled = (try? SecureFileReader.read(at: bundled)) == installed
        return DoctorCheck(
            title: title,
            passed: matchesBundled,
            detail: matchesBundled
                ? "\(display(destination)) matches the bundled file"
                : "\(display(destination)) differs from the bundled file — \(Self.install(agent))"
        )
    }

    private func codexNotifyCheck() -> DoctorCheck {
        let configURL = paths.codexConfig
        let config: String
        do {
            let configData = try SecureFileReader.read(at: configURL)
            guard let decoded = String(data: configData, encoding: .utf8) else {
                return DoctorCheck(
                    title: "Codex notify",
                    passed: false,
                    detail: "\(display(configURL)) is not valid UTF-8"
                )
            }
            config = decoded
        } catch {
            return unreadableFileCheck(title: "Codex notify", agent: .codex, fileURL: configURL, error: error)
        }
        guard let notify = CodexConfigMerger.rootNotifyValue(in: config) else {
            return notConnectedCheck(title: "Codex notify", agent: .codex, fileURL: configURL)
        }
        return codexNotifyCheck(notify: notify, configURL: configURL)
    }

    private func stateWritableCheck() -> DoctorCheck {
        let stateDirectory = paths.stateDirectory
        var metadata = stat()
        let writable = Darwin.lstat(stateDirectory.path, &metadata) == 0
            && metadata.st_mode & S_IFMT == S_IFDIR
            && metadata.st_uid == getuid()
            && metadata.st_mode & 0o022 == 0
            && Darwin.access(stateDirectory.path, W_OK) == 0
        return DoctorCheck(
            title: "state directory write access",
            passed: writable,
            detail: writable
                ? "state directory is private and writable"
                : "state directory is not writable by the current user"
        )
    }

    private func stateFreshnessCheck() -> DoctorCheck {
        let stateDirectory = paths.stateDirectory
        let files = (try? FileManager.default.contentsOfDirectory(
            at: stateDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        let threshold = Date().addingTimeInterval(-30 * 60)
        let hasRecentState = files.contains { url in
            guard url.pathExtension == "json",
                  let modified = try? url.resourceValues(
                      forKeys: [.contentModificationDateKey]
                  ).contentModificationDate else { return false }
            return modified >= threshold
        }
        return DoctorCheck(
            title: "state freshness",
            passed: true,
            detail: hasRecentState
                ? "state documents have arrived recently"
                : "no recent state document — hooks may be idle or not firing"
        )
    }

    /// A document the app cannot read is skipped on every load, and while one
    /// is present attention and turn-complete chimes stay silent — the only
    /// other trace is a single log line. Read-only, like every check.
    private func stateDocumentsCheck() -> DoctorCheck {
        let documents: [URL]
        do {
            documents = try FileManager.default.contentsOfDirectory(
                at: paths.stateDirectory,
                includingPropertiesForKeys: nil
            ).filter { $0.pathExtension == "json" }
        } catch CocoaError.fileReadNoSuchFile {
            return DoctorCheck(title: "state documents", passed: true, detail: "no state documents yet")
        } catch {
            return DoctorCheck(
                title: "state documents",
                passed: false,
                detail: "\(display(paths.stateDirectory)) could not be listed: \(error)"
            )
        }
        let unreadable = documents.filter { document in
            (try? AgentSession.decode(from: SecureFileReader.read(at: document))) == nil
        }.map(\.lastPathComponent).sorted()
        return DoctorCheck(
            title: "state documents",
            passed: unreadable.isEmpty,
            detail: unreadable.isEmpty
                ? "\(documents.count) state document(s) readable"
                : "unreadable, so ignored by the app: \(unreadable.joined(separator: ", ")) — delete them from \(display(paths.stateDirectory))"
        )
    }

    /// Codex's `notify` holds a single command, so tools that want it cooperate
    /// by taking the key and carrying the previous value forward as one of their
    /// own arguments. Our hook still runs in that arrangement, so it counts as
    /// wired whether it owns the key or merely appears inside it — and because a
    /// forwarded value travels as a nested string, the escapes have to come off
    /// before the path can be compared.
    ///
    /// The exact path matters, not just the script name: another installation
    /// can ship its own codex-notify.sh, and reporting that as ours would claim
    /// Codex is wired here while its events go somewhere else entirely.
    private func codexNotifyCheck(notify: String, configURL: URL) -> DoctorCheck {
        let ownScript = paths.codexNotifyScript.path
        let owner = CodexConfigMerger.notifyOwner(in: notify)
        guard CodexConfigMerger.notify(notify, reaches: ownScript) else {
            // Nothing here is Moonglade's, so this is no fault of an installation
            // whose owner may never have picked Codex. Installing deliberately
            // refuses to overwrite a notify key it did not write, so on its own
            // it must not be offered as the way to connect.
            return DoctorCheck(
                title: "Codex notify",
                outcome: .notConnected,
                detail: """
                    not connected, \(display(configURL)) points notify at \(owner), which does not \
                    forward to ours — to connect it, add \(display(URL(fileURLWithPath: ownScript))) \
                    to that tool's notify chain, or clear the notify line and \(Self.install(.codex))
                    """
            )
        }
        let ours = URL(fileURLWithPath: ownScript).lastPathComponent
        return DoctorCheck(
            title: "Codex notify",
            passed: true,
            detail: owner == ours
                ? "notify hook registered in \(display(configURL))"
                : "notify hook reached through \(owner)'s notify chain in \(display(configURL))"
        )
    }

    private func display(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        let homePath = homeDirectoryURL.standardizedFileURL.path
        guard path.hasPrefix(homePath + "/") else { return path }
        return "~" + path.dropFirst(homePath.count)
    }

    private func notConnectedCheck(title: String, agent: AgentIntegration, fileURL: URL) -> DoctorCheck {
        DoctorCheck(
            title: title,
            outcome: .notConnected,
            detail: "not connected, nothing of Moonglade's in \(display(fileURL)) — to connect it, \(Self.install(agent))"
        )
    }

    /// A file the doctor cannot read is not always missing: a group- or
    /// other-writable config fails the secure read, and "run: moonglade
    /// install" would send the user in exactly the wrong direction.
    private func unreadableFileCheck(
        title: String,
        agent: AgentIntegration,
        fileURL: URL,
        error: Error
    ) -> DoctorCheck {
        switch error {
        case let error as POSIXError where error.code == .ENOENT:
            return notConnectedCheck(title: title, agent: agent, fileURL: fileURL)
        case SecureFileReaderError.insecure:
            return DoctorCheck(
                title: title,
                passed: false,
                detail: "\(display(fileURL)) is not a private regular file owned by you"
                    + " — run: chmod og-w \(display(fileURL))"
            )
        default:
            return DoctorCheck(title: title, passed: false, detail: "\(display(fileURL)) could not be read: \(error)")
        }
    }
}
