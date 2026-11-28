import Darwin

/// PID alone can refer to an unrelated process after reuse. Unknown identity
/// is conservative: it never authorizes taking a living process's work.
public enum LocalProcessIdentity {
    public static func token(pid: Int32) -> String? {
        var info = proc_bsdinfo()
        let count = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        guard count == MemoryLayout<proc_bsdinfo>.size, info.pbi_start_tvsec > 0 else { return nil }
        return "\(pid):\(info.pbi_start_tvsec):\(info.pbi_start_tvusec)"
    }
}
