import Foundation

/// Capture references refer to an already protected immutable body. The ledger
/// does not open that body or acquire ownership merely from its filename.
public struct KernelOperation: Codable, Equatable, Sendable {
    public let id: String
    public let objectID: String
    public let generation: String
    public let action: ReconciliationAction
    public let parentID: String
    public let name: String
    public let expectedRemoteRevision: String?
    public let contentSHA256: String?
    public let captureID: String?
    public let requestedMTimeNS: Int64?
    /// Public system identity observed when admitting a background rebuild
    /// create. It is not a claim that Finder accepted the callback.
    public let sourceNativeID: String?
    public init(id: String, objectID: String, generation: String, action: ReconciliationAction,
                parentID: String, name: String, expectedRemoteRevision: String? = nil,
                contentSHA256: String? = nil, captureID: String? = nil, requestedMTimeNS: Int64? = nil, sourceNativeID: String? = nil) {
        self.id = id; self.objectID = objectID; self.generation = generation; self.action = action
        self.parentID = parentID; self.name = name; self.expectedRemoteRevision = expectedRemoteRevision
        self.contentSHA256 = contentSHA256; self.captureID = captureID; self.requestedMTimeNS = requestedMTimeNS; self.sourceNativeID = sourceNativeID
    }
    func validate() throws {
        guard [id, objectID, generation, parentID, name].allSatisfy(KernelEncoding.validToken),
              !name.contains("/"), name != ".", name != "..", name.utf8.count <= 255,
              action.mutatesRemote || action == .publishRemoteChange || action == .publishPlaceholder else { throw KernelError.invalidInput }
        if action == .uploadNew || action == .uploadChange {
            guard let contentSHA256, KernelEncoding.validHash(contentSHA256),
                  let captureID, KernelEncoding.validToken(captureID) else { throw KernelError.invalidInput }
        }
        if action == .publishRemoteChange || action == .publishPlaceholder {
            guard captureID == nil, contentSHA256.map(KernelEncoding.validHash) ?? true else { throw KernelError.invalidInput }
        }
        if action == .publishPlaceholder, expectedRemoteRevision != nil { throw KernelError.invalidInput }
        guard (action == .setRemoteMTime) == (requestedMTimeNS != nil) else { throw KernelError.invalidInput }
        if let sourceNativeID {
            guard KernelEncoding.validToken(sourceNativeID), id.hasPrefix("rebuild-local-"), [.uploadNew, .createDirectory].contains(action) else { throw KernelError.invalidInput }
        }
        if action == .setRemoteMTime { guard contentSHA256 == nil, captureID == nil else { throw KernelError.invalidInput } }
        if action == .uploadChange || action == .moveRemote || action == .deleteRemote || action == .publishRemoteChange || action == .setRemoteMTime {
            guard let expectedRemoteRevision, KernelEncoding.validToken(expectedRemoteRevision) else { throw KernelError.invalidInput }
        }
    }
    /// System request IDs are aliases; they do not change logical work identity.
    func workDigest() throws -> String {
        struct Work: Encodable {
            let objectID, generation: String
            let action: ReconciliationAction
            let parentID, name: String
            let expectedRemoteRevision, contentSHA256: String?
            let requestedMTimeNS: Int64?
            let sourceNativeID: String?
        }
        return try KernelEncoding.digest(Work(objectID: objectID, generation: generation, action: action,
            parentID: parentID, name: name, expectedRemoteRevision: expectedRemoteRevision,
            contentSHA256: contentSHA256, requestedMTimeNS: requestedMTimeNS, sourceNativeID: sourceNativeID))
    }
}

public struct KernelLease: Codable, Equatable, Sendable {
    public let operation: KernelOperation
    public let token: String
    public let owner: String
    public let epoch: Int64
}

public struct RemoteCommitEvidence: Codable, Equatable, Sendable {
    public let operationID: String
    public let requestDigest: String
    public let remoteID: String
    public let revision: String
    public let contentSHA256: String?
    public init(operationID: String, requestDigest: String, remoteID: String, revision: String, contentSHA256: String?) {
        self.operationID = operationID; self.requestDigest = requestDigest; self.remoteID = remoteID
        self.revision = revision; self.contentSHA256 = contentSHA256
    }
}

public struct KernelProjection: Codable, Equatable, Sendable {
    public let sequence: Int64
    public let operation: KernelOperation
    public let evidence: RemoteCommitEvidence
}

public struct KernelObjectState: Codable, Equatable, Sendable {
    public let objectID: String
    public let currentOperation: String
    public let remoteConfirmed: Bool
    public let systemConfirmed: Bool
    public let pendingProjection: Bool
    public let unresolved: Bool
    /// Necessary ledger conditions only. Actual eviction also needs the native
    /// system, a current local observation and protected-reference validation.
    public var confirmationComplete: Bool { remoteConfirmed && systemConfirmed && !pendingProjection && !unresolved }
}
