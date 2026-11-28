import Foundation

/// Repair policy for stale "package clone" placeholders.
///
/// OneDrive flattens macOS packages into `.pkgf` tar files, and BinDrive
/// presents them with a `.tar` compatibility suffix (see
/// `FileProviderItem.presentationFilename`). Items registered before that
/// presentation shipped may still have a pending package clone: macOS keeps a
/// DIRECTORY placeholder for what is remotely an ordinary file and retries the
/// clone on every provider restart. The clone can never finish — the stored
/// bytes are a tar archive, not a package — so each retry surfaces as a ghost
/// download that either fails noisily or pulls hundreds of megabytes the user
/// never asked for.
///
/// The cure: answer the content fetch with `noSuchItem`. fileproviderd drops
/// the stale placeholder, and the next working-set enumeration re-presents the
/// item as a plain `.tar` file that macOS never tries to clone.
public enum ZombieCloneRepair {
    /// A placeholder is a zombie clone only when the remote item is a file but
    /// the local placeholder is a directory. Missing placeholders (`nil`) and
    /// ordinary file placeholders are healthy; remote folders never clone.
    public static func shouldPurgePlaceholder(remoteIsFolder: Bool, localIsDirectory: Bool?) -> Bool {
        guard !remoteIsFolder else { return false }
        return localIsDirectory == true
    }

    public static func localIsDirectory(_ url: URL) -> Bool? {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory
    }
}
