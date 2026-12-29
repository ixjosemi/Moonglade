import Darwin
import Foundation

/// Tells the app's first launch on this Mac from a restart or an update. The
/// setup window opens by itself only then.
///
/// The evidence is the application lock: the app creates it at every launch
/// and nothing else does, so its absence means the app never ran here. The
/// directory around it proves nothing, because the installer and the hooks
/// create that as well, and neither do the preferences, which stay empty for
/// someone who never changed a setting. `moonglade uninstall` removes the
/// lock with the rest of the directory, so installing again is a new start.
public enum FirstLaunch {
    /// Ask before acquiring the lock, which creates the file. Anything but a
    /// clear absence counts as an earlier launch: a window that does not open
    /// by itself is still one click away in Settings.
    public static func isFirst(moongladeDirectory: URL) -> Bool {
        let locks = [
            SingleInstanceLock.applicationLockURL(inMoongladeDirectory: moongladeDirectory),
            // Where 0.5.0 and earlier kept it. Needed for as long as someone
            // may update from one of those without passing through a later one.
            moongladeDirectory.appendingPathComponent("state/.app.lock"),
        ]
        return locks.allSatisfy { lock in
            var metadata = stat()
            return Darwin.lstat(lock.path, &metadata) != 0 && errno == ENOENT
        }
    }
}
