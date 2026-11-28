import Darwin
import Foundation

/// Constructible publicly only after a PID/start-time check. Elapsed time and
/// a disconnected network do not prove that an old executor has stopped.
public struct VerifiedOwnerExit: Sendable {
    let owner: String
    init(owner: String) { self.owner = owner }
}

public enum KernelProcessOwner {
    public static func current() throws -> String {
        guard let value = identity(getpid()) else { throw KernelError.notReady }
        return value
    }
    public static func verifyExit(of owner: String) throws -> VerifiedOwnerExit {
        let pieces = owner.split(separator: ":")
        guard pieces.count == 3, let pid = Int32(pieces[0]), pid > 0,
              let seconds = UInt64(pieces[1]), seconds > 0,
              let microseconds = UInt64(pieces[2]), microseconds < 1_000_000,
              owner == "\(pid):\(seconds):\(microseconds)" else { throw KernelError.invalidInput }
        if kill(pid, 0) == -1 && errno == ESRCH { return .init(owner: owner) }
        guard let current = identity(pid), current != owner else { throw KernelError.inFlight }
        return .init(owner: owner)
    }
    private static func identity(_ pid: Int32) -> String? {
        var info = proc_bsdinfo()
        let bytes = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        guard bytes == MemoryLayout<proc_bsdinfo>.size, info.pbi_start_tvsec > 0 else { return nil }
        return "\(pid):\(info.pbi_start_tvsec):\(info.pbi_start_tvusec)"
    }
}
