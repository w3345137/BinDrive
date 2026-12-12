import CryptoKit
import Foundation

/// Only an expiring rendezvous and the Mac's public key appear in the QR code.
/// NAS credentials and the optional tunnel pre-auth key travel inside an
/// authenticated ECDH/AES-GCM response over the local network.
struct PairingInvitation: Codable {
    let bindrivePair: Int
    let host: String
    let port: UInt16
    let ticket: String
    let publicKey: String
    /// Unix seconds, shared unchanged with the planned Android client.
    let expiresAt: Int64

    static func parse(_ text: String) -> Self? {
        guard let data = text.data(using: .utf8),
              let value = try? JSONDecoder().decode(Self.self, from: data),
              value.bindrivePair == 2,
              !value.host.isEmpty, value.port > 0,
              let ticket = Data(base64Encoded: value.ticket), ticket.count == 32,
              let key = Data(base64Encoded: value.publicKey), key.count == 32,
              value.expiresAt > Int64(Date().timeIntervalSince1970) else { return nil }
        return value
    }
}

struct PairingWireRequest: Codable {
    /// HMAC(ticket, phone public key); the ticket itself never goes over TCP.
    let proof: String
    let publicKey: String
}

struct PairingWireResponse: Codable {
    let sealedPayload: String
}

enum PairingCrypto {
    static func seal(_ payload: Data, privateKey: Curve25519.KeyAgreement.PrivateKey,
                     peerPublicKey: Data, ticket: Data) throws -> Data {
        let key = try sharedKey(privateKey: privateKey, peerPublicKey: peerPublicKey, ticket: ticket)
        guard let combined = try AES.GCM.seal(payload, using: key).combined else {
            throw PairingError.invalidResponse
        }
        return combined
    }

    static func open(_ payload: Data, privateKey: Curve25519.KeyAgreement.PrivateKey,
                     peerPublicKey: Data, ticket: Data) throws -> Data {
        let key = try sharedKey(privateKey: privateKey, peerPublicKey: peerPublicKey, ticket: ticket)
        return try AES.GCM.open(AES.GCM.SealedBox(combined: payload), using: key)
    }

    private static func sharedKey(privateKey: Curve25519.KeyAgreement.PrivateKey,
                                  peerPublicKey: Data, ticket: Data) throws -> SymmetricKey {
        let publicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublicKey)
        let secret = try privateKey.sharedSecretFromKeyAgreement(with: publicKey)
        return secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: ticket,
            sharedInfo: Data("BinDrive mobile pairing v2".utf8), outputByteCount: 32)
    }
}

enum PairingError: LocalizedError {
    case unavailable, expired, invalidResponse, connectionFailed, timedOut
    var errorDescription: String? {
        switch self {
        case .unavailable: "Mac 当前无法在 Wi-Fi 上提供配对"
        case .expired: "配对码已过期，请在 Mac 上重新打开"
        case .invalidResponse: "配对响应无效，请重新扫码"
        case .connectionFailed: "无法连接 Mac，请确认手机与 Mac 在同一 Wi-Fi"
        case .timedOut: "配对超时，请重新扫码"
        }
    }
}
