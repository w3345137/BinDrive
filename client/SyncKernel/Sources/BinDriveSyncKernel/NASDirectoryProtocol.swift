import Foundation

/// Stable wire binding, persisted before sending. The NAS parent ID can differ
/// from the logical/published Mac parent ID; never infer it from a pathname.
public struct NASDirectoryRequest: Codable, Equatable, Sendable {
    public let scope, client, operation, parent, name, sourceIdentity, generation: String
    enum CodingKeys: String, CodingKey {
        case scope, client, operation, parent, name, generation
        case sourceIdentity = "source_identity"
    }
    public init(operation: KernelOperation, scope: String, clientID: String, remoteParentID: String) throws {
        try operation.validate()
        guard operation.action == .createDirectory, operation.contentSHA256 == nil,
              operation.captureID == nil, operation.expectedRemoteRevision == nil else { throw KernelError.invalidInput }
        self.scope = scope; client = clientID; self.operation = operation.id
        parent = remoteParentID; name = operation.name; sourceIdentity = operation.objectID; generation = operation.generation
        try validate()
    }
    private func validate() throws {
        guard [scope, client, operation, parent, sourceIdentity, generation].allSatisfy({
            KernelEncoding.validToken($0) && $0.utf8.count <= 256
        }), KernelEncoding.validToken(name), name.utf8.count <= 255,
        !name.contains("/"), ![".", "..", ".bindrive-system"].contains(name) else { throw KernelError.invalidInput }
    }
    /// Go encoding/json struct-field order and HTML escaping are part of the
    /// existing NAS request digest. Do not substitute sorted-key Swift JSON.
    public func wireData() throws -> Data {
        try validate()
        func quote(_ value: String) throws -> String {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.withoutEscapingSlashes]
            return String(decoding: try encoder.encode(value), as: UTF8.self)
                .replacingOccurrences(of: "<", with: "\\u003c")
                .replacingOccurrences(of: ">", with: "\\u003e")
                .replacingOccurrences(of: "&", with: "\\u0026")
                .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
                .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        }
        let fields = [("scope", scope), ("client", client), ("operation", operation), ("parent", parent),
                      ("name", name), ("source_identity", sourceIdentity), ("generation", generation),
                      ("content_sha256", ""), ("kind", "directory")]
        return Data(try ("{" + fields.map { try quote($0.0) + ":" + quote($0.1) }.joined(separator: ",") + "}").utf8)
    }
    public func requestDigest() throws -> String { KernelEncoding.hash(try wireData()) }
    public var remoteObjectID: String {
        "object-" + KernelEncoding.hash(Data((scope + "\0" + client + "\0" + sourceIdentity).utf8))
    }
}

public struct NASDirectoryReceipt: Codable, Equatable, Sendable {
    public let operation, requestDigest, objectID, revision, kind: String
    public let device, inode: UInt64
    enum CodingKeys: String, CodingKey {
        case operation, revision, kind, device, inode
        case requestDigest = "request_digest", objectID = "object_id"
    }
    public func validate(for request: NASDirectoryRequest) throws {
        guard operation == request.operation, requestDigest == (try request.requestDigest()),
              objectID == request.remoteObjectID, KernelEncoding.validHash(revision),
              kind == "directory", device > 0, inode > 0 else { throw KernelError.unverifiedReceipt }
    }
}

public protocol NASDirectoryTransport: Sendable {
    func createDirectory(_ request: NASDirectoryRequest) async throws -> NASDirectoryReceipt
    func directoryStatus(_ request: NASDirectoryRequest) async throws -> NASDirectoryReceipt
}

public enum NASDirectoryExecution {
    /// The supplied fence must verify exclusive ownership against the old
    /// engine and remain valid through execution. This package cannot itself
    /// fence an already-installed legacy binary; production wiring is gated.
    public static func run(_ lease: KernelLease, store: SyncKernelStore,
                           clientID: String, remoteParentID: String,
                           transport: any NASDirectoryTransport,
                           checkWriterFence: @Sendable () async throws -> Void) async throws {
        do {
            let request = try await store.bindDirectoryRequest(lease, clientID: clientID, remoteParentID: remoteParentID)
            try Task.checkCancellation()
            try await checkWriterFence()
            try await store.markSent(lease)
            let receipt = try await transport.createDirectory(request)
            try await commit(receipt, request: request, lease: lease, store: store)
        } catch {
            try? await store.requestFailed(lease)
            throw error
        }
    }
    /// Recovery uses the original persisted client/parent binding; configuration
    /// changes cannot silently redirect the unknown operation to another parent.
    public static func recover(_ lease: KernelLease, store: SyncKernelStore,
                               transport: any NASDirectoryTransport) async throws {
        do {
            let request = try await store.boundDirectoryRequest(lease)
            let receipt = try await transport.directoryStatus(request)
            try await commit(receipt, request: request, lease: lease, store: store)
        } catch {
            try? await store.requestFailed(lease)
            throw error
        }
    }
    private static func commit(_ receipt: NASDirectoryReceipt, request: NASDirectoryRequest,
                               lease: KernelLease, store: SyncKernelStore) async throws {
        try receipt.validate(for: request)
        let digest = try await store.requestDigest(lease.operation)
        try await store.confirmRemote(lease, evidence: .init(operationID: request.operation,
            requestDigest: digest, remoteID: receipt.objectID, revision: receipt.revision, contentSHA256: nil))
    }
}
