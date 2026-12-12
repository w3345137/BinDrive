import Foundation

public enum TransferDirection: String, Sendable {
    case download
    case upload
}

public enum TransferStatus: String, Sendable {
    case active
    case completed
    case cancelled
    case failed
}

/// The state BinDrive publishes to Finder for one item or an aggregated folder.
/// File Provider still owns the native cloud/downloaded state; this value only
/// describes provider work that Finder cannot infer from local materialization.
public enum FileProviderActivityState: Sendable, Equatable {
    case idle
    case downloading
    case uploading
    case downloadFailed(String)
    case uploadFailed(String)

    public var isBusy: Bool {
        switch self {
        case .downloading, .uploading: true
        case .idle, .downloadFailed, .uploadFailed: false
        }
    }

    public var isDownloading: Bool {
        self == .downloading
    }

    public var isUploading: Bool {
        self == .uploading
    }

    public var errorMessage: String? {
        switch self {
        case let .downloadFailed(message), let .uploadFailed(message): message
        case .idle, .downloading, .uploading: nil
        }
    }
}

public enum DownloadRequestSource: String, Sendable {
    case unknown, system, fileViewer, application, keepDownloaded

    /// A real application read can omit requestingExecutable, even for a pin.
    /// Ambiguous non-system reads must never be cancelled as background work.
    /// Explicit system requests and our known materializer remain background.
    public static func isForeground(isSystem: Bool, isFileViewer: Bool,
                                    keepDownloaded: Bool, executable: String?) -> Bool {
        if isFileViewer { return true }
        guard !isSystem else { return false }
        if !keepDownloaded { return true }
        guard let executable, !executable.isEmpty else { return true }
        return !["fileproviderd", "BinDrive", "BinDriveFileProvider"].contains(executable)
    }

    public static func classify(isSystem: Bool, isFileViewer: Bool, keepDownloaded: Bool) -> Self {
        if keepDownloaded { return .keepDownloaded }
        if isFileViewer { return .fileViewer }
        return isSystem ? .system : .application
    }

    public var label: String {
        switch self {
        case .unknown: "来源未记录"
        case .system: "系统后台读取"
        case .fileViewer: "Finder 或其辅助程序读取"
        case .application: "应用按需读取（应用名未知）"
        case .keepDownloaded: "保留本地"
        }
    }
}

public struct TransferRecord: Sendable, Equatable, Identifiable {
    public let id: String
    public let direction: TransferDirection
    public let relativePath: String
    public let totalBytes: Int64
    public let transferredBytes: Int64
    public let status: TransferStatus
    public let startedAt: Date
    public let updatedAt: Date
    public let completedAt: Date?
    public let errorMessage: String?
    public let requestSource: DownloadRequestSource

    public var requiresAttention: Bool {
        status == .failed && !isWaitingForRetry && !FileProviderActivityIndex.isBenignCancellation(errorMessage)
            && !(direction == .download && requestSource == .system)
    }

    public var isWaitingForRetry: Bool {
        (status == .failed || status == .cancelled) && errorMessage?.hasPrefix(NASActivityMessage.waitingForRetry + " · ") == true
    }

    public init(
        id: String,
        direction: TransferDirection,
        relativePath: String,
        totalBytes: Int64,
        transferredBytes: Int64,
        status: TransferStatus,
        startedAt: Date,
        updatedAt: Date,
        completedAt: Date?,
        errorMessage: String?,
        requestSource: DownloadRequestSource = .unknown
    ) {
        self.id = id
        self.direction = direction
        self.relativePath = relativePath
        self.totalBytes = totalBytes
        self.transferredBytes = transferredBytes
        self.status = status
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.completedAt = completedAt
        self.errorMessage = errorMessage
        self.requestSource = requestSource
    }
}

public enum FileProviderActivityResolver {
    /// Resolves the same priority used by OneDrive-style Finder badges:
    /// unresolved errors, active uploads, active downloads, then idle.
    /// Only the newest transfer for a path is considered so a successful retry
    /// clears the earlier failure without deleting diagnostic history.
    public static func resolve(
        relativePath: String,
        isFolder: Bool,
        transfers: [TransferRecord],
        now: Date = Date(),
        failureVisibility: TimeInterval = .infinity
    ) -> FileProviderActivityState {
        FileProviderActivityIndex(transfers: transfers, now: now, failureVisibility: failureVisibility)
            .resolve(relativePath: relativePath, isFolder: isFolder)
    }
}

/// Build once per revision, then perform O(1) lookup per published item.
/// Terminal successes/cancellations suppress older failures before idle rows
/// are discarded. Folder aggregates cover complete ancestor components.
public struct FileProviderActivityIndex: Sendable {
    private struct Entry: Sendable {
        var state: FileProviderActivityState
        var failedAt: Date?
    }
    private var files: [String: Entry] = [:]
    private var folders: [String: Entry] = [:]

    public init(transfers: [TransferRecord], now: Date = Date(), failureVisibility: TimeInterval = .infinity) {
        var latest: [String: TransferRecord] = [:]
        for row in transfers {
            let key = row.direction.rawValue + "|" + row.relativePath
            if let old = latest[key], old.startedAt > row.startedAt ||
                (old.startedAt == row.startedAt && old.id >= row.id) { continue }
            latest[key] = row
        }
        for row in latest.values {
            let entry: Entry
            if row.status == .failed, Self.isBenignCancellation(row.errorMessage) {
                // A pause, restart or app switch cancels in-flight work. The
                // upload will be retried from its captured payload, so showing
                // it as a failure only paints red badges across Finder.
                continue
            } else if row.status == .failed && now.timeIntervalSince(row.updatedAt) <= failureVisibility {
                let message = row.errorMessage ?? "传输失败"
                entry = Entry(state: row.direction == .upload ? .uploadFailed(message) : .downloadFailed(message), failedAt: row.updatedAt)
            } else if row.status == .active {
                entry = Entry(state: row.direction == .upload ? .uploading : .downloading, failedAt: nil)
            } else { continue }
            Self.merge(entry, into: &files, path: row.relativePath)
            Self.merge(entry, into: &folders, path: row.relativePath)
            var ancestor = row.relativePath
            while let slash = ancestor.lastIndex(of: "/") {
                ancestor = String(ancestor[..<slash])
                Self.merge(entry, into: &folders, path: ancestor)
            }
            Self.merge(entry, into: &folders, path: "")
        }
    }

    static func isBenignCancellation(_ message: String?) -> Bool {
        guard let message else { return false }
        return message.contains("CancellationError")
            || message.contains("NSURLErrorDomain") && message.contains("-999")
            || message.localizedCaseInsensitiveContains("cancelled")
            || message.localizedCaseInsensitiveContains("已取消")
    }

    private static func merge(_ entry: Entry, into map: inout [String: Entry], path: String) {
        if let old = map[path] {
            if let oldDate = old.failedAt {
                guard let newDate = entry.failedAt, newDate > oldDate else { return }
            } else if entry.failedAt == nil && (old.state == .uploading || entry.state == .downloading) { return }
        }
        map[path] = entry
    }

    public func resolve(relativePath: String, isFolder: Bool) -> FileProviderActivityState {
        (isFolder ? folders[relativePath] : files[relativePath])?.state ?? .idle
    }
}

/// Identity of one queue reservation/fetch. Never resolve a late callback's
/// identity from the current row: a newer fetch may already own that row.
public struct HydrationAttempt: Sendable, Equatable {
    public let remoteID: String
    public let token: String
    public let relativePath: String
    public let expectedSize: Int64
    public let expectedETag: String?
    public let expectedCTag: String?
    /// A requester timeout cannot terminate a provider fetch that adopted its
    /// reservation. Only the provider's own ticket may fail downloading work.
    public let isProviderFetch: Bool

    public init(remoteID: String, token: String, relativePath: String,
                expectedSize: Int64, expectedETag: String?, expectedCTag: String? = nil,
                isProviderFetch: Bool = false) {
        self.remoteID = remoteID
        self.token = token
        self.relativePath = relativePath
        self.expectedSize = expectedSize
        self.expectedETag = expectedETag
        self.expectedCTag = expectedCTag
        self.isProviderFetch = isProviderFetch
    }
}

public struct HydrationCandidate: Sendable, Equatable {
    public let remoteID: String
    public let relativePath: String
    public let expectedSize: Int64
    public let downloadedBytes: Int64
    public let isDownloading: Bool
    public let attempt: HydrationAttempt?
    public var expectedETag: String? { attempt?.expectedETag }
    public var expectedCTag: String? { attempt?.expectedCTag }

    public init(
        remoteID: String,
        relativePath: String,
        expectedSize: Int64,
        downloadedBytes: Int64 = 0,
        isDownloading: Bool = false,
        attempt: HydrationAttempt? = nil
    ) {
        self.remoteID = remoteID
        self.relativePath = relativePath
        self.expectedSize = expectedSize
        self.downloadedBytes = downloadedBytes
        self.isDownloading = isDownloading
        self.attempt = attempt
    }
}

public struct DirectoryDiscoveryCandidate: Sendable, Equatable {
    public let remoteID: String
    public let relativePath: String

    public init(remoteID: String, relativePath: String) {
        self.remoteID = remoteID
        self.relativePath = relativePath
    }
}

public struct DirectoryDiscoveryProgress: Sendable, Equatable {
    public let total: Int
    public let completed: Int
    public let active: Int
    public let failed: Int

    public static let empty = DirectoryDiscoveryProgress(total: 0, completed: 0, active: 0, failed: 0)

    public init(total: Int, completed: Int, active: Int, failed: Int) {
        self.total = total
        self.completed = completed
        self.active = active
        self.failed = failed
    }

    public var isComplete: Bool {
        completed >= total && active == 0 && failed == 0
    }
}

public struct NASManifestState: Sendable, Equatable {
    public let generation: String
    public let generatedAt: Date
    public let itemCount: Int

    public init(generation: String, generatedAt: Date, itemCount: Int) {
        self.generation = generation
        self.generatedAt = generatedAt
        self.itemCount = itemCount
    }
}

public struct NASManifestImportResult: Sendable, Equatable {
    public let state: NASManifestState
    public let changedParents: Int

    public init(state: NASManifestState, changedParents: Int) {
        self.state = state
        self.changedParents = changedParents
    }
}

public struct NASDeltaImportResult: Sendable, Equatable {
    public let state: NASManifestState
    public let changedParentIDs: [String]
    public let changedItemCount: Int

    public init(
        state: NASManifestState,
        changedParentIDs: [String],
        changedItemCount: Int
    ) {
        self.state = state
        self.changedParentIDs = changedParentIDs
        self.changedItemCount = changedItemCount
    }
}

public struct HydrationProgress: Sendable, Equatable {
    public let totalFiles: Int
    public let queuedFiles: Int
    public let activeFiles: Int
    public let completedFiles: Int
    public let failedFiles: Int
    public let totalBytes: Int64
    public let completedBytes: Int64
    public let transferredBytes: Int64

    public static let empty = HydrationProgress(
        totalFiles: 0,
        queuedFiles: 0,
        activeFiles: 0,
        completedFiles: 0,
        failedFiles: 0,
        totalBytes: 0,
        completedBytes: 0,
        transferredBytes: 0
    )

    public init(
        totalFiles: Int,
        queuedFiles: Int,
        activeFiles: Int,
        completedFiles: Int,
        failedFiles: Int,
        totalBytes: Int64,
        completedBytes: Int64,
        transferredBytes: Int64? = nil
    ) {
        self.totalFiles = totalFiles
        self.queuedFiles = queuedFiles
        self.activeFiles = activeFiles
        self.completedFiles = completedFiles
        self.failedFiles = failedFiles
        self.totalBytes = totalBytes
        self.completedBytes = completedBytes
        self.transferredBytes = transferredBytes ?? completedBytes
    }

    public var isComplete: Bool {
        totalFiles > 0 && completedFiles == totalFiles
    }
}

public struct LocalMaterializedSummary: Sendable, Equatable {
    public let fileCount: Int
    public let totalBytes: Int64

    public static let empty = LocalMaterializedSummary(fileCount: 0, totalBytes: 0)

    public init(fileCount: Int, totalBytes: Int64) {
        self.fileCount = fileCount
        self.totalBytes = totalBytes
    }
}


/// Only lifecycle changes since the previous anchor need new Finder metadata.
/// Progress-only byte updates do not affect decorations or these watermarks.
public enum TransferActivityDelta: Sendable, Equatable {
    case paths([String])
    /// The cursor predates retained durable history (or uses the legacy clock
    /// format). Restart enumeration so even deleted/moved old branches clear.
    case requiresFullEnumeration

    public static func pathsIncludingAncestors(_ touchedPaths: [String]) -> [String] {
        var paths = Set<String>()
        for touched in touchedPaths {
            var path = touched
            while !path.isEmpty {
                paths.insert(path)
                let parent = (path as NSString).deletingLastPathComponent
                path = parent == path ? "" : parent
            }
        }
        return paths.sorted()
    }

    @available(*, deprecated, message: "Legacy clock anchors only; use MetadataStore.transferActivityDelta(after:through:) for semantic revisions")
    public static func changed(_ records: [TransferRecord], since revision: String?) -> [TransferRecord] {
        guard let parts = revision?.split(separator: "|"), parts.count == 3,
              let started = Double(parts[1]), let completed = Double(parts[2]) else { return records }
        return records.filter {
            $0.startedAt.timeIntervalSince1970 > started ||
            ($0.completedAt?.timeIntervalSince1970 ?? 0) > completed
        }
    }
}

/// Overall completion of the user's retained-local files, measured by actual materialization.
public struct PinnedDownloadProgress: Sendable, Equatable {
    public let totalFiles: Int
    public let localFiles: Int
    public let totalBytes: Int64
    public let localBytes: Int64
    public var remainingFiles: Int { max(0, totalFiles - localFiles) }
    // File-based progress also accounts for missing zero-byte files.
    public var fractionCompleted: Double {
        totalFiles > 0 ? min(1, max(0, Double(localFiles) / Double(totalFiles))) : 0
    }
}

/// Known unfinished file transfers, separate from retained-local completion.
/// Failed writes must be retried in full: bytes sent are not a remote commit.
public struct PendingTransferSummary: Sendable, Equatable {
    public let downloadFiles: Int
    public let downloadBytes: Int64
    public let uploadFiles: Int
    public let uploadBytes: Int64
    public let failedFiles: Int
    /// Files the journal accepted but no lane has started yet.
    public let queuedUploadFiles: Int
    public let queuedUploadBytes: Int64

    public init(downloadFiles: Int, downloadBytes: Int64, uploadFiles: Int, uploadBytes: Int64,
                failedFiles: Int, queuedUploadFiles: Int = 0, queuedUploadBytes: Int64 = 0) {
        self.downloadFiles = downloadFiles
        self.downloadBytes = downloadBytes
        self.uploadFiles = uploadFiles
        self.uploadBytes = uploadBytes
        self.failedFiles = failedFiles
        self.queuedUploadFiles = queuedUploadFiles
        self.queuedUploadBytes = queuedUploadBytes
    }
    public var totalFiles: Int { downloadFiles + uploadFiles }
    public var totalBytes: Int64 { downloadBytes + uploadBytes }

    /// Adds work the upload journal already accepted but has not started yet.
    /// The dashboard used to show only transfers that had a row, which hid the
    /// real backlog by an order of magnitude.
    public func addingQueuedUploads(files: Int, bytes: Int64) -> PendingTransferSummary {
        guard files > 0 else { return self }
        return PendingTransferSummary(
            downloadFiles: downloadFiles, downloadBytes: downloadBytes,
            uploadFiles: uploadFiles + files, uploadBytes: uploadBytes + bytes,
            failedFiles: failedFiles,
            queuedUploadFiles: queuedUploadFiles + files, queuedUploadBytes: queuedUploadBytes + bytes)
    }
}
