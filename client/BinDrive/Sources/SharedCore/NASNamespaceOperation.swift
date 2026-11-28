import Foundation

public struct NASNamespaceOperation: Codable, Sendable {
    public let original: RemoteDriveItem
    public var current: RemoteDriveItem
    public let desiredName: String
    public let desiredParentID: String
    public let baseVersion: Data
    public var stepTargetPath: String?
    public var stepParentID: String?
    public var recoveryBlockedReason: String?

    public init(original: RemoteDriveItem, desiredName: String, desiredParentID: String, baseVersion: Data) {
        self.original = original
        self.current = original
        self.desiredName = desiredName
        self.desiredParentID = desiredParentID
        self.baseVersion = baseVersion
    }
}

public enum NamespaceActivityKind: String, Codable, Sendable {
    case rename
    case move
    case delete
    case releaseSpace = "release_space"
}

public enum NASActivityMessage {
    public static let waitingForRetry = "等待重试"
}

public struct NamespaceActivityRecord: Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: NamespaceActivityKind
    public let relativePath: String
    public let previousPath: String?
    public let status: TransferStatus
    public let startedAt: Date
    public let updatedAt: Date
    public let completedAt: Date?
    public let errorMessage: String?
    public let releaseProgress: ReleaseProgress?
    public let releaseIssues: [ReleaseIssue]

    // Live dispatch policy, enriched for display without changing the activity journal.
    public var isHeldForReview = false

    public var isWaitingForRetry: Bool {
        !isHeldForReview && status == .failed && errorMessage?.hasPrefix(NASActivityMessage.waitingForRetry + " · ") == true
    }

    public init(
        id: String,
        kind: NamespaceActivityKind,
        relativePath: String,
        previousPath: String?,
        status: TransferStatus,
        startedAt: Date,
        updatedAt: Date,
        completedAt: Date?,
        errorMessage: String?,
        releaseProgress: ReleaseProgress? = nil,
        releaseIssues: [ReleaseIssue] = []
    ) {
        self.id = id
        self.kind = kind
        self.relativePath = relativePath
        self.previousPath = previousPath
        self.status = status
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.completedAt = completedAt
        self.errorMessage = errorMessage
        self.releaseProgress = releaseProgress
        self.releaseIssues = releaseIssues
    }
}

/// Only Finder's known metadata file is local-only. Do not exclude arbitrary
/// dotfiles or a user-created directory with the same name.
public enum NASUploadPolicy {
    public static func keepsLocalOnly(name: String, isFolder: Bool) -> Bool {
        !isFolder && name == ".DS_Store"
    }
}

public struct ReleaseProgress: Sendable, Equatable {
    public let total: Int
    public let completed: Int
    public let waiting: Int
    public let failed: Int
    public let nextRetry: Date?
    public let hasRunnable: Bool
    public var awaitingSystem: Int = 0
    public var runnable: Int { max(0, total - completed - waiting - failed) }
    public var statusText: String {
        let count = "\(completed.formatted())/\(total.formatted())"
        if hasRunnable || (waiting > 0 && nextRetry.map { $0 <= Date() } == true) {
            return "释放中 \(count)" + (failed > 0 ? " · \(failed) 项未释放" : "")
        }
        if awaitingSystem > 0 { return "等待系统确认 \(awaitingSystem) 项" + (failed > 0 ? " · \(failed) 项未释放" : "") }
        if waiting > 0 { return "等待重试 \(waiting) 项 · \(count)" }
        return failed > 0 ? "\(failed) 项未释放 · \(count)" : "释放完成 \(count)"
    }
}
