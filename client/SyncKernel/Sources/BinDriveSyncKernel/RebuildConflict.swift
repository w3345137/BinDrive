import Foundation

/// Durable evidence for preserving two different versions during reimport.
/// This is not itself permission to send or acknowledge a Finder callback;
/// callers must still recheck the system source, parent and current NAS state.
public struct RebuildConflictContext: Codable, Equatable, Sendable {
    public let epoch, planSHA256, rootIdentity, localIdentity, localGeneration: String
    public let sourcePath, requestID, originalObjectID, originalRevision: String

    public init(epoch: String, planSHA256: String, rootIdentity: String, localIdentity: String, localGeneration: String,
                sourcePath: String, requestID: String, originalObjectID: String, originalRevision: String) {
        self.epoch = epoch; self.planSHA256 = planSHA256; self.rootIdentity = rootIdentity; self.localIdentity = localIdentity
        self.localGeneration = localGeneration; self.sourcePath = sourcePath; self.requestID = requestID
        self.originalObjectID = originalObjectID; self.originalRevision = originalRevision
    }

    func validate(operation: KernelOperation, destination: String) throws {
        guard [epoch, rootIdentity, localIdentity, localGeneration, requestID, originalObjectID].allSatisfy(KernelEncoding.validToken),
              KernelEncoding.validHash(planSHA256), KernelEncoding.validHash(originalRevision), KernelEncoding.validPath(sourcePath),
              operation.action == .uploadNew, operation.id.hasPrefix("rebuild-conflict-"), operation.objectID != originalObjectID,
              operation.generation == localGeneration, sourcePath != destination,
              (sourcePath as NSString).deletingLastPathComponent == (destination as NSString).deletingLastPathComponent else { throw KernelError.invalidInput }
    }
}

public enum RebuildConflictName {
    /// A stable descriptive name avoids creating a new numeric suffix on each
    /// retry. Collisions still require a live NAS namespace check; this value
    /// does not reserve or authorize the target.
    public static func make(originalName: String, scope: String, requestID: String) throws -> String {
        guard KernelEncoding.validToken(originalName), !originalName.contains("/"), ![".", ".."].contains(originalName),
              KernelEncoding.validToken(scope), KernelEncoding.validToken(requestID) else { throw KernelError.invalidInput }
        let hash = try KernelEncoding.digest([scope, requestID])
        let suffix = "（本机冲突 \(hash.prefix(12))）"
        let dot = originalName.lastIndex(of: ".")
        let hasExtension = dot.map { $0 != originalName.startIndex && $0 != originalName.index(before: originalName.endIndex) } ?? false
        var ext = hasExtension ? String(originalName[dot!...]) : ""
        if ext.utf8.count > 32 { ext = "" }
        let stem = hasExtension && !ext.isEmpty ? String(originalName[..<dot!]) : originalName
        let capacity = 255 - suffix.utf8.count - ext.utf8.count
        guard capacity > 0 else { throw KernelError.invalidInput }
        var trimmed = ""
        for character in stem {
            let part = String(character)
            if trimmed.utf8.count + part.utf8.count > capacity { break }
            trimmed += part
        }
        guard !trimmed.isEmpty else { throw KernelError.invalidInput }
        return trimmed + suffix + ext
    }
}

public struct RebuildConflictWork: Sendable {
    public let sequence: Int64
    public let operation: KernelOperation
    public let context: KernelPublicationContext
}

extension SyncKernelStore {
    /// A bounded restartable walk of committed conflict creates. Visibility and
    /// native acceptance remain separate checks in the catalog adapter.
    public func committedRebuildConflicts(afterSequence: Int64, limit: Int) throws -> [RebuildConflictWork] {
        guard afterSequence >= 0, (1...128).contains(limit) else { throw KernelError.invalidInput }
        let rows = try db.rows("SELECT sequence,payload FROM operations WHERE state='committed' AND sequence>? AND id LIKE 'rebuild-conflict-%' ORDER BY sequence LIMIT ?",
                               [.integer(afterSequence), .integer(Int64(limit))])
        return try rows.map { row in
            guard let sequence = row[0].flatMap(Int64.init), let raw = row[1] else { throw KernelError.schemaMismatch }
            let operation = try JSONDecoder().decode(KernelOperation.self, from: Data(raw.utf8))
            guard operation.id.hasPrefix("rebuild-conflict-"), let context = try publicationContext(operationID: operation.id),
                  context.rebuildConflict != nil else { throw KernelError.schemaMismatch }
            try context.validate(for: operation)
            return .init(sequence: sequence, operation: operation, context: context)
        }
    }
}
