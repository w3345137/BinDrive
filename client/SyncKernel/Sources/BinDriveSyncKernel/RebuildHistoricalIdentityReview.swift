import Foundation
import CryptoKit
import Darwin

/// A sealed negative guard derived from the retired local-identity journal.
/// Entries are possible old owners, never authority to merge or delete.  The
/// whole file is bound to the active epoch and source hashes; an unreadable or
/// changed required guard prevents the writer from opening.
public struct RebuildHistoricalIdentityReviewDescriptor: Codable, Equatable, Sendable {
    public let sha256, archiveManifestSHA256: String
    public let count: Int
    public init(sha256: String, archiveManifestSHA256: String, count: Int) {
        self.sha256 = sha256; self.archiveManifestSHA256 = archiveManifestSHA256; self.count = count
    }
}

public final class RebuildHistoricalIdentityReview: @unchecked Sendable {
    private struct Document: Decodable {
        struct Entry: Decodable { let kind, localIdentity, oldPath: String }
        let schema: Int
        let scope, domain, epoch, rootIdentity, planSHA256, archiveManifestSHA256: String
        let entries: [Entry]
    }
    private struct Key: Hashable { let kind, identity: String }
    private struct PhysicalKey: Hashable { let kind: String; let device: Int64; let inode: UInt64 }
    private let identities: [Key: Set<String>]
    private let physicalIdentities: [PhysicalKey: Set<String>]
    private let rootIdentity: String
    public let count: Int
    private struct FileStamp: Equatable {
        let device: Int32, inode: UInt64, size: Int64, mtimeSeconds: Int, mtimeNanos: Int, ctimeSeconds: Int, ctimeNanos: Int
        init(_ s: stat) {
            device = s.st_dev; inode = s.st_ino; size = s.st_size
            mtimeSeconds = s.st_mtimespec.tv_sec; mtimeNanos = s.st_mtimespec.tv_nsec
            ctimeSeconds = s.st_ctimespec.tv_sec; ctimeNanos = s.st_ctimespec.tv_nsec
        }
    }
    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var values: [String: (FileStamp, RebuildHistoricalIdentityReview)] = [:]
    }
    private static let cache = Cache()

    private init(document: Document) throws {
        var entries: [Key: Set<String>] = [:]
        var physicalEntries: [PhysicalKey: Set<String>] = [:]
        for value in document.entries {
            guard ["file", "directory"].contains(value.kind), KernelEncoding.validToken(value.localIdentity),
                  KernelEncoding.validPath(value.oldPath) else { throw KernelError.conflict }
            let key = Key(kind: value.kind, identity: value.localIdentity)
            guard entries[key, default: []].insert(value.oldPath.precomposedStringWithCanonicalMapping.lowercased()).inserted else { throw KernelError.conflict }
            if let physical = Self.physicalKey(kind: value.kind, identity: value.localIdentity) {
                physicalEntries[physical, default: []].insert(value.oldPath.precomposedStringWithCanonicalMapping.lowercased())
            }
        }
        identities = entries
        physicalIdentities = physicalEntries
        rootIdentity = document.rootIdentity
        count = document.entries.count
    }

    /// A missing or changed birth time is not proof of a different file.
    /// This coarser key can only hold a candidate; it never establishes that
    /// two names belong to the same object (the inode may have been reused).
    private static func physicalKey(kind: String, identity: String) -> PhysicalKey? {
        let parts = identity.split(separator: ";", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].hasPrefix("dev="), parts[1].hasPrefix("ino="), parts[2].hasPrefix("birth="),
              let device = Int64(parts[0].dropFirst(4)), let inode = UInt64(parts[1].dropFirst(4)), inode > 0 else { return nil }
        let birth = parts[2].dropFirst(6).split(separator: ".", omittingEmptySubsequences: false)
        guard birth.count == 2, Int64(birth[0]) != nil, let nanos = Int64(birth[1]),
              (0..<1_000_000_000).contains(nanos) else { return nil }
        return PhysicalKey(kind: kind, device: device, inode: inode)
    }

    public func requireUnambiguous(kind: ObjectKind, rootIdentity: String, localIdentity: String, relativePath: String) throws {
        guard self.rootIdentity == rootIdentity else { throw KernelError.wrongScope }
        guard KernelEncoding.validToken(localIdentity), KernelEncoding.validPath(relativePath) else { throw KernelError.invalidInput }
        let current = relativePath.precomposedStringWithCanonicalMapping.lowercased()
        if let paths = identities[Key(kind: kind.rawValue, identity: localIdentity)], paths.contains(where: { $0 != current }) {
            throw KernelError.conflict
        }
        if let physical = Self.physicalKey(kind: kind.rawValue, identity: localIdentity),
           let paths = physicalIdentities[physical], paths.contains(where: { $0 != current }) {
            throw KernelError.conflict
        }
    }

    public static func load(url: URL, descriptor: RebuildHistoricalIdentityReviewDescriptor,
                            scope: String, domain: String, epoch: String, rootIdentity: String,
                            planSHA256: String) throws -> RebuildHistoricalIdentityReview {
        guard KernelEncoding.validHash(descriptor.sha256), KernelEncoding.validHash(descriptor.archiveManifestSHA256),
              descriptor.count > 0, descriptor.count <= 1_000_000 else { throw KernelError.invalidInput }
        var named = stat()
        guard lstat(url.path, &named) == 0, named.st_mode & S_IFMT == S_IFREG, named.st_nlink == 1,
              named.st_uid == geteuid(), named.st_mode & 0o077 == 0, named.st_size > 0,
              named.st_size <= 64 * 1024 * 1024 else { throw KernelError.unsafeDatabase }
        let key = [url.standardizedFileURL.path, descriptor.sha256, descriptor.archiveManifestSHA256,
                   String(descriptor.count), scope, domain, epoch, rootIdentity, planSHA256].joined(separator: "\0")
        return try cache.lock.withLock {
            if let previous = cache.values[key], previous.0 == FileStamp(named) { return previous.1 }
            let value = try loadUncached(url: url, descriptor: descriptor, scope: scope, domain: domain,
                epoch: epoch, rootIdentity: rootIdentity, planSHA256: planSHA256)
            var after = stat()
            guard lstat(url.path, &after) == 0, FileStamp(after) == FileStamp(named) else { throw KernelError.conflict }
            cache.values[key] = (FileStamp(after), value)
            return value
        }
    }

    private static func loadUncached(url: URL, descriptor: RebuildHistoricalIdentityReviewDescriptor,
                                     scope: String, domain: String, epoch: String, rootIdentity: String,
                                     planSHA256: String) throws -> RebuildHistoricalIdentityReview {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw KernelError.unsafeDatabase }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var before = stat(), after = stat(), named = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1,
              before.st_uid == geteuid(), before.st_mode & 0o077 == 0, before.st_size > 0,
              before.st_size <= 64 * 1024 * 1024 else { throw KernelError.unsafeDatabase }
        let data = try file.readToEnd() ?? Data()
        guard fstat(fd, &after) == 0, lstat(url.path, &named) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              named.st_dev == before.st_dev, named.st_ino == before.st_ino,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == descriptor.sha256 else { throw KernelError.conflict }
        let document = try JSONDecoder().decode(Document.self, from: data)
        guard document.schema == 1, document.scope == scope, document.domain == domain, document.epoch == epoch,
              document.rootIdentity == rootIdentity, document.planSHA256 == planSHA256,
              document.archiveManifestSHA256 == descriptor.archiveManifestSHA256,
              document.entries.count == descriptor.count else { throw KernelError.wrongScope }
        return try RebuildHistoricalIdentityReview(document: document)
    }
}
