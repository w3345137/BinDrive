import Foundation
import Darwin

public struct ReleaseTargetProtection: LocalizedError {
    public let reason: ReleaseIssueReason
    public let detail: String
    public var errorDescription: String? { reason.title + "；" + detail }
}

public enum ReleaseTargetValidator {
    /// Metadata only; never traverse symlinks or hydrate a dataless ancestor.
    public static func protection(root: URL, relativePath: String, visibleURL: URL? = nil) throws -> ReleaseTargetProtection? {
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            return .init(reason: .pathIdentityMismatch, detail: "索引路径无效，未执行释放")
        }
        let expected = root.appendingPathComponent(relativePath).standardizedFileURL
        let mismatch = visibleURL.map {
            $0.standardizedFileURL.path.precomposedStringWithCanonicalMapping != expected.path.precomposedStringWithCanonicalMapping
        } ?? false
        let identityIssue: ReleaseTargetProtection? = mismatch
            ? .init(reason: .pathIdentityMismatch, detail: "索引路径：\(relativePath)；系统返回：\(visibleURL!.path)。未执行释放") : nil
        var info = stat()
        guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw POSIXError(.ENOENT) }
        var path = root.path
        for (offset, component) in components.enumerated() {
            path += "/" + component
            guard lstat(path, &info) == 0 else {
                if errno == ENOENT { return identityIssue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if info.st_mode & S_IFMT == S_IFLNK {
                return .init(reason: .pathIdentityMismatch, detail: "路径包含符号链接，未跟随链接释放")
            }
            if info.st_flags & UInt32(SF_DATALESS) != 0 { return identityIssue }
            if offset == components.count - 1, info.st_mode & S_IFMT == S_IFREG, info.st_nlink > 1 {
                return .init(reason: .hardLinksObserved, detail: "同一文件有 \(info.st_nlink) 个硬链接；未删除文件或拆链接"
                    + (mismatch ? "；系统可见路径与索引路径不一致" : ""))
            }
        }
        return identityIssue
    }
}

