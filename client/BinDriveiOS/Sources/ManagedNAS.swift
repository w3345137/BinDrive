import Foundation
import Mobile

struct ManagedProfile: Decodable {
    let peer, serverName, client, scope, serviceID: String
    enum CodingKeys: String, CodingKey {
        case peer = "Peer", serverName = "ServerName", client = "Client", scope = "Scope", serviceID = "ServiceID"
    }
}

final class ManagedNAS {
    let profile: ManagedProfile
    let reader: MobileSyncReader

    init(file: URL, client: MobileClient) throws {
        let data = try Data(contentsOf: file)
        profile = try JSONDecoder().decode(ManagedProfile.self, from: data)
        guard let raw = String(data: data, encoding: .utf8) else { throw ConnectionFailure.configuration }
        let identity = try CredentialStore.deviceIdentity {
            var error: NSError?
            let identity = MobileNewReaderIdentity(&error)
            if let error { throw error }
            return identity
        }
        struct PublicPart: Decodable { let Certificate: String }
        let publicPart = try JSONDecoder().decode(PublicPart.self, from: Data(identity.utf8))
        let base = file.deletingLastPathComponent()
        try Data(publicPart.Certificate.utf8).write(to: base.appendingPathComponent("sync-reader-public.pem"), options: .atomic)
        reader = try client.newSyncReader(raw, identity: identity)
        let enrollment = base.appendingPathComponent("sync-reader-enrollment")
        if FileManager.default.fileExists(atPath: enrollment.path) {
            let key = try String(contentsOf: enrollment, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { throw ConnectionFailure.configuration }
            try CredentialStore.save(key, account: "managed-headscale-enrollment")
            try FileManager.default.removeItem(at: enrollment)
        }
        let key = CredentialStore.read("managed-headscale-enrollment")
        if !key.isEmpty { client.setAuthKey(key) }
    }
}

struct ReaderVersion: Codable, Hashable {
    let object, revision, sha256: String
    let size: Int64
    func encoded() throws -> String { String(decoding: try JSONEncoder().encode(self), as: UTF8.self) }
}

struct ReaderDirectory: Decodable {
    let snapshot: String
    let total, next: Int
    let entries: [Entry]
    struct Entry: Decodable {
        let name, kind: String
        let size, mtime_ns: Int64
        let object, revision, sha256: String?
        func file(in parent: String) throws -> NASFile {
            guard !name.isEmpty, ![".", ".."].contains(name), !name.contains("/"), !name.contains("\0") else { throw ConnectionFailure.configuration }
            let path = parent == "/" ? "/" + name : parent + "/" + name
            var file = NASFile(name: name, path: path, isdir: kind == "directory",
                additional: .init(size: size, time: .init(mtime: mtime_ns / 1_000_000_000)))
            if let object, let revision, let sha256 {
                file.readerVersion = ReaderVersion(object: object, revision: revision, sha256: sha256, size: size)
            }
            return file
        }
    }
}
