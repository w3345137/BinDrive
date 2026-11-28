import Foundation

/// Current metadata only. Neither pathname nor inode is a remote logical ID;
/// no content hash, version, common baseline or deletion permission is implied.
public struct NASInventoryEntry: Codable, Equatable, Sendable {
    public let name, kind: String
    public let device, inode: UInt64
    public let size, mtime_ns, ctime_ns: Int64
    public let links: UInt64
    func validate() throws {
        guard KernelEncoding.validToken(name), !name.contains("/"), name != ".", name != "..",
              ["file", "directory", "symlink", "hardlink", "mount", "excluded", "unsupported"].contains(kind),
              device > 0, inode > 0, size >= 0, links > 0 else { throw KernelError.unverifiedReceipt }
    }
    func wire() throws -> Data {
        try NASObjectWire.join([("name", NASObjectWire.value(name)), ("kind", NASObjectWire.value(kind)),
            ("device", NASObjectWire.value(device)), ("inode", NASObjectWire.value(inode)), ("size", NASObjectWire.value(size)),
            ("mtime_ns", NASObjectWire.value(mtime_ns)), ("ctime_ns", NASObjectWire.value(ctime_ns)), ("links", NASObjectWire.value(links))])
    }
}
public struct NASDirectoryInventoryPage: Codable, Equatable, Sendable {
    public let path: String
    public let directory: NASObjectObservation
    public let snapshot: String
    public let offset, total: Int
    public let entries: [NASInventoryEntry]
    public let next: Int

    public func validate(path expectedPath: String, snapshot expectedSnapshot: String, offset expectedOffset: Int, limit: Int) throws {
        try directory.validate()
        guard path == expectedPath, directory.path == path, directory.kind == "directory",
              KernelEncoding.validHash(snapshot), expectedSnapshot.isEmpty || expectedSnapshot == snapshot,
              offset == expectedOffset, offset >= 0, total >= offset, total <= 100_000,
              (1...512).contains(limit), entries.count <= limit, entries.count == min(limit, total - offset),
              next == (offset + entries.count == total ? -1 : offset + entries.count),
              offset == 0 || offset < total else { throw KernelError.unverifiedReceipt }
        var last: String?
        for entry in entries {
            try entry.validate()
            guard last.map({ $0.utf8.lexicographicallyPrecedes(entry.name.utf8) }) ?? true else { throw KernelError.unverifiedReceipt }
            last = entry.name
        }
    }
}
public protocol NASDirectoryInventoryTransport: Sendable {
    func inventoryDirectory(scope: String, client: String, path: String, snapshot: String, offset: Int, limit: Int) async throws -> NASDirectoryInventoryPage
}

public struct NASDirectoryManifest: Codable, Equatable, Sendable {
    public let path: String
    public let directory: NASObjectObservation
    public let entries: [NASInventoryEntry]
    public let snapshot: String

    /// A failed/mixed/truncated enumeration never returns a manifest. The
    /// caller may checkpoint completed directories, not a partially seen tree.
    public static func read(scope: String, client: String, path: String, limit: Int = 512,
                            transport: any NASDirectoryInventoryTransport) async throws -> Self {
        guard path.isEmpty || KernelEncoding.validPath(path), (1...512).contains(limit) else { throw KernelError.invalidInput }
        var offset = 0, snapshot = "", entries: [NASInventoryEntry] = []
        var directory: NASObjectObservation?, total: Int?
        repeat {
            try Task.checkCancellation()
            let page = try await transport.inventoryDirectory(scope: scope, client: client, path: path, snapshot: snapshot, offset: offset, limit: limit)
            try page.validate(path: path, snapshot: snapshot, offset: offset, limit: limit)
            if let directory { guard directory == page.directory, total == page.total else { throw KernelError.conflict } }
            if let last = entries.last, let first = page.entries.first {
                guard last.name.utf8.lexicographicallyPrecedes(first.name.utf8) else { throw KernelError.unverifiedReceipt }
            }
            directory = page.directory; total = page.total; snapshot = page.snapshot
            entries.append(contentsOf: page.entries); offset = page.next
        } while offset != -1
        guard let directory, entries.count == total else { throw KernelError.unverifiedReceipt }
        let manifest = Self(path: path, directory: directory, entries: entries, snapshot: snapshot)
        guard try manifest.digest() == snapshot else { throw KernelError.unverifiedReceipt }
        return manifest
    }

    public func digest() throws -> String {
        var array = Data("[".utf8)
        for (index, entry) in entries.enumerated() { if index > 0 { array.append(Data(",".utf8)) }; array.append(try entry.wire()) }
        array.append(Data("]".utf8))
        return KernelEncoding.hash(try NASObjectWire.join([("path", NASObjectWire.value(path)), ("directory", directory.wire()), ("entries", array)]))
    }

    /// Prove that a descendant path cannot exist because its first component
    /// is absent from this complete, versioned directory listing. The caller
    /// must supply an independently catalog-bound ancestor observation and
    /// must re-observe the manifest before any action; this proof grants no
    /// authority to remove an item or acknowledge a File Provider request.
    public static func readMissingDescendantProof(scope: String, client: String, ancestorPath: String, targetPath: String,
                                                  expectedAncestor: NASObjectObservation,
                                                  transport: any NASDirectoryInventoryTransport) async throws -> NASMissingDescendantProof? {
        let manifest = try await read(scope: scope, client: client, path: ancestorPath, transport: transport)
        return try manifest.missingDescendantProof(path: targetPath, expectedAncestor: expectedAncestor)
    }

    func missingDescendantProof(path target: String, expectedAncestor: NASObjectObservation) throws -> NASMissingDescendantProof? {
        try directory.validate()
        try expectedAncestor.validate()
        guard (path.isEmpty || KernelEncoding.validPath(path)), KernelEncoding.validPath(target),
              directory.kind == "directory", expectedAncestor.kind == "directory",
              directory.path.utf8.elementsEqual(path.utf8), expectedAncestor.path.utf8.elementsEqual(path.utf8),
              directory.device == expectedAncestor.device, directory.inode == expectedAncestor.inode,
              directory.mtime_ns == expectedAncestor.mtime_ns, directory.ctime_ns == expectedAncestor.ctime_ns,
              entries.count <= 100_000, KernelEncoding.validHash(snapshot), try digest() == snapshot else { throw KernelError.unverifiedReceipt }
        var last: String?
        for entry in entries {
            try entry.validate()
            guard last.map({ $0.utf8.lexicographicallyPrecedes(entry.name.utf8) }) ?? true else { throw KernelError.unverifiedReceipt }
            last = entry.name
        }
        let prefix = path.isEmpty ? "" : path + "/"
        guard target.utf8.starts(with: prefix.utf8), target.utf8.count > prefix.utf8.count else { throw KernelError.invalidInput }
        let remainder = String(decoding: target.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
        guard let first = remainder.split(separator: "/", omittingEmptySubsequences: false).first, !first.isEmpty else { throw KernelError.invalidInput }
        let missing = String(first).precomposedStringWithCanonicalMapping
        // A case/Unicode presentation collision, including a symlink or other
        // unsupported kind, is presence, never proof of absence.
        guard !entries.contains(where: { $0.name.precomposedStringWithCanonicalMapping.caseInsensitiveCompare(missing) == .orderedSame }) else { return nil }
        return .init(targetPath: target, ancestorPath: path, ancestorDevice: directory.device, ancestorInode: directory.inode,
                     missingComponent: String(first), snapshot: snapshot)
    }
}

/// Metadata evidence only. A caller must bind this to its active root/epoch,
/// archived recovery approval and real native callback before using it.
public struct NASMissingDescendantProof: Codable, Equatable, Sendable {
    public let targetPath, ancestorPath: String
    public let ancestorDevice, ancestorInode: UInt64
    public let missingComponent, snapshot: String

    /// Structural validation only. It does not replace a fresh, authenticated
    /// read of the ancestor manifest or bind that ancestor to an active scope.
    func validate(target: String) throws {
        let prefix = ancestorPath.isEmpty ? "" : ancestorPath + "/"
        guard KernelEncoding.validPath(targetPath), targetPath.utf8.elementsEqual(target.utf8),
              ancestorPath.isEmpty || KernelEncoding.validPath(ancestorPath),
              targetPath.utf8.starts(with: prefix.utf8), targetPath.utf8.count > prefix.utf8.count,
              ancestorDevice > 0, ancestorInode > 0, KernelEncoding.validHash(snapshot) else { throw KernelError.invalidInput }
        let suffix = String(decoding: targetPath.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
        guard let first = suffix.split(separator: "/", omittingEmptySubsequences: false).first,
              first.utf8.elementsEqual(missingComponent.utf8) else { throw KernelError.invalidInput }
    }
}
