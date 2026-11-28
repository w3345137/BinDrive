import Foundation

/// FileStation `perm.acl` projected onto the capabilities Finder can honor.
/// Nil means "not reported" and must keep the provider's historical defaults.
public struct NASItemPermissions: Codable, Equatable, Sendable {
    public let canRead: Bool
    public let canWrite: Bool
    public let canDelete: Bool
    public let canAppend: Bool
    public let canExecute: Bool

    public init(canRead: Bool = true, canWrite: Bool = true,
                canDelete: Bool = true, canAppend: Bool = true,
                canExecute: Bool = true) {
        self.canRead = canRead
        self.canWrite = canWrite
        self.canDelete = canDelete
        self.canAppend = canAppend
        self.canExecute = canExecute
    }
}

public struct RemoteDriveItem: Codable, Equatable, Sendable {
    public func containsReleaseTarget(_ item: RemoteDriveItem) -> Bool {
        !item.isFolder && (id == item.id || (isFolder &&
            (isRoot || item.relativePath.utf8.starts(with: (relativePath + "/").utf8))))
    }

    /// The NAS name remains canonical. OneDrive package archives are exposed
    /// as regular tar files by our provider; every local observer must use the
    /// same presentation mapping as Finder.
    public var fileProviderFilename: String { !isFolder && name.lowercased().hasSuffix(".pkgf") ? name + ".tar" : name }
    public var fileProviderRelativePath: String {
        guard !isRoot else { return "" }
        return Self.presentationPath(relativePath: relativePath, isFolder: isFolder)
    }

    public static func presentationPath(relativePath: String, isFolder: Bool) -> String {
        !isFolder && relativePath.lowercased().hasSuffix(".pkgf") ? relativePath + ".tar" : relativePath
    }
    public let id: String
    public let parentID: String?
    public let name: String
    public let relativePath: String
    public let isFolder: Bool
    public let isRoot: Bool
    public let isDeleted: Bool
    public let size: Int64
    public let modifiedAt: Date?
    public let eTag: String?
    public let cTag: String?
    public let quickXorHash: String?
    public let contentFingerprint: String?
    public let createdAt: Date?
    public let permissions: NASItemPermissions?
    public let availabilityPolicy: AvailabilityPolicy

    public init(
        id: String,
        parentID: String?,
        name: String,
        relativePath: String,
        isFolder: Bool,
        isRoot: Bool,
        isDeleted: Bool,
        size: Int64,
        modifiedAt: Date?,
        eTag: String?,
        cTag: String?,
        quickXorHash: String?,
        availabilityPolicy: AvailabilityPolicy = .availableEvictable,
        contentFingerprint: String? = nil,
        createdAt: Date? = nil,
        permissions: NASItemPermissions? = nil
    ) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.relativePath = relativePath
        self.isFolder = isFolder
        self.isRoot = isRoot
        self.isDeleted = isDeleted
        self.size = size
        self.modifiedAt = modifiedAt
        self.eTag = eTag
        self.cTag = cTag
        self.quickXorHash = quickXorHash
        self.availabilityPolicy = availabilityPolicy
        self.contentFingerprint = contentFingerprint
        self.createdAt = createdAt
        self.permissions = permissions
    }

    public func applying(policy: AvailabilityPolicy) -> RemoteDriveItem {
        RemoteDriveItem(
            id: id,
            parentID: parentID,
            name: name,
            relativePath: relativePath,
            isFolder: isFolder,
            isRoot: isRoot,
            isDeleted: isDeleted,
            size: size,
            modifiedAt: modifiedAt,
            eTag: eTag,
            cTag: cTag,
            quickXorHash: quickXorHash,
            availabilityPolicy: policy,
            contentFingerprint: contentFingerprint,
            createdAt: createdAt,
            permissions: permissions
        )
    }

    public func hasSameRemoteVersion(as other: RemoteDriveItem) -> Bool {
        guard let eTag, let otherETag = other.eTag else { return false }
        return eTag == otherETag
    }

    public func rebased(
        id: String? = nil,
        parentID: String? = nil,
        policy: AvailabilityPolicy? = nil,
        fingerprint: String? = nil
    ) -> RemoteDriveItem {
        RemoteDriveItem(
            id: id ?? self.id,
            parentID: parentID ?? self.parentID,
            name: name,
            relativePath: relativePath,
            isFolder: isFolder,
            isRoot: isRoot,
            isDeleted: isDeleted,
            size: size,
            modifiedAt: modifiedAt,
            eTag: eTag,
            cTag: cTag,
            quickXorHash: quickXorHash,
            availabilityPolicy: policy ?? availabilityPolicy,
            contentFingerprint: fingerprint ?? contentFingerprint,
            createdAt: createdAt,
            permissions: permissions
        )
    }

    public func replacingPermissions(_ permissions: NASItemPermissions?) -> RemoteDriveItem {
        replacingAuxiliaryMetadata(createdAt: createdAt, permissions: permissions)
    }

    /// Catalog rows and ACL/date side tables are read separately. Compare
    /// equally enriched projections, rather than treating omitted side-table
    /// fields in a decoded row as a server-side metadata change.
    public func replacingAuxiliaryMetadata(createdAt: Date?, permissions: NASItemPermissions?) -> RemoteDriveItem {
        RemoteDriveItem(
            id: id,
            parentID: parentID,
            name: name,
            relativePath: relativePath,
            isFolder: isFolder,
            isRoot: isRoot,
            isDeleted: isDeleted,
            size: size,
            modifiedAt: modifiedAt,
            eTag: eTag,
            cTag: cTag,
            quickXorHash: quickXorHash,
            availabilityPolicy: availabilityPolicy,
            contentFingerprint: contentFingerprint,
            createdAt: createdAt,
            permissions: permissions
        )
    }
}

public enum RemoteIndexState: Equatable, Sendable {
    case idle
    case preparing
    case indexing(processed: Int)
    case ready(items: Int, lastSync: Date)
    case failed(message: String)

    public var displayName: String {
        switch self {
        case .idle:
            "云端目录尚未建立"
        case .preparing:
            "正在准备云端安全索引"
        case let .indexing(processed):
            "正在索引云端：\(processed.formatted()) 项"
        case let .ready(items, lastSync):
            "云端索引已就绪：\(items.formatted()) 项 · \(lastSync.formatted(date: .omitted, time: .shortened))"
        case let .failed(message):
            "云端索引失败：\(message)"
        }
    }
}

/// Local-only record for an upload whose NAS identity does not exist yet.
/// It never participates in Finder enumeration while the full pending-item
/// identity migration is deferred; it keeps progress, failure and future
/// release intent attached to the create operation across process restarts.
public enum PendingUploadStatus: String, Codable, Sendable, Equatable {
    case active
    case failed
    case cancelled
}

public struct PendingUpload: Sendable, Equatable, Identifiable {
    public let id: String
    public let parentID: String
    public let name: String
    public let relativePath: String
    public let size: Int64
    public let transferredBytes: Int64
    public let status: PendingUploadStatus
    public let intent: String?
    public let errorMessage: String?
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        id: String,
        parentID: String,
        name: String,
        relativePath: String,
        size: Int64,
        transferredBytes: Int64,
        status: PendingUploadStatus,
        intent: String?,
        errorMessage: String?,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.relativePath = relativePath
        self.size = size
        self.transferredBytes = transferredBytes
        self.status = status
        self.intent = intent
        self.errorMessage = errorMessage
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var isActive: Bool { status == .active }
    public var fractionCompleted: Double {
        guard size > 0 else { return status == .active ? 0 : 1 }
        return min(max(Double(transferredBytes) / Double(size), 0), 1)
    }
}
