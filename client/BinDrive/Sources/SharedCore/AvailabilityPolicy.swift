import CoreFoundation
import Foundation

public enum AvailabilityPolicy: String, Codable, CaseIterable, Sendable {
    case keepDownloaded = "keep_downloaded"
    case availableEvictable = "available_evictable"
    case cloudOnly = "cloud_only"

    public var displayName: String {
        switch self {
        case .keepDownloaded: "始终保留在此设备上"
        case .availableEvictable: "临时已下载（闲置自动释放）"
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

/// Shared availability preferences stored in the App Group defaults so both the
/// menu bar app and the File Provider extension observe identical policy rules.
public enum LocalAvailabilityPreferences {
    public static let autoReleaseUploadedKey = "availability.autoReleaseUploadedInCloudOnlyFolders"
    public static let temporaryAutoReleaseDaysKey = "availability.temporaryDownloadAutoReleaseDays"
    public static let defaultTemporaryAutoReleaseDays = 14

    private static var defaults: UserDefaults {
        UserDefaults(suiteName: BinDrivePaths.applicationGroupIdentifier) ?? .standard
    }

    /// When enabled, new files dragged/created into a folder that does NOT have
    /// `keepDownloaded` are automatically freed back to cloud-only once upload
    /// and system sync are confirmed.
    public static var autoReleaseUploadedInCloudOnlyFolders: Bool {
        get {
            if defaults.object(forKey: autoReleaseUploadedKey) == nil { return true }
            return defaults.bool(forKey: autoReleaseUploadedKey)
        }
        set {
            defaults.set(newValue, forKey: autoReleaseUploadedKey)
        }
    }

    /// Number of idle days before temporary local copies (from double-click or
    /// right-click "立即下载") are automatically freed back to the cloud. `0`
    /// disables timer-based auto-release (macOS disk-pressure eviction still applies).
    public static var temporaryDownloadAutoReleaseDays: Int {
        get {
            if defaults.object(forKey: temporaryAutoReleaseDaysKey) == nil {
                return defaultTemporaryAutoReleaseDays
            }
            return max(0, defaults.integer(forKey: temporaryAutoReleaseDaysKey))
        }
        set {
            defaults.set(max(0, newValue), forKey: temporaryAutoReleaseDaysKey)
        }
    }
}

/// Lightweight cross-process Darwin notifications used by the File Provider
/// extension to wake the menu bar app immediately instead of polling every 2s.
public enum BinDriveDarwinSignal: String, CaseIterable, Sendable {
    case availabilityChanged = "com.workbuddy.bindrive.signal.availabilityChanged"
    case materializedChanged = "com.workbuddy.bindrive.signal.materializedChanged"
    case pendingChanged = "com.workbuddy.bindrive.signal.pendingChanged"

    public static func post(_ signal: BinDriveDarwinSignal) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(center, CFNotificationName(signal.rawValue as CFString), nil, nil, true)
    }

    public static func observe(_ signal: BinDriveDarwinSignal, handler: @escaping @Sendable () -> Void) -> AnyObject {
        let token = DarwinSignalObserverToken(signal: signal, handler: handler)
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(token).toOpaque()
        CFNotificationCenterAddObserver(
            center,
            observer,
            { _, observer, _, _, _ in
                guard let observer else { return }
                let token = Unmanaged<DarwinSignalObserverToken>.fromOpaque(observer).takeUnretainedValue()
                token.handler()
            },
            signal.rawValue as CFString,
            nil,
            .deliverImmediately
        )
        return token
    }
}

private final class DarwinSignalObserverToken: @unchecked Sendable {
    let signal: BinDriveDarwinSignal
    let handler: @Sendable () -> Void

    init(signal: BinDriveDarwinSignal, handler: @escaping @Sendable () -> Void) {
        self.signal = signal
        self.handler = handler
    }

    deinit {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterRemoveObserver(
            center,
            Unmanaged.passUnretained(self).toOpaque(),
            CFNotificationName(signal.rawValue as CFString),
            nil
        )
    }
}

/// Per-item eligibility for the three Finder availability actions:
/// - `DownloadNow` (立即下载): one-shot temporary local copy, auto-evictable when idle.
/// - `KeepDownloaded` (始终保留在此设备上): permanent pin, inherited by new files in folders.
/// - `ReleaseSpace` (释放空间): clear pin and free local bytes back to cloud-only.
public struct AvailabilityActionEligibility: Sendable, Equatable {
    public let canDownload: Bool
    public let canKeep: Bool
    public let canRelease: Bool
    public let downloadReason: String?
    public let keepReason: String?
    public let releaseReason: String?

    public init(canDownload: Bool = false, canKeep: Bool, canRelease: Bool,
                downloadReason: String? = nil, keepReason: String? = nil, releaseReason: String? = nil) {
        self.canDownload = canDownload
        self.canKeep = canKeep
        self.canRelease = canRelease
        self.downloadReason = downloadReason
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
            return .init(canDownload: false, canKeep: false, canRelease: false,
                         downloadReason: reason, keepReason: reason, releaseReason: reason)
        }
        if isTrashed {
            let reason = "废纸篓中的项目不支持此操作"
            return .init(canDownload: false, canKeep: false, canRelease: false,
                         downloadReason: reason, keepReason: reason, releaseReason: reason)
        }

        // One-shot temporary download: available for cloud-only files or non-pinned folders.
        let canDownload = !isUploading && policy != .keepDownloaded && (isFolder || !isLocallyComplete)
        let downloadReason: String?
        if canDownload {
            downloadReason = nil
        } else if isUploading {
            downloadReason = "正在上传，无需下载"
        } else if policy == .keepDownloaded {
            downloadReason = "已设置为始终保留"
        } else {
            downloadReason = "文件已在本地"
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

        return .init(canDownload: canDownload, canKeep: canKeep, canRelease: canRelease,
                     downloadReason: downloadReason, keepReason: keepReason, releaseReason: releaseReason)
    }
}

