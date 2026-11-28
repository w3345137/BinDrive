import Foundation
import CryptoKit
import Darwin

/// Owns a private upload copy made from an already protected capture, never a
/// Finder placeholder. A caller replacing the source path cannot redirect the
/// later URLSession read. The durable capture remains owned by the ledger.
public final class NASFileSnapshot: Sendable {
    public let url: URL
    public let byteCount: Int64
    public let sha256: String
    private let directory: URL
    public init(protectedBody: URL, expectedSHA256: String) throws {
        guard protectedBody.isFileURL, KernelEncoding.validHash(expectedSHA256) else { throw KernelError.invalidInput }
        let fd = Darwin.open(protectedBody.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw KernelError.notReady }
        let source = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? source.close() }
        var before = stat(), after = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_size >= 0, before.st_flags & 0x40000000 == 0 else { throw KernelError.notReady } // SF_DATALESS
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bindrive-upload-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var success = false
        defer { if !success { try? FileManager.default.removeItem(at: directory) } }
        let url = directory.appendingPathComponent("body")
        let out = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard out >= 0 else { throw KernelError.notReady }
        let destination = FileHandle(fileDescriptor: out, closeOnDealloc: true)
        defer { try? destination.close() }
        var hash = SHA256(), total: Int64 = 0
        while let data = try source.read(upToCount: 256 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            guard Int64(data.count) <= before.st_size - total else { throw KernelError.conflict }
            total += Int64(data.count)
            hash.update(data: data)
            try destination.write(contentsOf: data)
        }
        guard fstat(fd, &after) == 0, total == before.st_size,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              hash.finalize().map({ String(format: "%02x", $0) }).joined() == expectedSHA256,
              fchmod(out, 0o400) == 0 else { throw KernelError.conflict }
        try destination.close()
        self.directory = directory; self.url = url; byteCount = total; sha256 = expectedSHA256
        success = true
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
}
