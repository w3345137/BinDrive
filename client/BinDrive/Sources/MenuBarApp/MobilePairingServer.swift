import BinDriveAuth
import CryptoKit
import Darwin
import Foundation
import Network

/// Short-lived, one-use pairing endpoint. It only listens while the Mac's
/// pairing popover is open; the QR grants access to one encrypted response.
final class MobilePairingServer: @unchecked Sendable {
    private let key = Curve25519.KeyAgreement.PrivateKey()
    private let ticket = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
    private let expiresAt = Date().addingTimeInterval(120)
    private let lock = NSLock()
    private var used = false
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private let readTimeout: TimeInterval
    private let connectionLimit: Int
    var activeConnectionCount: Int { lock.lock(); defer { lock.unlock() }; return connections.count }
    private let hostOverride: String?
    private let payloadProvider: @Sendable () -> Data?
    private let onConsumed: @Sendable () -> Void
    private let queue = DispatchQueue(label: "bindrive.mobile-pairing")

    init(authKey: String, hostOverride: String? = nil, readTimeout: TimeInterval = 5, connectionLimit: Int = 8,
         payloadProvider: (@Sendable () -> Data?)? = nil,
         onConsumed: @escaping @Sendable () -> Void) {
        self.readTimeout = readTimeout
        self.connectionLimit = connectionLimit
        self.hostOverride = hostOverride
        self.payloadProvider = payloadProvider ?? {
            SharedNASConfigurationStore.mobilePairingPayload(authKey: authKey)
        }
        self.onConsumed = onConsumed
    }

    deinit { stop() }

    func start(_ completion: @escaping @Sendable (Result<PairingInvitation, Error>) -> Void) {
        guard let host = hostOverride ?? Self.wifiAddress() else {
            completion(.failure(PairingError.unavailable))
            return
        }
        do {
            let listener = try NWListener(using: .tcp)
            self.listener = listener
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                self.accept(connection)
            }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    guard let port = listener.port?.rawValue else {
                        completion(.failure(PairingError.unavailable)); self.stop(); return
                    }
                    completion(.success(PairingInvitation(
                        bindrivePair: 2, host: host, port: port,
                        ticket: self.ticket.base64EncodedString(),
                        publicKey: self.key.publicKey.rawRepresentation.base64EncodedString(),
                        expiresAt: Int64(self.expiresAt.timeIntervalSince1970))))
                case .failed(let error): completion(.failure(error)); self.stop()
                default: break
                }
            }
            listener.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 120) { [weak self] in self?.stop() }
        } catch { completion(.failure(error)) }
    }

    func stop() {
        lock.lock()
        let listener = self.listener
        self.listener = nil
        let accepted = Array(connections.values)
        connections.removeAll()
        lock.unlock()
        listener?.cancel()
        accepted.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        lock.lock()
        guard listener != nil, !used, Date() < expiresAt, connections.count < connectionLimit else {
            lock.unlock(); connection.cancel(); return
        }
        connections[ObjectIdentifier(connection)] = connection
        lock.unlock()
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + readTimeout) { [weak self, weak connection] in
            if let connection {
                if let self { self.close(connection) } else { connection.cancel() }
            }
        }
        readLine(connection, accumulated: Data())
    }

    private func close(_ connection: NWConnection) {
        lock.lock(); connections.removeValue(forKey: ObjectIdentifier(connection)); lock.unlock()
        connection.cancel()
    }

    private func readLine(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, done, error in
            guard let self else { connection.cancel(); return }
            var bytes = accumulated
            if let data { bytes.append(data) }
            if bytes.count > 4096 { self.close(connection); return }
            if let newline = bytes.firstIndex(of: 10) {
                self.respond(connection, to: bytes.prefix(upTo: newline))
            } else if done || error != nil {
                self.close(connection)
            } else {
                self.readLine(connection, accumulated: bytes)
            }
        }
    }

    private func respond(_ connection: NWConnection, to bytes: Data) {
        guard let response = response(for: bytes) else { close(connection); return }
        connection.send(content: response + Data([10]), completion: .contentProcessed { [weak self] _ in
            self?.close(connection)
            self?.stop()
            self?.onConsumed()
        })
    }

    /// Kept separate from the socket so replay rejection can be tested without
    /// access to a real NAS or the user's saved credentials.
    func response(for bytes: Data) -> Data? {
        guard let request = try? JSONDecoder().decode(PairingWireRequest.self, from: bytes),
              let phoneKey = Data(base64Encoded: request.publicKey), phoneKey.count == 32,
              let proof = Data(base64Encoded: request.proof),
              HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: phoneKey,
                using: SymmetricKey(data: ticket)),
              let payload = payloadProvider() else { return nil }
        lock.lock()
        let eligible = !used && Date() < expiresAt && listener != nil
        if eligible { used = true }
        lock.unlock()
        guard eligible,
              let encrypted = try? PairingCrypto.seal(payload, privateKey: key,
                                                       peerPublicKey: phoneKey, ticket: ticket),
              let response = try? JSONEncoder().encode(PairingWireResponse(
                sealedPayload: encrypted.base64EncodedString())) else { return nil }
        return response
    }

    private static func wifiAddress() -> String? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(first) }
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let item = current {
            defer { current = item.pointee.ifa_next }
            let name = String(cString: item.pointee.ifa_name)
            guard name.hasPrefix("en"),
                  item.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  let address = item.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            let addr = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self)
            var addressValue = addr.pointee.sin_addr
            guard inet_ntop(AF_INET, &addressValue, &buffer,
                            socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let candidate = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let second = Int(candidate.split(separator: ".").dropFirst().first ?? "") ?? 0
            guard candidate.hasPrefix("10.") || candidate.hasPrefix("192.168.") ||
                  (candidate.hasPrefix("172.") && (16...31).contains(second)) else { continue }
            return candidate
        }
        return nil
    }
}
