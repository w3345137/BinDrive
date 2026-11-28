import Foundation
import CryptoKit
import Darwin

public protocol NASFileContentTransport: Sendable {
    func downloadFile(_ request: NASFileRequest, revision: String, to destination: URL) async throws -> NASFileReceipt
}

public enum NASFileContentVerification {
    /// Verify downloaded private bytes before exposing a URL to File Provider.
    /// A receipt alone, or an old FileStation eTag, cannot label this content.
    public static func verify(_ url: URL, request: NASFileRequest, receipt: NASFileReceipt, revision: String) throws {
        try receipt.validate(for: request)
        guard receipt.revision == revision, url.isFileURL else { throw KernelError.unverifiedReceipt }
        try verifyBytes(url, sha256: receipt.sha256, byteCount: receipt.size)
    }

    public static func verifyBytes(_ url: URL, sha256: String, byteCount: Int64) throws {
        guard url.isFileURL, KernelEncoding.validHash(sha256), byteCount >= 0 else { throw KernelError.invalidInput }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw KernelError.notReady }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var before = stat(), after = stat(), entry = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_size == byteCount, before.st_flags & 0x40000000 == 0 else { throw KernelError.unverifiedReceipt }
        var hash = SHA256(), size: Int64 = 0
        while let part = try file.read(upToCount: 256 * 1024), !part.isEmpty {
            try Task.checkCancellation()
            size += Int64(part.count)
            guard size <= byteCount else { throw KernelError.unverifiedReceipt }
            hash.update(data: part)
        }
        guard fstat(fd, &after) == 0, lstat(url.path, &entry) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              entry.st_dev == after.st_dev, entry.st_ino == after.st_ino, entry.st_size == after.st_size,
              size == byteCount, hash.finalize().map({ String(format: "%02x", $0) }).joined() == sha256 else {
            throw KernelError.unverifiedReceipt
        }
    }
}
