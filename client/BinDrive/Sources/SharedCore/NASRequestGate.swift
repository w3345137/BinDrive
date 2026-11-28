import Foundation

/// Keeps NAS requests away from the in-app tunnel helper while that helper is
/// being rebuilt.
///
/// The File Provider extension performs most transfers in its own process, so
/// the gate cannot live in memory: both processes read and write the shared
/// app-group defaults instead. A closed gate turns what used to be a reset
/// socket in the middle of the restart into an immediate error the File
/// Provider retries on its own.
public enum NASRequestGate {
    static let key = "nas-request-gate-closed-until"

    /// A helper needs its restart delay plus a few seconds to bring the tailnet
    /// back up; the gate is also opened explicitly once the runtime reports a
    /// usable path, so this only bounds a restart that never completes.
    public static let restartBudget: TimeInterval = 30

    public static var shared: UserDefaults? {
        UserDefaults(suiteName: BinDrivePaths.applicationGroupIdentifier)
    }

    /// Closes the gate for `duration` seconds from `now`.
    public static func close(for duration: TimeInterval, now: Date = Date(),
                             defaults: UserDefaults? = shared) {
        close(until: now.addingTimeInterval(max(duration, 0)), defaults: defaults)
    }

    public static func close(until date: Date, defaults: UserDefaults? = shared) {
        defaults?.set(date.timeIntervalSince1970, forKey: key)
    }

    public static func open(defaults: UserDefaults? = shared) {
        defaults?.removeObject(forKey: key)
    }

    public static func isClosed(now: Date = Date(), defaults: UserDefaults? = shared) -> Bool {
        let until = defaults?.double(forKey: key) ?? 0
        guard until > 0 else { return false }
        return now.timeIntervalSince1970 < until
    }
}
