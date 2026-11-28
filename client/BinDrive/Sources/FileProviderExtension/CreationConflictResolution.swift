@preconcurrency import FileProvider
import Foundation
import CryptoKit

enum CreationConflictResolution {
    static func folderCopyName(_ name: String, requestID: String, attempt: Int = 0) -> String {
        let token = SHA256.hash(data: Data(requestID.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let suffix = "（本机副本-\(token)" + (attempt == 0 ? "" : "-\(attempt)") + "）"
        var prefix = name
        while prefix.utf8.count + suffix.utf8.count > 240 { prefix.removeLast() }
        return prefix + suffix
    }

    /// A matching name, equal bytes, and mayAlreadyExist are observations,
    /// not evidence that a native request owns an existing system item. Reusing
    /// its identifier can cause fileproviderd to replace or merge disk items.
    static func canReuseExisting(
        sameKind: Bool, mayAlreadyExist: Bool, hasContents: Bool,
        completedRequest: Bool, verifiedIdenticalContents: Bool
    ) -> Bool {
        guard sameKind else { return false }
        guard completedRequest else { return false }
        if hasContents { return verifiedIdenticalContents }
        return true
    }

    static func ownershipHold() -> NSError {
        NSError(domain:NSFileProviderErrorDomain,code:NSFileProviderError.cannotSynchronize.rawValue,
                userInfo:[NSLocalizedDescriptionKey:"同名项目的归属尚未确认；已保留本地和 NAS 内容，等待核对"])
    }

    static func collision(with item: NSFileProviderItem, underlying: Error? = nil) -> NSError {
        let native = NSError.fileProviderErrorForCollision(with: item)
        var info = native.userInfo
        if let underlying { info[NSUnderlyingErrorKey] = underlying }
        return NSError(domain: native.domain, code: native.code, userInfo: info)
    }
}
