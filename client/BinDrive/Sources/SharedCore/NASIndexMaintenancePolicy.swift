import Foundation

public enum NASIndexMaintenancePolicy {
    public static let taskName = "BinDrive NAS Metadata Index v1"
    public static let staleAfter: TimeInterval = 8 * 24 * 60 * 60
    public static let retryAfter: TimeInterval = 6 * 60 * 60

    public static func hasFreshIndex(publishedAt: Date?, now: Date = Date()) -> Bool {
        guard let publishedAt else { return false }
        let age = now.timeIntervalSince(publishedAt)
        return age >= -300 && age <= staleAfter
    }

    public static func pollInterval(building: Bool, hasIndex: Bool) -> TimeInterval {
        building || !hasIndex ? 60 : 60 * 60
    }

    public static func shouldRequestRebuild(
        publishedAt: Date?, lastAttempt: Date?, now: Date = Date()
    ) -> Bool {
        guard let publishedAt, now.timeIntervalSince(publishedAt) <= staleAfter else {
            return lastAttempt.map { now.timeIntervalSince($0) >= retryAfter } ?? true
        }
        return false
    }
}
