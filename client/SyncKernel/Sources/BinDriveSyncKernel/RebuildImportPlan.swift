import Foundation
import CryptoKit

/// All creates during a rebuild use the same request/source reconciliation,
/// including items created after the frozen snapshot. Only the native option
/// allows a nil result for an approved dataless item.
public enum RebuildCreateRoute: Equatable, Sendable {
    case nativeCreation
    case reconcile(allowMissingPlaceholderRemoval: Bool)

    public static func select(hasPlan: Bool, mayAlreadyExist: Bool) -> Self {
        guard hasPlan else { return .nativeCreation }
        return .reconcile(allowMissingPlaceholderRemoval: mayAlreadyExist)
    }
}

/// Only tell File Provider to recreate a missing parent when the parent is
/// neither a system container nor an identity already known to the rebuild.
/// A known but not yet projected parent must remain pending instead.
public enum RebuildMissingParentRoute {
    public static func shouldRequestParentCreation(isSystemContainer: Bool, knownToRebuild: Bool) -> Bool {
        !isSystemContainer && !knownToRebuild
    }
}

/// A local inode alone cannot identify a new logical item. An unassigned
/// provider identity, an already-known identity, or a changed observation is
/// a hold, not permission to create an additional NAS object.
public enum RebuildSourceIdentity {
    /// The first component is owned by File Provider's system trash
    /// container, even when the NAS has an unrelated ordinary directory with
    /// the same name. Nested user directories called .Trash are not this root.
    public static func isSystemTrashPath(_ path: String) -> Bool {
        guard let first = path.split(separator: "/", omittingEmptySubsequences: false).first else { return false }
        return String(first).lowercased() == ".trash"
    }
    /// A known conflict may be exposed only after File Provider reports the
    /// expected new ID and a fresh full-body hash matches the committed body.
    /// The zero-birth exception is eligibility, never inode-only ownership.
    public static func permitsConflictHandoff(status: String, nativeID: String?, expectedNativeID: String,
        rootIdentity: String?, expectedRootIdentity: String, frozenIdentity: String, currentIdentity: String?,
        observedSHA256: String, committedSHA256: String) -> Bool {
        guard status == "nativeIdentityObserved", nativeID == expectedNativeID, !expectedNativeID.isEmpty,
              rootIdentity == expectedRootIdentity, let currentIdentity,
              KernelEncoding.validHash(observedSHA256), observedSHA256 == committedSHA256 else { return false }
        return currentIdentity == frozenIdentity || permitsZeroBirthParentRecheck(frozen: frozenIdentity, current: currentIdentity)
    }
    /// A materialized callback can arrive without mayAlreadyExist. Its
    /// independently correlated document ID may identify an approved frozen
    /// source, but only the explicit reimport option permits orphan removal.
    public static func permitsReviewedDocumentSource(action: String, hasContents: Bool, presence: LocalPresence?,
                                                       allowMissingRemoval: Bool, requiresCorrelation: Bool) -> Bool {
        let orphan = action == "recoverLocalPlaceholderWithoutNAS" && !hasContents && presence == .placeholder && allowMissingRemoval
        let existing = action == "preserveBoth" &&
            ((hasContents && presence == .materialized) || (!hasContents && presence == .placeholder && allowMissingRemoval))
        let localOnly = action == "uploadLocalOnlyCandidate" && hasContents && presence == .materialized
        return (orphan && !requiresCorrelation) || ((existing || localOnly) && requiresCorrelation)
    }
    /// Reimport can reset a directory's birth time to zero while preserving
    /// the same volume and inode. This is eligibility for an independent
    /// public File Provider identity check, never identity proof by itself.
    public static func permitsZeroBirthParentRecheck(frozen: String, current: String) -> Bool {
        func parse(_ value: String) -> (Int64, UInt64, String)? {
            let parts = value.split(separator: ";", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0].hasPrefix("dev="), parts[1].hasPrefix("ino="), parts[2].hasPrefix("birth="),
                  let device = Int64(parts[0].dropFirst(4)), device > 0,
                  let inode = UInt64(parts[1].dropFirst(4)), inode > 0 else { return nil }
            let birth = String(parts[2].dropFirst(6)), pieces = birth.split(separator: ".", omittingEmptySubsequences: false)
            guard pieces.count == 2, Int64(pieces[0]) != nil, UInt32(pieces[1]) != nil else { return nil }
            return (device, inode, birth)
        }
        guard let old = parse(frozen), let now = parse(current) else { return false }
        return old.0 == now.0 && old.1 == now.1 && old.2 != "0.0" && now.2 == "0.0"
    }
    /// File Provider's temporary IDs have been observed in this form. Treat
    /// anything else as unsupported rather than inferring identity from a name.
    public static func temporaryDocumentID(_ requestID: String) -> UInt32? {
        let prefix = "__fp/fs/docID("
        guard requestID.hasPrefix(prefix), requestID.hasSuffix(")") else { return nil }
        let digits = requestID.dropFirst(prefix.count).dropLast()
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let id = UInt32(digits), id > 0, String(id) == digits else { return nil }
        return id
    }
    public static func temporaryDirectoryFileID(_ requestID: String) -> UInt64? {
        let prefix = "__fp/fs/fileID("
        guard requestID.hasPrefix(prefix), requestID.hasSuffix(")") else { return nil }
        let digits = requestID.dropFirst(prefix.count).dropLast()
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let id = UInt64(digits), id > 0, String(id) == digits else { return nil }
        return id
    }
    public static func inode(fromLocalIdentity identity: String) -> UInt64? {
        let parts = identity.split(separator: ";", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].hasPrefix("dev="), parts[1].hasPrefix("ino="), parts[2].hasPrefix("birth="),
              let id = UInt64(parts[1].dropFirst(4)), id > 0 else { return nil }
        return id
    }
    /// The system may present a conflict-suffixed on-disk filename while the
    /// template still carries the original name. Only accept a direct child
    /// of the independently verified parent; never trust a supplied traversal.
    public static func callbackSourceName(root: URL, parentRelativePath: String, source: URL) -> String? {
        guard root.isFileURL, source.isFileURL,
              parentRelativePath.isEmpty || KernelEncoding.validPath(parentRelativePath) else { return nil }
        let parent = root.appendingPathComponent(parentRelativePath).standardizedFileURL.path.precomposedStringWithCanonicalMapping
        let actual = source.standardizedFileURL
        guard actual.deletingLastPathComponent().path.precomposedStringWithCanonicalMapping == parent else { return nil }
        let name = actual.lastPathComponent
        guard KernelEncoding.validPath(name), !name.contains("/") else { return nil }
        return name
    }

    /// The template name describes the requested remote name; it is not proof
    /// of which on-disk item the system is importing after a name collision.
    public static func matchesCallbackPath(root: URL, source: URL, relativePath: String) -> Bool {
        guard root.isFileURL, source.isFileURL, KernelEncoding.validPath(relativePath) else { return false }
        let expected = root.appendingPathComponent(relativePath).standardizedFileURL.path.precomposedStringWithCanonicalMapping
        return source.standardizedFileURL.path.precomposedStringWithCanonicalMapping == expected
    }

    public static func permitsNewObject(status: String, nativeID: String?, localIdentity: String?, generation: String?,
                                        rootIdentity: String?, expectedLocalIdentity: String, expectedGeneration: String,
                                        expectedRootIdentity: String, alreadyKnown: Bool) -> Bool {
        guard status == "nativeIdentityObserved", let nativeID, KernelEncoding.validToken(nativeID),
              localIdentity == expectedLocalIdentity, generation == expectedGeneration,
              rootIdentity == expectedRootIdentity, !alreadyKnown else { return false }
        return true
    }

    public static func permitsClaim(status: String, nativeID: String?, localIdentity: String?, generation: String?,
                                    rootIdentity: String?, expectedNativeID: String, expectedLocalIdentity: String,
                                    expectedGeneration: String, expectedRootIdentity: String) -> Bool {
        status == "nativeIdentityObserved" && nativeID == expectedNativeID && localIdentity == expectedLocalIdentity &&
        generation == expectedGeneration && rootIdentity == expectedRootIdentity
    }
}

/// A delayed system lookup is useful only while the same request still
/// identifies the same physical source in the same root and parent. Capture
/// metadata when the system answers, then compare again on callback retry.
public struct RebuildResolvedSource: Sendable {
    public let requestID, parentID: String
    public let sourceURL: URL
    public let local: LocalInventoryResult
    public let verifiedDocumentID: UInt32?
    public let documentIDRequiresCorrelation: Bool
    public let verifiedDirectoryFileID: UInt64?

    public init?(requestID: String, parentID: String, root: URL, parentRelativePath: String, sourceURL: URL, verifiedDocumentID: UInt32? = nil,
                 documentIDRequiresCorrelation: Bool = false, verifiedDirectoryFileID: UInt64? = nil) {
        guard KernelEncoding.validToken(requestID), KernelEncoding.validToken(parentID),
              let name = RebuildSourceIdentity.callbackSourceName(root: root, parentRelativePath: parentRelativePath, source: sourceURL) else { return nil }
        let path = [parentRelativePath, name].filter { !$0.isEmpty }.joined(separator: "/")
        let observed = LocalInventory.inspect(root: root, relativePath: path)
        // An absent pathname has no physical identity to bind to a delayed
        // system request. Tombstone cleanup must wait for independent proof.
        guard observed.status == "present", observed.rootIdentity != nil, observed.identity != nil,
              observed.generation != nil, observed.kind != nil, observed.presence != nil else { return nil }
        if let verifiedDocumentID {
            guard RebuildSourceIdentity.temporaryDocumentID(requestID) == verifiedDocumentID,
                  observed.kind == .file else { return nil }
        }
        if let verifiedDirectoryFileID {
            guard verifiedDocumentID == nil, RebuildSourceIdentity.temporaryDirectoryFileID(requestID) == verifiedDirectoryFileID,
                  observed.kind == .directory, let identity = observed.identity,
                  RebuildSourceIdentity.inode(fromLocalIdentity: identity) == verifiedDirectoryFileID else { return nil }
        }
        guard !documentIDRequiresCorrelation || verifiedDocumentID != nil else { return nil }
        self.requestID = requestID; self.parentID = parentID; self.sourceURL = sourceURL.standardizedFileURL; self.local = observed
        self.verifiedDocumentID = verifiedDocumentID; self.documentIDRequiresCorrelation = documentIDRequiresCorrelation
        self.verifiedDirectoryFileID = verifiedDirectoryFileID
    }

    public func matches(requestID: String, parentID: String, root: URL, relativePath: String, current: LocalInventoryResult) -> Bool {
        guard self.requestID == requestID, self.parentID == parentID, local.path == relativePath,
              current.path == relativePath, RebuildSourceIdentity.matchesCallbackPath(root: root, source: sourceURL, relativePath: relativePath),
              local.rootIdentity != nil, current.rootIdentity == local.rootIdentity, current.status == local.status else { return false }
        guard local.status == "present", local.identity != nil, current.identity == local.identity,
              current.kind == local.kind, current.presence == local.presence else { return false }
        // Child changes naturally alter directory timestamps; inode and birth
        // identity still protect the folder itself. Files require the same
        // full generation, and their staged bytes are independently checked.
        return local.kind == .directory || (local.generation != nil && current.generation == local.generation)
    }
}

/// Migration-only correspondence. A path maps user intent; the callback still
/// needs current NAS proof and, for resident files, equal protected bytes.
public struct RebuildImportEntry: Sendable {
    public let path, action, policy, residency: String
    public let local: LocalInventoryResult?
    public var mayMatchExisting: Bool { ["preserveBoth", "preserveNASLocalPresenceUnknown", "publishNASOnlyPlaceholder"].contains(action) }
    public var mayCreateLocalOnly: Bool { ["uploadLocalOnlyCandidate", "createLocalDirectoryCandidate"].contains(action) }
    /// A user can create a complete file at an orphan's old path after that
    /// placeholder was archived, or atomically replace a local-only file.
    /// This permits fresh-create assessment, never nil disposition or adoption
    /// of an existing NAS item. The session must still prove NAS absence.
    public func permitsMaterializedFileCreation(_ current: LocalInventoryResult, hasContents: Bool) -> Bool {
        guard hasContents, mayCreateLocalOnly || action == "recoverLocalPlaceholderWithoutNAS",
              let local, local.kind == .file, current.status == "present", current.kind == .file,
              current.presence == .materialized, current.identity != nil,
              current.rootIdentity == local.rootIdentity else { return false }
        return true
    }

    /// A rebuild can replace the local inode while the public File Provider
    /// request and current catalog object resolve to the same path. This is only
    /// eligibility for the session's protected-byte and fresh NAS checks, not
    /// permission to adopt a path or overwrite either body by itself.
    public func permitsOwnedMaterializedReconciliation(_ current: LocalInventoryResult, hasContents: Bool,
                                                        systemURLsMatch: Bool) -> Bool {
        guard mayMatchExisting, hasContents, let local, local.kind == .file,
              current.status == "present", current.kind == .file, current.presence == .materialized,
              current.rootIdentity == local.rootIdentity, current.identity != nil, current.generation != nil,
              systemURLsMatch else { return false }
        return true
    }
}

/// Frozen evidence for one local placeholder and one NAS file with the same
/// Finder presentation. This is a lookup hint, never native ownership or
/// permission to expose an item on its own.
public struct RebuildPresentationAlias: Sendable {
    public let sourcePath: String
    public let remoteEntry: RebuildImportEntry

    /// Reject a fresh NAS directory containing any competing Finder-visible
    /// name. Preserve the remote spelling byte-for-byte in the selected row.
    public static func uniqueRemoteEntry(_ entries: [NASInventoryEntry], remoteName: String) -> NASInventoryEntry? {
        func key(_ name: String) -> String {
            name.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        }
        let displayName = remoteName.lowercased().hasSuffix(".pkgf") ? remoteName + ".tar" : remoteName
        let expected = key(displayName)
        let matches = entries.filter { row in
            let display = row.kind == "file" && row.name.lowercased().hasSuffix(".pkgf") ? row.name + ".tar" : row.name
            return key(display) == expected
        }
        guard matches.count == 1, let found = matches.first,
              Data(found.name.utf8) == Data(remoteName.utf8) else { return nil }
        return found
    }
}

public struct RebuildAvailabilityRule: Sendable {
    public let path, kind, policy: String
    public let recursive: Bool
    public let updatedAt: Double
}

/// Written by the cutover coordinator before calling root reimport. The old
/// backing-store identity fences callbacks already queued before the rebuild.
public struct RebuildImportEpoch: Codable, Sendable {
    public let epoch, scope, domain, rootIdentity, namespaceSHA256, reconciliationSHA256: String
    public let previousBackingStoreIdentity, phase: String
    public var currentBackingStoreIdentity: String? = nil
    public var recoveryListSHA256: String? = nil
    public var recoveryArchiveSHA256: String? = nil
    public var historicalIdentityReviewSHA256: String? = nil
    public func validate(epoch: String, scope: String, domain: String, rootIdentity: String,
                         namespaceSHA256: String, reconciliationSHA256: String, backingStoreIdentity: Data?) throws {
        guard self.epoch == epoch, self.scope == scope, self.domain == domain, self.rootIdentity == rootIdentity,
              self.namespaceSHA256 == namespaceSHA256, self.reconciliationSHA256 == reconciliationSHA256,
              ["reimportRequested", "importing", "completed"].contains(phase),
              let old = Data(base64Encoded: previousBackingStoreIdentity), !old.isEmpty,
              let backingStoreIdentity, !backingStoreIdentity.isEmpty, backingStoreIdentity != old else { throw KernelError.notReady }
        if let historicalIdentityReviewSHA256 {
            guard KernelEncoding.validHash(historicalIdentityReviewSHA256) else { throw KernelError.invalidInput }
        }
        if let currentBackingStoreIdentity {
            guard Data(base64Encoded: currentBackingStoreIdentity) == backingStoreIdentity else { throw KernelError.notReady }
        } else if phase == "completed" { throw KernelError.notReady }
    }
    public func markingImportFinished(backingStoreIdentity: Data) throws -> Self {
        try validate(epoch: epoch, scope: scope, domain: domain, rootIdentity: rootIdentity, namespaceSHA256: namespaceSHA256,
            reconciliationSHA256: reconciliationSHA256, backingStoreIdentity: backingStoreIdentity)
        return .init(epoch: epoch, scope: scope, domain: domain, rootIdentity: rootIdentity, namespaceSHA256: namespaceSHA256,
            reconciliationSHA256: reconciliationSHA256, previousBackingStoreIdentity: previousBackingStoreIdentity,
            phase: "completed", currentBackingStoreIdentity: backingStoreIdentity.base64EncodedString(),
            recoveryListSHA256: recoveryListSHA256, recoveryArchiveSHA256: recoveryArchiveSHA256,
            historicalIdentityReviewSHA256: historicalIdentityReviewSHA256)
    }
}

public actor RebuildImportPlan {
    private let db: SQLiteConnection
    private let cleanupExact: Set<String>
    private let cleanupDirectories: Set<String>
    private let cleanupAncestors: Set<String>
    public nonisolated let rootIdentity, scope, sourceSHA256: String
    public nonisolated let hasCleanupHolds: Bool
    public nonisolated let cleanupHoldCount: Int?
    public nonisolated let cleanupHoldSHA256: String?
    private struct Manifest: Decodable {
        let rootIdentity, NASScope: String
        let preserveResidencyRequired: Bool
        let executableOperations, legacyJobsImported: Int
        let cleanupHoldCount: Int?
        let cleanupHoldSHA256: String?
    }
    private struct CleanupHold: Decodable {
        let path, kind, decision, systemState: String
    }
    private static func cleanupKey(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }
    public init(url: URL, scope: String, rootIdentity: String, sourceSHA256: String) throws {
        guard KernelEncoding.validHash(sourceSHA256), !rootIdentity.isEmpty else { throw KernelError.invalidInput }
        let db = try SQLiteConnection(url: url, create: false)
        try db.execute("PRAGMA query_only=ON")
        guard let raw = try db.scalar("SELECT payload FROM manifest WHERE slot=1") else { throw KernelError.notReady }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(raw.utf8))
        guard manifest.NASScope == scope, manifest.rootIdentity == rootIdentity,
              manifest.preserveResidencyRequired, manifest.executableOperations == 0, manifest.legacyJobsImported == 0 else { throw KernelError.wrongScope }
        let hasSnapshot = try db.scalar("SELECT name FROM sqlite_master WHERE type='table' AND name='cleanup_hold_snapshot'") != nil
        var exact = Set<String>(), directories = Set<String>(), ancestors = Set<String>()
        switch (manifest.cleanupHoldCount, manifest.cleanupHoldSHA256) {
        case (nil, nil):
            guard !hasSnapshot else { throw KernelError.invalidInput }
        case let (count?, digest?):
            guard hasSnapshot, (0...100_000).contains(count), KernelEncoding.validHash(digest),
                  let raw = try db.scalar("SELECT payload FROM cleanup_hold_snapshot WHERE slot=1"),
                  raw.utf8.count <= 64 * 1024 * 1024 else { throw KernelError.invalidInput }
            let data = Data(raw.utf8)
            let observed = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard observed == digest else { throw KernelError.conflict }
            let holds = try JSONDecoder().decode([CleanupHold].self, from: data)
            guard holds.count == count else { throw KernelError.invalidInput }
            var paths = Set<String>()
            for hold in holds {
                guard KernelEncoding.validPath(hold.path), !hold.path.isEmpty, paths.insert(hold.path).inserted,
                      ["file", "directory"].contains(hold.kind),
                      ["remove_confirmed_duplicate", "remove_missing_placeholder", "preserve_missing_directory", "preserve_recovery_artifact"].contains(hold.decision),
                      ["not_requested", "system_outcome_unknown", "verified_in_trash"].contains(hold.systemState),
                      hold.decision != "remove_missing_placeholder" || hold.kind == "file",
                      hold.decision != "preserve_missing_directory" || (hold.kind == "directory" && hold.systemState == "not_requested"),
                      hold.decision != "preserve_recovery_artifact" || (hold.kind == "directory" && hold.systemState == "not_requested") else { throw KernelError.invalidInput }
                let key = Self.cleanupKey(hold.path)
                exact.insert(key)
                if hold.kind == "directory" { directories.insert(key) }
                var parent = key
                while let slash = parent.lastIndex(of: "/") {
                    parent = String(parent[..<slash])
                    ancestors.insert(parent)
                }
            }
        default: throw KernelError.invalidInput
        }
        cleanupExact = exact; cleanupDirectories = directories; cleanupAncestors = ancestors; hasCleanupHolds = !exact.isEmpty
        cleanupHoldCount = manifest.cleanupHoldCount; cleanupHoldSHA256 = manifest.cleanupHoldSHA256
        self.db = db; self.rootIdentity = rootIdentity; self.scope = scope; self.sourceSHA256 = sourceSHA256
    }
    /// A directory hold protects later additions too. This only defers work;
    /// it does not delete, acknowledge, hide, or establish object identity.
    public func isCleanupHeld(path: String) throws -> Bool {
        guard KernelEncoding.validPath(path), !path.isEmpty else { throw KernelError.invalidInput }
        var current = path
        while !current.isEmpty {
            let key = Self.cleanupKey(current)
            if cleanupDirectories.contains(key) || (current == path && cleanupExact.contains(key)) { return true }
            guard let slash = current.lastIndex(of: "/") else { break }
            current = String(current[..<slash])
        }
        return false
    }
    /// A directory move/delete/remote projection can affect a held child even
    /// when the directory itself is not a cleanup candidate.
    public func overlapsCleanupHold(path: String) throws -> Bool {
        guard KernelEncoding.validPath(path), !path.isEmpty else { throw KernelError.invalidInput }
        if cleanupAncestors.contains(Self.cleanupKey(path)) { return true }
        return try isCleanupHeld(path: path)
    }
    /// An absent snapshot is an unknown decision set, not an empty one.
    /// Historical plans remain readable, but cannot authorize new cutover.
    public nonisolated func requireCleanupSnapshot() throws {
        guard cleanupHoldCount != nil, cleanupHoldSHA256 != nil else { throw KernelError.notReady }
    }
    public func entry(path: String) throws -> RebuildImportEntry? {
        guard KernelEncoding.validPath(path) else { throw KernelError.invalidInput }
        let rows = try db.rows("SELECT action,policy,residency,local FROM plan WHERE path=? COLLATE BINARY", [.text(path)])
        guard let row = rows.first else { return nil }
        guard rows.count == 1, let action = row[0], let policy = row[1], let residency = row[2],
              ["cloud_only", "available_evictable", "keep_downloaded"].contains(policy) else { throw KernelError.notReady }
        let local = try row[3].map { try JSONDecoder().decode(LocalInventoryResult.self, from: Data($0.utf8)) }
        if let local { guard local.path == path, local.rootIdentity == rootIdentity else { throw KernelError.wrongScope } }
        return .init(path: path, action: try isCleanupHeld(path: path) ? "holdUserCleanup" : action, policy: policy, residency: residency, local: local)
    }

    /// Recover a strictly one-to-one Unicode or `.pkgf` file presentation
    /// alias from the immutable rebuild plan. Case-only aliases, resident
    /// data, differing policies, extra aliases and kind/size conflicts remain held.
    /// The caller must still verify a genuine system callback and fresh NAS
    /// directory identity before reserving or claiming either item.
    public func placeholderPresentationAlias(parentPath: String, sourceName: String) throws -> RebuildPresentationAlias? {
        guard (parentPath.isEmpty || KernelEncoding.validPath(parentPath)), KernelEncoding.validPath(sourceName),
              !sourceName.contains("/") else { throw KernelError.invalidInput }
        let prefix = parentPath.isEmpty ? "" : parentPath + "/"
        let upper = parentPath.isEmpty ? "\u{10ffff}" : parentPath + "0"
        let source = prefix + sourceName
        guard try !isCleanupHeld(path: source) else { return nil }
        func collisionKey(_ path: String) -> String {
            path.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        }
        let key = collisionKey(source)
        let rows = try db.rows("SELECT path,action,policy,residency,local,nas,catalog FROM plan WHERE path>=? COLLATE BINARY AND path<? COLLATE BINARY AND instr(substr(path,length(?) + 1),'/')=0 ORDER BY path LIMIT 100001", [.text(prefix), .text(upper), .text(prefix)])
        guard rows.count <= 100_000 else { throw KernelError.notReady }
        struct Row {
            let path, action: String
            let policy, residency, local, nas, catalog: String?
        }
        struct NASMetadata: Decodable { let kind: String; let size: Int64 }
        struct CatalogIdentity: Decodable { let id: String }
        var group: [Row] = []
        for values in rows {
            guard let path = values[0], let action = values[1] else { throw KernelError.schemaMismatch }
            let nativeKey = collisionKey(path)
            let packageKey = values[5] != nil && path.lowercased().hasSuffix(".pkgf") ? collisionKey(path + ".tar") : nil
            guard nativeKey == key || packageKey == key else { continue }
            group.append(.init(path: path, action: action, policy: values[2], residency: values[3],
                               local: values[4], nas: values[5], catalog: values[6]))
        }
        guard group.count == 2, group.allSatisfy({ $0.action == "holdNameOrPresentationCollision" }),
              let localRow = group.first(where: { $0.local != nil && $0.nas == nil }),
              let remoteRow = group.first(where: { $0.local == nil && $0.nas != nil }),
              Data(localRow.path.utf8) != Data(remoteRow.path.utf8),
              localRow.path.precomposedStringWithCanonicalMapping == source.precomposedStringWithCanonicalMapping,
              localRow.path.precomposedStringWithCanonicalMapping ==
                (remoteRow.path.lowercased().hasSuffix(".pkgf") ? remoteRow.path + ".tar" : remoteRow.path).precomposedStringWithCanonicalMapping,
              let localJSON = localRow.local, let nasJSON = remoteRow.nas,
              let localCatalog = localRow.catalog, let remoteCatalog = remoteRow.catalog,
              let policy = remoteRow.policy, policy == localRow.policy,
              ["cloud_only", "available_evictable", "keep_downloaded"].contains(policy) else { return nil }
        guard try !isCleanupHeld(path: remoteRow.path) else { return nil }
        let local = try JSONDecoder().decode(LocalInventoryResult.self, from: Data(localJSON.utf8))
        let remote = try JSONDecoder().decode(NASMetadata.self, from: Data(nasJSON.utf8))
        let localHistory = try JSONDecoder().decode([CatalogIdentity].self, from: Data(localCatalog.utf8))
        let remoteHistory = try JSONDecoder().decode([CatalogIdentity].self, from: Data(remoteCatalog.utf8))
        guard localHistory.isEmpty, remoteHistory.count == 1,
              local.path == localRow.path, local.rootIdentity == rootIdentity, local.status == "present",
              local.kind == .file, local.presence == .placeholder, local.identity != nil, local.generation != nil,
              remote.kind == "file", local.size == remote.size else { return nil }
        let entry = RebuildImportEntry(path: remoteRow.path, action: "preserveBoth", policy: policy,
                                       residency: "placeholder", local: local)
        return .init(sourcePath: localRow.path, remoteEntry: entry)
    }
    /// A bounded, restartable walk of the original local-only candidates. The
    /// frozen plan is a hint: callers must reobserve local identity and the NAS
    /// parent before admitting any work.
    public func localCreationCandidates(afterPath: String, limit: Int) throws -> [RebuildImportEntry] {
        guard afterPath.isEmpty || KernelEncoding.validPath(afterPath), (1...128).contains(limit) else { throw KernelError.invalidInput }
        // Walk the path index in cursor order instead of collecting and
        // sorting every matching action on every four-item background pass.
        let rows = try db.rows("SELECT path FROM plan WHERE path>? COLLATE BINARY AND +action IN ('uploadLocalOnlyCandidate','createLocalDirectoryCandidate') ORDER BY path COLLATE BINARY LIMIT ?", [.text(afterPath), .integer(Int64(limit))])
        return try rows.map { row in
            guard let path = row[0], let value = try entry(path: path), value.mayCreateLocalOnly else { throw KernelError.schemaMismatch }
            return value
        }
    }
    /// Candidate folders for system coordination only. A frozen orphan child
    /// is not proof that the folder or child still exists, nor permission to
    /// create, remove, claim or acknowledge either object.
    public func orphanParentCandidates(afterPath: String, limit: Int = 32) throws -> [RebuildImportEntry] {
        guard (afterPath.isEmpty || KernelEncoding.validPath(afterPath)), (1...128).contains(limit) else { throw KernelError.invalidInput }
        let rows = try db.rows("""
            SELECT d.path FROM plan d
             WHERE d.action='createLocalDirectoryCandidate' AND d.path>? COLLATE BINARY
               AND EXISTS (SELECT 1 FROM plan c
                    WHERE c.path>=d.path||'/' COLLATE BINARY AND c.path<d.path||'0' COLLATE BINARY
                      AND +c.action='recoverLocalPlaceholderWithoutNAS'
                      AND instr(substr(c.path,length(d.path)+2),'/')=0)
             ORDER BY d.path COLLATE BINARY LIMIT ?
            """, [.text(afterPath), .integer(Int64(limit))])
        return try rows.map { row in
            guard let path = row[0], let value = try entry(path: path), value.action == "createLocalDirectoryCandidate" else { throw KernelError.schemaMismatch }
            return value
        }
    }

    public func availabilityRules() throws -> [RebuildAvailabilityRule] {
        try db.rows("SELECT path,kind,policy,recursive,updated_at FROM policy_rules WHERE mapping='exactPathPolicyIntent' ORDER BY length(path),updated_at,source_remote_id").map { row in
            guard let path = row[0], path.isEmpty || KernelEncoding.validPath(path), let kind = row[1],
                  ["file", "directory"].contains(kind), let policy = row[2],
                  ["cloud_only", "available_evictable", "keep_downloaded"].contains(policy),
                  let recursive = row[3], ["0", "1"].contains(recursive),
                  let text = row[4], let time = Double(text), time.isFinite else { throw KernelError.invalidInput }
            return .init(path: path, kind: kind, policy: policy, recursive: recursive == "1", updatedAt: time)
        }
    }

    public func cachedLocalPaths() throws -> [String] {
        try db.rows("SELECT path FROM plan WHERE nas IS NOT NULL AND (local IS NOT NULL OR action LIKE 'hold%') AND action!='excluded' ORDER BY path").map { row in
            guard let path = row[0], KernelEncoding.validPath(path) else { throw KernelError.invalidInput }
            return path
        }
    }

    /// Enumerate only the frozen, user-reviewed orphan candidates directly
    /// under this parent. These are hints: the recovery store and a fresh NAS
    /// absence check remain mandatory before any native disposition.
    public func recoveryCandidates(parentPath: String) throws -> [LocalInventoryResult] {
        guard parentPath.isEmpty || KernelEncoding.validPath(parentPath) else { throw KernelError.invalidInput }
        let prefix = parentPath.isEmpty ? "" : parentPath + "/"
        let upper = parentPath.isEmpty ? "\u{10ffff}" : parentPath + "0"
        let rows = try db.rows("SELECT path,local FROM plan WHERE action='recoverLocalPlaceholderWithoutNAS' AND path>=? COLLATE BINARY AND path<? COLLATE BINARY ORDER BY path LIMIT 100001", [.text(prefix), .text(upper)])
        guard rows.count <= 100_000 else { throw KernelError.notReady }
        var result: [LocalInventoryResult] = []
        for row in rows {
            guard let path = row[0], path.hasPrefix(prefix), let raw = row[1] else { throw KernelError.invalidInput }
            if try isCleanupHeld(path: path) { continue }
            let remainder = String(path.dropFirst(prefix.count))
            guard !remainder.isEmpty else { throw KernelError.invalidInput }
            if remainder.contains("/") { continue }
            let local = try JSONDecoder().decode(LocalInventoryResult.self, from: Data(raw.utf8))
            guard local.path == path, local.rootIdentity == rootIdentity else { throw KernelError.conflict }
            guard local.kind == .file, local.presence == .placeholder, local.identity != nil else { continue }
            result.append(local)
        }
        return result
    }

    /// Candidate hints for a claimed parent, limited to direct children with
    /// a frozen physical file identity. Existing and local-only files still
    /// require public request-ID corroboration, protected local bytes and NAS proof.
    public func reviewedFileCandidates(parentPath: String, includeExisting: Bool) throws -> [RebuildImportEntry] {
        guard parentPath.isEmpty || KernelEncoding.validPath(parentPath) else { throw KernelError.invalidInput }
        let prefix = parentPath.isEmpty ? "" : parentPath + "/"
        let upper = parentPath.isEmpty ? "\u{10ffff}" : parentPath + "0"
        let actions = includeExisting ? "('recoverLocalPlaceholderWithoutNAS','preserveBoth','uploadLocalOnlyCandidate','holdNameOrPresentationCollision')" : "('recoverLocalPlaceholderWithoutNAS')"
        let rows = try db.rows("SELECT path,action,policy,residency,local FROM plan WHERE action IN \(actions) AND local IS NOT NULL AND path>=? COLLATE BINARY AND path<? COLLATE BINARY AND instr(substr(path,length(?) + 1),'/')=0 ORDER BY path LIMIT 100001", [.text(prefix), .text(upper), .text(prefix)])
        guard rows.count <= 100_000 else { throw KernelError.notReady }
        var result: [RebuildImportEntry] = []
        for row in rows {
            guard let path = row[0], path.hasPrefix(prefix), path != prefix, let action = row[1],
                  let policy = row[2], let residency = row[3], let raw = row[4] else { throw KernelError.invalidInput }
            if try isCleanupHeld(path: path) { continue }
            let local = try JSONDecoder().decode(LocalInventoryResult.self, from: Data(raw.utf8))
            guard local.path == path, local.rootIdentity == rootIdentity else { throw KernelError.conflict }
            guard local.kind == .file, local.identity != nil, local.presence != nil,
                  action != "recoverLocalPlaceholderWithoutNAS" || local.presence == .placeholder else { continue }
            if action == "holdNameOrPresentationCollision" {
                let name = String(path.dropFirst(prefix.count))
                guard includeExisting, let alias = try placeholderPresentationAlias(parentPath: parentPath, sourceName: name),
                      Data(alias.sourcePath.utf8) == Data(path.utf8) else { continue }
                // This is a document-ID lookup hint only. The actual callback
                // repeats all alias, native, parent and NAS proofs.
                result.append(.init(path: path, action: "preserveBoth", policy: alias.remoteEntry.policy,
                                    residency: "placeholder", local: local))
                continue
            }
            result.append(.init(path: path, action: action, policy: policy, residency: residency, local: local))
        }
        return result
    }

    public func availabilityRule(path: String) throws -> RebuildAvailabilityRule? {
        try availabilityRules().first { $0.path == path }
    }
}
