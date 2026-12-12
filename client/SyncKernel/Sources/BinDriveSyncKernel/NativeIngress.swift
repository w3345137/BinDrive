import Foundation

/// A durable reference to a captured system callback body. It is retained even
/// when the current native identity/generation cannot yet admit an operation.
public enum KernelPayloadOrigin: String, Codable, Sendable { case nativeCallback, localObservation }
public struct KernelNativePayload: Codable, Equatable, Sendable {
    public let id, requestID, captureID, sha256, md5: String
    public let byteCount: Int64
    public let origin: KernelPayloadOrigin
    public init(id: String, requestID: String, captureID: String, sha256: String, md5: String, byteCount: Int64,
                origin: KernelPayloadOrigin = .nativeCallback) {
        self.id = id; self.requestID = requestID; self.captureID = captureID
        self.sha256 = sha256; self.md5 = md5; self.byteCount = byteCount; self.origin = origin
    }
    func validate() throws {
        guard [id, requestID, captureID].allSatisfy(KernelEncoding.validToken),
              KernelEncoding.validHash(sha256), Self.validMD5(md5), byteCount >= 0,
              !captureID.contains("/"), captureID != ".", captureID != ".." else { throw KernelError.invalidInput }
    }
    static func validMD5(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// Metadata for publishing this exact generation. Paths describe a verified
/// parent/child relationship; they never establish remote ownership.
public struct KernelPublicationContext: Codable, Equatable, Sendable {
    public let relativePath: String
    public let byteCount: Int64
    public let receiptSHA256: String?
    public let md5: String?
    public let rebuildConflict: RebuildConflictContext?
    /// Local presentation key. The NAS mutation and its digest do not use it.
    public private(set) var finderCreationRequestID: String?

    public init(relativePath: String, byteCount: Int64, md5: String?, receiptSHA256: String? = nil, rebuildConflict: RebuildConflictContext? = nil, finderCreationRequestID: String? = nil) {
        self.finderCreationRequestID = finderCreationRequestID
        self.relativePath = relativePath; self.byteCount = byteCount; self.receiptSHA256 = receiptSHA256; self.md5 = md5; self.rebuildConflict = rebuildConflict
    }
    public init(relativePath: String, observation: NASObjectObservation) {
        self.init(relativePath: relativePath, byteCount: observation.size, md5: observation.legacyMD5,
                  receiptSHA256: observation.usesSHA256Receipt ? observation.sha256 : nil)
    }
    func acceptsRetry(_ proposed: Self) -> Bool {
        var normalized = proposed
        // Old persisted operations have no presentation key. Keep their original context.
        if finderCreationRequestID == nil { normalized.finderCreationRequestID = nil }
        return self == normalized
    }
    func validate(for operation: KernelOperation) throws {
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }),
              parts.last.map(String.init) == operation.name, byteCount >= 0 else { throw KernelError.invalidInput }
        switch operation.action {
        case .uploadNew, .uploadChange:
            guard receiptSHA256 == nil, let md5, KernelNativePayload.validMD5(md5) else { throw KernelError.invalidInput }
        case .createDirectory:
            guard receiptSHA256 == nil, md5 == nil, byteCount == 0 else { throw KernelError.invalidInput }
        case .moveRemote, .deleteRemote, .setRemoteMTime, .publishRemoteChange, .publishPlaceholder:
            if let receiptSHA256 {
                guard md5 == nil, KernelEncoding.validHash(receiptSHA256) else { throw KernelError.invalidInput }
            } else {
                guard md5.map(KernelNativePayload.validMD5) ?? (byteCount == 0) else { throw KernelError.invalidInput }
            }
        default: throw KernelError.invalidInput
        }
        if let rebuildConflict { try rebuildConflict.validate(operation: operation, destination: relativePath) }
        else if operation.id.hasPrefix("rebuild-conflict-") { throw KernelError.invalidInput }
    }
}

public struct KernelPublication: Codable, Equatable, Sendable {
    public let ledgerID, scopeID, domainID: String
    public let projection: KernelProjection
    public let context: KernelPublicationContext
}

/// Prepared means the exact callback body is eligible to be returned. It is
/// not proof that File Provider accepted the completion or allows eviction.
public struct KernelNativeResponse: Codable, Equatable, Sendable {
    public let payloadID, operationID, objectID, generation, revision: String
}
