import Foundation
import CryptoKit
import Darwin

/// Body hashing/capture belongs off the UI actor, but detached work must still
/// stop when its owning sync task is cancelled (pause/update/shutdown).
public enum LocalFileWork {
    public static func run<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        let task = Task.detached(priority: .utility) { try Task.checkCancellation(); return try operation() }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
    }
}

public enum LocalUploadCaptureError: Error, Equatable, LocalizedError {
    case unsafePath, unsupportedType, dataless, sourceChanged, system(Int32)

    /// 系统日志只显示 bridged code，定位时必须能看出具体分支。
    public var errorDescription: String? {
        switch self {
        case .unsafePath: "capture unsafe path"
        case .unsupportedType: "capture unsupported type"
        case .dataless: "capture source is a cloud placeholder"
        case .sourceChanged: "capture source changed"
        case let .system(code): "capture system error \(code)"
        }
    }
}

public struct LocalFileMetadata: Sendable, Equatable {
    public enum Kind: Sendable { case file, directory, other }
    public let kind: Kind
    public let isDataless: Bool
    public let byteCount: Int64
    public let identity: String
    public let generation: String
}

public struct SystemStagingBudget: Sendable, Equatable {
    public let byteCount, availableBytes: Int64
}

/// Captures already-local bytes without materializing a cloud-only file and
/// without unlinking, replacing or splitting any user hard link. An APFS clone
/// owns the upload version while later user edits remain on the original.
public enum LocalUploadSnapshotter {
    private static let dataless: UInt32 = 0x40000000

    /// Inspect only the callback's exact staging file and the actual capture
    /// volume. The later capture must recheck the size after quota admission.
    public static func systemStagingBudget(contents: URL, userRoot: URL, storage: URL) throws -> SystemStagingBudget {
        guard contents.isFileURL else { throw LocalUploadCaptureError.unsafePath }
        let access = contents.startAccessingSecurityScopedResource()
        defer { if access { contents.stopAccessingSecurityScopedResource() } }
        let source = Darwin.open(contents.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard source >= 0 else { throw LocalUploadCaptureError.system(errno) }
        defer { close(source) }
        var file = stat()
        guard fstat(source, &file) == 0 else { throw LocalUploadCaptureError.system(errno) }
        guard file.st_mode & S_IFMT == S_IFREG, file.st_size >= 0 else { throw LocalUploadCaptureError.unsupportedType }
        guard file.st_flags & dataless == 0 else { throw LocalUploadCaptureError.dataless }
        let destination = try privateStorageURL(root: userRoot, storage: storage)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let directory = Darwin.open(destination.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw LocalUploadCaptureError.system(errno) }
        defer { close(directory) }
        var parent = stat(), volume = statfs()
        guard fstat(directory, &parent) == 0, parent.st_uid == geteuid(), parent.st_mode & 0o077 == 0,
              fstatfs(directory, &volume) == 0 else { throw LocalUploadCaptureError.unsafePath }
        guard let blocks = UInt64(exactly: volume.f_bavail), let blockSize = UInt64(exactly: volume.f_bsize), blockSize > 0 else { throw LocalUploadCaptureError.unsafePath }
        let (available, overflow) = blocks.multipliedReportingOverflow(by: blockSize)
        guard !overflow, available <= UInt64(Int64.max) else { throw LocalUploadCaptureError.unsafePath }
        return .init(byteCount: Int64(file.st_size), availableBytes: Int64(available))
    }

    /// Verify the owned capture against the original intent while calculating
    /// the new protocol digest. No original user file is opened or modified.
    public static func serviceSHA256(captures: URL, intent: LocalUploadIntent) throws -> String {
        guard !intent.snapshotName.isEmpty, intent.snapshotName.utf8.count <= 255,
              intent.snapshotName != ".", intent.snapshotName != "..",
              !intent.snapshotName.contains("/"), !intent.snapshotName.contains("\0") else {
            throw LocalUploadCaptureError.unsafePath
        }
        let dir = Darwin.open(captures.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw LocalUploadCaptureError.system(errno) }; defer { close(dir) }
        var parent = stat()
        guard fstat(dir, &parent) == 0, parent.st_uid == geteuid(), parent.st_mode & 0o077 == 0 else {
            throw LocalUploadCaptureError.unsafePath
        }
        let fd = openat(dir, intent.snapshotName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw LocalUploadCaptureError.system(errno) }; defer { close(fd) }
        var before = stat(), after = stat(), entry = stat()
        guard fstat(fd, &before) == 0 else { throw LocalUploadCaptureError.system(errno) }
        guard before.st_mode & S_IFMT == S_IFREG, before.st_uid == geteuid(), before.st_nlink == 1,
              before.st_flags & dataless == 0, before.st_size == intent.byteCount else { throw LocalUploadCaptureError.sourceChanged }
        let reader = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var sha = SHA256(), md5 = Insecure.MD5()
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let bytes = try reader.read(upToCount: 1_048_576), !bytes.isEmpty else { return false }
            sha.update(data: bytes); md5.update(data: bytes); return true
        }) {}
        guard fstat(fd, &after) == 0,
              fstatat(dir, intent.snapshotName, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              before.st_nlink == after.st_nlink, generation(before) == generation(after),
              generation(after) == generation(entry), entry.st_mode & S_IFMT == S_IFREG,
              md5.finalize().map({ String(format: "%02x", $0) }).joined() == intent.expectedMD5 else {
            throw LocalUploadCaptureError.sourceChanged
        }
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func comparisonName(_ snapshotName: String) throws -> String {
        let prefix = "provisional-", suffix = ".body"
        guard snapshotName.hasPrefix(prefix), snapshotName.hasSuffix(suffix),
              snapshotName.count == prefix.count + 64 + suffix.count,
              snapshotName.dropFirst(prefix.count).dropLast(suffix.count).utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw LocalUploadCaptureError.unsafePath }
        return snapshotName + ".compare"
    }

    private static func discardComparisonClone(directory: Int32, name: String, verifyLock: () throws -> Void) throws {
        var old = stat()
        if fstatat(directory, name, &old, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw LocalUploadCaptureError.system(errno) }
            return
        }
        guard old.st_mode & S_IFMT == S_IFREG, old.st_uid == geteuid(), old.st_nlink == 1 else { throw LocalUploadCaptureError.unsafePath }
        try verifyLock()
        var current = stat()
        guard fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              current.st_mode & S_IFMT == S_IFREG, current.st_uid == old.st_uid, current.st_nlink == 1,
              current.st_dev == old.st_dev, current.st_ino == old.st_ino else { throw LocalUploadCaptureError.sourceChanged }
        guard unlinkat(directory, name, 0) == 0, fsync(directory) == 0 else { throw LocalUploadCaptureError.system(errno) }
    }

    /// Recover a disposable comparison clone before releasing its associated
    /// capture slot. The caller holds and verifies the same request lock.
    public static func discardComparisonClone(captures: URL, snapshotName: String,
                                               verifyLock: @Sendable () throws -> Void) throws {
        let temporary = try comparisonName(snapshotName)
        try verifyLock()
        let directory = Darwin.open(captures.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw LocalUploadCaptureError.system(errno) }
        defer { close(directory) }
        var parent = stat(), path = stat()
        guard fstat(directory, &parent) == 0, lstat(captures.path, &path) == 0,
              parent.st_uid == geteuid(), parent.st_mode & 0o077 == 0,
              parent.st_dev == path.st_dev, parent.st_ino == path.st_ino else { throw LocalUploadCaptureError.unsafePath }
        try discardComparisonClone(directory: directory, name: temporary, verifyLock: verifyLock)
    }

    /// Compare a resident source with an already protected provisional body.
    /// The caller holds the request's cross-process lock through this call.
    /// A clone is unlinked before hashing; a crash before unlink leaves only a
    /// fixed-name disposable clone, recoverable under the same request lock.
    public static func compareResidentSource(root: URL, relativePath: String, expectedRootIdentity: String,
                                             expected: LocalFileMetadata, captures: URL, intent: LocalUploadIntent,
                                             expectedSHA256: String, freeSpaceFloor: Int64,
                                             verifyLock: @Sendable () throws -> Void) throws {
        let temporary = try comparisonName(intent.snapshotName)
        guard expectedSHA256.utf8.count == 64, expectedSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              expected.kind == .file, !expected.isDataless, expected.byteCount == intent.byteCount,
              expected.generation == intent.sourceGeneration, freeSpaceFloor >= 0 else { throw LocalUploadCaptureError.unsafePath }
        try verifyLock()
        let storage = try privateStorageURL(root: root, storage: captures)
        guard try metadata(root: root, relativePath: "").identity == expectedRootIdentity,
              try metadata(root: root, relativePath: relativePath) == expected else { throw LocalUploadCaptureError.sourceChanged }
        let source = try openSource(root: root, parts: components(relativePath))
        defer { close(source) }
        var before = stat()
        guard fstat(source, &before) == 0, generation(before) == expected.generation,
              before.st_flags & dataless == 0, before.st_size == intent.byteCount else { throw LocalUploadCaptureError.sourceChanged }
        let directory = Darwin.open(storage.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw LocalUploadCaptureError.system(errno) }
        defer { close(directory) }
        var parent = stat(), pathParent = stat()
        guard fstat(directory, &parent) == 0, lstat(storage.path, &pathParent) == 0,
              parent.st_uid == geteuid(), parent.st_mode & 0o077 == 0,
              parent.st_dev == pathParent.st_dev, parent.st_ino == pathParent.st_ino else { throw LocalUploadCaptureError.unsafePath }
        // Never follow or remove a symlink, hard link, directory, or another
        // user's file from the reserved disposable name.
        try discardComparisonClone(directory: directory, name: temporary, verifyLock: verifyLock)
        var volume = statfs()
        guard fstatfs(directory, &volume) == 0,
              let blocks = UInt64(exactly: volume.f_bavail), let blockSize = UInt64(exactly: volume.f_bsize), blockSize > 0 else { throw LocalUploadCaptureError.unsafePath }
        let (available, overflow) = blocks.multipliedReportingOverflow(by: blockSize)
        let (required, requiredOverflow) = intent.byteCount.addingReportingOverflow(freeSpaceFloor)
        guard !overflow, !requiredOverflow, required >= 0, available >= UInt64(required) else { throw LocalUploadCaptureError.system(ENOSPC) }
        guard fclonefileat(source, directory, temporary, UInt32(CLONE_NOOWNERCOPY)) == 0 else { throw LocalUploadCaptureError.system(errno) }
        var created = stat()
        guard fstatat(directory, temporary, &created, AT_SYMLINK_NOFOLLOW) == 0,
              created.st_mode & S_IFMT == S_IFREG, created.st_uid == geteuid(), created.st_nlink == 1,
              created.st_flags & dataless == 0, created.st_size == before.st_size,
              created.st_ino != before.st_ino else { throw LocalUploadCaptureError.sourceChanged }
        let clone = openat(directory, temporary, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard clone >= 0 else { throw LocalUploadCaptureError.system(errno) }
        defer { close(clone) }
        var opened = stat(), entry = stat()
        guard fstat(clone, &opened) == 0, fstatat(directory, temporary, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              opened.st_dev == created.st_dev, opened.st_ino == created.st_ino,
              entry.st_dev == opened.st_dev, entry.st_ino == opened.st_ino, entry.st_nlink == 1 else { throw LocalUploadCaptureError.sourceChanged }
        try verifyLock()
        guard fstatat(directory, temporary, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              entry.st_mode & S_IFMT == S_IFREG, entry.st_uid == geteuid(), entry.st_nlink == 1,
              entry.st_dev == opened.st_dev, entry.st_ino == opened.st_ino else { throw LocalUploadCaptureError.sourceChanged }
        guard unlinkat(directory, temporary, 0) == 0 else { throw LocalUploadCaptureError.system(errno) }
        var unlinked = stat()
        guard fstat(clone, &unlinked) == 0, unlinked.st_dev == opened.st_dev,
              unlinked.st_ino == opened.st_ino, unlinked.st_nlink == 0 else { throw LocalUploadCaptureError.sourceChanged }
        let reader = FileHandle(fileDescriptor: clone, closeOnDealloc: false)
        var sha = SHA256(), md5 = Insecure.MD5()
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let bytes = try reader.read(upToCount: 1_048_576), !bytes.isEmpty else { return false }
            sha.update(data: bytes); md5.update(data: bytes); return true
        }) {}
        var after = stat(), cloneAfter = stat()
        guard fstat(source, &after) == 0, fstat(clone, &cloneAfter) == 0,
              generation(before) == generation(after), generation(unlinked) == generation(cloneAfter),
              try metadata(root: root, relativePath: "").identity == expectedRootIdentity,
              try metadata(root: root, relativePath: relativePath) == expected,
              sha.finalize().map({ String(format: "%02x", $0) }).joined() == expectedSHA256,
              md5.finalize().map({ String(format: "%02x", $0) }).joined() == intent.expectedMD5 else { throw LocalUploadCaptureError.sourceChanged }
        try verifyLock()
    }

    private static func resolveStorage(_ input: URL) throws -> URL {
        // Foundation may leave a symlink unresolved when its final child does
        // not exist yet. Resolve the closest existing ancestor with realpath
        // before appending new private-directory components.
        var ancestor = input.standardizedFileURL
        var missing: [String] = []
        var value = stat()
        while lstat(ancestor.path, &value) != 0 {
            guard errno == ENOENT, ancestor.path != "/" else { throw LocalUploadCaptureError.unsafePath }
            missing.append(ancestor.lastPathComponent)
            ancestor.deleteLastPathComponent()
        }
        guard let physical = realpath(ancestor.path, nil) else { throw LocalUploadCaptureError.unsafePath }
        defer { free(physical) }
        var result = URL(fileURLWithPath: String(cString: physical))
        for component in missing.reversed() { result.appendPathComponent(component) }
        return result
    }

    public static func privateStorageURL(root: URL, storage: URL) throws -> URL {
        let storage = try resolveStorage(storage), resolvedRoot = try resolveStorage(root)
        guard storage != resolvedRoot, !storage.path.hasPrefix(resolvedRoot.path + "/") else { throw LocalUploadCaptureError.unsafePath }
        return storage
    }

    private static func components(_ path: String) throws -> [String] {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, path.utf8.count <= 4096,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }),
              !NASUploadPolicy.keepsLocalOnly(name: parts.last!, isFolder: false) else {
            NSLog("BinDrive unsafeComponents path=%@ last=%@", path, parts.last ?? "")
            throw LocalUploadCaptureError.unsafePath
        }
        return parts
    }

    private static func openNode(root: URL, parts: [String]) throws -> Int32 {
        // Traversal only needs inode metadata, never directory contents. An
        // O_RDONLY open of a dataless ancestor can request provider hydration
        // and block the discovery worker (including cancellation) indefinitely.
        var parent = Darwin.open(root.path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw LocalUploadCaptureError.system(errno) }
        defer { close(parent) }
        func requireLocalDirectory(_ descriptor: Int32) throws {
            var value = stat()
            guard fstat(descriptor, &value) == 0 else { throw LocalUploadCaptureError.system(errno) }
            guard value.st_flags & dataless == 0 else { throw LocalUploadCaptureError.dataless }
        }
        try requireLocalDirectory(parent)
        for part in parts.dropLast() {
            try Task.checkCancellation()
            let next = openat(parent, part, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else {
                // Missing ancestors are normal after a user moves/deletes a
                // directory. Preserve errno so scheduling can stop that old
                // path instead of endlessly retrying an alleged unsafe path.
                if errno == ELOOP {
                    NSLog("BinDrive unsafePath part=%@ full=%@",
                          part, (parts.dropLast().prefix(while: { $0 != part }) + [part]).joined(separator: "/"))
                    throw LocalUploadCaptureError.unsafePath
                }
                throw LocalUploadCaptureError.system(errno)
            }
            close(parent); parent = next
            // A cloud-only directory may be stat'ed, but resolving even the
            // next component inside it can materialize it. Stop before that.
            try requireLocalDirectory(parent)
        }
        // O_EVTONLY does not ask File Provider to fetch document contents.
        let source = openat(parent, parts.last!, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
        guard source >= 0 else { throw LocalUploadCaptureError.system(errno) }
        var value = stat()
        guard fstat(source, &value) == 0 else { let code = errno; close(source); throw LocalUploadCaptureError.system(code) }
        return source
    }

    private static func openSource(root: URL, parts: [String]) throws -> Int32 {
        let source = try openNode(root: root, parts: parts)
        var value = stat()
        guard fstat(source, &value) == 0 else { let code = errno; close(source); throw LocalUploadCaptureError.system(code) }
        guard value.st_mode & S_IFMT == S_IFREG else { close(source); throw LocalUploadCaptureError.unsupportedType }
        guard value.st_flags & dataless == 0 else { close(source); throw LocalUploadCaptureError.dataless }
        return source
    }

    private static func generation(_ value: stat) -> String {
        "dev=\(value.st_dev);ino=\(value.st_ino);birth=\(value.st_birthtimespec.tv_sec).\(value.st_birthtimespec.tv_nsec);size=\(value.st_size);mtime=\(value.st_mtimespec.tv_sec).\(value.st_mtimespec.tv_nsec);ctime=\(value.st_ctimespec.tv_sec).\(value.st_ctimespec.tv_nsec)"
    }

    /// File metadata only. Do not ask Foundation for contents or resource
    /// values that can materialize a cloud placeholder during discovery.
    public static func metadata(root: URL, relativePath: String) throws -> LocalFileMetadata {
        let descriptor: Int32
        if relativePath.isEmpty {
            descriptor = Darwin.open(root.path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw LocalUploadCaptureError.system(errno) }
        } else { descriptor = try openNode(root: root, parts: components(relativePath)) }
        defer { close(descriptor) }
        var value = stat()
        guard fstat(descriptor, &value) == 0 else { throw LocalUploadCaptureError.system(errno) }
        let kind: LocalFileMetadata.Kind = value.st_mode & S_IFMT == S_IFREG ? .file :
            value.st_mode & S_IFMT == S_IFDIR ? .directory : .other
        return LocalFileMetadata(kind: kind, isDataless: value.st_flags & dataless != 0, byteCount: value.st_size,
            identity: "dev=\(value.st_dev);ino=\(value.st_ino);birth=\(value.st_birthtimespec.tv_sec).\(value.st_birthtimespec.tv_nsec)",
            generation: generation(value))
    }

    /// Read the kernel document identifier from an already inspected inode.
    /// O_EVTONLY and fgetattrlist do not open file contents or hydrate an
    /// evicted placeholder. A hard link is ambiguous as a pathname source.
    public static func documentIdentifier(root: URL, relativePath: String, expected: LocalFileMetadata) throws -> UInt32? {
        guard expected.kind == .file else { throw LocalUploadCaptureError.unsupportedType }
        let descriptor = try openNode(root: root, parts: components(relativePath))
        defer { close(descriptor) }
        var before = stat(), after = stat()
        guard fstat(descriptor, &before) == 0 else { throw LocalUploadCaptureError.system(errno) }
        guard before.st_mode & S_IFMT == S_IFREG,
              generation(before) == expected.generation,
              (before.st_flags & dataless != 0) == expected.isDataless else { throw LocalUploadCaptureError.sourceChanged }
        guard before.st_nlink == 1 else { return nil }
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = UInt32(ATTR_CMN_DOCUMENT_ID)
        var result = (UInt32(0), UInt32(0))
        let size = MemoryLayout<(UInt32, UInt32)>.size
        let status = withUnsafeMutablePointer(to: &result) { fgetattrlist(descriptor, &attributes, $0, size, UInt32(FSOPT_ATTR_CMN_EXTENDED)) }
        guard status == 0 else { throw LocalUploadCaptureError.system(errno) }
        guard result.0 >= UInt32(size), fstat(descriptor, &after) == 0, after.st_nlink == 1,
              generation(after) == expected.generation, try metadata(root: root, relativePath: relativePath) == expected else {
            throw LocalUploadCaptureError.sourceChanged
        }
        return result.1 == 0 ? nil : result.1
    }

    /// Enumerate names from the inspected local directory inode. Never enter a
    /// dataless directory or follow a symlink to discover upload candidates.
    public static func childNames(root: URL, relativePath: String, expected: LocalFileMetadata) throws -> [String] {
        guard expected.kind == .directory, !expected.isDataless else { throw LocalUploadCaptureError.dataless }
        let descriptor: Int32
        if relativePath.isEmpty { descriptor = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        else {
            let node = try openNode(root: root, parts: components(relativePath))
            defer { close(node) }
            var value = stat()
            guard fstat(node, &value) == 0, value.st_flags & dataless == 0 else { throw LocalUploadCaptureError.dataless }
            descriptor = openat(node, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw LocalUploadCaptureError.system(errno) }
        guard let directory = fdopendir(descriptor) else { let code = errno; close(descriptor); throw LocalUploadCaptureError.system(code) }
        defer { closedir(directory) }
        guard try metadata(root: root, relativePath: relativePath).identity == expected.identity else { throw LocalUploadCaptureError.sourceChanged }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw LocalUploadCaptureError.system(errno) }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.append(name) }
            if names.count % 256 == 0 { try Task.checkCancellation() }
            guard names.count <= 100_000 else { throw CocoaError(.fileReadTooLarge) }
        }
        guard try metadata(root: root, relativePath: relativePath) == expected else { throw LocalUploadCaptureError.sourceChanged }
        return names.sorted()
    }

    public static func currentGeneration(root: URL, relativePath: String) throws -> String {
        let source = try openSource(root: root, parts: components(relativePath))
        defer { close(source) }
        var value = stat()
        guard fstat(source, &value) == 0 else { throw LocalUploadCaptureError.system(errno) }
        return generation(value)
    }

    public static func capture(scopeID: String, root: URL, relativePath: String, storage: URL, expectedRootIdentity: String? = nil) throws -> LocalUploadIntent {
        guard !scopeID.isEmpty, scopeID.utf8.count <= 256, !scopeID.contains("\0") else {
            throw LocalUploadCaptureError.unsafePath
        }
        let root = root.standardizedFileURL
        let rootIdentity = try metadata(root: root, relativePath: "").identity
        if let expectedRootIdentity, expectedRootIdentity != rootIdentity { throw LocalUploadCaptureError.sourceChanged }
        let storage = try privateStorageURL(root: root, storage: storage)
        let parts = try components(relativePath)
        let source = try openSource(root: root, parts: parts)
        defer { close(source) }
        var before = stat()
        guard fstat(source, &before) == 0 else { throw LocalUploadCaptureError.system(errno) }
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let destination = Darwin.open(storage.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard destination >= 0 else {
            NSLog("BinDrive capture storageOpenFailed errno=%d path=%@", errno, storage.path)
            throw LocalUploadCaptureError.unsafePath
        }
        defer { close(destination) }
        let name = UUID().uuidString + ".body"
        guard fclonefileat(source, destination, name, UInt32(CLONE_NOOWNERCOPY)) == 0 else {
            // A byte-copy fallback could hydrate a raced cloud-only file.
            let code = errno
            NSLog("BinDrive capture stage=clone errno=%d", code)
            throw LocalUploadCaptureError.system(code)
        }
        var retained = false
        defer { if !retained { _ = unlinkat(destination, name, 0) } }
        var captured = stat(), after = stat()
        guard fstatat(destination, name, &captured, AT_SYMLINK_NOFOLLOW) == 0,
              fstat(source, &after) == 0 else { throw LocalUploadCaptureError.system(errno) }
        guard captured.st_mode & S_IFMT == S_IFREG, captured.st_flags & dataless == 0,
              captured.st_nlink == 1, captured.st_ino != before.st_ino,
              captured.st_size == before.st_size,
              generation(before) == generation(after),
              try currentGeneration(root: root, relativePath: relativePath) == generation(before) else {
            throw LocalUploadCaptureError.sourceChanged
        }
        let payload = storage.appendingPathComponent(name)
        let reader = try FileHandle(forReadingFrom: payload)
        defer { try? reader.close() }
        var digest = Insecure.MD5()
        // FileHandle bridges through autoreleased NSData on macOS. A detached
        // capture can outlive the usual run-loop pool, retaining every chunk
        // until the entire multi-GB hash returns. Drain each bounded chunk.
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let bytes = try reader.read(upToCount: 1_048_576), !bytes.isEmpty else { return false }
            digest.update(data: bytes)
            return true
        }) {}
        guard try metadata(root: root, relativePath: "").identity == rootIdentity,
              try currentGeneration(root: root, relativePath: relativePath) == generation(before) else {
            throw LocalUploadCaptureError.sourceChanged
        }
        guard fchmodat(destination, name, S_IRUSR, 0) == 0 else { throw LocalUploadCaptureError.system(errno) }
        let md5 = digest.finalize().map { String(format: "%02x", $0) }.joined()
        let intent = LocalUploadIntent(scopeID: scopeID, relativePath: relativePath, sourceGeneration: generation(before),
            byteCount: Int64(before.st_size), snapshotName: name, expectedMD5: md5)
        retained = true
        return intent
    }

    /// Verify the current resident generation without requesting cloud content.
    /// Read an unlinked copy-on-write clone so no persistent file is created.
    public static func residentBaselineSHA256(root: URL, relativePath: String, rootIdentity: String,
                                              expectedGeneration: String, storage: URL) throws -> String {
        guard try metadata(root: root, relativePath: "").identity == rootIdentity else { throw LocalUploadCaptureError.sourceChanged }
        let source = try openSource(root: root, parts: components(relativePath))
        defer { close(source) }
        var before = stat()
        guard fstat(source, &before) == 0, generation(before) == expectedGeneration, before.st_flags & dataless == 0,
              before.st_nlink == 1 else { throw LocalUploadCaptureError.sourceChanged }
        let directoryURL = try privateStorageURL(root: root, storage: storage)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let directory = Darwin.open(directoryURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw LocalUploadCaptureError.system(errno) }
        defer { close(directory) }
        var folder = stat()
        guard fstat(directory, &folder) == 0, folder.st_uid == geteuid(), folder.st_mode & 0o077 == 0 else {
            throw LocalUploadCaptureError.unsafePath
        }
        let name = UUID().uuidString + ".verify"
        guard fclonefileat(source, directory, name, UInt32(CLONE_NOOWNERCOPY)) == 0 else {
            throw LocalUploadCaptureError.system(errno)
        }
        var linked = true
        defer { if linked { _ = unlinkat(directory, name, 0) } }
        let clone = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard clone >= 0 else { throw LocalUploadCaptureError.system(errno) }
        defer { close(clone) }
        var captured = stat(), entry = stat()
        guard fstat(clone, &captured) == 0, fstatat(directory, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              captured.st_mode & S_IFMT == S_IFREG, captured.st_uid == geteuid(),
              captured.st_ino == entry.st_ino, captured.st_dev == entry.st_dev,
              captured.st_ino != before.st_ino, captured.st_size == before.st_size,
              captured.st_nlink == 1, captured.st_flags & dataless == 0 else {
            throw LocalUploadCaptureError.sourceChanged
        }
        guard unlinkat(directory, name, 0) == 0 else { throw LocalUploadCaptureError.system(errno) }
        linked = false
        let reader = FileHandle(fileDescriptor: clone, closeOnDealloc: false)
        var digest = SHA256()
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let bytes = try reader.read(upToCount: 1_048_576), !bytes.isEmpty else { return false }
            digest.update(data: bytes)
            return true
        }) {}
        guard try metadata(root: root, relativePath: "").identity == rootIdentity,
              try currentGeneration(root: root, relativePath: relativePath) == expectedGeneration else {
            throw LocalUploadCaptureError.sourceChanged
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Compute digests of a File Provider staging file without creating a new
    /// capture copy, so repeated retries of identical bytes can safely reuse an
    /// already verified unbound capture.
    public static func systemStagingDigests(contents: URL) throws -> (byteCount: Int64, sha256: String, md5: String) {
        guard contents.isFileURL else { throw LocalUploadCaptureError.unsafePath }
        let access = contents.startAccessingSecurityScopedResource()
        defer { if access { contents.stopAccessingSecurityScopedResource() } }
        let source = Darwin.open(contents.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard source >= 0 else { throw LocalUploadCaptureError.system(errno) }
        defer { close(source) }
        var before = stat(), after = stat()
        guard fstat(source, &before) == 0 else { throw LocalUploadCaptureError.system(errno) }
        guard before.st_mode & S_IFMT == S_IFREG else { throw LocalUploadCaptureError.unsupportedType }
        guard before.st_flags & dataless == 0 else { throw LocalUploadCaptureError.dataless }
        let reader = FileHandle(fileDescriptor: source, closeOnDealloc: false)
        var sha = SHA256(), md5 = Insecure.MD5()
        var total: Int64 = 0
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let bytes = try reader.read(upToCount: 1_048_576), !bytes.isEmpty else { return false }
            total += Int64(bytes.count)
            sha.update(data: bytes); md5.update(data: bytes); return true
        }) {}
        guard fstat(source, &after) == 0,
              total == before.st_size,
              generation(before) == generation(after) else {
            throw LocalUploadCaptureError.sourceChanged
        }
        return (
            byteCount: total,
            sha256: sha.finalize().map { String(format: "%02x", $0) }.joined(),
            md5: md5.finalize().map { String(format: "%02x", $0) }.joined()
        )
    }

    /// A native File Provider callback grants access to the supplied staging
    /// file, not necessarily its parent directory. Open that exact regular
    /// file; never traverse its parent or use this path for visible cloud files.
    public static func captureSystemStaging(scopeID: String, contents: URL, userRoot: URL, storage: URL) throws -> LocalUploadIntent {
        try captureSystemStaging(scopeID: scopeID, contents: contents, userRoot: userRoot, storage: storage, useClone: true)
    }

    /// A budgeted provisional capture has a stable, ledger-assigned name.
    /// Replaying after a crash may reuse it only after comparing the complete
    /// staged bytes and rechecking both file generations.
    public static func captureSystemStaging(scopeID: String, contents: URL, userRoot: URL, storage: URL,
                                            reservedName: String, expectedByteCount: Int64, requireExisting: Bool = false) throws -> LocalUploadIntent {
        try captureSystemStaging(scopeID: scopeID, contents: contents, userRoot: userRoot, storage: storage,
                                 useClone: true, reservedName: reservedName, expectedByteCount: expectedByteCount, requireExisting: requireExisting)
    }

    static func captureSystemStaging(scopeID: String, contents: URL, userRoot: URL, storage: URL, useClone: Bool,
                                     reservedName: String? = nil, expectedByteCount: Int64? = nil, requireExisting: Bool = false) throws -> LocalUploadIntent {
        guard contents.isFileURL, !scopeID.isEmpty, scopeID.utf8.count <= 256, !scopeID.contains("\0") else {
            throw LocalUploadCaptureError.unsafePath
        }
        let name = contents.lastPathComponent
        _ = try components(name)
        let access = contents.startAccessingSecurityScopedResource()
        defer { if access { contents.stopAccessingSecurityScopedResource() } }
        let source = Darwin.open(contents.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard source >= 0 else {
            let code = errno; NSLog("BinDrive system staging stage=open errno=%d", code)
            throw LocalUploadCaptureError.system(code)
        }
        defer { close(source) }
        var before = stat()
        guard fstat(source, &before) == 0 else { throw LocalUploadCaptureError.system(errno) }
        guard before.st_mode & S_IFMT == S_IFREG else { throw LocalUploadCaptureError.unsupportedType }
        guard before.st_flags & dataless == 0 else { throw LocalUploadCaptureError.dataless }
        if let expectedByteCount, expectedByteCount != before.st_size { throw LocalUploadCaptureError.sourceChanged }
        let destinationURL = try privateStorageURL(root: userRoot, storage: storage)
        try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let directory = Darwin.open(destinationURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw LocalUploadCaptureError.system(errno) }
        defer { close(directory) }
        let snapshot: String
        if let reservedName {
            let prefix = "provisional-", suffix = ".body"
            guard reservedName.hasPrefix(prefix), reservedName.hasSuffix(suffix),
                  reservedName.utf8.count == prefix.utf8.count + 64 + suffix.utf8.count else { throw LocalUploadCaptureError.unsafePath }
            let digest = reservedName.dropFirst(prefix.count).dropLast(suffix.count)
            guard digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw LocalUploadCaptureError.unsafePath }
            var parent = stat(), existing = stat()
            guard fstat(directory, &parent) == 0, parent.st_uid == geteuid(), parent.st_mode & 0o077 == 0 else { throw LocalUploadCaptureError.unsafePath }
            if fstatat(directory, reservedName, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
                return try recoverSystemStaging(scopeID: scopeID, name: name, source: source, before: before,
                                                directory: directory, snapshot: reservedName)
            }
            guard errno == ENOENT else { throw LocalUploadCaptureError.system(errno) }
            guard !requireExisting else { throw LocalUploadCaptureError.sourceChanged }
            snapshot = reservedName
        } else {
            guard !requireExisting else { throw LocalUploadCaptureError.unsafePath }
            snapshot = UUID().uuidString + ".body"
        }
        var retained = false
        var ownsSnapshot = false
        defer { if ownsSnapshot && !retained { _ = unlinkat(directory, snapshot, 0) } }
        if !useClone || fclonefileat(source, directory, snapshot, UInt32(CLONE_NOOWNERCOPY)) != 0 {
            let code = useClone ? errno : EXDEV
            guard code == EPERM || code == EXDEV || code == ENOTSUP || code == EOPNOTSUPP else {
                throw LocalUploadCaptureError.system(code)
            }
            let output = openat(directory, snapshot, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
            guard output >= 0 else { throw LocalUploadCaptureError.system(errno) }
            ownsSnapshot = true
            defer { close(output) }
            let reader = FileHandle(fileDescriptor: source, closeOnDealloc: false)
            let writer = FileHandle(fileDescriptor: output, closeOnDealloc: false)
            while try autoreleasepool(invoking: {
                try Task.checkCancellation()
                guard let data = try reader.read(upToCount: 1_048_576), !data.isEmpty else { return false }
                try writer.write(contentsOf: data)
                return true
            }) {}
            guard fsync(output) == 0 else { throw LocalUploadCaptureError.system(errno) }
        } else { ownsSnapshot = true }
        var copied = stat(), after = stat()
        guard fstatat(directory, snapshot, &copied, AT_SYMLINK_NOFOLLOW) == 0,
              fstat(source, &after) == 0 else { throw LocalUploadCaptureError.system(errno) }
        guard copied.st_mode & S_IFMT == S_IFREG, copied.st_flags & dataless == 0,
              copied.st_nlink == 1, (copied.st_dev != before.st_dev || copied.st_ino != before.st_ino),
              copied.st_size == before.st_size, generation(before) == generation(after) else {
            throw LocalUploadCaptureError.sourceChanged
        }
        let reader = try FileHandle(forReadingFrom: destinationURL.appendingPathComponent(snapshot))
        defer { try? reader.close() }
        var digest = Insecure.MD5()
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let data = try reader.read(upToCount: 1_048_576), !data.isEmpty else { return false }
            digest.update(data: data)
            return true
        }) {}
        guard fstat(source, &after) == 0, generation(before) == generation(after) else {
            throw LocalUploadCaptureError.sourceChanged
        }
        guard fchmodat(directory, snapshot, S_IRUSR, 0) == 0 else { throw LocalUploadCaptureError.system(errno) }
        if reservedName != nil {
            let owned = openat(directory, snapshot, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard owned >= 0 else { throw LocalUploadCaptureError.system(errno) }
            defer { close(owned) }
            var file = stat(), entry = stat()
            guard fstat(owned, &file) == 0, fstatat(directory, snapshot, &entry, AT_SYMLINK_NOFOLLOW) == 0,
                  file.st_dev == copied.st_dev, file.st_ino == copied.st_ino,
                  file.st_dev == entry.st_dev, file.st_ino == entry.st_ino,
                  file.st_nlink == 1, fsync(owned) == 0, fsync(directory) == 0,
                  fstat(source, &after) == 0, generation(before) == generation(after) else { throw LocalUploadCaptureError.sourceChanged }
        }
        let md5 = digest.finalize().map { String(format: "%02x", $0) }.joined()
        let intent = LocalUploadIntent(scopeID: scopeID, relativePath: name, sourceGeneration: generation(before),
            byteCount: Int64(before.st_size), snapshotName: snapshot, expectedMD5: md5)
        retained = true
        return intent
    }

    private static func recoverSystemStaging(scopeID: String, name: String, source: Int32, before: stat,
                                             directory: Int32, snapshot: String) throws -> LocalUploadIntent {
        let captured = openat(directory, snapshot, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard captured >= 0 else { throw LocalUploadCaptureError.system(errno) }
        defer { close(captured) }
        var first = stat(), after = stat(), entry = stat(), sourceAfter = stat()
        guard fstat(captured, &first) == 0, first.st_mode & S_IFMT == S_IFREG,
              first.st_uid == geteuid(), first.st_nlink == 1, first.st_flags & dataless == 0,
              first.st_size == before.st_size, (first.st_dev != before.st_dev || first.st_ino != before.st_ino) else {
            throw LocalUploadCaptureError.sourceChanged
        }
        func hashes(_ descriptor: Int32) throws -> (String, String) {
            let reader = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
            var sha = SHA256(), md5 = Insecure.MD5()
            while try autoreleasepool(invoking: {
                try Task.checkCancellation()
                guard let bytes = try reader.read(upToCount: 1_048_576), !bytes.isEmpty else { return false }
                sha.update(data: bytes); md5.update(data: bytes); return true
            }) {}
            return (sha.finalize().map { String(format: "%02x", $0) }.joined(), md5.finalize().map { String(format: "%02x", $0) }.joined())
        }
        let sourceHashes = try hashes(source), capturedHashes = try hashes(captured)
        guard sourceHashes.0 == capturedHashes.0, sourceHashes.1 == capturedHashes.1,
              fstat(source, &sourceAfter) == 0, generation(sourceAfter) == generation(before),
              fstat(captured, &after) == 0, fstatat(directory, snapshot, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              generation(first) == generation(after), generation(after) == generation(entry),
              after.st_nlink == 1, entry.st_nlink == 1 else { throw LocalUploadCaptureError.sourceChanged }
        guard fchmod(captured, S_IRUSR) == 0, fsync(captured) == 0, fsync(directory) == 0 else { throw LocalUploadCaptureError.system(errno) }
        guard fstat(source, &sourceAfter) == 0, generation(sourceAfter) == generation(before) else { throw LocalUploadCaptureError.sourceChanged }
        return LocalUploadIntent(scopeID: scopeID, relativePath: name, sourceGeneration: generation(before),
                                 byteCount: Int64(before.st_size), snapshotName: snapshot, expectedMD5: capturedHashes.1)
    }
}
