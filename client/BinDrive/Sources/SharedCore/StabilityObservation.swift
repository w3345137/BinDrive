import Foundation

public struct StabilityObservation: Codable, Equatable, Sendable {
    public static let schemaVersion = 2
    public static let interruptionThreshold: TimeInterval = 5 * 60

    public let schema: Int
    public private(set) var continuousSince: Date
    public private(set) var lastHeartbeatAt: Date
    public private(set) var lastHealthyAt: Date?
    public private(set) var unhealthySince: Date?
    public private(set) var launchCount: Int
    public private(set) var interruptionCount: Int
    public private(set) var interruptionRecordedForCurrentOutage: Bool
    public private(set) var previousRunEndedCleanly: Bool?

    public init(startedAt: Date) {
        schema = Self.schemaVersion
        continuousSince = startedAt
        lastHeartbeatAt = startedAt
        lastHealthyAt = nil
        unhealthySince = nil
        launchCount = 0
        interruptionCount = 0
        interruptionRecordedForCurrentOutage = false
        previousRunEndedCleanly = nil
    }

    public mutating func recordLaunch(
        at date: Date,
        interruptionThreshold: TimeInterval = Self.interruptionThreshold
    ) {
        let unexpectedRestart = launchCount > 0 && previousRunEndedCleanly == false
        let heartbeatGap = date.timeIntervalSince(lastHeartbeatAt) > interruptionThreshold
        if unexpectedRestart || heartbeatGap {
            continuousSince = date
            interruptionCount += 1
            unhealthySince = nil
            interruptionRecordedForCurrentOutage = false
        }
        launchCount += 1
        lastHeartbeatAt = date
        previousRunEndedCleanly = false
    }

    public mutating func recordExpectedTermination(at date: Date) {
        lastHeartbeatAt = date
        previousRunEndedCleanly = true
    }

    public mutating func recordHeartbeat(
        at date: Date,
        healthy: Bool,
        interruptionThreshold: TimeInterval = Self.interruptionThreshold
    ) {
        lastHeartbeatAt = date
        if healthy {
            if interruptionRecordedForCurrentOutage {
                continuousSince = date
            } else if let unhealthySince,
                      date.timeIntervalSince(unhealthySince) > interruptionThreshold {
                continuousSince = date
                interruptionCount += 1
            }
            lastHealthyAt = date
            unhealthySince = nil
            interruptionRecordedForCurrentOutage = false
            return
        }

        if unhealthySince == nil {
            unhealthySince = date
        }
        guard let unhealthySince,
              date.timeIntervalSince(unhealthySince) > interruptionThreshold else {
            return
        }
        if !interruptionRecordedForCurrentOutage {
            interruptionCount += 1
            interruptionRecordedForCurrentOutage = true
        }
        // Do not accrue replacement-readiness time while the provider remains
        // unhealthy. A healthy heartbeat starts a fresh continuous window.
        continuousSince = date
    }

    public func continuousDuration(at date: Date) -> TimeInterval {
        max(0, date.timeIntervalSince(continuousSince))
    }
}

public enum StabilityObservationStore {
    public static func load(from url: URL) throws -> StabilityObservation {
        try JSONDecoder().decode(StabilityObservation.self, from: Data(contentsOf: url))
    }

    public static func save(_ observation: StabilityObservation, to url: URL) throws {
        let data = try JSONEncoder().encode(observation)
        try data.write(to: url, options: .atomic)
    }
}
