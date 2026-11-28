import Foundation
import Darwin

/// Cross-process ownership of one provisional callback handoff. A fixed set
/// of durable lock files bounds filesystem growth. Lock files and their parent
/// must never be removed or replaced while the journal is active: unlinking a
/// locked file could create two independent locks for the same request.
public final class RebuildProvisionalRequestLock: @unchecked Sendable {
    private let baseURL, directoryURL: URL
    private let name, requestID: String
    private let baseFD, directoryFD, lockFD: Int32
    private let baseDevice, baseInode, directoryDevice, directoryInode, lockDevice, lockInode: UInt64

    private init(baseURL: URL, directoryURL: URL, name: String, requestID: String,
                 baseFD: Int32, directoryFD: Int32, lockFD: Int32,
                 base: stat, directory: stat, lock: stat) {
        self.baseURL = baseURL; self.directoryURL = directoryURL; self.name = name; self.requestID = requestID
        self.baseFD = baseFD; self.directoryFD = directoryFD; self.lockFD = lockFD
        baseDevice = UInt64(bitPattern: Int64(base.st_dev)); baseInode = base.st_ino
        directoryDevice = UInt64(bitPattern: Int64(directory.st_dev)); directoryInode = directory.st_ino
        lockDevice = UInt64(bitPattern: Int64(lock.st_dev)); lockInode = lock.st_ino
    }

    deinit { Darwin.close(lockFD); Darwin.close(directoryFD); Darwin.close(baseFD) }

    /// The owning journal determines base and directory names. No caller may
    /// select an alternate lock directory for the same journal.
    static func acquire(baseURL: URL, directoryName: String, requestID: String) throws -> RebuildProvisionalRequestLock {
        guard baseURL.isFileURL, KernelEncoding.validToken(requestID), KernelEncoding.validToken(directoryName),
              !directoryName.contains("/"), directoryName != ".", directoryName != ".." else { throw KernelError.invalidInput }
        let baseFD = Darwin.open(baseURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard baseFD >= 0 else { throw KernelError.unsafeDatabase }
        var ownsBase = true; defer { if ownsBase { Darwin.close(baseFD) } }
        var base = stat(), basePath = stat()
        guard fstat(baseFD, &base) == 0, lstat(baseURL.path, &basePath) == 0,
              base.st_mode & S_IFMT == S_IFDIR, base.st_uid == geteuid(), base.st_mode & 0o077 == 0,
              base.st_dev == basePath.st_dev, base.st_ino == basePath.st_ino else { throw KernelError.unsafeDatabase }
        if mkdirat(baseFD, directoryName, 0o700) != 0 && errno != EEXIST { throw KernelError.unsafeDatabase }
        let dirFD = openat(baseFD, directoryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { throw KernelError.unsafeDatabase }
        var ownsDirectory = true; defer { if ownsDirectory { Darwin.close(dirFD) } }
        var directory = stat(), directoryEntry = stat()
        guard fstat(dirFD, &directory) == 0, fstatat(baseFD, directoryName, &directoryEntry, AT_SYMLINK_NOFOLLOW) == 0,
              directory.st_mode & S_IFMT == S_IFDIR, directory.st_uid == geteuid(), directory.st_mode & 0o077 == 0,
              directory.st_dev == directoryEntry.st_dev, directory.st_ino == directoryEntry.st_ino else { throw KernelError.unsafeDatabase }
        let stripe = String(KernelEncoding.hash(Data(requestID.utf8)).prefix(2))
        let lockFD = openat(dirFD, stripe, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { throw KernelError.unsafeDatabase }
        var ownsLock = true; defer { if ownsLock { Darwin.close(lockFD) } }
        var lock = stat(), lockEntry = stat()
        guard fstat(lockFD, &lock) == 0, lock.st_mode & S_IFMT == S_IFREG, lock.st_uid == geteuid(),
              lock.st_mode & 0o077 == 0, lock.st_nlink == 1 else { throw KernelError.unsafeDatabase }
        if flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
            if errno == EWOULDBLOCK || errno == EAGAIN { throw KernelError.busy }
            throw KernelError.unsafeDatabase
        }
        guard fstatat(dirFD, stripe, &lockEntry, AT_SYMLINK_NOFOLLOW) == 0,
              lock.st_dev == lockEntry.st_dev, lock.st_ino == lockEntry.st_ino, lockEntry.st_nlink == 1 else { throw KernelError.unsafeDatabase }
        let result = RebuildProvisionalRequestLock(baseURL: baseURL, directoryURL: baseURL.appendingPathComponent(directoryName),
            name: stripe, requestID: requestID, baseFD: baseFD, directoryFD: dirFD, lockFD: lockFD,
            base: base, directory: directory, lock: lock)
        ownsLock = false; ownsDirectory = false; ownsBase = false
        return result
    }

    /// Invoke immediately before responding to the real system callback. It
    /// checks the locked inode and both directory paths still refer to the
    /// same owned objects; it is not proof that File Provider accepted a reply.
    public func verify(requestID: String) throws {
        guard self.requestID.utf8.elementsEqual(requestID.utf8) else { throw KernelError.conflict }
        var base = stat(), basePath = stat(), directory = stat(), directoryPath = stat(), lock = stat(), lockPath = stat()
        guard fstat(baseFD, &base) == 0, lstat(baseURL.path, &basePath) == 0,
              fstat(directoryFD, &directory) == 0, lstat(directoryURL.path, &directoryPath) == 0,
              fstat(lockFD, &lock) == 0, fstatat(directoryFD, name, &lockPath, AT_SYMLINK_NOFOLLOW) == 0,
              base.st_mode & S_IFMT == S_IFDIR, directory.st_mode & S_IFMT == S_IFDIR,
              lock.st_mode & S_IFMT == S_IFREG, lockPath.st_mode & S_IFMT == S_IFREG,
              base.st_uid == geteuid(), directory.st_uid == geteuid(), lock.st_uid == geteuid(),
              base.st_mode & 0o077 == 0, directory.st_mode & 0o077 == 0, lock.st_mode & 0o077 == 0,
              lock.st_nlink == 1, lockPath.st_nlink == 1,
              UInt64(bitPattern: Int64(base.st_dev)) == baseDevice, base.st_ino == baseInode,
              basePath.st_dev == base.st_dev, basePath.st_ino == base.st_ino,
              UInt64(bitPattern: Int64(directory.st_dev)) == directoryDevice, directory.st_ino == directoryInode,
              directoryPath.st_dev == directory.st_dev, directoryPath.st_ino == directory.st_ino,
              UInt64(bitPattern: Int64(lock.st_dev)) == lockDevice, lock.st_ino == lockInode,
              lockPath.st_dev == lock.st_dev, lockPath.st_ino == lock.st_ino else { throw KernelError.conflict }
    }

    /// The synchronous system completion must run inside this closure so the
    /// lock remains held from the final identity check until the reply returns.
    public func withVerifiedLock<T>(requestID: String, _ body: () throws -> T) throws -> T {
        try verify(requestID: requestID)
        return try withExtendedLifetime(self) { try body() }
    }

    func verify(requestID: String, baseURL: URL, directoryName: String) throws {
        guard self.baseURL.standardizedFileURL == baseURL.standardizedFileURL,
              directoryURL.standardizedFileURL == baseURL.appendingPathComponent(directoryName).standardizedFileURL else { throw KernelError.wrongScope }
        try verify(requestID: requestID)
    }
}
