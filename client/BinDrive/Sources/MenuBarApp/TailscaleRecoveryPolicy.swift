import Foundation
import BinDriveCore

/// Uses monotonic time so sleep and wall-clock changes cannot create a restart loop.
struct TailscaleRecoveryPolicy {
    private var failureSince: TimeInterval?
    private var healthySince: TimeInterval?
    private var lastProbe: String?
    private var failedProbes = 0
    private var restarts: [TimeInterval] = []
    private(set) var attempt = 0

    mutating func observe(_ runtime: BinDriveTailscaleRuntime?, now: TimeInterval) -> String? {
        guard let runtime, runtime.isCurrent else {
            healthySince = nil
            return failure("连接状态持续未更新", now: now, duration: 30)
        }
        guard runtime.backendState == "Running", runtime.controlStatus == "connected" else {
            clearObservation()
            return nil // Login/offline coordination is not repaired by restarting the node.
        }
        if ["direct_ipv4", "direct_ipv6", "peer_relay", "derp"].contains(runtime.dataPath ?? ""),
           let probe = runtime.pathCheckedAt, probeIsCurrent(probe) {
            failureSince = nil; failedProbes = 0; lastProbe = nil
            if healthySince == nil { healthySince = now }
            if now - (healthySince ?? now) >= 120 { attempt = 0 }
            return nil
        }
        healthySince = nil
        if runtime.targetPeerOnline == false {
            clearObservation()
            return nil // Restarting our node cannot bring a remote NAS online.
        }
        guard runtime.dataPath == "unreachable", let probe = runtime.pathCheckedAt,
              probeIsCurrent(probe) else {
            failureSince = nil; failedProbes = 0; lastProbe = nil
            return nil
        }
        if probe != lastProbe { failedProbes += 1; lastProbe = probe }
        if failureSince == nil { failureSince = now }
        guard failedProbes >= 3 else { return nil }
        return failure("NAS 数据链路持续不可达", now: now, duration: 60)
    }

    mutating func reserveRestart(now: TimeInterval) -> TimeInterval? {
        restarts.removeAll { now - $0 >= 900 }
        guard restarts.count < 3 else { return nil }
        let delay = min(60, 5 * pow(2, Double(min(attempt, 4))))
        attempt += 1; restarts.append(now); clearObservation()
        return delay
    }
    mutating func helperStarted() { clearObservation() }
    private mutating func clearObservation() {
        failureSince = nil; healthySince = nil; failedProbes = 0; lastProbe = nil
    }
    private mutating func failure(_ reason: String, now: TimeInterval, duration: TimeInterval) -> String? {
        if failureSince == nil { failureSince = now }
        return now - (failureSince ?? now) >= duration ? reason : nil
    }
    private func probeIsCurrent(_ value: String) -> Bool {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = f.date(from: value) ?? ISO8601DateFormatter().date(from: value) else { return false }
        return (-5...75).contains(Date().timeIntervalSince(date))
    }
}
