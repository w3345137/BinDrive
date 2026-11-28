import Foundation

/// Bound both system Progress notifications and database writes before creating
/// asynchronous work for network callbacks. Completion is always admitted.
public final class TransferProgressGate: @unchecked Sendable {
    private let lock = NSLock()
    private var lastTime: TimeInterval?
    private var lastBytes: Int64 = -1

    private let interval: TimeInterval
    public init(interval: TimeInterval = 0.25) { self.interval = max(0, interval) }

    public func shouldReport(bytes: Int64, total: Int64, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.withLock {
            guard bytes > lastBytes else { return false }
            guard lastTime == nil || now - lastTime! >= interval || (total > 0 && bytes >= total) else { return false }
            lastTime = now
            lastBytes = bytes
            return true
        }
    }
}

public enum FileOperationProgress {
    public static func configureDownload(
        _ progress: Progress,
        totalBytes: Int64,
        fileURL: URL? = nil
    ) {
        progress.kind = .file
        progress.fileOperationKind = .downloading
        progress.fileTotalCount = 1
        progress.fileCompletedCount = 0
        progress.totalUnitCount = max(totalBytes, 1)
        progress.completedUnitCount = 0
        if let fileURL {
            progress.fileURL = fileURL
        }
    }

    public static func updateDownload(
        _ progress: Progress,
        completedBytes: Int64,
        totalBytes: Int64
    ) {
        let normalizedTotal = max(totalBytes, 1)
        if progress.totalUnitCount != normalizedTotal {
            progress.totalUnitCount = normalizedTotal
        }
        progress.completedUnitCount = min(max(completedBytes, 0), normalizedTotal)
    }

    public static func completeDownload(_ progress: Progress, totalBytes: Int64) {
        let normalizedTotal = max(totalBytes, 1)
        progress.totalUnitCount = normalizedTotal
        progress.completedUnitCount = normalizedTotal
        progress.fileCompletedCount = 1
    }

    /// Finder shows provider uploads through the `Progress` returned by
    /// createItem/modifyItem. Report real bytes instead of a single opaque
    /// 0/1 unit so a large upload has a meaningful progress bar.
    public static func configureUpload(
        _ progress: Progress,
        totalBytes: Int64,
        fileURL: URL? = nil
    ) {
        progress.kind = .file
        progress.fileOperationKind = .uploading
        progress.fileTotalCount = 1
        progress.fileCompletedCount = 0
        progress.totalUnitCount = max(totalBytes, 1)
        progress.completedUnitCount = 0
        if let fileURL {
            progress.fileURL = fileURL
        }
    }

    public static func updateUpload(
        _ progress: Progress,
        completedBytes: Int64,
        totalBytes: Int64
    ) {
        let normalizedTotal = max(totalBytes, 1)
        if progress.totalUnitCount != normalizedTotal {
            progress.totalUnitCount = normalizedTotal
        }
        progress.completedUnitCount = min(max(completedBytes, 0), normalizedTotal)
    }

    public static func completeUpload(_ progress: Progress, totalBytes: Int64) {
        let normalizedTotal = max(totalBytes, 1)
        progress.totalUnitCount = normalizedTotal
        progress.completedUnitCount = normalizedTotal
        progress.fileCompletedCount = 1
    }
}
