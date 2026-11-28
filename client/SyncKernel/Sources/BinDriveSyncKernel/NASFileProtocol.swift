import Foundation

/// A create-only request. Byte count is a local receipt constraint, excluded
/// from the established Go wire format. Updates require a separate protocol.
public struct NASFileRequest: Codable, Equatable, Sendable {
    public let scope, client, operation, parent, name, sourceIdentity, generation, contentSHA256: String
    public let byteCount: Int64
    public init(operation: KernelOperation, scope: String, clientID: String, remoteParentID: String, byteCount: Int64) throws {
        try operation.validate()
        guard operation.action == .uploadNew, operation.expectedRemoteRevision == nil,
              let hash = operation.contentSHA256 else { throw KernelError.invalidInput }
        self.scope = scope; client = clientID; self.operation = operation.id; parent = remoteParentID
        name = operation.name; sourceIdentity = operation.objectID; generation = operation.generation
        contentSHA256 = hash; self.byteCount = byteCount
        try validate()
    }
    private func validate() throws {
        guard [scope, client, operation, parent, sourceIdentity, generation].allSatisfy({
            KernelEncoding.validToken($0) && $0.utf8.count <= 256
        }), KernelEncoding.validToken(name), name.utf8.count <= 255,
        !name.contains("/"), ![".", "..", ".bindrive-system"].contains(name),
        KernelEncoding.validHash(contentSHA256), byteCount >= 0 else { throw KernelError.invalidInput }
    }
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
                      ("name", name), ("source_identity", sourceIdentity), ("generation", generation), ("content_sha256", contentSHA256)]
        return Data(try ("{" + fields.map { try quote($0.0) + ":" + quote($0.1) }.joined(separator: ",") + "}").utf8)
    }
    public func requestDigest() throws -> String { KernelEncoding.hash(try wireData()) }
    public var remoteObjectID: String {
        "object-" + KernelEncoding.hash(Data((scope + "\0" + client + "\0" + sourceIdentity).utf8))
    }
}

public struct NASFileReceipt: Codable, Equatable, Sendable {
    public let operation, requestDigest, objectID, revision, kind, sha256: String
    public let device, inode: UInt64
    public let size: Int64
    enum CodingKeys: String, CodingKey {
        case operation, revision, kind, sha256, device, inode, size
        case requestDigest = "request_digest", objectID = "object_id"
    }
    public func validate(for request: NASFileRequest) throws {
        guard operation == request.operation, requestDigest == (try request.requestDigest()),
              objectID == request.remoteObjectID, KernelEncoding.validHash(revision), kind == "file",
              device > 0, inode > 0, size == request.byteCount, sha256 == request.contentSHA256 else {
            throw KernelError.unverifiedReceipt
        }
    }
}

public protocol NASFileTransport: Sendable {
    func createFile(_ request: NASFileRequest, snapshot: NASFileSnapshot) async throws -> NASFileReceipt
    func fileStatus(_ request: NASFileRequest) async throws -> NASFileReceipt
}

public enum NASFileExecution {
    public static func run(_ lease: KernelLease, store: SyncKernelStore, clientID: String, remoteParentID: String,
                           captureID: String, protectedBody: URL, transport: any NASFileTransport,
                           checkWriterFence: @Sendable () async throws -> Void) async throws {
        do {
            guard lease.operation.captureID == captureID, let hash = lease.operation.contentSHA256,
                  lease.operation.action == .uploadNew else { throw KernelError.invalidInput }
            let snapshot = try NASFileSnapshot(protectedBody: protectedBody, expectedSHA256: hash)
            let request = try await store.bindFileRequest(lease, clientID: clientID, remoteParentID: remoteParentID, byteCount: snapshot.byteCount)
            try Task.checkCancellation()
            // Caller must hold its writer permit until this async call returns.
            try await checkWriterFence()
            try await store.markSent(lease)
            let receipt = try await transport.createFile(request, snapshot: snapshot)
            try await commit(receipt, request: request, lease: lease, store: store)
        } catch {
            try? await store.requestFailed(lease)
            throw error
        }
    }
    public static func recover(_ lease: KernelLease, store: SyncKernelStore, transport: any NASFileTransport) async throws {
        do {
            let request = try await store.boundFileRequest(lease)
            let receipt = try await transport.fileStatus(request)
            try await commit(receipt, request: request, lease: lease, store: store)
        } catch {
            try? await store.requestFailed(lease)
            throw error
        }
    }
    private static func commit(_ receipt: NASFileReceipt, request: NASFileRequest, lease: KernelLease, store: SyncKernelStore) async throws {
        try receipt.validate(for: request)
        let digest = try await store.requestDigest(lease.operation)
        try await store.confirmRemote(lease, evidence: .init(operationID: request.operation, requestDigest: digest,
            remoteID: receipt.objectID, revision: receipt.revision, contentSHA256: receipt.sha256))
    }
}
