import Foundation
import Darwin

public enum SyncWriterMode: String, Codable, Sendable { case legacy, quiescing, kernel }
public struct SyncWriterState: Codable, Equatable, Sendable {
    public let version: Int
    public let mode: SyncWriterMode
    public let epoch: String
}
public enum SyncWriterFenceError: Error { case busy, invalidState, wrongOwner, staleEpoch, system(Int32) }

/// Retain through the whole async mutation, including response persistence.
/// Closing the descriptor releases the cross-process shared lock; no timeout
/// or PID reuse can steal it from a live writer.
public final class SyncWriterPermit: Sendable {
    public let state: SyncWriterState
    private let descriptor: Int32
    fileprivate init(_ fd: Int32, state: SyncWriterState) { descriptor = fd; self.state = state }
    deinit { Darwin.close(descriptor) }
}

/// Held only while an explicitly quiesced ledger migration runs. The
/// exclusive lock prevents another process from resuming a writer mid-change.
public final class SyncQuiescencePermit: Sendable {
    public let state: SyncWriterState
    private let descriptor: Int32
    fileprivate init(_ fd: Int32, state: SyncWriterState) { descriptor = fd; self.state = state }
    deinit { Darwin.close(descriptor) }
}

/// One stable inode stores both flock and the mode. Never replace/unlink this
/// file: doing so would split the writer population across different locks.
/// This fences cooperating builds only. Old binaries and ambiguous remote
/// FileStation jobs must be drained separately before handing over ownership.
public struct SyncWriterFence: Sendable {
    public let url: URL
    public init(directory: URL) { url = directory.appendingPathComponent("writer-fence.lock") }
    public static func production() throws -> SyncWriterFence { .init(directory: try BinDrivePaths.localUploadDirectoryURL()) }

    public func acquire(_ mode: SyncWriterMode) throws -> SyncWriterPermit {
        let permit = try acquireCurrent()
        guard permit.state.mode == mode else { throw SyncWriterFenceError.wrongOwner }
        return permit
    }
    /// Read the active engine and lease its epoch in one shared lock.
    public func acquireCurrent() throws -> SyncWriterPermit {
        let fd = try openLocked(LOCK_SH)
        do {
            let state = try read(fd)
            guard state.mode != .quiescing else { throw SyncWriterFenceError.wrongOwner }
            return SyncWriterPermit(fd, state: state)
        } catch { Darwin.close(fd); throw error }
    }
    public func state() throws -> SyncWriterState {
        let fd = try openLocked(LOCK_SH); defer { Darwin.close(fd) }
        return try read(fd)
    }
    public func acquireQuiescent() throws -> SyncQuiescencePermit {
        let fd = try openLocked(LOCK_EX)
        do {
            let state = try read(fd)
            guard state.mode == .quiescing else { throw SyncWriterFenceError.wrongOwner }
            return SyncQuiescencePermit(fd, state: state)
        } catch { Darwin.close(fd); throw error }
    }
    /// Nonblocking: callers must stop/join workers and retry; never wait while
    /// holding a writer permit. A quiescing state rejects both engines.
    public func transition(from expected: SyncWriterState, to mode: SyncWriterMode) throws -> SyncWriterState {
        let fd = try openLocked(LOCK_EX); defer { Darwin.close(fd) }
        let current = try read(fd)
        guard current == expected else { throw SyncWriterFenceError.staleEpoch }
        guard current.mode != mode, current.mode == .quiescing || mode == .quiescing else { throw SyncWriterFenceError.invalidState }
        let next = SyncWriterState(version: 1, mode: mode, epoch: UUID().uuidString)
        try write(next, fd: fd)
        return next
    }
    private func openLocked(_ lock: Int32) throws -> Int32 {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        let created = fd >= 0
        if !created {
            guard errno == EEXIST else { throw SyncWriterFenceError.system(errno) }
            fd = Darwin.open(url.path, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else { throw SyncWriterFenceError.system(errno) }
        do {
            // Only first initialization waits: a racing reader of the empty
            // record fails closed and immediately closes its descriptor.
            guard flock(fd, created ? LOCK_EX : (lock | LOCK_NB)) == 0 else { throw SyncWriterFenceError.busy }
            var info = stat(), entry = stat()
            guard fstat(fd, &info) == 0, lstat(url.path, &entry) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == getuid(),
                  info.st_mode & 0o077 == 0, info.st_dev == entry.st_dev, info.st_ino == entry.st_ino else { throw SyncWriterFenceError.invalidState }
            if created {
                try write(.init(version: 1, mode: .legacy, epoch: UUID().uuidString), fd: fd)
                let parent = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard parent >= 0 else { throw SyncWriterFenceError.system(errno) }
                defer { Darwin.close(parent) }
                guard fsync(parent) == 0 else { throw SyncWriterFenceError.system(errno) }
                if lock == LOCK_SH, flock(fd, LOCK_SH | LOCK_NB) != 0 { throw SyncWriterFenceError.busy }
            }
            return fd
        } catch { Darwin.close(fd); throw error }
    }
    private func read(_ fd: Int32) throws -> SyncWriterState {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 0, info.st_size <= 1024 else { throw SyncWriterFenceError.invalidState }
        var data = Data(count: Int(info.st_size))
        let count = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
        guard count == data.count, let state = try? JSONDecoder().decode(SyncWriterState.self, from: data),
              state.version == 1, UUID(uuidString: state.epoch) != nil else { throw SyncWriterFenceError.invalidState }
        return state
    }
    private func write(_ state: SyncWriterState, fd: Int32) throws {
        let data = try JSONEncoder().encode(state)
        // A torn transition leaves an invalid record and fails closed. No
        // automatic reset to legacy is permitted for an existing empty file.
        guard ftruncate(fd, 0) == 0 else { throw SyncWriterFenceError.system(errno) }
        let count = data.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
        guard count == data.count, fsync(fd) == 0 else { throw SyncWriterFenceError.system(errno) }
    }
}

/// Foundation's URL FileHandle initializer rejects directory handles on macOS.
/// Use an actual no-follow directory descriptor for durable rename boundaries.
public enum SyncFileDurability {
    public static func synchronizeDirectory(_ url: URL) throws {
        let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { Darwin.close(fd) }
        guard Darwin.fsync(fd) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }
}
