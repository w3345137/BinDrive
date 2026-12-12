import Foundation
import Darwin

public struct LocalInventoryResult: Codable, Sendable {
    public let path: String
    public let status: String
    public let rootIdentity: String?
    public let identity: String?
    public let generation: String?
    public let kind: ObjectKind?
    public let presence: LocalPresence?
    public let size: Int64?
}

/// Metadata-only observation. O_EVTONLY handles do not request content, and a
/// dataless ancestor is a boundary, never evidence that its children are absent.
public enum LocalInventory {
    /// Resolve an inode only on the verified root's filesystem. The result is
    /// merely a candidate path; callers must separately prove system request,
    /// parent, frozen identity and remote ownership before accepting it.
    public static func directoryURL(root: URL, expectedRootIdentity: String, inode: UInt64) -> URL? {
        itemURL(root: root, expectedRootIdentity: expectedRootIdentity, inode: inode, kind: .directory)
    }

    /// Resolve only as a candidate for a negative safety check. A matching
    /// inode inside the root is enough to hold a deletion; failure to resolve
    /// it is not evidence that the object was deleted or moved to the trash.
    public static func itemURL(root: URL, expectedRootIdentity: String, inode: UInt64, kind: ObjectKind) -> URL? {
        guard inode > 0 else { return nil }
        let fd = Darwin.open(root.path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var before = stat(), after = stat(), pathAfter = stat(), volume = statfs()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFDIR, before.st_flags & 0x40000000 == 0,
              identity(before) == expectedRootIdentity, fstatfs(fd, &volume) == 0 else { return nil }
        var fsid = volume.f_fsid, buffer = [CChar](repeating: 0, count: 4096)
        let length = fsgetpath(&buffer, buffer.count, &fsid, inode)
        guard length > 0, length < buffer.count else { return nil }
        let resolved = URL(fileURLWithPath: String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)).standardizedFileURL
        let rootPath = root.standardizedFileURL.path, path = resolved.path
        guard path.hasPrefix(rootPath + "/") else { return nil }
        let relative = String(path.dropFirst(rootPath.count + 1))
        let current = inspect(root: root, relativePath: relative)
        guard current.status == "present", current.kind == kind, current.rootIdentity == expectedRootIdentity,
              let localIdentity = current.identity,
              localIdentity.split(separator: ";").contains(Substring("dev=\(before.st_dev)")),
              localIdentity.split(separator: ";").contains(Substring("ino=\(inode)")),
              fstat(fd, &after) == 0, lstat(root.path, &pathAfter) == 0,
              identity(after) == expectedRootIdentity, identity(pathAfter) == expectedRootIdentity else { return nil }
        return resolved
    }

    /// This is a one-way guard: finding a bound inode holds the request.
    /// Failure to find it does not establish identity or deletion intent.
    public static func rejectLiveBoundSources(root: URL, expectedRootIdentity: String, originalPath: String, kind: ObjectKind,
                                              bindings: [KernelNativeIdentityBinding], verifiedTrashIdentity: String? = nil,
                                              confirmedSuccessors: [String: String] = [:]) throws {
        let original = inspect(root: root, relativePath: originalPath)
        guard original.rootIdentity == expectedRootIdentity else { throw KernelError.conflict }
        // Even without a binding, a present replacement or an unobservable
        // ancestor makes a remote deletion unsafe. Only a directly verified
        // absent leaf may pass this negative check.
        guard original.status == "absent" else { throw KernelError.conflict }
        for binding in bindings {
            guard binding.rootIdentity == expectedRootIdentity else { throw KernelError.conflict }
            let parts = binding.localIdentity.split(separator: ";", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0].hasPrefix("dev="), parts[1].hasPrefix("ino="), parts[2].hasPrefix("birth="),
                  let inode = UInt64(parts[1].dropFirst(4)), inode > 0 else { throw KernelError.conflict }
            if let live = itemURL(root: root, expectedRootIdentity: expectedRootIdentity, inode: inode, kind: kind) {
                let prefix = root.standardizedFileURL.path + "/.Trash/"
                let relative = String(live.path.dropFirst(root.standardizedFileURL.path.count + 1))
                let observed = inspect(root: root, relativePath: relative)
                if kind == .file, relative != originalPath, !relative.hasPrefix(".Trash/"),
                   let generation = observed.generation, confirmedSuccessors[relative] == generation { continue }
                // Only an independently native-ID-verified system-trash item
                // may survive the negative check for a genuine trash callback.
                guard let verifiedTrashIdentity, matchesVerifiedTrashBinding(binding.localIdentity, verifiedTrashIdentity),
                      live.path.hasPrefix(prefix), observed.identity == verifiedTrashIdentity else {
                    throw KernelError.conflict
                }
            }
        }
    }

    static func matchesVerifiedTrashBinding(_ bound: String, _ observed: String) -> Bool {
        if bound == observed { return true }
        let original = bound.split(separator: ";")
        let current = observed.split(separator: ";")
        // APFS/File Provider can lose the birth timestamp when moving an item
        // into Trash. Allow that representation change only after the system
        // verified the native ID, and never accept two different known births.
        guard original.count == 3, current.count == 3,
              original[0].hasPrefix("dev="), original[1].hasPrefix("ino="),
              original[0] == current[0], original[1] == current[1],
              original[2].hasPrefix("birth="), current[2].hasPrefix("birth=") else { return false }
        return original[2] == "birth=0.0" || current[2] == "birth=0.0"
    }

    /// Prove that the original physical inode no longer exists anywhere on
    /// the current root's filesystem. Never enumerate directories or read
    /// data. Unsupported volumes, access failures and inode reuse all hold.
    public static func confirmsMissingInode(root: URL, expectedRootIdentity: String, localIdentity: String) -> Bool {
        let parts = localIdentity.split(separator: ";", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].hasPrefix("dev="), parts[1].hasPrefix("ino="), parts[2].hasPrefix("birth="),
              let device = Int64(parts[0].dropFirst(4)), let inode = UInt64(parts[1].dropFirst(4)), inode > 0 else { return false }
        let birth = parts[2].dropFirst(6).split(separator: ".", omittingEmptySubsequences: false)
        guard birth.count == 2, Int64(birth[0]) != nil, let nanos = Int64(birth[1]), (0..<1_000_000_000).contains(nanos) else { return false }
        let fd = Darwin.open(root.path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var rootBefore = stat(), rootAfter = stat(), pathAfter = stat(), volumeBefore = statfs(), volumeAfter = statfs()
        guard fstat(fd, &rootBefore) == 0, rootBefore.st_mode & S_IFMT == S_IFDIR,
              rootBefore.st_flags & 0x40000000 == 0, identity(rootBefore) == expectedRootIdentity,
              Int64(rootBefore.st_dev) == device, fstatfs(fd, &volumeBefore) == 0 else { return false }
        func missing(_ fsid: fsid_t) -> Bool {
            var fsid = fsid, buffer = [CChar](repeating: 0, count: 4096)
            let value = fsgetpath(&buffer, buffer.count, &fsid, inode)
            return value < 0 && errno == ENOENT
        }
        guard missing(volumeBefore.f_fsid), fstat(fd, &rootAfter) == 0, lstat(root.path, &pathAfter) == 0,
              identity(rootAfter) == expectedRootIdentity, identity(pathAfter) == expectedRootIdentity,
              fstatfs(fd, &volumeAfter) == 0,
              volumeBefore.f_fsid.val.0 == volumeAfter.f_fsid.val.0,
              volumeBefore.f_fsid.val.1 == volumeAfter.f_fsid.val.1 else { return false }
        guard missing(volumeAfter.f_fsid), fstat(fd, &rootAfter) == 0, lstat(root.path, &pathAfter) == 0,
              identity(rootAfter) == expectedRootIdentity, identity(pathAfter) == expectedRootIdentity else { return false }
        return true
    }

    public static func inspect(root: URL, relativePath: String) -> LocalInventoryResult {
        var rootIdentity: String?
        func result(_ status: String, _ info: stat? = nil, kind: ObjectKind? = nil,
                    presence: LocalPresence? = nil) -> LocalInventoryResult {
            .init(path: relativePath, status: status, rootIdentity: rootIdentity,
                  identity: info.map(identity), generation: info.map(generation), kind: kind,
                  presence: presence, size: info.map { Int64($0.st_size) })
        }
        guard KernelEncoding.validPath(relativePath) else { return result("invalidPath") }
        let rootFD = Darwin.open(root.path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else { return result("rootUnavailable") }
        defer { Darwin.close(rootFD) }
        var rootInfo = stat()
        guard fstat(rootFD, &rootInfo) == 0, rootInfo.st_mode & S_IFMT == S_IFDIR else { return result("rootUnavailable") }
        rootIdentity = identity(rootInfo)
        guard rootInfo.st_flags & 0x40000000 == 0 else { return result("ancestorPlaceholder") }
        var current = dup(rootFD)
        guard current >= 0 else { return result("unavailable") }
        defer { if current >= 0 { Darwin.close(current) } }
        let parts = relativePath.split(separator: "/").map(String.init)
        var ancestors = [identity(rootInfo)]
        for (index, component) in parts.enumerated() {
            var info = stat()
            if fstatat(current, component, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { return result("unavailable") }
                // Missing an ancestor cannot establish whether a child is a
                // new remote item; its parent must be materialized first.
                guard index == parts.count - 1 else { return result("ancestorAbsent") }
                var check = dup(rootFD)
                guard check >= 0 else { return result("unavailable") }
                defer { Darwin.close(check) }
                for (i, part) in parts.dropLast().enumerated() {
                    let next = openat(check, part, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
                    guard next >= 0 else { return result("ancestorChanged") }
                    var opened = stat()
                    guard fstat(next, &opened) == 0, opened.st_mode & S_IFMT == S_IFDIR,
                          opened.st_flags & 0x40000000 == 0, identity(opened) == ancestors[i + 1] else {
                        Darwin.close(next); return result("ancestorChanged")
                    }
                    Darwin.close(check); check = next
                }
                var second = stat(), rootNow = stat()
                guard fstatat(check, component, &second, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT,
                      lstat(root.path, &rootNow) == 0, identity(rootNow) == rootIdentity else { return result("ancestorChanged") }
                return result("absent")
            }
            let kind: ObjectKind?
            switch info.st_mode & S_IFMT {
            case S_IFREG: kind = .file
            case S_IFDIR: kind = .directory
            default: return result("unsupported", info)
            }
            let placeholder = info.st_flags & 0x40000000 != 0
            if index == parts.count - 1 {
                var now = stat()
                guard lstat(root.path, &now) == 0, identity(now) == rootIdentity else { return result("rootChanged") }
                return result("present", info, kind: kind, presence: placeholder ? .placeholder : .materialized)
            }
            guard kind == .directory else { return result("ancestorNotDirectory") }
            guard !placeholder else { return result("ancestorPlaceholder") }
            let next = openat(current, component, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { return result("ancestorUnavailable") }
            var opened = stat()
            guard fstat(next, &opened) == 0, identity(opened) == identity(info),
                  opened.st_mode & S_IFMT == S_IFDIR, opened.st_flags & 0x40000000 == 0 else {
                Darwin.close(next); return result("ancestorChanged")
            }
            Darwin.close(current); current = next
            ancestors.append(identity(opened))
        }
        return result("invalidPath")
    }
    private static func identity(_ value: stat) -> String {
        "dev=\(value.st_dev);ino=\(value.st_ino);birth=\(value.st_birthtimespec.tv_sec).\(value.st_birthtimespec.tv_nsec)"
    }
    private static func generation(_ value: stat) -> String {
        identity(value) + ";size=\(value.st_size);mtime=\(value.st_mtimespec.tv_sec).\(value.st_mtimespec.tv_nsec);ctime=\(value.st_ctimespec.tv_sec).\(value.st_ctimespec.tv_nsec)"
    }
}
