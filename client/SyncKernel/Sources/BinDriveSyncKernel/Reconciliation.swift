import Foundation
import CryptoKit

public enum ObjectKind: String, Codable, Sendable { case file, directory }
public enum LocalPresence: String, Codable, Sendable { case materialized, placeholder, inaccessible }

/// A logical ID comes from a native request or an explicit migration decision.
/// dev/inode/birth and path remain observations, never the logical primary key.
public struct LocalObservation: Codable, Equatable, Sendable {
    public var objectID: String?
    public var path: String
    public var kind: ObjectKind
    public var presence: LocalPresence
    public var generation: String
    public var sha256: String?
    public init(objectID: String?, path: String, kind: ObjectKind, presence: LocalPresence,
                generation: String, sha256: String? = nil) {
        self.objectID = objectID; self.path = path; self.kind = kind
        self.presence = presence; self.generation = generation; self.sha256 = sha256
    }
}

public struct RemoteObservation: Codable, Equatable, Sendable {
    public var objectID: String
    public var path: String
    public var kind: ObjectKind
    public var revision: String
    public var sha256: String?
    public init(objectID: String, path: String, kind: ObjectKind, revision: String, sha256: String? = nil) {
        self.objectID = objectID; self.path = path; self.kind = kind
        self.revision = revision; self.sha256 = sha256
    }
}

/// Accepted common ancestry, not inferred from an old "completed" flag.
/// decisionID distinguishes verified import from a positive create receipt.
public struct CommonBaseline: Codable, Equatable, Sendable {
    public var objectID: String
    public var remoteID: String
    public var path: String
    public var kind: ObjectKind
    public var localGeneration: String
    public var remoteRevision: String
    public var sha256: String?
    public var decisionID: String
    public init(objectID: String, remoteID: String, path: String, kind: ObjectKind,
                localGeneration: String, remoteRevision: String, sha256: String?, decisionID: String) {
        self.objectID = objectID; self.remoteID = remoteID; self.path = path; self.kind = kind
        self.localGeneration = localGeneration; self.remoteRevision = remoteRevision
        self.sha256 = sha256; self.decisionID = decisionID
    }
}

public struct ReconciliationInput: Codable, Equatable, Sendable {
    public var key: String
    public var local: LocalObservation?
    public var remote: RemoteObservation?
    public var baseline: CommonBaseline?
    /// nil observations mean unknown unless a complete enumeration proved absence.
    public var localAbsenceVerified: Bool
    public var remoteAbsenceVerified: Bool
    public init(key: String, local: LocalObservation?, remote: RemoteObservation?, baseline: CommonBaseline? = nil,
                localAbsenceVerified: Bool = false, remoteAbsenceVerified: Bool = false) {
        self.key = key; self.local = local; self.remote = remote; self.baseline = baseline
        self.localAbsenceVerified = localAbsenceVerified; self.remoteAbsenceVerified = remoteAbsenceVerified
    }
}

public enum ReconciliationAction: String, Codable, Sendable {
    case synchronized, uploadNew, createDirectory, publishPlaceholder, uploadChange, moveRemote
    case publishRemoteChange, review, deleteRemote, setRemoteMTime

    public var mutatesRemote: Bool {
        [.uploadNew, .createDirectory, .uploadChange, .moveRemote, .deleteRemote, .setRemoteMTime].contains(self)
    }
}

public enum ReconciliationReason: String, Codable, Sendable {
    case commonVersion, unchangedPlaceholder, newLocalObject, newRemoteObject
    case localEdit, localMove, remoteEdit, remoteMove
    case incompleteObservation, inaccessibleLocal, missingBaseline, identityMismatch
    case kindMismatch, missingContentEvidence, contentDiverged, concurrentChange
    case absenceIsNotDeletion, placeholderWithoutRemote, invalidEvidence, combinedMoveAndEdit
}

public struct ReconciliationDecision: Codable, Equatable, Sendable {
    public let action: ReconciliationAction
    public let reason: ReconciliationReason
    public let objectID: String?
    public let expectedRemoteRevision: String?
    public let sourceGeneration: String?
    /// Binds the plan to the exact observation; execution must reobserve both ends.
    public let evidenceDigest: String
}

public enum ReconciliationPlanner {
    public static func evaluate(_ input: ReconciliationInput) throws -> ReconciliationDecision {
        let digest = try KernelEncoding.digest(input)
        func result(_ action: ReconciliationAction, _ reason: ReconciliationReason) -> ReconciliationDecision {
            .init(action: action, reason: reason, objectID: input.baseline?.objectID ?? input.local?.objectID,
                  expectedRemoteRevision: input.remote?.revision, sourceGeneration: input.local?.generation,
                  evidenceDigest: digest)
        }
        guard KernelEncoding.validToken(input.key),
              input.local.map({ KernelEncoding.validPath($0.path) && KernelEncoding.validToken($0.generation)
                  && ($0.objectID.map(KernelEncoding.validToken) ?? true)
                  && ($0.sha256.map(KernelEncoding.validHash) ?? true) }) ?? true,
              input.remote.map({ KernelEncoding.validPath($0.path) && KernelEncoding.validToken($0.objectID)
                  && KernelEncoding.validToken($0.revision) && ($0.sha256.map(KernelEncoding.validHash) ?? true) }) ?? true,
              input.baseline.map({ KernelEncoding.validPath($0.path) && KernelEncoding.validToken($0.objectID)
                  && KernelEncoding.validToken($0.remoteID) && KernelEncoding.validToken($0.decisionID)
                  && KernelEncoding.validToken($0.localGeneration) && KernelEncoding.validToken($0.remoteRevision)
                  && ($0.sha256.map(KernelEncoding.validHash) ?? true) }) ?? true else {
            return result(.review, .invalidEvidence)
        }
        if input.local?.presence == .inaccessible { return result(.review, .inaccessibleLocal) }
        guard let local = input.local else {
            guard input.localAbsenceVerified else { return result(.review, .incompleteObservation) }
            // A missing local ancestor may be dataless; only an explicit new
            // delete operation can authorize removal, never a migration scan.
            if input.baseline != nil { return result(.review, .absenceIsNotDeletion) }
            guard input.remote != nil else { return result(.review, .incompleteObservation) }
            return result(.publishPlaceholder, .newRemoteObject)
        }
        guard let remote = input.remote else {
            guard input.remoteAbsenceVerified else { return result(.review, .incompleteObservation) }
            guard input.baseline == nil else { return result(.review, .absenceIsNotDeletion) }
            guard local.presence != .placeholder else { return result(.review, .placeholderWithoutRemote) }
            if local.kind == .file && local.sha256 == nil { return result(.review, .missingContentEvidence) }
            return result(local.kind == .directory ? .createDirectory : .uploadNew, .newLocalObject)
        }
        guard local.kind == remote.kind else { return result(.review, .kindMismatch) }
        guard let base = input.baseline else {
            // Even equal hashes and equal names do not assign a system ID.
            return result(.review, .missingBaseline)
        }
        guard base.objectID == local.objectID, base.remoteID == remote.objectID else {
            return result(.review, .identityMismatch)
        }
        guard base.kind == local.kind else { return result(.review, .kindMismatch) }
        let localMoved = local.path != base.path, remoteMoved = remote.path != base.path
        let localChanged = local.generation != base.localGeneration
        let remoteChanged = remote.revision != base.remoteRevision
        if local.presence == .placeholder {
            // A placeholder must not authorize an upload or deletion. Namespace
            // changes still need a native request or a confirmed move mapping.
            if localMoved { return result(.review, .identityMismatch) }
            return result(remoteChanged || remoteMoved ? .publishRemoteChange : .synchronized,
                          remoteMoved ? .remoteMove : remoteChanged ? .remoteEdit : .unchangedPlaceholder)
        }
        if local.kind == .file {
            guard let localHash = local.sha256, let remoteHash = remote.sha256, let baseHash = base.sha256 else {
                return result(.review, .missingContentEvidence)
            }
            // A claimed unchanged revision with different bytes is inconsistent
            // evidence, not permission to overwrite.
            if (!remoteChanged && remoteHash != baseHash) || (!localChanged && localHash != baseHash) {
                return result(.review, .invalidEvidence)
            }
            let localBytesChanged = localHash != baseHash, remoteBytesChanged = remoteHash != baseHash
            if localBytesChanged && remoteBytesChanged { return result(.review, .concurrentChange) }
            if localMoved && localBytesChanged { return result(.review, .combinedMoveAndEdit) }
            if localMoved && (remoteMoved || remoteChanged) { return result(.review, .concurrentChange) }
            if remoteMoved && (localMoved || localBytesChanged) { return result(.review, .concurrentChange) }
            if localMoved { return result(.moveRemote, .localMove) }
            if remoteMoved { return result(.publishRemoteChange, .remoteMove) }
            if localBytesChanged {
                guard !remoteChanged else { return result(.review, .concurrentChange) }
                return result(.uploadChange, .localEdit)
            }
            if remoteBytesChanged { return result(.publishRemoteChange, .remoteEdit) }
            return result(.synchronized, .commonVersion)
        }
        // Directory mtime changes with children; it is not body identity.
        if localMoved && (remoteMoved || remoteChanged) { return result(.review, .concurrentChange) }
        if localMoved { return result(.moveRemote, .localMove) }
        if remoteMoved { return result(.publishRemoteChange, .remoteMove) }
        return result(.synchronized, .commonVersion)
    }
}

enum KernelEncoding {
    static func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
    static func digest<T: Encodable>(_ value: T) throws -> String { hash(Data(try encode(value).utf8)) }
    static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func validToken(_ value: String) -> Bool { !value.isEmpty && value.utf8.count <= 4096 && !value.contains("\0") }
    static func validHash(_ value: String) -> Bool { value.count == 64 && value.allSatisfy { "0123456789abcdef".contains($0) } }
    static func validPath(_ value: String) -> Bool {
        validToken(value) && !value.hasPrefix("/") && value.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}
