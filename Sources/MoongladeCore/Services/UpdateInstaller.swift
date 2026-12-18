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

    /// Where `install-app.sh` puts the app: `/Applications` when this user
    /// can write there, `~/Applications` otherwise. An update replaces only
    /// the copy at this path, so a copy running anywhere else would be left
    /// behind as a second app.
    public static func installDestination(homeDirectoryURL: URL, applicationsAreWritable: Bool) -> URL {
        let applications = applicationsAreWritable
            ? URL(fileURLWithPath: "/Applications", isDirectory: true)
            : homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)
        return applications.appendingPathComponent("Moonglade.app", isDirectory: true)
    }

    public static func installDestination(homeDirectoryURL: URL) -> URL {
        installDestination(homeDirectoryURL: homeDirectoryURL, applicationsAreWritable: access("/Applications", W_OK) == 0)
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
            var result: pid_t
            repeat {
                result = waitpid(processID, &status, 0)
            } while result == -1 && errno == EINTR
            // Without a status there is no telling it succeeded.
            let exitCode = result == processID ? Self.exitCode(fromWaitStatus: status) : -1
            if exitCode != 0 { onFailure(exitCode) }
        }
    }

    /// The child starts with the default signal mask and dispositions
    /// rather than the app's, because an ignored signal survives `exec`.
    private func spawnDetached(logDescriptor: Int32) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        try Self.require(posix_spawnattr_init(&attributes), "spawn attributes")
        defer { posix_spawnattr_destroy(&attributes) }
        var fileActions: posix_spawn_file_actions_t?
        try Self.require(posix_spawn_file_actions_init(&fileActions), "spawn file actions")
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        var noSignals = sigset_t()
        var allSignals = sigset_t()
        sigemptyset(&noSignals)
        sigfillset(&allSignals)
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        try Self.require(posix_spawnattr_setflags(&attributes, Int16(flags)), "spawn flags")
        try Self.require(posix_spawnattr_setsigmask(&attributes, &noSignals), "signal mask")
        try Self.require(posix_spawnattr_setsigdefault(&attributes, &allSignals), "signal dispositions")
        try Self.require(posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0), "standard input")
        try Self.require(posix_spawn_file_actions_adddup2(&fileActions, logDescriptor, STDOUT_FILENO), "standard output")
        try Self.require(posix_spawn_file_actions_adddup2(&fileActions, logDescriptor, STDERR_FILENO), "standard error")

        let arguments = ["/bin/sh", scriptURL.path]
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var processID: pid_t = 0
        try Self.require(posix_spawn(&processID, "/bin/sh", &fileActions, &attributes, &argv, environ), "installer")
        return processID
    }

    /// The posix_spawn family returns its error rather than setting errno.
    private static func require(_ result: Int32, _ step: String) throws {
        guard result == 0 else {
            throw UpdateInstallError.launchFailed("\(step): \(String(cString: strerror(result)))")
        }
    }

    /// The shell's convention: the exit code, or 128 plus the signal.
    private static func exitCode(fromWaitStatus status: Int32) -> Int32 {
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }

    /// Truncated per attempt, private to the user, and never followed
    /// through a link someone else planted at its path. Opened without
    /// blocking, so a pipe planted there fails at once instead of stalling
    /// the main actor, and then refused like anything but this user's own
    /// regular file, as `SingleInstanceLock` does.
    private func openLog() throws -> FileHandle {
        let descriptor = open(logURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else {
            throw UpdateInstallError.logUnavailable(logURL.path)
        }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_uid == getuid(),
              // O_CREAT's mode applies only to a new file; tighten an old one too.
              fchmod(descriptor, 0o600) == 0,
              fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) & ~O_NONBLOCK) == 0 else {
            close(descriptor)
            throw UpdateInstallError.logUnavailable(logURL.path)
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }
}
