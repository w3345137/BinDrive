import Foundation

/// One v2 catalog state for either an imported baseline (sequence zero) or a
/// committed operation. Native IDs remain the existing published IDs.
public struct KernelCatalogObject: Codable, Equatable, Sendable {
    /// Missing means the original prototype used the CAS revision as cTag.
    /// Scheme 2 keeps file content versions stable across namespace changes.
    public let digestVersion: Int?
    public let contentVersionScheme: Int?
    public let owner: KernelCatalogOwner
    public let sequence: Int64
    public let operationID: String?
    public let generation, remoteID: String
    public let sha256: String?
    public let item: RemoteDriveItem
    public init(owner: KernelCatalogOwner, sequence: Int64, operationID: String?, generation: String,
                remoteID: String, sha256: String?, item: RemoteDriveItem, contentVersionScheme: Int? = 2, digestVersion: Int? = nil) {
        self.digestVersion = digestVersion
        self.contentVersionScheme = contentVersionScheme
        self.owner = owner; self.sequence = sequence; self.operationID = operationID; self.generation = generation
        self.remoteID = remoteID; self.sha256 = sha256; self.item = item
    }
    public func replacing(item: RemoteDriveItem) -> KernelCatalogObject {
        .init(owner: owner, sequence: sequence, operationID: operationID, generation: generation, remoteID: remoteID, sha256: sha256, item: item, contentVersionScheme: contentVersionScheme, digestVersion: digestVersion)
    }
    var isCloudNamespaceBaseline: Bool {
        guard sequence == 0, contentVersionScheme == 3, let tag = item.cTag else { return false }
        return generation == "namespace:" + tag
    }
    func validate() throws {
        try owner.validate()
        func hash(_ value: String?, count: Int) -> Bool {
            guard let value else { return false }
            return value.utf8.count == count && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard sequence >= 0, (sequence == 0) == (operationID == nil),
              [generation, remoteID, item.id].allSatisfy({ !$0.isEmpty && !$0.contains("\0") }),
              operationID.map({ !$0.isEmpty && !$0.contains("\0") }) ?? true,
              item.size >= 0, hash(item.eTag, count: 64), contentVersionScheme == nil || contentVersionScheme == 2 || contentVersionScheme == 3 else { throw KernelCatalogError.invalidEvidence }
        if contentVersionScheme == 3 {
            guard !item.isFolder, let tag = item.cTag, tag.hasPrefix("nas-observed-"),
                  hash(String(tag.dropFirst("nas-observed-".count)), count: 64) else { throw KernelCatalogError.invalidEvidence }
        } else {
            guard item.cTag == (contentVersionScheme == 2 && !item.isFolder ? sha256 : item.eTag) else { throw KernelCatalogError.invalidEvidence }
        }
        if item.isRoot {
            guard sequence == 0, item.isFolder, item.parentID == nil, item.relativePath.isEmpty, !item.isDeleted else { throw KernelCatalogError.invalidEvidence }
        } else {
            let parts = item.relativePath.split(separator: "/", omittingEmptySubsequences: false)
            guard let parent = item.parentID, !parent.isEmpty, !parts.isEmpty,
                  parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }),
                  parts.last.map(String.init) == item.name else { throw KernelCatalogError.invalidEvidence }
        }
        if item.isFolder { guard digestVersion == nil, sha256 == nil, item.contentFingerprint == nil, item.size == 0 else { throw KernelCatalogError.invalidEvidence } }
        else {
            guard hash(sha256, count: 64) else { throw KernelCatalogError.invalidEvidence }
            switch digestVersion {
            case nil where hash(item.contentFingerprint, count: 32), 2 where item.contentFingerprint == nil: break
            default: throw KernelCatalogError.invalidEvidence
            }
        }
    }
    func sameReceipt(as other: KernelCatalogObject) -> Bool {
        digestVersion == other.digestVersion && contentVersionScheme == other.contentVersionScheme && owner == other.owner && sequence == other.sequence && operationID == other.operationID && generation == other.generation &&
        remoteID == other.remoteID && sha256 == other.sha256 && item.id == other.item.id && item.parentID == other.item.parentID &&
        item.relativePath == other.item.relativePath && item.isDeleted == other.item.isDeleted && item.isFolder == other.item.isFolder &&
        item.size == other.item.size && item.eTag == other.item.eTag && item.cTag == other.item.cTag && item.contentFingerprint == other.item.contentFingerprint
    }
}
