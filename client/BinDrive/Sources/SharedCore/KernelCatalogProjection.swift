import Foundation

public struct KernelCatalogOwner: Codable, Equatable, Sendable {
    public let scopeID, domainID, ledgerID: String
    public init(scopeID: String, domainID: String, ledgerID: String) {
        self.scopeID = scopeID; self.domainID = domainID; self.ledgerID = ledgerID
    }
    func validate() throws {
        guard [scopeID, domainID].allSatisfy({ !$0.isEmpty && !$0.contains("\0") }),
              UUID(uuidString: ledgerID) != nil else { throw KernelCatalogError.invalidEvidence }
    }
}

/// The published ID belongs to File Provider; remoteID belongs to the NAS
/// service. They are deliberately separate, and neither is inferred from a path.
public struct KernelCatalogProjection: Codable, Equatable, Sendable {
    public let owner: KernelCatalogOwner
    public let sequence: Int64
    public let operationID, generation, publishedID, parentID, remoteID, revision, relativePath: String
    public let sha256, md5: String?
    public let byteCount: Int64
    public let isFolder: Bool
    public init(owner: KernelCatalogOwner, sequence: Int64, operationID: String, generation: String,
                publishedID: String, parentID: String, remoteID: String, revision: String, relativePath: String,
                sha256: String?, md5: String?, byteCount: Int64, isFolder: Bool) {
        self.owner = owner; self.sequence = sequence; self.operationID = operationID; self.generation = generation
        self.publishedID = publishedID; self.parentID = parentID; self.remoteID = remoteID; self.revision = revision
        self.relativePath = relativePath; self.sha256 = sha256; self.md5 = md5; self.byteCount = byteCount; self.isFolder = isFolder
    }
    public func validate(item: RemoteDriveItem) throws {
        try owner.validate()
        func hex(_ value: String?, count: Int) -> Bool {
            guard let value else { return false }
            return value.utf8.count == count && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard sequence > 0, byteCount >= 0,
              [operationID, generation, publishedID, parentID, remoteID].allSatisfy({ !$0.isEmpty && !$0.contains("\0") }),
              hex(revision, count: 64), !parts.isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }),
              parts.last.map(String.init) == item.name, item.id == publishedID, item.parentID == parentID,
              item.relativePath == relativePath, item.isFolder == isFolder, !item.isRoot, !item.isDeleted,
              item.size == byteCount, item.eTag == revision, item.cTag == revision,
              item.contentFingerprint == md5 else { throw KernelCatalogError.invalidEvidence }
        if isFolder {
            guard sha256 == nil, md5 == nil, byteCount == 0 else { throw KernelCatalogError.invalidEvidence }
        } else {
            guard hex(sha256, count: 64), hex(md5, count: 32) else { throw KernelCatalogError.invalidEvidence }
        }
    }
}

public enum KernelCatalogError: Error { case invalidEvidence, wrongOwner, conflictingProjection, parentChanged, legacyWriterDisabled }
