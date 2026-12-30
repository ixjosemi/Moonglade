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

/// How much of an agent reaches the notch.
public enum AgentConnection: Equatable, Sendable {
    /// Its sessions do not.
    case absent
    /// Its sessions do, without something that connecting again would not add.
    case partial
    case complete
}

/// Read-only diagnosis of an Moonglade installation. Every check inspects
/// the same files the Installer writes — binaries, Claude hooks, OpenCode
/// plugin, Codex notify, Antigravity hooks and status line — without
/// mutating anything, so it is safe to run at any time.
public struct InstallationDoctor {
    private static let hookBinaryNames = [
        "moonglade",
        "claude-hook.sh",
        "codex-notify.sh",
        "antigravity-hook.sh",
        "antigravity-statusline.sh",
    ]
    private static let refresh = "run: \(InstallationPaths.refreshCommand)"

    private static func install(_ agent: AgentIntegration) -> String {
        "run: \(InstallationPaths.installCommand(for: agent))"
    }
    /// The user's own choice, so it does not fail the check.
    private static let switchedOff = #", but switched off there with "enabled": false"#

    private static let maximumSearchedSize = 16 * 1_048_576

    private let homeDirectoryURL: URL
    private let paths: InstallationPaths

    public init(homeDirectoryURL: URL) {
        self.homeDirectoryURL = homeDirectoryURL
        self.paths = InstallationPaths(homeDirectoryURL: homeDirectoryURL)
    }

    public func diagnose() -> [DoctorCheck] {
        hookSupportChecks()
            + [stateFreshnessCheck(), stateDocumentsCheck()]
            + AgentIntegration.allCases.flatMap(integrationChecks)
    }

    /// Whether the agent's sessions reach the notch.
    public func isConnected(_ agent: AgentIntegration) -> Bool {
        connection(of: agent) != .absent
    }

    /// Connected means wired, with what its hooks run and write to in place.
    public func connection(of agent: AgentIntegration) -> AgentConnection {
        guard hookSupportChecks().allSatisfy(\.passed) else { return .absent }
        if integrationChecks(of: agent).allSatisfy(\.passed) { return .complete }
        return agent == .antigravity && antigravityLacksOnlyItsStatusLine() ? .partial : .absent
    }

    /// Antigravity's sessions arrive through its hooks. A status line slot
    /// that someone else's command holds, or whose file cannot be read, costs
    /// only the permission prompts. An empty one is still to be filled.
    private func antigravityLacksOnlyItsStatusLine() -> Bool {
        let statusLine = antigravityStatusLineFinding()
        return antigravityHooksFinding().passed && (statusLine.isForeign || statusLine.isUnusable)
    }

    /// The agents an update has to refresh. One with a fault counts, because
    /// the installer is what mends it or says what stands in the way.
    public func connectedAgents() -> [AgentIntegration] {
        AgentIntegration.allCases.filter { agent in
            integrationChecks(of: agent).contains { $0.outcome != .notConnected }
        }
    }

    /// Moonglade's own files, which every hook relies on.
    private func hookSupportChecks() -> [DoctorCheck] {
        [hookBinariesCheck(), resourceBundleCheck(), stateDirectoryCheck(), stateWritableCheck()]
    }

    private func integrationChecks(of agent: AgentIntegration) -> [DoctorCheck] {
        switch agent {
        case .claude: [claudeHooksCheck()]
        case .codex: [codexNotifyCheck()]
        case .opencode: [openCodePluginCheck()]
        case .antigravity: antigravityChecks()
        case .pi: [piExtensionCheck()]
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
            return unusableFileCheck(
                title: "Claude Code hooks",
                agent: .claude,
                fileURL: settingsURL,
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
        guard matchesBundled || Installer.isMoongladeOwned(installed) else {
            // Install refuses to replace it, so it must not be offered alone.
            return DoctorCheck(
                title: title,
                outcome: .notConnected,
                detail: """
                    not connected, \(display(destination)) is not Moonglade's, which leaves it in place — \
                    to connect it, move it away, then \(Self.install(agent))
                    """
            )
        }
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
                return unusableFileCheck(
                    title: "Codex notify",
                    agent: .codex,
                    fileURL: configURL,
                    detail: "\(display(configURL)) is not valid UTF-8 — fix the file, then \(Self.install(.codex))"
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

    /// Two files, either of which shows that Antigravity is connected, and
    /// then the other one is held to it too.
    private func antigravityChecks() -> [DoctorCheck] {
        let findings = [antigravityHooksFinding(), antigravityStatusLineFinding()]
        let isConnected = findings.contains(where: \.holdsOurs)
        return findings.map { finding in
            guard isConnected || finding.isUnusable else {
                return notConnectedCheck(title: finding.title, agent: .antigravity, fileURL: finding.file)
            }
            return DoctorCheck(
                title: finding.title,
                outcome: finding.passed ? .passed : isConnected ? .failed : .notConnected,
                detail: finding.detail
            )
        }
    }

    private struct AntigravityFinding {
        let title: String
        let file: URL
        var passed = false
        /// Something in the file is Moonglade's, whole or not.
        var holdsOurs = false
        var isUnusable = false
        /// The slot is taken by a command that does not run ours.
        var isForeign = false
        var detail = ""
    }

    private func antigravityHooksFinding() -> AntigravityFinding {
        let file = paths.antigravityHooks
        return antigravityFinding(title: "Antigravity hooks", file: file) { hooks, finding in
            let command = paths.antigravityHookScript.path
            finding.passed = try AntigravityConfigMerger.hooksAreInstalled(hooksData: hooks, hookCommand: command)
            finding.holdsOurs = try AntigravityConfigMerger.containsHooks(hooksData: hooks, hookCommand: command)
            let isOff = try AntigravityConfigMerger.hooksAreSwitchedOff(hooksData: hooks)
            finding.detail = finding.passed
                ? "hooks registered in \(display(file))" + (isOff ? Self.switchedOff : "")
                : "hooks missing from \(display(file)) — \(Self.install(.antigravity))"
        }
    }

    /// Antigravity runs one status line command. Ours still runs when
    /// another command holds the slot and pipes its input on, so that counts
    /// as wired; a command that does not leaves hooks as the only signal, and
    /// no hook reports a permission prompt.
    private func antigravityStatusLineFinding() -> AntigravityFinding {
        let settings = display(paths.antigravitySettings)
        let script = paths.antigravityStatusLineScript
        return antigravityFinding(title: "Antigravity status line", file: paths.antigravitySettings) { data, finding in
            let note = try AntigravityConfigMerger.statusLineIsSwitchedOff(settingsData: data) ? Self.switchedOff : ""
            let statusLine = try AntigravityConfigMerger.statusLine(settingsData: data, statusLineCommand: script.path)
            finding.passed = statusLine == .moonglade || statusLine == .chained
            finding.holdsOurs = finding.passed
            finding.isForeign = statusLine == .foreign
            finding.detail = switch statusLine {
            case .moonglade:
                "status line command registered in \(settings)" + note
            case .chained:
                "status line command reached through another statusLine command in \(settings)" + note
            case .absent:
                "no statusLine in \(settings) — \(Self.install(.antigravity))"
            case .foreign:
                // Installation leaves a status line it did not write in
                // place, so `moonglade install` alone cannot resolve this.
                """
                \(settings) has a statusLine that does not run ours, so permission prompts go \
                unseen — make the command itself also pipe its input to \(display(script)), or remove \
                statusLine and \(Self.install(.antigravity))
                """
            }
        }
    }

    private func antigravityFinding(
        title: String,
        file: URL,
        _ inspect: (Data, inout AntigravityFinding) throws -> Void
    ) -> AntigravityFinding {
        var finding = AntigravityFinding(title: title, file: file)
        do {
            let contents = try SecureFileReader.read(at: file)
            do {
                try inspect(contents, &finding)
            } catch {
                // Install refuses the same file, so offering it would be a dead end.
                finding.isUnusable = true
                finding.detail = """
                    \(display(file)) cannot be read as Antigravity configuration: \(error) — fix the file, \
                    then \(Self.install(.antigravity))
                    """
            }
        } catch let error as POSIXError where error.code == .ENOENT {
            finding.detail = "\(display(file)) is missing — \(Self.install(.antigravity))"
        } catch {
            finding.isUnusable = true
            finding.detail = unreadableFileDetail(for: file, error: error)
        }
        if finding.isUnusable { finding.holdsOurs = mayHoldOurs(.antigravity, at: file) }
        return finding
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
        // Claude's file can hold Moonglade's status line, for the plan limits.
        let absence = agent == .claude ? "no Moonglade hooks" : "nothing of Moonglade's"
        return DoctorCheck(
            title: title,
            outcome: .notConnected,
            detail: "not connected, \(absence) in \(display(fileURL)) — to connect it, \(Self.install(agent))"
        )
    }

    private func unreadableFileCheck(
        title: String,
        agent: AgentIntegration,
        fileURL: URL,
        error: Error
    ) -> DoctorCheck {
        if (error as? POSIXError)?.code == .ENOENT {
            return notConnectedCheck(title: title, agent: agent, fileURL: fileURL)
        }
        return unusableFileCheck(
            title: title, agent: agent, fileURL: fileURL, detail: unreadableFileDetail(for: fileURL, error: error)
        )
    }

    /// A file that cannot be used is a fault only of an agent that is
    /// connected through it. Of one the user left out, it is what to fix first.
    private func unusableFileCheck(title: String, agent: AgentIntegration, fileURL: URL, detail: String) -> DoctorCheck {
        DoctorCheck(title: title, outcome: mayHoldOurs(agent, at: fileURL) ? .failed : .notConnected, detail: detail)
    }

    /// Whether a file that cannot be used names something of Moonglade's. The
    /// answer decides how it is reported and nothing else, so it is asked of a
    /// file others can write to as well; one that cannot be searched counts.
    private func mayHoldOurs(_ agent: AgentIntegration, at fileURL: URL) -> Bool {
        let names = switch agent {
        case .claude: [paths.claudeHookScript.lastPathComponent]
        case .codex: [paths.codexNotifyScript.lastPathComponent]
        case .opencode, .pi: [Installer.integrationOwnershipMarker]
        case .antigravity:
            [paths.antigravityHookScript.lastPathComponent, paths.antigravityStatusLineScript.lastPathComponent]
        }
        let values = try? fileURL.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values?.isRegularFile == true, values?.fileSize ?? .max <= Self.maximumSearchedSize,
              let contents = try? Data(contentsOf: fileURL) else { return true }
        return names.contains { contents.range(of: Data($0.utf8)) != nil }
    }

    /// A file the doctor cannot read is not always missing: a group- or
    /// other-writable config fails the secure read, and "run: moonglade
    /// install" would send the user in exactly the wrong direction.
    private func unreadableFileDetail(for fileURL: URL, error: Error) -> String {
        switch error {
        case SecureFileReaderError.insecure:
            "\(display(fileURL)) is not a private regular file owned by you — run: chmod og-w \(display(fileURL))"
        default:
            "\(display(fileURL)) could not be read: \(error)"
        }
    }
}
