import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import BinDrive

final class SecureMobilePairingTests: XCTestCase {
    func testQRContainsNoCredentialAndExpires() throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let invitation = PairingInvitation(bindrivePair: 2, host: "192.168.1.2", port: 12345,
            ticket: Data(repeating: 7, count: 32).base64EncodedString(),
            publicKey: key.publicKey.rawRepresentation.base64EncodedString(),
            expiresAt: Int64(Date().addingTimeInterval(120).timeIntervalSince1970))
        let text = String(decoding: try JSONEncoder().encode(invitation), as: UTF8.self)
        XCTAssertNotNil(PairingInvitation.parse(text))
        XCTAssertFalse(text.contains("password"))
        XCTAssertFalse(text.contains("authKey"))
        let expired = PairingInvitation(bindrivePair: 2, host: invitation.host, port: invitation.port,
            ticket: invitation.ticket, publicKey: invitation.publicKey,
            expiresAt: Int64(Date().addingTimeInterval(-1).timeIntervalSince1970))
        XCTAssertNil(PairingInvitation.parse(String(decoding: try JSONEncoder().encode(expired), as: UTF8.self)))
    }

    func testOnlyQRKeyCanDecryptConfiguration() throws {
        let mac = Curve25519.KeyAgreement.PrivateKey()
        let phone = Curve25519.KeyAgreement.PrivateKey()
        let ticket = Data(repeating: 9, count: 32)
        let payload = Data(#"{"account":"example","password":"secret"}"#.utf8)
        let sealed = try PairingCrypto.seal(payload, privateKey: mac,
            peerPublicKey: phone.publicKey.rawRepresentation, ticket: ticket)
        XCTAssertNotEqual(sealed, payload)
        XCTAssertEqual(try PairingCrypto.open(sealed, privateKey: phone,
            peerPublicKey: mac.publicKey.rawRepresentation, ticket: ticket), payload)
        XCTAssertThrowsError(try PairingCrypto.open(sealed,
            privateKey: Curve25519.KeyAgreement.PrivateKey(),
            peerPublicKey: mac.publicKey.rawRepresentation, ticket: ticket))
    }

    func testServerRejectsWrongProofAndReplays() async throws {
        let secret = Data(#"{"bindrivePair":1,"password":"only-once"}"#.utf8)
        let server = MobilePairingServer(authKey: "", hostOverride: "127.0.0.1",
            payloadProvider: { secret }, onConsumed: {})
        defer { server.stop() }
        let invitation = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<PairingInvitation, Error>) in
            server.start { continuation.resume(with: $0) }
        }
        let phone = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = phone.publicKey.rawRepresentation
        let ticket = try XCTUnwrap(Data(base64Encoded: invitation.ticket))
        let wrong = PairingWireRequest(proof: Data(repeating: 0, count: 32).base64EncodedString(),
            publicKey: publicKey.base64EncodedString())
        XCTAssertNil(server.response(for: try JSONEncoder().encode(wrong)))
        let proof = Data(HMAC<SHA256>.authenticationCode(
            for: publicKey, using: SymmetricKey(data: ticket)))
        let valid = try JSONEncoder().encode(PairingWireRequest(
            proof: proof.base64EncodedString(), publicKey: publicKey.base64EncodedString()))
        let reply = try XCTUnwrap(server.response(for: valid))
        XCTAssertNil(server.response(for: valid))
        let wire = try JSONDecoder().decode(PairingWireResponse.self, from: reply)
        let sealed = try XCTUnwrap(Data(base64Encoded: wire.sealedPayload))
        XCTAssertEqual(try PairingCrypto.open(sealed, privateKey: phone,
            peerPublicKey: Data(base64Encoded: invitation.publicKey)!, ticket: ticket), secret)
    }

    private func idleSocket(port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else { Darwin.close(fd); throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    func testStopClosesAcceptedConnectionsAndEnforcesLimit() async throws {
        let server = MobilePairingServer(authKey: "", hostOverride: "127.0.0.1", readTimeout: 5,
            connectionLimit: 1, payloadProvider: { Data() }, onConsumed: {})
        defer { server.stop() }
        let invitation = try await withCheckedThrowingContinuation { continuation in
            server.start { continuation.resume(with: $0) }
        }
        let first = try idleSocket(port: invitation.port); defer { Darwin.close(first) }
        for _ in 0..<50 {
            if server.activeConnectionCount == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(server.activeConnectionCount, 1)
        let second = try idleSocket(port: invitation.port); defer { Darwin.close(second) }
        var byte: UInt8 = 0
        XCTAssertEqual(Darwin.read(second, &byte, 1), 0, "Excess idle connection must close")
        server.stop()
        XCTAssertEqual(server.activeConnectionCount, 0)
        XCTAssertEqual(Darwin.read(first, &byte, 1), 0, "Already accepted socket must close on stop")
    }

    func testIdleConnectionTimesOut() async throws {
        let server = MobilePairingServer(authKey: "", hostOverride: "127.0.0.1", readTimeout: 0.1,
            payloadProvider: { Data() }, onConsumed: {})
        defer { server.stop() }
        let invitation = try await withCheckedThrowingContinuation { continuation in
            server.start { continuation.resume(with: $0) }
        }
        let fd = try idleSocket(port: invitation.port); defer { Darwin.close(fd) }
        var byte: UInt8 = 0
        XCTAssertEqual(Darwin.read(fd, &byte, 1), 0)
        XCTAssertEqual(server.activeConnectionCount, 0)
    }
}
