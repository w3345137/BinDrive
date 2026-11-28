import CryptoKit
import Foundation
import XCTest
@testable import BinDriveMobile

final class SecureMobilePairingTests: XCTestCase {
    func testVersionTwoInvitationAndEncryptedPayload() throws {
        let mac = Curve25519.KeyAgreement.PrivateKey()
        let phone = Curve25519.KeyAgreement.PrivateKey()
        let ticket = Data(repeating: 3, count: 32)
        let invitation = PairingInvitation(bindrivePair: 2, host: "192.168.1.2", port: 5555,
            ticket: ticket.base64EncodedString(),
            publicKey: mac.publicKey.rawRepresentation.base64EncodedString(),
            expiresAt: Int64(Date().addingTimeInterval(60).timeIntervalSince1970))
        let qr = String(decoding: try JSONEncoder().encode(invitation), as: UTF8.self)
        XCTAssertNotNil(PairingInvitation.parse(qr))
        XCTAssertFalse(qr.contains("password"))
        let payload = Data(#"{"bindrivePair":1,"peer":"100.64.0.1:5001","serverName":"nas.example.com","root":"/share","account":"a","password":"p"}"#.utf8)
        let sealed = try PairingCrypto.seal(payload, privateKey: mac,
            peerPublicKey: phone.publicKey.rawRepresentation, ticket: ticket)
        let plain = try PairingCrypto.open(sealed, privateKey: phone,
            peerPublicKey: mac.publicKey.rawRepresentation, ticket: ticket)
        XCTAssertEqual(MobilePairing.parse(String(decoding: plain, as: UTF8.self))?.password, "p")
    }
}
