import Foundation
import CryptoKit

public struct NASContentReplacement: Codable, Sendable {
    public let itemID: String
    public let sourcePath: String
    public let backupName: String
    public let originalHash: String
    public let newHash: String

    public init(itemID: String, sourcePath: String, originalHash: String, newHash: String) {
        self.itemID = itemID
        self.sourcePath = sourcePath
        self.backupName = ".bindrive-partial-" + UUID().uuidString + ".previous"
        self.originalHash = originalHash
        self.newHash = newHash
    }
}

/// Positive write evidence shared by native callbacks and the local engine.
/// A path, an old creation receipt, or equal bytes alone never grants permission
/// to replace an incumbent. Legacy receipts are deliberately not migrated here.
public struct NASFileGenerationReceipt: Codable, Sendable, Equatable {
    public let sourceGeneration: String
    public let md5: String
    public let remote: RemoteDriveItem
    public let mayAdvance: Bool
    public let authorityKind: String?
    public let authorityRequestID: String?
    public var hasMutationAuthority: Bool {
        mayAdvance && (authorityKind == "positive-create" ||
            (authorityKind == "native-modify" && !(authorityRequestID ?? "").isEmpty))
    }
    public init(sourceGeneration: String, md5: String, remote: RemoteDriveItem, mayAdvance: Bool,
                authorityKind: String? = nil, authorityRequestID: String? = nil) {
        self.sourceGeneration = sourceGeneration; self.md5 = md5
        self.remote = remote; self.mayAdvance = mayAdvance
        self.authorityKind = authorityKind ?? (mayAdvance ? "positive-create" : "read-only-reconciliation")
        self.authorityRequestID = authorityRequestID
    }
}

public struct NASPendingFileGeneration: Codable, Sendable, Equatable {
    public let sourceGeneration: String
    public let md5: String
    public let base: NASFileGenerationReceipt?
    public var positiveCreateResponse: RemoteDriveItem?
    public init(sourceGeneration: String, md5: String, base: NASFileGenerationReceipt?) {
        self.sourceGeneration = sourceGeneration; self.md5 = md5; self.base = base
    }
}

public struct NASFileGenerationRecord: Codable, Sendable, Equatable {
    public let schema: Int
    public let scopeID: String
    public let relativePath: String
    public let rootIdentity: String
    public let localIdentity: String
    public var baseline: NASFileGenerationReceipt?
    public var pending: NASPendingFileGeneration?
    public var projectionPending: Bool
    public init(scopeID: String, relativePath: String, rootIdentity: String, localIdentity: String) {
        schema = 1; self.scopeID = scopeID; self.relativePath = relativePath
        self.rootIdentity = rootIdentity; self.localIdentity = localIdentity; projectionPending = false
    }
    public static func storageKey(scopeID: String, relativePath: String) -> String {
        "file-generation-v1:" + SHA256.hash(data: Data((scopeID + "\0" + relativePath.precomposedStringWithCanonicalMapping.lowercased()).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}

/// Persistent presentation fact. NAS bytes can be confirmed while the native
/// request still has .contents pending. An idle transfer row cannot clear it.
public struct NativeContentConfirmation: Codable, Sendable, Equatable {
    public let scopeID: String
    public let sourceGeneration: String
    public let md5: String
    public let relativePath: String
    public let eTag: String?
    public let cTag: String?
    public let size: Int64
    public let contentsDeferred: Bool
    public init(scopeID: String, sourceGeneration: String, md5: String, remote: RemoteDriveItem, contentsDeferred: Bool) {
        self.scopeID = scopeID; self.sourceGeneration = sourceGeneration; self.md5 = md5
        relativePath = remote.relativePath; eTag = remote.eTag; cTag = remote.cTag; size = remote.size
        self.contentsDeferred = contentsDeferred
    }
    public func matches(_ remote: RemoteDriveItem) -> Bool {
        !remote.isFolder && relativePath == remote.relativePath && size == remote.size && eTag == remote.eTag && cTag == remote.cTag
    }
    public func sameGeneration(as other: NativeContentConfirmation) -> Bool {
        scopeID == other.scopeID && sourceGeneration == other.sourceGeneration && md5 == other.md5 &&
        relativePath == other.relativePath && eTag == other.eTag && cTag == other.cTag && size == other.size
    }
    public static func storageKey(scopeID: String, itemID: String) -> String {
        "native-content-response-v1:" + SHA256.hash(data: Data((scopeID + "\0" + itemID).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}
