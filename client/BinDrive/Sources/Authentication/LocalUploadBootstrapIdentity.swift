import Foundation

/// Offline restart needs prior authenticated pairing evidence, not just a
/// directory name. Scope includes the configured NAS endpoints/account/share;
/// changing those cannot reuse an old catalog's upload authority.
public enum LocalUploadBootstrapIdentity {
    private struct SavedState: Decodable { let build: String; let schema: Int; let scope: String; let phase: String }
    public static func permitsOfflineStart(state: Data?, scopeID: String, catalogRootID: String?,
                                           catalogShare: String?, configuredShare: String) -> Bool {
        guard let state, let saved = try? JSONDecoder().decode(SavedState.self, from: state),
              saved.schema == 1, let build = Int(saved.build), build >= 607,
              ["starting", "running", "waiting", "stopped"].contains(saved.phase),
              saved.scope == scopeID, !scopeID.isEmpty, catalogRootID == SynologyNASService.rootID,
              let catalogShare, !configuredShare.isEmpty else { return false }
        func normalized(_ path: String) -> String { path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path }
        return normalized(catalogShare) == normalized(configuredShare)
    }
}
