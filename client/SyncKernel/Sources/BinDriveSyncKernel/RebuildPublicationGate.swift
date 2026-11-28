import Foundation

/// A local directory entry and its independently obtained public system-ID
/// observation. Both metadata samples must refer to the same local generation.
public struct RebuildPublicationChild: Sendable {
    public let name, logicalName, localIdentity, generation: String
    public let observedDomainID, observedParentID, observedNativeID: String
    public let observedLocalIdentity, observedGeneration: String
    /// A system bounce's original name, if independently available. Absence
    /// is never treated as proof that the item owns a same-named NAS object.
    public let beforeBounceName: String?

    public init(name: String, logicalName: String, localIdentity: String, generation: String,
                observedDomainID: String, observedParentID: String, observedNativeID: String,
                observedLocalIdentity: String, observedGeneration: String, beforeBounceName: String? = nil) {
        self.name = name; self.logicalName = logicalName; self.localIdentity = localIdentity; self.generation = generation
        self.observedDomainID = observedDomainID; self.observedParentID = observedParentID; self.observedNativeID = observedNativeID
        self.observedLocalIdentity = observedLocalIdentity; self.observedGeneration = observedGeneration
        self.beforeBounceName = beforeBounceName
    }
}

/// Metadata-only gating evidence, not authority to bind, delete or overwrite
/// a remote object. The caller must perform a complete directory scan, obtain
/// public system observations, and recheck the same parent generation at the
/// moment of publication. A directory not yet observed remains held.
public struct RebuildPublicationDirectory: Sendable {
    public let scope, observedScope, epoch, observedEpoch: String
    public let backingSHA256, observedBackingSHA256, planSHA256, observedPlanSHA256: String
    public let domainID, observedDomainID, parentNativeID, observedParentNativeID, rootIdentity, observedRootIdentity: String
    public let parentPath: String
    public let parentIdentity, observedParentIdentity, beforeGeneration, afterGeneration: String
    public let localImportFinished, completeScan: Bool
    public let children: [RebuildPublicationChild]

    public init(scope: String, observedScope: String, epoch: String, observedEpoch: String,
                backingSHA256: String, observedBackingSHA256: String, planSHA256: String, observedPlanSHA256: String,
                domainID: String, observedDomainID: String, parentNativeID: String, observedParentNativeID: String,
                rootIdentity: String, observedRootIdentity: String, parentPath: String,
                parentIdentity: String, observedParentIdentity: String, beforeGeneration: String, afterGeneration: String,
                localImportFinished: Bool, completeScan: Bool, children: [RebuildPublicationChild]) {
        self.scope = scope; self.observedScope = observedScope; self.epoch = epoch; self.observedEpoch = observedEpoch
        self.backingSHA256 = backingSHA256; self.observedBackingSHA256 = observedBackingSHA256
        self.planSHA256 = planSHA256; self.observedPlanSHA256 = observedPlanSHA256
        self.domainID = domainID; self.observedDomainID = observedDomainID
        self.parentNativeID = parentNativeID; self.observedParentNativeID = observedParentNativeID; self.rootIdentity = rootIdentity
        self.parentPath = parentPath
        self.observedRootIdentity = observedRootIdentity; self.parentIdentity = parentIdentity
        self.observedParentIdentity = observedParentIdentity; self.beforeGeneration = beforeGeneration
        self.afterGeneration = afterGeneration; self.localImportFinished = localImportFinished
        self.completeScan = completeScan; self.children = children
    }
}

public enum RebuildPublicationDecision: Equatable, Sendable {
    /// The local namespace is clear at the verified generation. Remote ID,
    /// current NAS version, context, and the parent generation still need
    /// separate checks by the publication transaction.
    case locallyClear
    /// A name or provider ID is already present locally; ownership is unknown.
    case localCollision
    /// The evidence is incomplete, contradictory or no longer current.
    case hold
}

public enum RebuildPublicationGate {
    private static func validName(_ name: String) -> Bool {
        KernelEncoding.validToken(name) && !name.contains("/") && name != "." && name != ".."
    }
    static func key(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    /// The name must be the exact Finder presentation of the remote item,
    /// including package aliases, not merely the NAS storage name.
    public static func decide(directory: RebuildPublicationDirectory, remoteNativeID: String,
                              presentedName: String) -> RebuildPublicationDecision {
        let target = [directory.parentPath, presentedName].filter { !$0.isEmpty }.joined(separator: "/")
        guard KernelEncoding.validToken(remoteNativeID), validName(presentedName),
              (directory.parentPath.isEmpty || KernelEncoding.validPath(directory.parentPath)),
              !RebuildSourceIdentity.isSystemTrashPath(target),
              [directory.scope, directory.observedScope, directory.epoch, directory.observedEpoch,
               directory.domainID, directory.observedDomainID, directory.parentNativeID, directory.observedParentNativeID,
               directory.rootIdentity, directory.observedRootIdentity,
               directory.parentIdentity, directory.observedParentIdentity, directory.beforeGeneration, directory.afterGeneration]
                .allSatisfy(KernelEncoding.validToken),
              directory.localImportFinished, directory.completeScan,
              [directory.backingSHA256, directory.observedBackingSHA256, directory.planSHA256, directory.observedPlanSHA256]
                .allSatisfy(KernelEncoding.validHash),
              directory.scope == directory.observedScope, directory.epoch == directory.observedEpoch,
              directory.backingSHA256 == directory.observedBackingSHA256, directory.planSHA256 == directory.observedPlanSHA256,
              directory.domainID == directory.observedDomainID, directory.parentNativeID == directory.observedParentNativeID,
              directory.rootIdentity == directory.observedRootIdentity,
              directory.parentIdentity == directory.observedParentIdentity,
              directory.beforeGeneration == directory.afterGeneration else { return .hold }
        var localIDs = Set<String>(), nativeIDs = Set<String>(), names = Set<String>()
        var collision = false
        for child in directory.children {
            guard validName(child.name), validName(child.logicalName),
                  [child.localIdentity, child.generation, child.observedDomainID, child.observedParentID,
                   child.observedNativeID, child.observedLocalIdentity, child.observedGeneration].allSatisfy(KernelEncoding.validToken),
                  child.observedDomainID == directory.domainID, child.observedParentID == directory.parentNativeID,
                  child.localIdentity == child.observedLocalIdentity, child.generation == child.observedGeneration,
                  localIDs.insert(child.localIdentity).inserted, nativeIDs.insert(child.observedNativeID).inserted,
                  names.insert(key(child.name)).inserted else { return .hold }
            if child.observedNativeID == remoteNativeID || key(child.name) == key(presentedName) ||
                key(child.logicalName) == key(presentedName) { collision = true }
            if let original = child.beforeBounceName {
                guard validName(original) else { return .hold }
                if key(original) == key(presentedName) { collision = true }
            }
        }
        return collision ? .localCollision : .locallyClear
    }
}
