import Foundation
import Security

struct NASSettings: Codable, Equatable {
    var peer = ""
    var serverName = ""
    var root = ""
    var account = ""
    /// 局域网地址（可选）：同 Wi-Fi 下直连 NAS，无需 Tailscale。
    var lanPeer: String?
    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: "nas-settings"),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value
    }
    func save(to defaults: UserDefaults = .standard) throws { defaults.set(try JSONEncoder().encode(self), forKey: "nas-settings") }
    var credentialKey: String { "\(peer)|\(serverName)|\(account)" }
}

/// Mac 端配对二维码的载荷格式，Android 端解析同一格式（见 client/Bridge/README.md）。
struct MobilePairing: Decodable {
    var bindrivePair: Int
    var peer: String
    var serverName: String
    var root: String
    var account: String
    var password: String
    /// Tailscale 授权密钥（可选）：带它扫码即自动入 Tailnet，无需浏览器授权。
    var authKey: String?
    /// 局域网地址（可选）：同一 Wi-Fi 下手机直连 NAS，完全不需要 Tailscale。
    var lanPeer: String?
    /// 解析扫码文本；不是 BinDrive 配对码或缺字段时返回 nil。
    static func parse(_ text: String) -> MobilePairing? {
        guard let data = text.data(using: .utf8),
              let payload = try? JSONDecoder().decode(MobilePairing.self, from: data),
              payload.bindrivePair == 1,
              !payload.peer.isEmpty, !payload.serverName.isEmpty,
              !payload.root.isEmpty, !payload.account.isEmpty,
              !payload.password.isEmpty else { return nil }
        return payload
    }
    var settings: NASSettings {
        var s = NASSettings()
        s.peer = peer; s.serverName = serverName; s.root = root; s.account = account
        s.lanPeer = lanPeer
        return s
    }
}

/// Static, credential-free code supplied to App Review. It opens bundled
/// sample files only; production NAS invitations remain short-lived and
/// require a nearby Mac.
enum ReviewDemoCode {
    static let payload = "bindrive://review-demo/v1"
    static func matches(_ text: String) -> Bool { text == payload }
}

/// 本机钥匙串（不同步）：NAS 密码按「地址|域名|账号」区分，避免换 NAS 时串号。
enum CredentialStore {
    static func read(_ account: String) -> String {
        var q = query(account); q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
    static func save(_ password: String, account: String) throws {
        let attrs: [String: Any] = [kSecValueData as String: Data(password.utf8),
             kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(query(account) as CFDictionary, attrs as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw failure(status) }
        let result = SecItemAdd(query(account).merging(attrs) { _, new in new } as CFDictionary, nil)
        guard result == errSecSuccess else { throw failure(result) }
    }
    static func delete(_ account: String) {
        SecItemDelete(query(account) as CFDictionary)
    }
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.workbuddy.bindrive.ios.nas", kSecAttrAccount as String: account]
    }
    private static func failure(_ status: OSStatus) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [NSLocalizedDescriptionKey: "无法保存 NAS 凭据（\(status)）"])
    }
}

struct NASFile: Decodable, Identifiable, Hashable {
    var name: String
    var path: String
    var isdir: Bool
    var additional: Additional?
    struct Additional: Decodable, Hashable {
        var size: Int64?
        var time: Timestamp?
        struct Timestamp: Decodable, Hashable { var mtime: Int64?; var crtime: Int64? }
    }
    var modifiedAt: Int64? { additional?.time?.mtime }
    var id: String { path }
    var size: Int64 { additional?.size ?? -1 }
    enum Kind: String {
        case folder, image, video, audio, pdf, document, other
    }
    var kind: Kind {
        if isdir { return .folder }
        switch (name as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "heic", "gif", "webp", "tiff", "bmp": return .image
        case "mp4", "mov", "m4v", "mkv", "avi", "wmv", "flv", "ts", "webm", "rm", "rmvb", "mpeg", "mpg", "m2ts", "mts", "3gp": return .video
        case "mp3", "m4a", "aac", "flac", "wav", "ogg", "wma": return .audio
        case "pdf": return .pdf
        case "txt", "md", "log", "json", "xml", "csv", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key": return .document
        default: return .other
        }
    }
    var streamable: Bool { kind == .video || kind == .audio }
    /// AVPlayer 可以尝试的容器；具体编码仍以运行时解码结果为准。
    var nativeStreamable: Bool {
        switch (name as NSString).pathExtension.lowercased() {
        case "mp4", "mov", "m4v", "mp3", "m4a", "aac", "wav": return true
        default: return false
        }
    }
    var symbol: String {
        switch kind {
        case .folder: return "folder.fill"
        case .image: return "photo"
        case .video: return "film"
        case .audio: return "music.note"
        case .pdf: return "doc.richtext"
        case .document: return "doc.text"
        case .other: return "doc"
        }
    }
}
struct Listing: Decodable {
    struct Payload: Decodable { var files: [NASFile]; var total: Int }
    var data: Payload
}
struct NetworkStatus: Decodable { var state: String; var authURL: String }
struct PreviewItem: Identifiable, Hashable {
    var url: URL
    var id: String { url.absoluteString }
}
struct PlaybackItem: Identifiable, Hashable {
    var url: URL
    var title: String
    var useVLC: Bool
    var id: String { url.absoluteString }
}
/// 浏览层级与文件页面共享一条导航路径，返回时保留当前目录。
enum FileRoute: Hashable {
    case folder(String)
    case player(PlaybackItem)
    case preview(PreviewItem)
}
struct OfflineFile: Codable, Identifiable {
    var id: String
    var name: String
    var remotePath: String
    var localPath: String
    var size: Int64
    var savedAt: Date
    var remoteModifiedAt: Int64? = nil

    func matches(_ file: NASFile) -> Bool {
        guard size >= 0, size == file.size,
              let version = remoteModifiedAt, let current = file.modifiedAt else { return false }
        return version == current
    }
}
