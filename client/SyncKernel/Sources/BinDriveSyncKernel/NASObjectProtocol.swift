import Foundation

public struct NASObjectObservation: Codable, Equatable, Sendable {
    public let path, kind: String
    public let device, inode: UInt64
    public let size, mtime_ns, ctime_ns: Int64
    public let sha256, md5: String
    public let physical_id: String?
    public let digest_version: Int?
    public init(path: String, kind: String, device: UInt64, inode: UInt64, size: Int64,
                mtime_ns: Int64, ctime_ns: Int64, sha256: String, md5: String, physical_id: String? = nil, digest_version: Int? = nil) {
        self.path = path; self.kind = kind; self.device = device; self.inode = inode; self.size = size
        self.mtime_ns = mtime_ns; self.ctime_ns = ctime_ns; self.sha256 = sha256; self.md5 = md5; self.physical_id = physical_id; self.digest_version = digest_version
    }
    /// Exact old-path evidence comparison when replaying an import made before
    /// physical_id existed. Absence of the old field never proves a move.
    public func matchesHistoricalObservation(_ expected: NASObjectObservation) -> Bool {
        guard expected.physical_id == nil else { return self == expected }
        return NASObjectObservation(path: path, kind: kind, device: device, inode: inode, size: size,
            mtime_ns: mtime_ns, ctime_ns: ctime_ns, sha256: sha256, md5: md5) == expected
    }
    /// Adding or removing a child changes the parent directory's timestamps.
    /// The authenticated object head and the children's own events establish
    /// revisions; a timestamp hint alone must not create a new directory head.
    public func isSameDirectoryIgnoringTimes(as other: Self) -> Bool {
        kind == "directory" && other.kind == kind && path == other.path
            && device == other.device && inode == other.inode
            && physical_id.map(KernelEncoding.validHash) == true && physical_id == other.physical_id
            && size == 0 && other.size == 0 && sha256.isEmpty && other.sha256.isEmpty
            && md5.isEmpty && other.md5.isEmpty
    }
    public var usesSHA256Receipt: Bool {
        digest_version == 2 && kind == "file" && md5.isEmpty && physical_id.map(KernelEncoding.validHash) == true && KernelEncoding.validHash(sha256)
    }
    public func receiptFormat(of previous: Self) -> Self {
        guard previous.usesSHA256Receipt, kind == "file" else { return self }
        return Self(path: path, kind: kind, device: device, inode: inode, size: size,
                    mtime_ns: mtime_ns, ctime_ns: ctime_ns, sha256: sha256, md5: "",
                    physical_id: physical_id, digest_version: 2)
    }
    public var legacyMD5: String? { kind == "file" && digest_version == nil ? md5 : nil }
    public func matchesBody(sha256: String, size: Int64, md5: String) -> Bool {
        self.kind == "file" && self.sha256 == sha256 && self.size == size &&
            (usesSHA256Receipt || (digest_version == nil && self.md5 == md5 && KernelNativePayload.validMD5(md5)))
    }
    func validate() throws {
        guard path.isEmpty || KernelEncoding.validPath(path), device > 0, inode > 0, size >= 0 else { throw KernelError.invalidInput }
        if let physical_id { guard KernelEncoding.validHash(physical_id) else { throw KernelError.invalidInput } }
        if kind == "file" {
            guard !path.isEmpty, KernelEncoding.validHash(sha256), usesSHA256Receipt || (digest_version == nil && KernelNativePayload.validMD5(md5)) else { throw KernelError.invalidInput }
        } else {
            guard digest_version == nil, kind == "directory", size == 0, sha256.isEmpty, md5.isEmpty else { throw KernelError.invalidInput }
        }
    }
    func wire() throws -> Data {
        var fields: [(String, Data)] = try [("path", NASObjectWire.value(path)), ("kind", NASObjectWire.value(kind)),
            ("device", NASObjectWire.value(device)), ("inode", NASObjectWire.value(inode)), ("size", NASObjectWire.value(size)),
            ("mtime_ns", NASObjectWire.value(mtime_ns)), ("ctime_ns", NASObjectWire.value(ctime_ns)),
            ("sha256", NASObjectWire.value(sha256)), ("md5", NASObjectWire.value(md5))]
        if let physical_id { fields.append(("physical_id", try NASObjectWire.value(physical_id))) }
        if let digest_version { fields.append(("digest_version", try NASObjectWire.value(digest_version))) }
        return try NASObjectWire.join(fields)
    }
}
public struct NASObjectRecord: Codable, Equatable, Sendable {
    public let id, client, native_id, parent, revision: String
    public let observation: NASObjectObservation
    public let deleted: Bool
    public func validateReference(scope: String, client: String, objectID: String) throws {
        guard self.client == client, id == objectID,
              id == NASObjectWire.remoteID(scope: scope, client: client, nativeID: native_id),
              NASObjectWire.token(native_id), KernelEncoding.validHash(revision),
              observation.path.isEmpty ? parent.isEmpty : NASObjectWire.token(parent) else { throw KernelError.unverifiedReceipt }
        try observation.validate()
    }
}
/// Old published full-version proof (upload receipt or native callback base),
/// distinct from the current protected local
/// generation. MD5 is retained as legacy evidence; it is not represented as a
/// historical SHA-256 or as an independently retained old body.
public struct NASLegacyFileBaseline: Codable, Equatable, Sendable {
    public let scope, native_id, generation, etag, ctag: String
    public let size: Int64
    public let md5, receipt_digest: String
    public init(scope: String, nativeID: String, generation: String, eTag: String, cTag: String,
                size: Int64, md5: String, receiptDigest: String) {
        self.scope = scope; native_id = nativeID; self.generation = generation; etag = eTag; ctag = cTag
        self.size = size; self.md5 = md5; receipt_digest = receiptDigest
    }
    func validate(for request: NASBaselineImport) throws {
        let observation = request.expected
        let seconds = observation.mtime_ns / 1_000_000_000 - (observation.mtime_ns < 0 && observation.mtime_ns % 1_000_000_000 != 0 ? 1 : 0)
        let version = "nas-\(seconds)-\(observation.size)"
        guard request.local_presence == "materialized", observation.kind == "file",
              KernelEncoding.validHash(request.local_sha256), request.local_sha256 != observation.sha256,
              scope == request.scope, native_id == request.native_id, KernelEncoding.validToken(generation), generation != request.local_generation,
              etag == version, ctag == version, size == observation.size, md5 == observation.md5,
              KernelEncoding.validHash(receipt_digest) else { throw KernelError.conflict }
    }
    func wire() throws -> Data {
        try NASObjectWire.join([("scope", NASObjectWire.value(scope)), ("native_id", NASObjectWire.value(native_id)),
            ("generation", NASObjectWire.value(generation)), ("etag", NASObjectWire.value(etag)), ("ctag", NASObjectWire.value(ctag)),
            ("size", NASObjectWire.value(size)), ("md5", NASObjectWire.value(md5)), ("receipt_digest", NASObjectWire.value(receipt_digest))])
    }
}

public struct NASBaselineImport: Codable, Equatable, Sendable {
    public let scope, client, decision, native_id, parent, local_generation, local_presence, local_sha256, evidence_digest: String
    public let expected: NASObjectObservation
    public let legacy_base: NASLegacyFileBaseline?
    public let expected_revision: String?
    public init(scope: String, client: String, decision: String, nativeID: String, parent: String,
                localGeneration: String, localPresence: String, localSHA256: String, evidenceDigest: String, expected: NASObjectObservation,
                legacyBase: NASLegacyFileBaseline? = nil, expectedRevision: String? = nil) {
        self.scope = scope; self.client = client; self.decision = decision; native_id = nativeID; self.parent = parent
        local_generation = localGeneration; local_presence = localPresence; local_sha256 = localSHA256; evidence_digest = evidenceDigest; self.expected = expected; legacy_base = legacyBase
        expected_revision = expectedRevision
    }
    public var remoteID: String { NASObjectWire.remoteID(scope: scope, client: client, nativeID: native_id) }
    func usingDecision(_ decision: String) -> NASBaselineImport {
        .init(scope: scope, client: client, decision: decision, nativeID: native_id, parent: parent,
              localGeneration: local_generation, localPresence: local_presence, localSHA256: local_sha256,
              evidenceDigest: evidence_digest, expected: expected, legacyBase: legacy_base, expectedRevision: expected_revision)
    }
    public func wireData() throws -> Data {
        try expected.validate()
        if let expected_revision {
            guard KernelEncoding.validHash(expected_revision), legacy_base == nil else { throw KernelError.invalidInput }
        }
        guard [scope, client, decision, native_id, local_generation].allSatisfy(NASObjectWire.token),
              KernelEncoding.validHash(evidence_digest), ["materialized", "placeholder", "absent"].contains(local_presence),
              expected.path.isEmpty ? parent.isEmpty : NASObjectWire.token(parent) else { throw KernelError.invalidInput }
        if local_presence == "absent" {
            guard !expected.path.isEmpty, expected.physical_id.map(KernelEncoding.validHash) == true,
                  local_sha256.isEmpty, legacy_base == nil, expected_revision == nil else { throw KernelError.invalidInput }
        }
        if let legacy_base { try legacy_base.validate(for: self) }
        else if expected.kind == "file", local_presence == "materialized" {
            guard local_sha256 == expected.sha256 else { throw KernelError.conflict }
        } else if !local_sha256.isEmpty { throw KernelError.invalidInput }
        var fields: [(String, Data)] = try [("scope", NASObjectWire.value(scope)), ("client", NASObjectWire.value(client)),
            ("decision", NASObjectWire.value(decision)), ("native_id", NASObjectWire.value(native_id)), ("parent", NASObjectWire.value(parent)),
            ("local_generation", NASObjectWire.value(local_generation)), ("local_presence", NASObjectWire.value(local_presence)),
            ("local_sha256", NASObjectWire.value(local_sha256)), ("evidence_digest", NASObjectWire.value(evidence_digest)), ("expected", expected.wire())]
        if let legacy_base { fields.append(("legacy_base", try legacy_base.wire())) }
        if let expected_revision { fields.append(("expected_revision", try NASObjectWire.value(expected_revision))) }
        return try NASObjectWire.join(fields)
    }
    public func requestDigest() throws -> String { KernelEncoding.hash(try wireData()) }
}
public struct NASBaselineReceipt: Codable, Equatable, Sendable {
    public let decision, request_digest: String
    public let object: NASObjectRecord
    public func validate(for request: NASBaselineImport) throws {
        let digest = try request.requestDigest()
        guard decision == request.decision, request_digest == digest, object.revision == (request.expected_revision ?? digest), !object.deleted,
              object.id == request.remoteID, object.client == request.client, object.native_id == request.native_id,
              object.parent == request.parent, object.observation == request.expected else { throw KernelError.unverifiedReceipt }
    }
}

public struct NASBaselineObservationRequest: Codable, Sendable {
    public let path, kind: String
    public let device, inode: UInt64
    public let size, mtime_ns, ctime_ns: Int64
    public let object_id, revision: String?

    public init(entry: PreparedNamespaceEntry, record: NASObjectRecord? = nil) {
        path = entry.path
        kind = entry.kind
        device = entry.metadata.device
        inode = entry.metadata.inode
        size = kind == "directory" ? 0 : entry.metadata.size
        let current = record.flatMap { entry.matchesIssuedTakeover($0) ? $0.observation : nil }
        mtime_ns = current?.mtime_ns ?? entry.metadata.mtime_ns
        ctime_ns = current?.ctime_ns ?? entry.metadata.ctime_ns
        object_id = record?.id
        revision = record?.revision
    }
}

public struct NASBaselineObservationResult: Codable, Equatable, Sendable {
    public let path: String
    public let observation: NASObjectObservation?
    public let record: NASObjectRecord?
    public let seal, code: String?

    public func validate(for request: NASBaselineObservationRequest, scope: String, client: String) throws {
        guard path.utf8.elementsEqual(request.path.utf8) else { throw KernelError.unverifiedReceipt }
        if let code {
            guard Self.failureCodes.contains(code), observation == nil, record == nil, seal == nil else { throw KernelError.unverifiedReceipt }
            return
        }
        guard let observation, let seal, KernelEncoding.validHash(seal),
              observation.path.utf8.elementsEqual(request.path.utf8), observation.kind == request.kind,
              observation.device == request.device, observation.inode == request.inode,
              observation.kind == "directory" || (observation.size == request.size && observation.mtime_ns == request.mtime_ns
                                                    && observation.ctime_ns == request.ctime_ns) else { throw KernelError.unverifiedReceipt }
        try observation.validate()
        if let id = request.object_id, let record {
            try record.validateReference(scope: scope, client: client, objectID: id)
            guard record.revision == request.revision, record.observation == observation, !record.deleted else { throw KernelError.unverifiedReceipt }
        } else if request.object_id != nil || record != nil {
            throw KernelError.unverifiedReceipt
        }
    }

    static let failureCodes: Set<String> = ["held", "pending", "review", "retry", "scope"]
}

public struct NASBaselineSubmission: Codable, Sendable {
    public let request: NASBaselineImport
    public let seal: String
    public let require_seal: Bool?
    public init(request: NASBaselineImport, seal: String, requireSeal: Bool = false) {
        self.request = request; self.seal = seal; require_seal = requireSeal ? true : nil
    }
}

public struct NASBaselineBatchResult: Codable, Sendable {
    public let decision: String
    public let receipt: NASBaselineReceipt?
    public let code: String?

    public func validate(for submission: NASBaselineSubmission) throws {
        guard decision == submission.request.decision else { throw KernelError.unverifiedReceipt }
        if let receipt, code == nil {
            try receipt.validate(for: submission.request)
        } else {
            guard receipt == nil, let code, NASBaselineObservationResult.failureCodes.contains(code) else { throw KernelError.unverifiedReceipt }
        }
    }
}
public struct NASObjectMutation: Codable, Equatable, Sendable {
    public let scope, client, operation, action, native_id, object_id, expected_revision, parent, name, sha256: String
    public let size: Int64
    public let expected_tree_digest: String?
    public let mtime_ns: Int64?
    public init(scope: String, client: String, operation: String, action: String, nativeID: String,
                expectedRevision: String, parent: String, name: String, sha256: String = "", size: Int64 = 0, expectedTreeDigest: String? = nil, mtimeNS: Int64? = nil) {
        self.scope = scope; self.client = client; self.operation = operation; self.action = action; native_id = nativeID
        object_id = NASObjectWire.remoteID(scope: scope, client: client, nativeID: nativeID)
        expected_revision = expectedRevision; self.parent = parent; self.name = name; self.sha256 = sha256; self.size = size; expected_tree_digest = expectedTreeDigest; mtime_ns = mtimeNS
    }
    fileprivate var movesToTrash: Bool { action == "delete" || action == "trash" }
    public func wireData() throws -> Data {
        guard [scope, client, operation, native_id].allSatisfy(NASObjectWire.token), size >= 0,
              object_id == NASObjectWire.remoteID(scope: scope, client: client, nativeID: native_id),
              ["create-file", "create-directory", "replace", "move", "delete", "trash", "restore-trash", "set-mtime"].contains(action),
              (action == "set-mtime") == (mtime_ns != nil) else { throw KernelError.invalidInput }
        if let expected_tree_digest { guard movesToTrash, KernelEncoding.validHash(expected_tree_digest) else { throw KernelError.invalidInput } }
        if action.hasPrefix("create-") { guard expected_revision.isEmpty else { throw KernelError.invalidInput } }
        else { guard KernelEncoding.validHash(expected_revision) else { throw KernelError.invalidInput } }
        if movesToTrash { guard parent.isEmpty, name.isEmpty else { throw KernelError.invalidInput } }
        else { guard NASObjectWire.token(parent), KernelEncoding.validPath(name), !name.contains("/"), name != ".bindrive-system", name.utf8.count <= 255 else { throw KernelError.invalidInput } }
        if ["replace", "create-file"].contains(action) { guard KernelEncoding.validHash(sha256) else { throw KernelError.invalidInput } }
        else { guard sha256.isEmpty, size == 0 else { throw KernelError.invalidInput } }
        var fields: [(String, Data)] = try [("scope", NASObjectWire.value(scope)), ("client", NASObjectWire.value(client)),
            ("operation", NASObjectWire.value(operation)), ("action", NASObjectWire.value(action)), ("native_id", NASObjectWire.value(native_id)),
            ("object_id", NASObjectWire.value(object_id)), ("expected_revision", NASObjectWire.value(expected_revision)), ("parent", NASObjectWire.value(parent)),
            ("name", NASObjectWire.value(name)), ("sha256", NASObjectWire.value(sha256)), ("size", NASObjectWire.value(size))]
        if let expected_tree_digest { fields.append(("expected_tree_digest", try NASObjectWire.value(expected_tree_digest))) }
        if let mtime_ns { fields.append(("mtime_ns", try NASObjectWire.value(mtime_ns))) }
        return try NASObjectWire.join(fields)
    }
    public func requestDigest() throws -> String { KernelEncoding.hash(try wireData()) }
}
public struct NASObjectMutationReceipt: Codable, Equatable, Sendable {
    public let operation, request_digest: String
    public let object: NASObjectRecord
    /// Validate the NAS commit against the Mac's frozen, pre-delete tree.
    /// This performs no mutation and can be used before admitting an external commit.
    public func validateDirectoryDeletion(for request: NASObjectMutation, prior: [NASObjectRecord]) throws {
        try validate(for: request)
        guard request.action == "delete", let root = prior.first(where: { $0.id == request.object_id }),
              root.revision == request.expected_revision, object.parent == root.parent,
              object.observation.kind == "directory", object.observation.path == root.observation.path,
              object.observation.device == root.observation.device, object.observation.inode == root.observation.inode,
              root.observation.physical_id == nil || object.observation.physical_id == root.observation.physical_id,
              try NASObjectTreeDigest.digest(root: root, records: prior) == request.expected_tree_digest else {
            throw KernelError.unverifiedReceipt
        }
        let byID = Dictionary(uniqueKeysWithValues: prior.map { ($0.id, $0) })
        for record in prior {
            try record.validateReference(scope: request.scope, client: request.client, objectID: record.id)
            if record.id != root.id {
                guard let parent = byID[record.parent], parent.observation.kind == "directory",
                      parent.observation.path == (record.observation.path as NSString).deletingLastPathComponent else {
                    throw KernelError.unverifiedReceipt
                }
            }
        }
    }

    public func validate(for request: NASObjectMutation) throws {
        let digest = try request.requestDigest()
        try object.observation.validate()
        guard operation == request.operation, request_digest == digest, object.revision == digest,
              object.id == request.object_id, object.native_id == request.native_id, object.client == request.client,
              object.deleted == request.movesToTrash else { throw KernelError.unverifiedReceipt }
        if !request.movesToTrash {
            guard object.parent == request.parent, (object.observation.path as NSString).lastPathComponent == request.name else { throw KernelError.unverifiedReceipt }
        }
        if request.action == "replace" || request.action == "create-file" {
            guard object.observation.kind == "file", object.observation.sha256 == request.sha256, object.observation.size == request.size else { throw KernelError.unverifiedReceipt }
        }
        if request.action == "create-directory", object.observation.kind != "directory" { throw KernelError.unverifiedReceipt }
        if request.action == "set-mtime" {
            guard object.observation.kind == "file", object.observation.mtime_ns == request.mtime_ns else { throw KernelError.unverifiedReceipt }
        }
    }
}
public struct NASObjectMutationStatus: Codable, Equatable, Sendable {
    public let state: String
    public let receipt: NASObjectMutationReceipt?
    /// Supplied only by the authenticated status endpoint's explicit
    /// unknown-operation reply, never inferred from a directory listing.
    public static let absent = Self(state: "absent", receipt: nil)
    public var confirmsNoDeleteApplied: Bool {
        receipt == nil && (state == "absent" || state == "cancelled")
    }
}
public protocol NASObjectTransport: Sendable {
    func objectRecord(scope: String, client: String, objectID: String) async throws -> NASObjectRecord
    func observeObject(scope: String, client: String, path: String) async throws -> NASObjectObservation
    func importBaseline(_ request: NASBaselineImport) async throws -> NASBaselineReceipt
    func observeBaselineBatch(scope: String, client: String, requests: [NASBaselineObservationRequest]) async throws -> [NASBaselineObservationResult]
    func importBaselineBatch(scope: String, client: String, submissions: [NASBaselineSubmission]) async throws -> [NASBaselineBatchResult]
    func applyObjectMutation(_ request: NASObjectMutation, snapshot: NASFileSnapshot?) async throws -> NASObjectMutationReceipt
    func applyObjectMutation(_ request: NASObjectMutation, snapshot: NASFileSnapshot?,
                             progress: (@Sendable (Int64) -> Void)?) async throws -> NASObjectMutationReceipt
    func objectMutationStatus(_ request: NASObjectMutation) async throws -> NASObjectMutationStatus
}
extension NASObjectTransport {
    public func objectRecord(scope: String, client: String, objectID: String) async throws -> NASObjectRecord { throw KernelError.notReady }
    public func observeBaselineBatch(scope: String, client: String, requests: [NASBaselineObservationRequest]) async throws -> [NASBaselineObservationResult] { throw KernelError.notReady }
    public func importBaselineBatch(scope: String, client: String, submissions: [NASBaselineSubmission]) async throws -> [NASBaselineBatchResult] { throw KernelError.notReady }
    public func applyObjectMutation(_ request: NASObjectMutation, snapshot: NASFileSnapshot?,
                                    progress: (@Sendable (Int64) -> Void)?) async throws -> NASObjectMutationReceipt {
        try await applyObjectMutation(request, snapshot: snapshot)
    }
}
public enum NASObjectTreeDigest {
    /// Supply the complete common-baseline subtree, not a fresh remote listing
    /// that could silently include a NAS file the Mac has never observed.
    public static func digest(root: NASObjectRecord, records: [NASObjectRecord]) throws -> String {
        guard root.observation.kind == "directory", !root.deleted, !root.observation.path.isEmpty,
              Set(records.map(\.id)).count == records.count, records.contains(root),
              records.allSatisfy({ !$0.deleted && $0.client == root.client && ($0.id == root.id || $0.observation.path.hasPrefix(root.observation.path + "/")) }) else { throw KernelError.invalidInput }
        let entries = try records.sorted { $0.observation.path.utf8.lexicographicallyPrecedes($1.observation.path.utf8) }.map { record in
            try NASObjectWire.join([("id", NASObjectWire.value(record.id)), ("revision", NASObjectWire.value(record.revision)), ("path", NASObjectWire.value(record.observation.path))])
        }
        var data = Data("[".utf8)
        for (index, entry) in entries.enumerated() { if index > 0 { data.append(Data(",".utf8)) }; data.append(entry) }
        data.append(Data("]".utf8)); return KernelEncoding.hash(data)
    }
}

enum NASObjectWire {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
    static func token(_ value: String) -> Bool { KernelEncoding.validToken(value) && value.utf8.count <= 256 && !value.contains("\n") && !value.contains("\r") }
    static func remoteID(scope: String, client: String, nativeID: String) -> String { "object-" + KernelEncoding.hash(Data((scope + "\0" + client + "\0" + nativeID).utf8)) }

    /// Single-pass Go-compatible JSON string encoding matching
    /// `JSONEncoder(.withoutEscapingSlashes)` plus HTML/line-separator escapes
    /// without allocating a `JSONEncoder` or running `NSString` replacements.
    static func value(_ string: String) throws -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(string.utf8.count + 2)
        bytes.append(0x22) // "
        let utf8 = string.utf8
        var index = utf8.startIndex
        while index < utf8.endIndex {
            let b = utf8[index]
            if b < 0x80 {
                switch b {
                case 0x22: bytes.append(0x5C); bytes.append(0x22) // \"
                case 0x5C: bytes.append(0x5C); bytes.append(0x5C) // \\
                case 0x08: bytes.append(0x5C); bytes.append(0x62) // \b
                case 0x09: bytes.append(0x5C); bytes.append(0x74) // \t
                case 0x0A: bytes.append(0x5C); bytes.append(0x6E) // \n
                case 0x0C: bytes.append(0x5C); bytes.append(0x66) // \f
                case 0x0D: bytes.append(0x5C); bytes.append(0x72) // \r
                case 0x3C: bytes.append(contentsOf: [0x5C, 0x75, 0x30, 0x30, 0x33, 0x63]) // \u003c
                case 0x3E: bytes.append(contentsOf: [0x5C, 0x75, 0x30, 0x30, 0x33, 0x65]) // \u003e
                case 0x26: bytes.append(contentsOf: [0x5C, 0x75, 0x30, 0x30, 0x32, 0x36]) // \u0026
                case 0x00..<0x20:
                    bytes.append(contentsOf: [0x5C, 0x75, 0x30, 0x30, hexDigits[Int(b >> 4)], hexDigits[Int(b & 0x0F)]])
                default:
                    bytes.append(b)
                }
                index = utf8.index(after: index)
            } else if b == 0xE2 {
                // U+2028 = E2 80 A8, U+2029 = E2 80 A9
                let i1 = utf8.index(after: index)
                if i1 < utf8.endIndex, utf8[i1] == 0x80 {
                    let i2 = utf8.index(after: i1)
                    if i2 < utf8.endIndex {
                        let b2 = utf8[i2]
                        if b2 == 0xA8 {
                            bytes.append(contentsOf: [0x5C, 0x75, 0x32, 0x30, 0x32, 0x38]) // \u2028
                            index = utf8.index(after: i2)
                            continue
                        } else if b2 == 0xA9 {
                            bytes.append(contentsOf: [0x5C, 0x75, 0x32, 0x30, 0x32, 0x39]) // \u2029
                            index = utf8.index(after: i2)
                            continue
                        }
                    }
                }
                bytes.append(b)
                index = i1
            } else {
                bytes.append(b)
                index = utf8.index(after: index)
            }
        }
        bytes.append(0x22) // "
        return Data(bytes)
    }

    static func value(_ number: Int64) throws -> Data { Data(String(number).utf8) }
    static func value(_ number: UInt64) throws -> Data { Data(String(number).utf8) }
    static func value(_ number: Int) throws -> Data { Data(String(number).utf8) }
    static func value(_ flag: Bool) throws -> Data { flag ? Data("true".utf8) : Data("false".utf8) }

    static func value<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.withoutEscapingSlashes]
        let string = String(decoding: try encoder.encode(value), as: UTF8.self)
            .replacingOccurrences(of: "<", with: "\\u003c").replacingOccurrences(of: ">", with: "\\u003e").replacingOccurrences(of: "&", with: "\\u0026")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        return Data(string.utf8)
    }
    static func join(_ fields: [(String, Data)]) throws -> Data {
        var total = 2
        for (key, val) in fields { total += key.utf8.count + val.count + 4 }
        var result = Data(capacity: total)
        result.append(0x7B) // {
        for (index, field) in fields.enumerated() {
            if index != 0 { result.append(0x2C) } // ,
            result.append(try value(field.0))
            result.append(0x3A) // :
            result.append(field.1)
        }
        result.append(0x7D) // }
        return result
    }
}

public protocol NASObjectContentTransport: Sendable {
    func downloadObject(_ expected: NASObjectRecord, scope: String, client: String, to destination: URL) async throws -> NASObjectRecord
}
