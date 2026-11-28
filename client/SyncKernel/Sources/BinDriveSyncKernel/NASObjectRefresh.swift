import Foundation

/// Metadata transaction for an observed NAS change, separate from a request to
/// write business files. The original request and receipt survive lost replies.
public struct NASObjectRefresh: Codable, Equatable, Sendable {
    public let scope, client, operation, object_id, expected_revision, parent: String
    public let expected: NASObjectObservation
    public init(scope: String, client: String, operation: String, objectID: String,
                expectedRevision: String, parent: String, expected: NASObjectObservation) {
        self.scope = scope; self.client = client; self.operation = operation; object_id = objectID
        expected_revision = expectedRevision; self.parent = parent; self.expected = expected
    }
    public func wireData() throws -> Data {
        try expected.validate()
        guard [scope, client, operation, object_id].allSatisfy(NASObjectWire.token),
              KernelEncoding.validHash(expected_revision), expected.physical_id.map(KernelEncoding.validHash) == true,
              expected.path.isEmpty ? parent.isEmpty : NASObjectWire.token(parent) else { throw KernelError.invalidInput }
        return try NASObjectWire.join([("scope", NASObjectWire.value(scope)), ("client", NASObjectWire.value(client)),
            ("operation", NASObjectWire.value(operation)), ("object_id", NASObjectWire.value(object_id)),
            ("expected_revision", NASObjectWire.value(expected_revision)), ("parent", NASObjectWire.value(parent)), ("expected", expected.wire())])
    }
    public func requestDigest() throws -> String { KernelEncoding.hash(try wireData()) }
}

public struct NASObjectRefreshReceipt: Codable, Equatable, Sendable {
    public let sequence: Int64
    public let request: NASObjectRefresh
    public let request_digest: String
    public let before, after: [NASObjectRecord]

    public var updatesOnlyDirectoryTimes: Bool {
        before.count == 1 && after.count == 1 && before[0].parent == after[0].parent &&
            before[0].observation.isSameDirectoryIgnoringTimes(as: after[0].observation)
    }

    public func validate() throws {
        let digest = try request.requestDigest()
        guard sequence > 0, request_digest == digest, !before.isEmpty, before.count <= 10_000, before.count == after.count,
              Set(before.map(\.id)).count == before.count,
              before.map(\.id) == after.map(\.id),
              before.map(\.id) == before.map(\.id).sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }),
              let rootIndex = before.firstIndex(where: { $0.id == request.object_id }) else { throw KernelError.unverifiedReceipt }
        let oldRoot = before[rootIndex], newRoot = after[rootIndex]
        guard oldRoot.revision == request.expected_revision, newRoot.revision == digest, newRoot.parent == request.parent,
              newRoot.observation == request.expected.receiptFormat(of: oldRoot.observation),
              oldRoot.observation.kind == "directory" || before.count == 1,
              oldRoot.observation.path != newRoot.observation.path || before.count == 1 else { throw KernelError.unverifiedReceipt }
        for (old, new) in zip(before, after) {
            try old.observation.validate(); try new.observation.validate()
            guard old.client == request.client, new.client == old.client, !old.deleted, !new.deleted,
                  old.native_id == new.native_id,
                  old.id == NASObjectWire.remoteID(scope: request.scope, client: request.client, nativeID: old.native_id),
                  KernelEncoding.validHash(old.revision), old.observation.kind == new.observation.kind,
                  old.observation.device == new.observation.device, old.observation.inode == new.observation.inode,
                  new.observation.physical_id.map(KernelEncoding.validHash) == true else { throw KernelError.unverifiedReceipt }
            if let oldIdentity = old.observation.physical_id {
                guard oldIdentity == new.observation.physical_id else { throw KernelError.unverifiedReceipt }
            } else {
                let observation = new.observation
                let withoutIdentity = NASObjectObservation(path: observation.path, kind: observation.kind,
                    device: observation.device, inode: observation.inode, size: observation.size,
                    mtime_ns: observation.mtime_ns, ctime_ns: observation.ctime_ns, sha256: observation.sha256, md5: observation.md5)
                let pinnedScopeRoot = old.observation.path.isEmpty && observation.path.isEmpty && old.observation.kind == "directory" && observation.kind == "directory"
                    && old.observation.device == observation.device && old.observation.inode == observation.inode
                guard old.id == oldRoot.id, pinnedScopeRoot || old.observation == withoutIdentity else { throw KernelError.unverifiedReceipt }
            }
            if old.id != oldRoot.id {
                guard old.observation.path.hasPrefix(oldRoot.observation.path + "/"), old.parent == new.parent,
                      new.observation.path == newRoot.observation.path + old.observation.path.dropFirst(oldRoot.observation.path.count) else { throw KernelError.unverifiedReceipt }
                let revision = KernelEncoding.hash(try NASObjectWire.join([("refresh", NASObjectWire.value(digest)),
                    ("object", NASObjectWire.value(new.id)), ("observation", new.observation.wire())]))
                guard new.revision == revision else { throw KernelError.unverifiedReceipt }
            }
        }
    }
}

public struct NASObjectChangePage: Codable, Equatable, Sendable {
    public let after, next: Int64
    public let events: [NASObjectRefreshReceipt]
    public func validate(scope: String, client: String, after expectedAfter: Int64, limit: Int) throws {
        guard after == expectedAfter, after >= 0, (1...128).contains(limit), events.count <= limit,
              next == (events.last?.sequence ?? after) else { throw KernelError.unverifiedReceipt }
        var cursor = after
        for event in events {
            try event.validate()
            guard event.sequence > cursor, event.request.scope == scope, event.request.client == client else { throw KernelError.unverifiedReceipt }
            cursor = event.sequence
        }
    }
}
public protocol NASObjectRefreshTransport: Sendable {
    func refreshObject(_ request: NASObjectRefresh) async throws -> NASObjectRefreshReceipt
    func objectChanges(scope: String, client: String, after: Int64, limit: Int) async throws -> NASObjectChangePage
}
