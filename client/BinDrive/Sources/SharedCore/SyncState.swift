import Foundation

public enum SyncPhase: String, Codable, Sendable {
    case development
    case needsAuthentication
    case ready
    case syncing
    case paused
    case error

    public var displayName: String {
        switch self {
        case .development: "开发构建"
        case .needsAuthentication: "等待登录"
        case .ready: "已就绪"
        case .syncing: "正在同步"
        case .paused: "已暂停"
        case .error: "需要处理"
        }
    }
}

public protocol RemoteStorageAdapter: Sendable {
    func listChildren(of remoteID: String?) async throws -> [RemoteItem]
    func download(remoteID: String, to destination: URL) async throws
    func upload(localURL: URL, parentRemoteID: String) async throws -> RemoteItem
    func delete(remoteID: String) async throws
}

public struct RemoteItem: Codable, Equatable, Sendable {
    public let id: String
    public let parentID: String?
    public let name: String
    public let isDirectory: Bool
    public let size: Int64
    public let version: String

    public init(id: String, parentID: String?, name: String, isDirectory: Bool, size: Int64, version: String) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.version = version
    }
}

