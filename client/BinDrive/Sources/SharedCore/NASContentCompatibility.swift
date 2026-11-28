import Foundation

public enum NASContentCompatibility {
    /// A stale version alone is not proof of conflicting content. Only accept
    /// byte equality or append-only UTF-8 text; truncations and edits still conflict.
    public static func canRebase(local: Data, remote: Data, filename: String) -> Bool {
        if local == remote { return true }
        let textExtensions: Set<String> = ["md", "txt", "log", "csv", "tsv", "jsonl"]
        guard textExtensions.contains((filename as NSString).pathExtension.lowercased()),
              !remote.isEmpty, local.count > remote.count,
              !local.contains(0), !remote.contains(0),
              String(data: local, encoding: .utf8) != nil,
              String(data: remote, encoding: .utf8) != nil else { return false }
        return local.starts(with: remote)
    }
}
