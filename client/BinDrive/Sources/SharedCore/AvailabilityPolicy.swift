import Foundation

public enum AvailabilityPolicy: String, Codable, CaseIterable, Sendable {
    case keepDownloaded = "keep_downloaded"
    case availableEvictable = "available_evictable"
    case cloudOnly = "cloud_only"

    public var displayName: String {
        switch self {
        case .keepDownloaded: "始终保留在此设备上"
        case .availableEvictable: "已下载，可释放空间"
        case .cloudOnly: "仅在云端"
        }
    }

    public var contentPolicyRawValue: Int {
        switch self {
        // A cloud-only item may be opened on demand, but remote updates must
        // evict its cached body rather than trigger a background refresh.
        case .cloudOnly: 2
        case .availableEvictable: 1
        case .keepDownloaded: 3
        }
    }

    public var requiresInitialEviction: Bool {
        self == .cloudOnly
    }
}

/// Per-item eligibility for the two Finder availability actions. The Finder
/// menu activation rule and the extension's preflight both use this value so
/// a visible action never silently turns into a no-op.
public struct AvailabilityActionEligibility: Sendable, Equatable {
    public let canKeep: Bool
    public let canRelease: Bool
    public let keepReason: String?
    public let releaseReason: String?

    public init(canKeep: Bool, canRelease: Bool,
                keepReason: String? = nil, releaseReason: String? = nil) {
        self.canKeep = canKeep
        self.canRelease = canRelease
        self.keepReason = keepReason
        self.releaseReason = releaseReason
    }

    public static func evaluate(
        policy: AvailabilityPolicy,
        isFolder: Bool,
        isUploading: Bool,
        isLocallyComplete: Bool,
        isRoot: Bool = false,
        isTrashed: Bool = false
    ) -> AvailabilityActionEligibility {
        if isRoot {
            let reason = "根目录不支持此操作"
            return .init(canKeep: false, canRelease: false,
                         keepReason: reason, releaseReason: reason)
        }
        if isTrashed {
            let reason = "废纸篓中的项目不支持此操作"
            return .init(canKeep: false, canRelease: false,
                         keepReason: reason, releaseReason: reason)
        }

        // Keeping is safe while an upload is running; releasing is deferred
        // until the upload is confirmed, otherwise Finder would offer an
        // action that cannot evict the local body yet.
        let canKeep = policy != .keepDownloaded
        let keepReason = canKeep ? nil : "已设置为始终保留"

        let canRelease = !isUploading
            && (isFolder || policy != .cloudOnly || isLocallyComplete)
        let releaseReason: String?
        if canRelease {
            releaseReason = nil
        } else if isUploading {
            releaseReason = "正在上传，完成后再释放"
        } else {
            releaseReason = "已在云端且没有本地内容"
        }

        return .init(canKeep: canKeep, canRelease: canRelease,
                     keepReason: keepReason, releaseReason: releaseReason)
    }
}

