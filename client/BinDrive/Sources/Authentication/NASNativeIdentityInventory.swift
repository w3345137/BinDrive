import Foundation
import FileProvider
import BinDriveCore
import BinDriveSyncKernel

public struct NASNativeIdentityObservation: Codable, Sendable {
    public let path, status: String
    public let local: LocalInventoryResult
    public let nativeID, domainID: String?
    public let errorDomain: String?
    public let errorCode: Int?
}

/// Read-only migration adapter. A system identifier is evidence for this local
/// generation, not proof that a same-named NAS object belongs to it.
public enum NASNativeIdentityInventory {
    @MainActor public static func inspect(paths: [String], domainID: String) async throws -> [NASNativeIdentityObservation] {
        guard !paths.isEmpty, paths.count <= 256, Set(paths).count == paths.count,
              let manager = NSFileProviderManager(for: NSFileProviderDomain(identifier: .init(domainID), displayName: "BinDrive")) else {
            throw NASServiceError.invalidConfiguration
        }
        let root: URL = try await BoundedValueCallback.wait(seconds: 10) {
            manager.getUserVisibleURL(for: .rootContainer, completionHandler: $0)
        }
        return try await inspect(root: root, paths: paths, domainID: domainID)
    }

    @MainActor public static func verifiedRootIdentity(root: URL, domainID: String) async throws -> String {
        // Verify the URL directly through the public native identity API. This
        // also works in a signed migration helper where getUserVisibleURL may
        // fail to connect to the provider host (4097). A child directory cannot
        // impersonate the root: both rootContainer ID and domain must match.
        let before = try LocalUploadSnapshotter.metadata(root: root, relativePath: "")
        let key = NativeIdentityQueryCoordinator.Key(rootPath: root.standardizedFileURL.path, parentPath: "",
            parentIdentity: before.identity, domain: domainID)
        let identity = try await NativeIdentityQueryCoordinator.sharedRoot.resolve(key: key, url: root)
        guard identity.item == NSFileProviderItemIdentifier.rootContainer.rawValue, identity.domain == domainID,
              before.kind == .directory, !before.isDataless,
              try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity == before.identity else { throw NASServiceError.conflict }
        return before.identity
    }

    /// The caller may supply the root previously returned by the installed
    /// provider host. Native results must still belong to the expected domain.
    @MainActor public static func inspect(root: URL, paths: [String], domainID: String) async throws -> [NASNativeIdentityObservation] {
        guard root.isFileURL, !paths.isEmpty, paths.count <= 256,
              Set(paths).count == paths.count, !domainID.isEmpty else { throw NASServiceError.invalidConfiguration }
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        var results: [NASNativeIdentityObservation] = []
        for path in paths {
            let before = LocalInventory.inspect(root: root, relativePath: path)
            guard before.status != "invalidPath" else { throw NASServiceError.invalidConfiguration }
            guard before.status == "present" else {
                results.append(.init(path: path, status: before.status, local: before,
                    nativeID: nil, domainID: nil, errorDomain: nil, errorCode: nil))
                continue
            }
            do {
                guard let localIdentity = before.identity else { throw NASServiceError.conflict }
                let key = NativeIdentityQueryCoordinator.Key(rootPath: root.standardizedFileURL.path, parentPath: path,
                    parentIdentity: localIdentity, domain: domainID)
                let identity = try await NativeIdentityQueryCoordinator.sharedItem.resolve(key: key, url: root.appendingPathComponent(path))
                let after = LocalInventory.inspect(root: root, relativePath: path)
                let unchanged = after.status == "present" && after.rootIdentity == before.rootIdentity && after.generation == before.generation
                let accepted = unchanged && identity.domain == domainID
                results.append(.init(path: path, status: accepted ? "nativeIdentityObserved" : "identityOrGenerationChanged",
                    local: before, nativeID: accepted ? identity.item : nil, domainID: identity.domain, errorDomain: nil, errorCode: nil))
            } catch {
                // Timeout does not cancel the system query. Stop this batch
                // rather than accumulating more unresolved native requests.
                if (error as? URLError)?.code == .timedOut { throw error }
                let failure = error as NSError
                results.append(.init(path: path, status: "identityUnassignedOrUnavailable", local: before,
                    nativeID: nil, domainID: nil, errorDomain: failure.domain, errorCode: failure.code))
            }
        }
        return results
    }
}
