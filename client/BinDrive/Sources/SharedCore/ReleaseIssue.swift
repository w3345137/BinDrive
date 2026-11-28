import Foundation

public enum ReleaseIssueReason: String, Sendable, Codable {
    case resuming, uploadConfirmation, hardLinksObserved, pathIdentityMismatch, fileInUse, systemNotEvictable, transient, unknown, legacy

    public var title: String {
        switch self {
        case .resuming: "系统同步已确认，正在继续释放"
        case .uploadConfirmation: "等待系统上传确认，确认后自动释放"
        case .hardLinksObserved: "检测到硬链接，已保留本地"
        case .pathIdentityMismatch: "系统路径与索引不一致，已保留本地"
        case .fileInUse: "文件正被占用，稍后重试"
        case .systemNotEvictable: "系统暂不允许释放"
        case .transient: "临时错误，稍后重试"
        case .unknown: "释放未完成，原因待核实"
        case .legacy: "旧版释放失败，原因待重新核实"
        }
    }
}

public struct ReleaseIssue: Sendable, Equatable, Identifiable {
    public let actionID: String
    public let itemID: String
    public let token: Double
    public let relativePath: String
    public let reason: ReleaseIssueReason
    public let errorDomain: String
    public let errorCode: Int
    public let detail: String
    public var id: String { itemID }
    public var name: String { (relativePath as NSString).lastPathComponent }
    public var displayText: String { name + "：" + reason.title }
    public var helpText: String {
        relativePath + "\n" + reason.title + (detail.isEmpty ? "" : "\n" + detail)
            + (errorDomain.isEmpty ? "" : "\n\(errorDomain) (\(errorCode))")
    }

    public func withSystemStatus(_ status: String?) -> ReleaseIssue {
        let marker = "\n系统同步状态："
        let original = detail.range(of: marker).map { String(detail[..<$0.lowerBound]) } ?? detail
        return ReleaseIssue(actionID: actionID, itemID: itemID, token: token, relativePath: relativePath,
            reason: reason, errorDomain: errorDomain, errorCode: errorCode,
            detail: original + (status.map { marker + $0 } ?? ""))
    }

    public init(actionID: String, itemID: String, token: Double, relativePath: String,
                reason: ReleaseIssueReason, errorDomain: String = "", errorCode: Int = 0, detail: String = "") {
        self.actionID = actionID; self.itemID = itemID; self.token = token
        self.relativePath = relativePath; self.reason = reason
        self.errorDomain = errorDomain; self.errorCode = errorCode; self.detail = detail
    }
}
