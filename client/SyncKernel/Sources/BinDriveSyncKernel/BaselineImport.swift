import Foundation

public struct KernelNamespaceBaselineProof: Codable, Equatable, Sendable {
    public let epoch, sourceSHA256, versionHint: String
    public init(epoch: String, sourceSHA256: String, versionHint: String) {
        self.epoch = epoch; self.sourceSHA256 = sourceSHA256; self.versionHint = versionHint
    }
}

/// Auth must obtain the native ID from File Provider and protect/reobserve a
/// materialized body before constructing this value. Paths alone cannot do so.
public struct KernelBaselineObservation: Codable, Equatable, Sendable {
    public let namespaceBase: KernelNamespaceBaselineProof?
    public let domainID, rootIdentity: String
    public let parentID: String?
    public let local: LocalObservation
    public let legacyBase: NASLegacyFileBaseline?
    public let protectedPayloadID: String?
    public let nativeBaseToken: String?
    public let nativeCallbackPayloadID: String?
    public init(domainID: String, rootIdentity: String, parentID: String?, local: LocalObservation, legacyBase: NASLegacyFileBaseline? = nil, protectedPayloadID: String? = nil,
                nativeBaseToken: String? = nil, nativeCallbackPayloadID: String? = nil,
                namespaceBase: KernelNamespaceBaselineProof? = nil) {
        self.namespaceBase = namespaceBase
        self.domainID = domainID; self.rootIdentity = rootIdentity; self.parentID = parentID; self.local = local; self.legacyBase = legacyBase; self.protectedPayloadID = protectedPayloadID
        self.nativeBaseToken = nativeBaseToken; self.nativeCallbackPayloadID = nativeCallbackPayloadID
    }
    public func evidenceDigest() throws -> String { try KernelEncoding.digest(self) }
}
public struct KernelBaselineIntent: Codable, Equatable, Sendable {
    public let observation: KernelBaselineObservation
    public let request: NASBaselineImport
    public init(observation: KernelBaselineObservation, request: NASBaselineImport) { self.observation = observation; self.request = request }
    func validate(scope: String, domain: String) throws {
        _ = try request.wireData()
        let local = observation.local
        if let proof = observation.namespaceBase {
            guard KernelEncoding.validToken(proof.epoch), KernelEncoding.validHash(proof.sourceSHA256),
                  KernelEncoding.validToken(proof.versionHint), observation.legacyBase == nil,
                  observation.protectedPayloadID == nil, observation.nativeBaseToken == nil,
                  observation.nativeCallbackPayloadID == nil,
                  local.path.isEmpty ? local.generation == observation.rootIdentity :
                    ((local.presence == .placeholder && local.generation == "namespace:" + proof.versionHint) ||
                     (local.presence == .materialized && local.kind == .file && KernelEncoding.validToken(local.generation)
                      && !local.generation.hasPrefix("namespace:") && local.sha256 == request.expected.sha256)) else { throw KernelError.invalidInput }
        }
        guard observation.domainID == domain, request.scope == scope, KernelEncoding.validToken(observation.rootIdentity),
              request.native_id == local.objectID, request.local_generation == local.generation,
              request.expected.path == local.path, request.expected.kind == local.kind.rawValue,
              request.local_presence == local.presence.rawValue, request.legacy_base == observation.legacyBase, request.evidence_digest == (try observation.evidenceDigest()),
              (local.path.isEmpty && local.kind == .directory && observation.parentID == nil) || (!local.path.isEmpty && observation.parentID != nil) else { throw KernelError.invalidInput }
        guard observation.legacyBase == nil ? observation.protectedPayloadID == nil : observation.protectedPayloadID.map(KernelEncoding.validToken) == true else { throw KernelError.invalidInput }
        if let token = observation.nativeBaseToken {
            guard let base = observation.legacyBase, observation.nativeCallbackPayloadID.map(KernelEncoding.validToken) == true,
                  Data(base.ctag.utf8).base64EncodedString() == token,
                  base.generation == "native-base:" + KernelEncoding.hash(Data(token.utf8)) else { throw KernelError.invalidInput }
        } else { guard observation.nativeCallbackPayloadID == nil else { throw KernelError.invalidInput } }
        if local.kind == .file && local.presence == .materialized {
            guard local.sha256 == request.local_sha256 else { throw KernelError.conflict }
        } else { guard local.sha256 == nil, request.local_sha256.isEmpty else { throw KernelError.invalidInput } }
    }
}

public struct KernelImportedBaseline: Codable, Equatable, Sendable {
    public let observation: KernelBaselineObservation
    public let request: NASBaselineImport
    public let receipt: NASBaselineReceipt
    public init(observation: KernelBaselineObservation, request: NASBaselineImport, receipt: NASBaselineReceipt) {
        self.observation = observation; self.request = request; self.receipt = receipt
    }
    func validate(scope: String, domain: String) throws {
        try receipt.validate(for: request)
        try KernelBaselineIntent(observation: observation, request: request).validate(scope: scope, domain: domain)
    }
}
