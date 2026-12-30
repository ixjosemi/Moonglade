import Foundation
import Darwin

public struct InstallReport: Equatable, Sendable {
    public let lines: [String]
    /// An update could not refresh an agent, which the command's exit status
    /// has to say. What Moonglade leaves alone on purpose, and an Antigravity
    /// file it cannot change, are only named in `lines`.
    public let hasFailures: Bool
}

public struct Installer {
    private let homeDirectoryURL: URL
    private let executableURL: URL
    private let paths: InstallationPaths

    public init(homeDirectoryURL: URL, executableURL: URL) {
        self.homeDirectoryURL = homeDirectoryURL
        self.executableURL = executableURL
        self.paths = InstallationPaths(homeDirectoryURL: homeDirectoryURL)
    }

    /// Installs Moonglade's own files, connects `agents`, and returns what it
    /// deliberately left undone, one sentence each, so the caller never
    /// reports a full install that is not one. The other agents' files are
    /// neither read nor written, so a problem in one cannot block the rest.
    @discardableResult
    public func install(_ agents: [AgentIntegration] = AgentIntegration.allCases) throws -> [String] {
        try preflight(agents)
        for directory in privateDirectories {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        try installBinaries()
        return try agents.flatMap(connect)
    }

    /// What `moonglade install` does, and what it says about it.
    public func run(_ selection: InstallSelection) throws -> InstallReport {
        let agents: [AgentIntegration]
        let undone: (notices: [String], failures: [String])
        switch selection {
        case let .agents(named):
            agents = named
            undone = (try install(named), [])
        case .connected:
            agents = InstallationDoctor(homeDirectoryURL: homeDirectoryURL).connectedAgents()
            undone = try refresh(agents)
        }
        guard !agents.isEmpty else {
            return InstallReport(
                lines: ["No agent is connected yet. Pick yours in Moonglade: Settings → General → Set Up Moonglade…"],
                hasFailures: false
            )
        }
        let sentences = undone.notices + undone.failures
        return InstallReport(
            lines: [sentences.isEmpty ? "Moonglade hooks installed." : "Moonglade hooks installed, except:"]
                + sentences.map { "- \($0)" },
            hasFailures: !undone.failures.isEmpty
        )
    }

    /// What an update runs: Moonglade's own files, then each agent by itself, so
    /// one with a file that needs its owner's hand leaves the others up to
    /// date. `failures` says what stopped each of those.
    public func refresh(_ agents: [AgentIntegration]) throws -> (notices: [String], failures: [String]) {
        try install([])
        var notices: [String] = []
        var failures: [String] = []
        for agent in agents {
            do {
                try preflight([agent])
                notices += try connect(agent)
            } catch {
                failures.append("\(agent.name): \(error)")
            }
        }
        return (notices, failures)
    }

    private func connect(_ agent: AgentIntegration) throws -> [String] {
        switch agent {
        case .claude: try installClaudeSettings()
        case .codex: return try installCodexNotify()
        case .opencode: try installIntegrationFile(bundled: BundledResources.opencodePluginURL, at: paths.openCodePlugin)
        case .pi: try installIntegrationFile(bundled: BundledResources.piExtensionURL, at: paths.piExtension)
        case .antigravity: return installAntigravity()
        }
        return []
    }

    private var privateDirectories: [URL] {
        [paths.moongladeDirectory, paths.binaryDirectory, paths.stateDirectory]
    }

    /// Removes every integration and returns what it had to leave behind, one
    /// sentence each.
    @discardableResult
    public func uninstall() throws -> [String] {
        try validatePrivateDirectory(paths.moongladeDirectory)
        try validateIntegrationDirectories(of: AgentIntegration.allCases.compactMap(paths.integrationFile))
        let claudeNotices = try uninstallClaudeSettings()
        try uninstallCodexNotify()
        let notices = claudeNotices + uninstallAntigravity()
        try removeOwnedIntegrationFile(at: paths.openCodePlugin, matching: BundledResources.opencodePluginURL)
        try removeOwnedIntegrationFile(at: paths.piExtension, matching: BundledResources.piExtensionURL)
        try removeIfPresent(paths.moongladeDirectory)
        return notices
    }

    private func installBinaries() throws {
        let binaryDirectory = paths.binaryDirectory
        try copy(executableURL, to: paths.commandLineTool, executable: true)
        // The installed binary resolves its scripts and icons relative to
        // itself, so the resource bundle has to travel with it. Without this
        // copy it fell back to the build directory of the machine that
        // compiled it and trapped once that path was gone.
        try copy(
            BundledResources.bundleURL,
            to: binaryDirectory.appendingPathComponent(BundledResources.bundleName),
            executable: false
        )
        try copy(BundledResources.claudeHookScriptURL, to: paths.claudeHookScript, executable: true)
        try copy(BundledResources.codexNotifyScriptURL, to: paths.codexNotifyScript, executable: true)
        try copy(BundledResources.antigravityHookScriptURL, to: paths.antigravityHookScript, executable: true)
        try copy(
            BundledResources.antigravityStatusLineScriptURL,
            to: paths.antigravityStatusLineScript,
            executable: true
        )
    }

    /// First-line marker that identifies an installed integration file as
    /// ours: bundled integrations carry it, user files do not. Without it,
    /// exact-match comparison alone would block every reinstall that ships
    /// changed plugin content.
    static let integrationOwnershipMarker = "Moonglade-managed integration"

    static func isMoongladeOwned(_ contents: Data) -> Bool {
        // Only the first line counts, so a user file that merely mentions
        // the marker somewhere inside is never claimed.
        let firstLine = String(decoding: contents.prefix(200), as: UTF8.self)
            .split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            .first ?? ""
        return firstLine.contains(integrationOwnershipMarker)
    }

    /// An integration file may be replaced (or removed on uninstall) when it
    /// does not exist, matches this build's bundled content, or carries the
    /// ownership marker; anything else belongs to the user.
    private func mayReplaceIntegrationFile(at destination: URL, bundled: URL) throws -> Bool {
        let resolvedDestination = try writableFileURL(at: destination)
        guard FileManager.default.fileExists(atPath: resolvedDestination.path) else { return true }
        let existing = try read(at: resolvedDestination)
        return existing == (try read(at: bundled))
            || Self.isMoongladeOwned(existing)
    }

    private func removeOwnedIntegrationFile(at destination: URL, matching bundled: URL) throws {
        let resolvedDestination = try writableFileURL(at: destination)
        if FileManager.default.fileExists(atPath: resolvedDestination.path),
           try mayReplaceIntegrationFile(at: destination, bundled: bundled) {
            try removeIfPresent(resolvedDestination)
        }
    }

    private func uninstallClaudeSettings() throws -> [String] {
        let hookCommand = paths.claudeHookScript.path
        var statusLineWasEdited = false
        try removeFromSettings(at: paths.claudeSettings) { existing in
            try withClaudeSettingsPath {
                let executable = paths.commandLineTool.path
                statusLineWasEdited = try ClaudeStatusLine.wasEdited(settingsData: existing, executable: executable)
                let disconnected = try ClaudeStatusLine.disconnected(settingsData: existing, executable: executable)
                let settings = disconnected ?? existing
                guard try ClaudeSettingsMerger.containsAnyHook(settingsData: settings, hookCommand: hookCommand) else {
                    return disconnected
                }
                return try ClaudeSettingsMerger.remove(settingsData: settings, hookCommand: hookCommand)
            }
        }
        return statusLineWasEdited ? ["""
            \(paths.claudeSettings.path) still names Moonglade in its status line, which was edited after it was \
            connected: take that part out by hand.
            """] : []
    }

    private func uninstallAntigravity() -> [String] {
        let hookCommand = paths.antigravityHookScript.path
        let hooksNotice = removeFromAntigravity(
            paths.antigravityHooks,
            script: paths.antigravityHookScript,
            otherwise: "Antigravity hooks may remain"
        ) { existing in
            guard try AntigravityConfigMerger.containsHooks(hooksData: existing, hookCommand: hookCommand) else {
                return nil
            }
            return try AntigravityConfigMerger.removeHooks(hooksData: existing, hookCommand: hookCommand)
        }
        let statusLineNotice = removeFromAntigravity(
            paths.antigravitySettings,
            script: paths.antigravityStatusLineScript,
            otherwise: "The Antigravity status line may remain"
        ) { existing in
            guard try antigravityStatusLine(in: existing) == .moonglade else { return nil }
            return try AntigravityConfigMerger.removeStatusLine(settingsData: existing)
        }
        return [hooksNotice, statusLineNotice].compactMap { $0 }
    }

    /// Removes what Moonglade wrote for this home, and names the file when a
    /// command left in it still runs the script.
    private func removeFromAntigravity(
        _ file: URL,
        script: URL,
        otherwise consequence: String,
        _ change: (Data) throws -> Data?
    ) -> String? {
        var isStillNamed = false
        let failure = attemptingAntigravity(file, otherwise: consequence) {
            try removeFromSettings(at: file) { existing in
                let updated = try change(existing)
                isStillNamed = try AntigravityConfigMerger.mentions(script.path, in: updated ?? existing)
                return updated
            }
        }
        guard failure == nil, isStillNamed else { return failure }
        return """
            \(file.path) still has a command that runs Moonglade's \(script.lastPathComponent), added by hand or \
            by Moonglade on another Mac: remove it unless that Mac shares the file.
            """
    }

    /// Takes one step on one of Antigravity's files, and returns a notice when
    /// it fails. Many who install Moonglade never run `agy`, so a file of its
    /// that cannot be read or changed is left as it is and costs no other
    /// agent its integration.
    private func attemptingAntigravity(
        _ file: URL,
        otherwise consequence: String,
        _ step: () throws -> Void
    ) -> String? {
        do {
            try validateIntegrationDirectories(of: [file])
            try step()
            return nil
        } catch let error as InstallationError {
            return "\(consequence): \(error)"
        } catch {
            let isOurs = error is SettingsFileError || error is SecureFileReaderError
            let reason = isOurs ? "\(error)" : error.localizedDescription
            return "\(consequence): \(InstallationError.invalidAntigravityConfig(path: file.path, reason: reason))"
        }
    }

    /// Rewrites an existing settings file with what `change` returns; nil
    /// means it holds nothing of Moonglade's and is left untouched.
    private func removeFromSettings(at destination: URL, _ change: (Data) throws -> Data?) throws {
        let settingsURL = try writableFileURL(at: destination)
        guard FileManager.default.fileExists(atPath: settingsURL.path),
              let updated = try change(try read(at: settingsURL)) else { return }
        try SecureFileWriter.writeAtomically(updated, to: settingsURL)
    }

    /// Whether Claude Code's status line already reaches Moonglade.
    public func isClaudeStatusLineConnected() throws -> Bool {
        guard let existing = try claudeSettings()?.data else { return false }
        return try withClaudeSettingsPath { try ClaudeStatusLine.isConnected(settingsData: existing) }
    }

    /// Hands Claude Code's plan limits to Moonglade, on the user's request
    /// only. Their own status line keeps running inside, unchanged.
    public func connectClaudeStatusLine() throws {
        guard FileManager.default.isExecutableFile(atPath: paths.commandLineTool.path) else {
            throw InstallationError.integrationsNotInstalled
        }
        try validateIntegrationDirectories(of: [paths.claudeSettings])
        try mergeIntoSettings(at: paths.claudeSettings) { existing in
            try withClaudeSettingsPath {
                guard try !ClaudeStatusLine.isConnected(settingsData: existing) else { return nil }
                return try ClaudeStatusLine.connected(settingsData: existing, executable: paths.commandLineTool.path)
            }
        }
    }

    /// Puts the user's status line back as it was.
    public func disconnectClaudeStatusLine() throws {
        guard let settings = try claudeSettings() else { return }
        let updated = try withClaudeSettingsPath {
            let executable = paths.commandLineTool.path
            guard try !ClaudeStatusLine.wasEdited(settingsData: settings.data, executable: executable) else {
                throw SettingsFileError(reason: "its status line was edited after Moonglade was connected, so take Moonglade out by hand")
            }
            return try ClaudeStatusLine.disconnected(settingsData: settings.data, executable: executable)
        }
        if let updated {
            try SecureFileWriter.writeAtomically(updated, to: settings.url)
        }
    }

    private func claudeSettings() throws -> (url: URL, data: Data)? {
        let url = try writableFileURL(at: paths.claudeSettings)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return (url, try read(at: url))
    }

    private func uninstallCodexNotify() throws {
        let configURL = try writableFileURL(at: paths.codexConfig)
        guard FileManager.default.fileExists(atPath: configURL.path) else { return }
        let config = try codexConfigText(at: configURL)
        let updated = CodexConfigMerger.removed(config: config, script: paths.codexNotifyScript.path)
        if updated != config {
            try SecureFileWriter.writeAtomically(Data(updated.utf8), to: configURL)
        }
    }

    private func installClaudeSettings() throws {
        let hookCommand = paths.claudeHookScript.path
        try mergeIntoSettings(at: paths.claudeSettings) { existing in
            try withClaudeSettingsPath {
                guard try !ClaudeSettingsMerger.isInstalled(settingsData: existing, hookCommand: hookCommand) else {
                    return nil
                }
                return try ClaudeSettingsMerger.merge(settingsData: existing, hookCommand: hookCommand)
            }
        }
    }

    /// Adds the hooks entry, and the status line command unless another one
    /// holds that single slot; reports the case where the existing command
    /// does not run ours, which leaves permission prompts unseen.
    private func installAntigravity() -> [String] {
        let hookCommand = paths.antigravityHookScript.path
        let hooksNotice = attemptingAntigravity(paths.antigravityHooks, otherwise: "Antigravity hooks were not wired") {
            try mergeIntoSettings(at: paths.antigravityHooks) { existing in
                guard try !AntigravityConfigMerger.hooksAreInstalled(hooksData: existing, hookCommand: hookCommand) else {
                    return nil
                }
                return try AntigravityConfigMerger.mergeHooks(hooksData: existing, hookCommand: hookCommand)
            }
        }
        var statusLine = AntigravityConfigMerger.StatusLine.absent
        let statusLineNotice = attemptingAntigravity(
            paths.antigravitySettings,
            otherwise: "The Antigravity status line was not wired"
        ) {
            try mergeIntoSettings(at: paths.antigravitySettings) { existing in
                statusLine = try antigravityStatusLine(in: existing)
                guard statusLine == .absent else { return nil }
                return try AntigravityConfigMerger.addStatusLine(
                    settingsData: existing,
                    statusLineCommand: paths.antigravityStatusLineScript.path
                )
            }
        }
        let foreignNotice = statusLine != .foreign ? nil : """
            Antigravity permission prompts were not wired: \(paths.antigravitySettings.path) already has a \
            statusLine, which Moonglade leaves in place. Sessions are still tracked through hooks; to also \
            see permission prompts, make the command itself also pipe its input to \
            \(paths.antigravityStatusLineScript.path), or remove statusLine and install again.
            """
        return [hooksNotice, statusLineNotice, foreignNotice].compactMap { $0 }
    }

    private func antigravityStatusLine(in settings: Data) throws -> AntigravityConfigMerger.StatusLine {
        try AntigravityConfigMerger.statusLine(
            settingsData: settings,
            statusLineCommand: paths.antigravityStatusLineScript.path
        )
    }

    /// Writes what `change` makes of a settings file, starting a missing one
    /// as an empty object and backing an existing one up before its first
    /// rewrite; nil means the file is already as wanted.
    private func mergeIntoSettings(at destination: URL, _ change: (Data) throws -> Data?) throws {
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let settingsURL = try writableFileURL(at: destination)
        let exists = FileManager.default.fileExists(atPath: settingsURL.path)
        let existing = exists ? try read(at: settingsURL) : Data("{}".utf8)
        guard let merged = try change(existing) else { return }
        if exists {
            try createSettingsBackup(for: destination, original: existing)
        }
        try SecureFileWriter.writeAtomically(merged, to: settingsURL)
    }

    /// Settings errors carry no path of their own; the file they came from
    /// is always the Claude settings.
    private func withClaudeSettingsPath<Result>(_ body: () throws -> Result) throws -> Result {
        do {
            return try body()
        } catch let error as SettingsFileError {
            throw InstallationError.invalidClaudeSettings(path: paths.claudeSettings.path, reason: error.reason)
        }
    }

    /// Copies a bundled integration file, refusing to replace an existing
    /// file with unknown content — that file belongs to the user.
    private func installIntegrationFile(bundled: URL, at destination: URL) throws {
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let writableDestination = try writableFileURL(at: destination)
        try refuseForeignFile(at: destination, bundled: bundled)
        try copy(bundled, to: writableDestination, executable: false)
    }

    /// Adds the root `notify` unless another one owns the key, and reports
    /// that case when the existing command does not forward to ours.
    private func installCodexNotify() throws -> [String] {
        try FileManager.default.createDirectory(
            at: paths.codexConfig.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let configURL = try writableFileURL(at: paths.codexConfig)
        let config = FileManager.default.fileExists(atPath: configURL.path)
            ? try codexConfigText(at: configURL)
            : ""
        let script = paths.codexNotifyScript.path
        if let merged = CodexConfigMerger.merged(config: config, script: script) {
            try SecureFileWriter.writeAtomically(Data(merged.utf8), to: configURL)
            return []
        }
        guard let notify = CodexConfigMerger.rootNotifyValue(in: config),
              !CodexConfigMerger.notify(notify, reaches: script) else { return [] }
        return [
            """
            Codex was not wired: \(paths.codexConfig.path) already sends notify to \
            \(CodexConfigMerger.notifyOwner(in: notify)), which Moonglade leaves in place. \
            Add \(script) to that tool's notify chain, or remove the notify line and install again.
            """,
        ]
    }

    private func codexConfigText(at configURL: URL) throws -> String {
        guard let config = String(data: try read(at: configURL), encoding: .utf8) else {
            throw InstallationError.invalidCodexConfig(path: paths.codexConfig.path, reason: "the file is not valid UTF-8")
        }
        return config
    }

    /// A failed read carries no path of its own, and what fixes it is done to
    /// that file.
    private func read(at url: URL) throws -> Data {
        do {
            return try SecureFileReader.read(at: url)
        } catch {
            throw InstallationError.unreadableFile(
                path: url.path,
                reason: (error as? SecureFileReaderError)?.description ?? error.localizedDescription
            )
        }
    }

    private func createSettingsBackup(for destination: URL, original: Data) throws {
        let backupURL = destination.appendingPathExtension("moonglade-backup")
        var metadata = stat()
        if Darwin.lstat(backupURL.path, &metadata) == 0 {
            guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_uid == getuid() else {
                throw InstallationError.unsafeInstallationPath(backupURL.path)
            }
            return
        }
        guard errno == ENOENT else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try SecureFileWriter.writeIfAbsent(original, to: backupURL)
    }

    private func copy(_ source: URL, to destination: URL, executable: Bool) throws {
        if source.standardizedFileURL.resolvingSymlinksInPath()
            == destination.standardizedFileURL.resolvingSymlinksInPath() {
            return
        }
        try removeIfPresent(destination)
        try FileManager.default.copyItem(at: source, to: destination)
        if executable {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
        }
    }

    private func removeIfPresent(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    /// The private directory holds executables run by hooks; any symlink in
    /// its path could redirect them, so every existing component must be a
    /// real directory.
    private func validatePrivateDirectory(_ directory: URL) throws {
        try walkComponents(of: directory) { componentURL, metadata in
            guard metadata.st_mode & S_IFMT == S_IFDIR else {
                throw InstallationError.unsafeInstallationPath(componentURL.path)
            }
        }
    }

    /// Integration directories live in tool configs that dotfile setups
    /// routinely symlink into a config repository. A symlink component is
    /// acceptable when it resolves to a directory the user owns inside their
    /// home; anything else is rejected.
    private func validateIntegrationDirectories(of files: [URL]) throws {
        for file in files {
            try walkComponents(of: file.deletingLastPathComponent()) { componentURL, metadata in
                switch metadata.st_mode & S_IFMT {
                case S_IFDIR:
                    return
                case S_IFLNK:
                    _ = try resolvedInsideHome(componentURL, expecting: S_IFDIR)
                default:
                    throw InstallationError.unsafeInstallationPath(componentURL.path)
                }
            }
        }
    }

    private func writableFileURL(at destination: URL) throws -> URL {
        var metadata = stat()
        guard Darwin.lstat(destination.path, &metadata) == 0 else {
            guard errno == ENOENT else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return destination
        }
        guard metadata.st_mode & S_IFMT == S_IFLNK else {
            guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_uid == getuid() else {
                throw InstallationError.unsafeInstallationPath(destination.path)
            }
            return destination
        }
        return try resolvedInsideHome(destination, expecting: S_IFREG)
    }

    /// The real path behind a symlink, accepted only when it lands inside the
    /// home directory on an item of the expected type that the user owns.
    private func resolvedInsideHome(_ link: URL, expecting fileType: mode_t) throws -> URL {
        guard let resolvedPath = realpathString(link.path),
              let resolvedHome = realpathString(homeDirectoryURL.path),
              resolvedPath == resolvedHome || resolvedPath.hasPrefix(resolvedHome + "/") else {
            throw InstallationError.unsafeInstallationPath(link.path)
        }
        // realpath already resolved every link, so lstat inspects the target
        // itself (the C stat() function is shadowed by the struct in Swift).
        var resolvedMetadata = stat()
        guard Darwin.lstat(resolvedPath, &resolvedMetadata) == 0,
              resolvedMetadata.st_mode & S_IFMT == fileType,
              resolvedMetadata.st_uid == getuid() else {
            throw InstallationError.unsafeInstallationPath(link.path)
        }
        return URL(fileURLWithPath: resolvedPath)
    }

    private func walkComponents(
        of directory: URL,
        validateExisting: (URL, stat) throws -> Void
    ) throws {
        let homePath = homeDirectoryURL.standardizedFileURL.path
        let path = directory.standardizedFileURL.path
        guard path == homePath || path.hasPrefix(homePath + "/") else {
            throw InstallationError.unsafeInstallationPath(path)
        }
        var current = homeDirectoryURL.standardizedFileURL
        let relativeComponents = directory.standardizedFileURL.pathComponents
            .dropFirst(homeDirectoryURL.standardizedFileURL.pathComponents.count)
        for component in relativeComponents {
            current.appendPathComponent(component)
            var metadata = stat()
            if Darwin.lstat(current.path, &metadata) == 0 {
                try validateExisting(current, metadata)
            } else if errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    private func realpathString(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Everything install could refuse is checked here, before the first
    /// write, so a refusal never leaves a partial install behind. Antigravity
    /// refuses nothing: install goes on without it and says so.
    private func preflight(_ agents: [AgentIntegration]) throws {
        for directory in privateDirectories {
            try validatePrivateDirectory(directory)
        }
        try validateIntegrationDirectories(of: agents.compactMap(paths.integrationFile))

        // A regular file, never a link: copyItem would install the link itself.
        var executableMetadata = stat()
        guard Darwin.lstat(executableURL.path, &executableMetadata) == 0,
              executableMetadata.st_mode & S_IFMT == S_IFREG else {
            throw InstallationError.unsafeInstallationPath(executableURL.path)
        }

        for agent in agents {
            // Resolved before the existence check, so a dangling link is
            // refused here rather than when install first writes through it.
            guard let fileURL = try paths.integrationFile(of: agent).map(writableFileURL),
                  FileManager.default.fileExists(atPath: fileURL.path) else { continue }
            switch agent {
            case .claude:
                let settings = try read(at: fileURL)
                _ = try withClaudeSettingsPath {
                    try ClaudeSettingsMerger.merge(settingsData: settings, hookCommand: paths.claudeHookScript.path)
                }
            case .codex:
                _ = try codexConfigText(at: fileURL)
            case .opencode:
                try refuseForeignFile(at: paths.openCodePlugin, bundled: BundledResources.opencodePluginURL)
            case .pi:
                try refuseForeignFile(at: paths.piExtension, bundled: BundledResources.piExtensionURL)
            case .antigravity:
                break
            }
        }
    }

    private func refuseForeignFile(at destination: URL, bundled: URL) throws {
        guard try mayReplaceIntegrationFile(at: destination, bundled: bundled) else {
            throw InstallationError.existingIntegrationFile(destination.path)
        }
    }
}
