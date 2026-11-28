import CryptoKit
import Foundation

public enum NASRemoteVersion {
    public static func make(
        remotePath: String,
        isFolder: Bool,
        modifiedTime: Int?,
        size: Int64
    ) -> String {
        guard isFolder else {
            return "nas-\(modifiedTime ?? 0)-\(size)"
        }

        // Synology updates a directory's mtime whenever one of its children changes.
        // File Provider treats that as the directory's own metadata version, so using
        // mtime here creates false conflicts when a locally initiated child mutation is
        // followed by a rename, move, or delete of the parent directory. The canonical
        // path represents the directory entry itself; child changes are versioned by the
        // enumerator and do not change this value.
        let canonicalPath = remotePath.precomposedStringWithCanonicalMapping
        let digest = SHA256.hash(data: Data(canonicalPath.utf8))
        let fingerprint = digest.map { String(format: "%02x", $0) }.joined().prefix(32)
        return "nas-folder-\(fingerprint)"
    }
}
