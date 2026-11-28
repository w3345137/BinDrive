import Foundation

/// 通过 Tailscale API 现铸一次性授权密钥，让手机扫码即自动入 Tailnet，
/// 用户无需访问管理后台。OAuth 客户端凭据在 Tailscale 后台创建一次
/// （Settings → OAuth clients，scope 需含 auth keys 写权限），存于共享钥匙串。
public actor TailscaleAuthKeyMinter {
    public static let shared = TailscaleAuthKeyMinter()
    private let session: URLSession
    private var cachedToken: (clientID: String, clientSecret: String, token: String, expiry: Date)?

    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// 铸一枚 10 分钟内有效的一次性密钥。手机是持久设备，不能设成 ephemeral。
    public func mintKey(clientID: String, clientSecret: String,
                        tag: String = "tag:bindrive-mobile") async throws -> String {
        guard tag.hasPrefix("tag:"), tag.count > 4,
              !tag.contains(where: { $0.isWhitespace }) else {
            throw SynologyNASError.tailscaleAPI(-3)
        }
        let token = try await accessToken(clientID: clientID, clientSecret: clientSecret)
        var request = URLRequest(url: URL(string: "https://api.tailscale.com/api/v2/tailnet/-/keys")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "capabilities": ["devices": ["create": [
                "reusable": false, "ephemeral": false, "preauthorized": true,
                "tags": [tag]
            ]]],
            "expirySeconds": 600
        ])
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw SynologyNASError.tailscaleAPI((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        guard let key = try JSONDecoder().decode(MintedKey.self, from: data).key, !key.isEmpty else {
            throw SynologyNASError.tailscaleAPI(-2)
        }
        return key
    }

    private func accessToken(clientID: String, clientSecret: String) async throws -> String {
        if let cached = cachedToken, cached.clientID == clientID,
           cached.clientSecret == clientSecret, cached.expiry.timeIntervalSinceNow > 60 {
            return cached.token
        }
        var request = URLRequest(url: URL(string: "https://api.tailscale.com/api/v2/oauth/token")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        let basic = Data("\(clientID):\(clientSecret)".utf8).base64EncodedString()
        request.setValue("Basic \(basic)", forHTTPHeaderField: "Authorization")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("grant_type=client_credentials".utf8)
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw SynologyNASError.tailscaleAPI((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        let token = try JSONDecoder().decode(OAuthToken.self, from: data)
        guard !token.accessToken.isEmpty else { throw SynologyNASError.tailscaleAPI(-2) }
        cachedToken = (clientID, clientSecret, token.accessToken,
                       Date().addingTimeInterval(TimeInterval(token.expiresIn)))
        return token.accessToken
    }

    private struct OAuthToken: Decodable {
        let accessToken: String
        let expiresIn: Int
        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case expiresIn = "expires_in"
        }
    }
    private struct MintedKey: Decodable { let key: String? }
}
