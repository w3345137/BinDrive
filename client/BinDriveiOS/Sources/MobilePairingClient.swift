import CryptoKit
import Foundation
import Network

/// Fetches a single encrypted configuration from the Mac over local Wi-Fi.
enum MobilePairingClient {
    static func retrieve(_ invitation: PairingInvitation) async throws -> MobilePairing {
        guard invitation.expiresAt > Int64(Date().timeIntervalSince1970),
              let ticket = Data(base64Encoded: invitation.ticket), ticket.count == 32,
              let macKey = Data(base64Encoded: invitation.publicKey), macKey.count == 32,
              let port = NWEndpoint.Port(rawValue: invitation.port) else { throw PairingError.expired }
        let phoneKey = Curve25519.KeyAgreement.PrivateKey()
        let proof = Data(HMAC<SHA256>.authenticationCode(
            for: phoneKey.publicKey.rawRepresentation, using: SymmetricKey(data: ticket)))
        let request = PairingWireRequest(proof: proof.base64EncodedString(),
            publicKey: phoneKey.publicKey.rawRepresentation.base64EncodedString())
        let bytes = try JSONEncoder().encode(request) + Data([10])
        let response = try await receive(host: invitation.host, port: port, request: bytes)
        guard let wire = try? JSONDecoder().decode(PairingWireResponse.self, from: response),
              let sealed = Data(base64Encoded: wire.sealedPayload) else {
            throw PairingError.invalidResponse
        }
        let plain = try PairingCrypto.open(sealed, privateKey: phoneKey,
            peerPublicKey: macKey, ticket: ticket)
        guard let pairing = MobilePairing.parse(String(decoding: plain, as: UTF8.self)) else {
            throw PairingError.invalidResponse
        }
        return pairing
    }

    private static func receive(host: String, port: NWEndpoint.Port, request: Data) async throws -> Data {
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        let queue = DispatchQueue(label: "bindrive.mobile.pairing")
        return try await withCheckedThrowingContinuation { continuation in
            let gate = CompletionGate(continuation: continuation, connection: connection)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.send(content: request, completion: .contentProcessed { error in
                        if error != nil { gate.finish(.failure(PairingError.connectionFailed)) }
                        else { readLine(connection, accumulated: Data(), gate: gate) }
                    })
                case .failed: gate.finish(.failure(PairingError.connectionFailed))
                case .cancelled: gate.finish(.failure(PairingError.connectionFailed))
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 12) { gate.finish(.failure(PairingError.timedOut)) }
        }
    }

    private static func readLine(_ connection: NWConnection, accumulated: Data,
                                 gate: CompletionGate) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, done, error in
            var bytes = accumulated
            if let data { bytes.append(data) }
            if let newline = bytes.firstIndex(of: 10) {
                gate.finish(.success(bytes.prefix(upTo: newline)))
            } else if done || error != nil || bytes.count > 16_384 {
                gate.finish(.failure(PairingError.invalidResponse))
            } else {
                readLine(connection, accumulated: bytes, gate: gate)
            }
        }
    }

    private final class CompletionGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Data, Error>?
        private let connection: NWConnection
        init(continuation: CheckedContinuation<Data, Error>, connection: NWConnection) {
            self.continuation = continuation
            self.connection = connection
        }
        func finish(_ result: Result<Data, Error>) {
            lock.lock()
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            guard let continuation else { return }
            continuation.resume(with: result)
            connection.cancel()
        }
    }
}
