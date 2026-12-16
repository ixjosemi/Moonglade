import Foundation
import Security

public enum UpdateInstallError: Error, Equatable, Sendable {
    case installerMissing(String)
    case logUnavailable(String)
    case launchFailed(String)
}

/// Installs the latest release by running the copy of the remote installer
/// that ships inside the running app. That script downloads the release,
/// checks its digest and the pinned signer, and hands the new bundle to its
/// own `install-app.sh` — the same path `curl … | sh` takes, so an update
/// and a fresh install cannot drift apart. The installed copy is already
/// trusted, so no code fetched from the network runs before verification.
///
/// `install-app.sh` stops this app before replacing it, so the script must
/// outlive it: it runs detached, and its output goes to a log file rather
/// than a pipe, which would break and kill the script once the app exits.
public struct UpdateInstaller: Sendable {
    /// The signer every published build carries, as `install-remote.sh`
    /// and the release workflow pin it.
    public static let publishedRequirement =
        "identifier \"com.moonglade.app\" and certificate leaf = H\"b5938e7ec9cccdf6e3de22e047cc1b961a0fe1b1\""

    public let scriptURL: URL
    public let logURL: URL

    public init(bundleURL: URL, logURL: URL) {
        scriptURL = bundleURL.appendingPathComponent("Contents/Resources/install-remote.sh")
        self.logURL = logURL
    }

    /// Whether the bundle is a published build. A source build carries an
    /// ad-hoc signature, and the published one would replace it with a
    /// different app — so only published builds offer to update.
    public static func isPublishedBuild(at bundleURL: URL) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &code) == errSecSuccess,
              let code,
              SecRequirementCreateWithString(publishedRequirement as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess
    }

    /// Starts the installer and returns at once. `onFailure` receives the
    /// exit status when the script fails while this app is still running;
    /// a successful update replaces and relaunches the app instead.
    ///
    /// The script runs in a session of its own, outside the app's process
    /// group, so nothing that ends the app — `install-app.sh` stopping it,
    /// or launchd cleaning up after it — takes the installer down with it.
    /// It inherits no descriptor but /dev/null and the log.
    public func launch(onFailure: @escaping @Sendable (Int32) -> Void) throws {
        guard FileManager.default.isReadableFile(atPath: scriptURL.path) else {
            throw UpdateInstallError.installerMissing(scriptURL.path)
        }
        let log = try openLog()
        defer { try? log.close() }
        let processID = try spawnDetached(logDescriptor: log.fileDescriptor)
        DispatchQueue.global(qos: .utility).async {
            var status: Int32 = 0
            while waitpid(processID, &status, 0) == -1 && errno == EINTR {}
            let exitCode = Self.exitCode(fromWaitStatus: status)
            if exitCode != 0 { onFailure(exitCode) }
        }
    }

    private func spawnDetached(logDescriptor: Int32) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        var fileActions: posix_spawn_file_actions_t?
        posix_spawnattr_init(&attributes)
        posix_spawn_file_actions_init(&fileActions)
        defer {
            posix_spawnattr_destroy(&attributes)
            posix_spawn_file_actions_destroy(&fileActions)
        }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fileActions, logDescriptor, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, logDescriptor, STDERR_FILENO)
        let arguments = ["/bin/sh", scriptURL.path]
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var processID: pid_t = 0
        let result = posix_spawn(&processID, "/bin/sh", &fileActions, &attributes, &argv, environ)
        guard result == 0 else {
            throw UpdateInstallError.launchFailed(String(cString: strerror(result)))
        }
        return processID
    }

    /// The shell's convention: the exit code, or 128 plus the signal.
    private static func exitCode(fromWaitStatus status: Int32) -> Int32 {
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }

    /// Truncated per attempt, private to the user, and never followed
    /// through a link someone else planted at its path.
    private func openLog() throws -> FileHandle {
        let descriptor = open(logURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw UpdateInstallError.logUnavailable(logURL.path)
        }
        // O_CREAT's mode applies only to a new file; tighten an old one too.
        guard fchmod(descriptor, 0o600) == 0 else {
            close(descriptor)
            throw UpdateInstallError.logUnavailable(logURL.path)
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }
}
