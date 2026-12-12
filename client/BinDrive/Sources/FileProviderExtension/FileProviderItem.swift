import FileProvider
import CryptoKit
import UniformTypeIdentifiers
import BinDriveCore
import BinDriveSyncKernel

final class FileProviderItem: NSObject, NSFileProviderItem, NSFileProviderItemDecorating {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType
    let itemVersion: NSFileProviderItemVersion
    let policy: AvailabilityPolicy
    let remoteSize: Int64?
    let remoteModifiedAt: Date?
    let remoteCreatedAt: Date?
    let remotePermissions: NASItemPermissions?
    let supportsWriting: Bool
    let activity: FileProviderActivityState
    let isLocallyComplete: Bool

    init(
        identifier: NSFileProviderItemIdentifier,
        parentIdentifier: NSFileProviderItemIdentifier,
        filename: String,
        contentType: UTType,
        version: String,
        policy: AvailabilityPolicy,
        size: Int64? = nil,
        modifiedAt: Date? = nil,
        createdAt: Date? = nil,
        permissions: NASItemPermissions? = nil,
        supportsWriting: Bool = true,
        activity: FileProviderActivityState = .idle,
        isLocallyComplete: Bool = false
    ) {
        itemIdentifier = identifier
        parentItemIdentifier = parentIdentifier
        self.filename = filename
        self.contentType = contentType
        // A folder has no data/resource fork to download. The remote cTag changes
        // when descendants change, so using it as the folder content version
        // leaves File Provider waiting for a directory "content download" that
        // can never complete. Keep folder content stable and carry cTag/eTag in
        // metadataVersion; child changes are delivered by the enumerator.
        let rawContent = contentType == .folder
            ? Data("bindrive-folder-content-v1".utf8)
            : Data(version.utf8)
        // Apple's opaque version components have a hard 128-byte limit.
        // Preserve ordinary content versions so a metadata migration does not
        // trigger downloads; bound unusually long remote tags deterministically.
        let versionData = rawContent.count <= 128 ? rawContent
            : Data("bdc2:".utf8) + Data(SHA256.hash(data: rawContent))
        // Availability and activity belong to metadata, not content. Keep
        // their opaque version independently comparable without changing the
        // body version when a badge or pin policy changes.
        // Folder pin intent is fulfilled by our bounded hydration queue. A
        // folder's own inode being local does not prove all descendants are
        // present, so only pinned folders need a metadata-version bump for
        // the lazy folder policy migration.
        let capabilitiesVersion = policy == .cloudOnly
            ? "capabilities-v43-cloud-only-evict-on-update"
            : policy == .keepDownloaded
                ? (contentType == .folder ? "capabilities-v44-folder-pinned-badge" : "capabilities-v44-pinned-badge")
                : "capabilities-v41"
        let modificationStamp = modifiedAt.map { String($0.timeIntervalSince1970) } ?? "unknown"
        let creationStamp = createdAt.map { String($0.timeIntervalSince1970) } ?? "unknown"
        let permissionSuffix = permissions.map {
            "|acl=\($0.canRead ? 1 : 0)\($0.canWrite ? 1 : 0)\($0.canDelete ? 1 : 0)\($0.canAppend ? 1 : 0)\($0.canExecute ? 1 : 0)"
        } ?? ""
        // A folder's aggregate child activity is not a failed upload of the
        // directory inode. Version this presentation contract to clear legacy
        // inherited upload errors without changing the folder content version.
        let activityScope = contentType == .folder ? "|scope=descendants-v2" : ""
        // A namespace mutation must change metadataVersion even when the NAS
        // preserves content tags and timestamps. Zero separators are safe here:
        // file names and provider identifiers cannot contain NUL.
        // 版本里只放“契约”字段：能力、可用性、时间戳、权限、名字、父节点。
        // activity / isLocallyComplete 这类易变状态不再参与版本计算——它们每变一次
        // 都会让系统认为条目被远端改动，进而把本地改动弹成“名称 2…N”的副本
        // （曾出现单个文件被弹到 82 份）。状态刷新改用 signalEnumerator 通知。
        let presentation = Data(
            "\(capabilitiesVersion)|availability=\(policy.rawValue)\(activityScope)|modified=\(modificationStamp)|created=\(creationStamp)\(permissionSuffix)".utf8
        ) + Data([0]) + Data(filename.utf8) + Data([0]) + Data(parentIdentifier.rawValue.utf8)
        // Keep the remote digest separately comparable for legacy folder-delete
        // checks while presentation changes remain independent of remote content.
        let metadataVersionData = Self.metadataPrefix
            + Data(SHA256.hash(data: Data(version.utf8)))
            + Data(SHA256.hash(data: presentation))
        itemVersion = NSFileProviderItemVersion(
            contentVersion: versionData,
            metadataVersion: metadataVersionData
        )
        self.policy = policy
        remoteSize = size
        remoteModifiedAt = modifiedAt
        remoteCreatedAt = createdAt
        remotePermissions = permissions
        self.supportsWriting = supportsWriting
        self.activity = activity
        self.isLocallyComplete = isLocallyComplete
    }

    /// Local availability and activity are presentation metadata. They must
    /// not invalidate a directory deletion; the remote tag still guards
    /// against a concurrently changed directory on the server.
    func matchesRemoteVersionForDeletion(_ base: NSFileProviderItemVersion) -> Bool {
        guard contentType == .folder else {
            return base.contentVersion == itemVersion.contentVersion
        }
        return Self.sameRemoteFolderMetadata(base.metadataVersion, itemVersion.metadataVersion)
    }

    /// Namespace writes compare the server revision, never local presentation
    /// (badges, policy, date projection). Unknown pre-sync baselines stay unknown.
    static func sameRemoteFolderMetadata(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs != NSFileProviderItemVersion.beforeFirstSyncComponent,
              rhs != NSFileProviderItemVersion.beforeFirstSyncComponent else { return false }
        return remoteFolderDigest(lhs) == remoteFolderDigest(rhs)
    }

    private static func remoteFolderDigest(_ metadata: Data) -> Data {
        if metadata.count == Self.metadataPrefix.count + 64,
           metadata.starts(with: Self.metadataPrefix) {
            return Data(metadata.dropFirst(Self.metadataPrefix.count).prefix(32))
        }
        let value = String(decoding: metadata, as: UTF8.self)
        let tag = value.range(of: "|capabilities-", options: .backwards)
            .map { String(value[..<$0.lowerBound]) } ?? value
        return Data(SHA256.hash(data: Data(tag.utf8)))
    }

    static func kernelBaseToken(_ version: NSFileProviderItemVersion, isFolder: Bool) -> String {
        (isFolder ? remoteFolderDigest(version.metadataVersion) : version.contentVersion).base64EncodedString()
    }

    static func areLocalDateFields(_ fields: NSFileProviderItemFields) -> Bool {
        !fields.isEmpty && fields.subtracting([.lastUsedDate, .creationDate]).isEmpty
    }

    static func hasSameNamespace(requested: NSFileProviderItem, current: FileProviderItem) -> Bool {
        requested.itemIdentifier == current.itemIdentifier && requested.filename == current.filename
            && requested.parentItemIdentifier == current.parentItemIdentifier
    }

    /// Directory mtime is the NAS-observed consequence of child changes, not
    /// a writable folder-body version. Consume only this exact notification;
    /// namespace changes, file timestamps and new contents remain conditional.
    static func canAcknowledgeFolderTimestamp(requested: NSFileProviderItem, current: FileProviderItem,
                                               changedFields: NSFileProviderItemFields, hasNewContents: Bool) -> Bool {
        current.contentType == .folder && !hasNewContents
            && changedFields == [.contentModificationDate]
            && hasSameNamespace(requested: requested, current: current)
    }

    /// macOS can replay a rename/move before it has ever accepted a provider
    /// metadata baseline. This is not evidence of a remote conflict. Only a
    /// non-destructive folder namespace change may take the independently
    /// verified server path; deletion and content writes stay strict.
    static func canRebaseUnsyncedFolderNamespace(
        requested: NSFileProviderItem, current: FileProviderItem,
        base: NSFileProviderItemVersion, fields: NSFileProviderItemFields,
        hasNewContents: Bool
    ) -> Bool {
        let beforeFirstSync = NSFileProviderItemVersion.beforeFirstSyncComponent
        let metadata = base.metadataVersion
        // A rename queued during the initial create may keep the sentinel
        // together with the first provider version in the reconciliation row.
        let hasFirstProviderVersion = metadata.count == beforeFirstSync.count + Self.metadataPrefix.count + 64
            && metadata.starts(with: beforeFirstSync)
            && metadata.dropFirst(beforeFirstSync.count).starts(with: Self.metadataPrefix)
            && sameRemoteFolderMetadata(Data(metadata.dropFirst(beforeFirstSync.count)), current.itemVersion.metadataVersion)
        return current.contentType == .folder && !hasNewContents
            && requested.itemIdentifier == current.itemIdentifier
            && (metadata == beforeFirstSync || hasFirstProviderVersion)
            && base.contentVersion == current.itemVersion.contentVersion
            && requested.parentItemIdentifier != .trashContainer
            && !fields.intersection([.filename, .parentItemIdentifier]).isEmpty
            && fields.subtracting([.filename, .parentItemIdentifier, .contentModificationDate]).isEmpty
            && !hasSameNamespace(requested: requested, current: current)
    }

    /// A namespace-only replay can be acknowledged independently of an old
    /// content baseline, but never consume a new body or a real move/rename.
    static func canAcknowledgeUnchangedFileNamespace(
        requested: NSFileProviderItem, current: FileProviderItem,
        changedFields: NSFileProviderItemFields, hasNewContents: Bool
    ) -> Bool {
        !hasNewContents && current.contentType != .folder && !changedFields.isEmpty
            && changedFields.subtracting([.filename, .parentItemIdentifier]).isEmpty
            && hasSameNamespace(requested: requested, current: current)
    }

    /// Only reuse a system-supplied local copy when its bytes match integrity
    /// evidence tied to this remote revision. Recognize the old MD5-suffixed
    /// version for migration without changing the new contentVersion again.
    static func canReuseExistingContent(existingVersion: Data, currentVersion: Data,
                                        expectedMD5: String?, actualMD5: String,
                                        expectedSize: Int64, actualSize: Int64) -> Bool {
        guard let expectedMD5, expectedMD5 == actualMD5, expectedSize == actualSize else { return false }
        return existingVersion == currentVersion
            || existingVersion == currentVersion + Data("|md5=\(expectedMD5)".utf8)
    }

    static func root(
        domainName: String,
        supportsWriting: Bool = true,
        activity: FileProviderActivityState = .idle
    ) -> FileProviderItem {
        FileProviderItem(
            identifier: .rootContainer,
            parentIdentifier: .rootContainer,
            filename: domainName,
            contentType: .folder,
            version: "bootstrap-v1",
            policy: .availableEvictable,
            supportsWriting: supportsWriting,
            activity: activity
        )
    }

    static func trash(supportsWriting: Bool = true) -> FileProviderItem {
        FileProviderItem(
            identifier: .trashContainer,
            parentIdentifier: .rootContainer,
            filename: ".Trash",
            contentType: .folder,
            version: "trash-v1",
            policy: .availableEvictable,
            supportsWriting: supportsWriting
        )
    }

    var capabilities: NSFileProviderItemCapabilities {
        var caps: NSFileProviderItemCapabilities
        if itemIdentifier == .trashContainer {
            caps = supportsWriting
                ? [.allowsReading, .allowsContentEnumerating, .allowsAddingSubItems]
                : [.allowsReading, .allowsContentEnumerating]
        } else if !supportsWriting {
            caps = contentType == .folder
                ? [.allowsReading, .allowsContentEnumerating, .allowsEvicting]
                : [.allowsReading, .allowsEvicting]
        } else {
            caps = contentType == .folder
                ? [.allowsReading, .allowsContentEnumerating, .allowsRenaming, .allowsReparenting, .allowsAddingSubItems, .allowsTrashing, .allowsDeleting, .allowsEvicting]
                : [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsTrashing, .allowsDeleting, .allowsEvicting]
        }
        if let permissions = remotePermissions {
            if !permissions.canRead {
                caps.subtract([.allowsReading, .allowsContentEnumerating])
            }
            if !permissions.canDelete {
                caps.subtract([.allowsDeleting, .allowsTrashing])
            }
            if !permissions.canWrite {
                caps.subtract([.allowsWriting, .allowsRenaming, .allowsReparenting])
            }
            if contentType == .folder, !permissions.canAppend || !permissions.canWrite {
                caps.remove(.allowsAddingSubItems)
            }
        }
        return caps
    }

    var fileSystemFlags: NSFileProviderFileSystemFlags {
        // Directories need execute/search permission for Finder to enter them.
        // A writable local inode cannot compensate for a provider metadata
        // record that omits this flag. Never grant execution to ordinary files.
        var flags: NSFileProviderFileSystemFlags = contentType == .folder
            ? [.userReadable, .userWritable, .userExecutable]
            : [.userReadable, .userWritable]
        if let permissions = remotePermissions {
            if !permissions.canRead { flags.remove(.userReadable) }
            if !permissions.canWrite { flags.remove(.userWritable) }
            if contentType == .folder, !permissions.canExecute { flags.remove(.userExecutable) }
        }
        return flags
    }

    // Remote items returned by the replicated provider are already committed
    // to the remote service. Declaring both values also clears upload-state metadata left by
    // early experimental builds, which Finder otherwise keeps indefinitely.
    var isUploaded: Bool {
        if contentType == .folder { return true }
        return switch activity {
        case .uploading, .uploadFailed:
            false
        case .idle, .downloading, .downloadFailed:
            true
        }
    }
    var isUploading: Bool { contentType != .folder && activity.isUploading }
    var isDownloading: Bool { contentType != .folder && activity.isDownloading }
    var isInTrash: Bool {
        itemIdentifier == .trashContainer || parentItemIdentifier == .trashContainer
    }

    /// Finder draws the cloud badge from this. Without an explicit value the
    /// protocol default reports every item as downloaded, so cloud-only files
    /// look identical to files that really are on disk.
    var isDownloaded: Bool {
        contentType == .folder || isLocallyComplete
    }

    var isMostRecentVersionDownloaded: Bool { isDownloaded }

    var uploadingError: Error? {
        guard contentType != .folder, case let .uploadFailed(message) = activity else { return nil }
        return Self.transferError(message)
    }

    var downloadingError: Error? {
        guard contentType != .folder, case let .downloadFailed(message) = activity else { return nil }
        return Self.transferError(message)
    }

    var decorations: [NSFileProviderItemDecorationIdentifier]? {
        switch activity {
        case .downloadFailed, .uploadFailed:
            [Self.warningDecoration]
        case .downloading, .uploading:
            [Self.syncingDecoration]
        case .idle where policy == .keepDownloaded && (isLocallyComplete || contentType == .folder):
            [Self.pinnedDecoration]
        case .idle where isLocallyComplete:
            [Self.localDecoration]
        case .idle:
            nil
        }
    }

    var contentPolicy: NSFileProviderContentPolicy {
        // A keep-local request is fulfilled by our bounded hydration queue.
        // Giving an unmaterialized file or folder the system's eager recursive
        // policy also starts a second download wave, and Finder can wait for a
        // large child fetch before showing an otherwise indexed directory.
        // Protect the item from eviction only once macOS confirms it is local.
        let rawValue = policy == .keepDownloaded &&
            (contentType == .folder || !isLocallyComplete)
            ? AvailabilityPolicy.availableEvictable.contentPolicyRawValue
            : policy.contentPolicyRawValue
        return NSFileProviderContentPolicy(rawValue: rawValue) ?? .inherited
    }

    /// Shared by `userInfo` (Finder menu activation) and the action preflight.
    /// Keeping and releasing have separate reasons because an uploading item
    /// can still be pinned but must not be released yet.
    var availabilityEligibility: AvailabilityActionEligibility {
        AvailabilityActionEligibility.evaluate(
            policy: policy,
            isFolder: contentType == .folder,
            isUploading: activity.isUploading,
            isLocallyComplete: isLocallyComplete,
            isRoot: itemIdentifier == .rootContainer,
            isTrashed: isInTrash
        )
    }

    var userInfo: [AnyHashable: Any]? {
        let eligibility = availabilityEligibility
        var result: [AnyHashable: Any] = [
            "bindriveCanDownload": eligibility.canDownload,
            "bindriveCanPin": eligibility.canKeep,
            "bindriveCanRelease": eligibility.canRelease,
            "bindriveAvailability": policy.rawValue,
            "bindriveLocallyComplete": isLocallyComplete,
            "bindriveSyncing": activity.isBusy
        ]
        if let reason = eligibility.downloadReason {
            result["bindriveDownloadReason"] = reason
        }
        if let reason = eligibility.keepReason {
            result["bindriveKeepReason"] = reason
        }
        if let reason = eligibility.releaseReason {
            result["bindriveReleaseReason"] = reason
        }
        if let message = activity.errorMessage {
            result["bindriveTransferError"] = message
        }
        return result
    }

    var documentSize: NSNumber? {
        remoteSize.map(NSNumber.init(value:))
    }

    var contentModificationDate: Date? {
        remoteModifiedAt
    }

    var creationDate: Date? {
        remoteCreatedAt
    }

    static func remote(
        _ item: RemoteDriveItem,
        rootID: String,
        supportsWriting: Bool = true,
        activity: FileProviderActivityState = .idle,
        nativeContentsPending: Bool = false,
        isLocallyComplete: Bool = false,
        createdAt: Date? = nil,
        permissions: NASItemPermissions? = nil
    ) -> FileProviderItem {
        let parentIdentifier: NSFileProviderItemIdentifier = item.parentID == rootID
            ? .rootContainer
            : NSFileProviderItemIdentifier(item.parentID ?? rootID)
        let presentedFilename = presentationFilename(for: item)
        let type: UTType
        if item.isFolder {
            type = .folder
        } else {
            let pathExtension = URL(fileURLWithPath: presentedFilename).pathExtension
            type = UTType(filenameExtension: pathExtension) ?? .data
        }
        return FileProviderItem(
            identifier: NSFileProviderItemIdentifier(item.id),
            parentIdentifier: parentIdentifier,
            filename: presentedFilename,
            contentType: type,
            // The verified hash is learned during fetchContents. It is local
            // evidence about the bytes, not a new remote revision. Including
            // it in contentVersion changes the version between the system's
            // request and our completion callback, so File Provider can keep
            // the placeholder dataless after a successful NAS download.
            version: item.cTag ?? item.eTag ?? "remote-\(item.size)",
            policy: item.availabilityPolicy,
            size: item.isFolder ? nil : item.size,
            modifiedAt: item.modifiedAt,
            createdAt: createdAt ?? item.createdAt,
            permissions: permissions ?? item.permissions,
            supportsWriting: supportsWriting,
            activity: activity == .idle && nativeContentsPending ? .uploading : activity,
            isLocallyComplete: isLocallyComplete
        )
    }

    /// OneDrive flattens macOS packages into POSIX tar files and appends the
    /// private `.pkgf` suffix. Its own provider knows how to expand those
    /// bytes back into a directory package. A generic provider that exposes
    /// the suffix unchanged makes macOS request a package clone, then retry
    /// forever when the downloaded object is an ordinary file. Present the
    /// preserved bytes honestly as a tar archive without renaming the NAS
    /// object. Users can still download or extract it losslessly.
    static func presentationFilename(for item: RemoteDriveItem) -> String {
        item.fileProviderFilename
    }

    /// A provider-side presentation suffix is not a user rename. Translate
    /// the unchanged display name back to the existing NAS name while letting
    /// real Finder renames pass through normally.
    static func remoteFilename(fromPresentedName name: String, original item: RemoteDriveItem) -> String {
        name == presentationFilename(for: item) ? item.name : name
    }


    private static let metadataPrefix = Data("bdm2:".utf8)

    private static let syncingDecoration = NSFileProviderItemDecorationIdentifier(
        "com.workbuddy.bindrive.fileprovider.v5.syncing"
    )
    private static let pinnedDecoration = NSFileProviderItemDecorationIdentifier(
        "com.workbuddy.bindrive.fileprovider.v5.pinned"
    )
    private static let localDecoration = NSFileProviderItemDecorationIdentifier(
        "com.workbuddy.bindrive.fileprovider.v4.local"
    )
    static let warningDecoration = NSFileProviderItemDecorationIdentifier(
        "com.workbuddy.bindrive.fileprovider.v5.warning"
    )

    private static func transferError(_ message: String) -> NSError {
        // File Provider only renders errors from NSCocoaErrorDomain or
        // NSFileProviderErrorDomain. A custom domain makes macOS log
        // "__FILEPROVIDER_UNSUPPORTED_ERROR__" for every item and shows Finder
        // an opaque failure instead of a retryable state.
        NSError(
            domain: NSFileProviderErrorDomain,
            code: NSFileProviderError.cannotSynchronize.rawValue,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}

private extension FileProviderActivityState {
    // The fingerprint feeds metadataVersion, which Finder compares to decide
    // whether to re-apply an item. Error message text must stay out of it:
    // two failed attempts with different descriptions carry the same warning
    // badge, and flipping metadataVersion per retry message makes the badge
    // visibly churn. The message still reaches Finder through userInfo and
    // downloadingError/uploadingError.
    var fingerprint: String {
        switch self {
        case .idle: "idle"
        case .downloading: "downloading"
        case .uploading: "uploading"
        case .downloadFailed: "download-failed"
        case .uploadFailed: "upload-failed"
        }
    }
}

/// Durable, lossless projection data for a provisional reimport item. This is
/// not yet wired to the production callback. The callback adapter must only
/// populate fields that the system supplied and keep all uncommitted fields
/// pending until the NAS transaction is independently confirmed.
struct RebuildProvisionalTemplate: Codable, Equatable, Sendable {
    let parentID, name, contentTypeIdentifier: String
    let requestedFields: UInt
    let size: Int64?
    let createdAt, modifiedAt, lastUsedAt: Date?
    let tags: Data?
    let favoriteRank: UInt64?
    let flags: UInt?
    let extendedAttributes: [String: Data]
    let finderType, finderCreator: UInt32
    /// nil means the pre-reimport intent has not yet been tied to a verified
    /// local source; it must be recovered from the frozen policy plan later.
    let policy: AvailabilityPolicy?

    /// Capture only metadata that the callback declares meaningful. Unhandled
    /// fields remain in requestedFields and cannot be marked remotely synced.
    /// A non-nil policy must come from verified intent, never from a same-named
    /// NAS row. Unknown intent remains unresolved in the durable template.
    static func capture(_ item: NSFileProviderItem, fields: NSFileProviderItemFields,
                        body: RebuildProvisionalReservation.Body, payload: KernelNativePayload?,
                        policy: AvailabilityPolicy?) throws -> Self {
        guard !fields.contains(.favoriteRank), let type = item.contentType else { throw KernelError.notReady }
        let flags: UInt?
        if fields.contains(.fileSystemFlags) {
            guard let supplied = item.fileSystemFlags else { throw KernelError.notReady }
            flags = supplied.rawValue
        } else { flags = nil }
        let itemSize = (item.documentSize ?? nil)?.int64Value
        let size: Int64?
        switch body {
        case .directory: size = nil
        case .dataless: size = itemSize
        case .protectedFile:
            guard let payload, itemSize == nil || itemSize == payload.byteCount else { throw KernelError.conflict }
            size = payload.byteCount
        }
        let attrs: [String: Data]
        if fields.contains(.extendedAttributes) {
            guard let supplied = item.extendedAttributes else { throw KernelError.notReady }
            attrs = supplied
        } else { attrs = [:] }
        let finder: NSFileProviderTypeAndCreator
        if fields.contains(.typeAndCreator) {
            guard let supplied = item.typeAndCreator else { throw KernelError.notReady }
            finder = supplied
        } else { finder = .init(type: 0, creator: 0) }
        let snapshot = Self(parentID: item.parentItemIdentifier.rawValue, name: item.filename, contentTypeIdentifier: type.identifier,
            requestedFields: fields.rawValue, size: size,
            createdAt: fields.contains(.creationDate) ? (item.creationDate ?? nil) : nil,
            modifiedAt: fields.contains(.contentModificationDate) ? (item.contentModificationDate ?? nil) : nil,
            lastUsedAt: fields.contains(.lastUsedDate) ? (item.lastUsedDate ?? nil) : nil,
            tags: fields.contains(.tagData) ? (item.tagData ?? nil) : nil, favoriteRank: nil,
            flags: flags, extendedAttributes: attrs, finderType: finder.type, finderCreator: finder.creator, policy: policy)
        _ = try snapshot.validated(body: body, payload: payload)
        return snapshot
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard data.count <= 1_048_576 else { throw KernelError.invalidInput }
        return data
    }

    func validated(for reservation: RebuildProvisionalReservation) throws -> UTType {
        guard parentID.utf8.elementsEqual(reservation.parentID.utf8), name.utf8.elementsEqual(reservation.name.utf8),
              !NSFileProviderItemFields(rawValue: requestedFields).contains(.favoriteRank) else { throw KernelError.conflict }
        return try validated(body: reservation.body, payload: reservation.protectedPayload)
    }

    private func validated(body: RebuildProvisionalReservation.Body, payload: KernelNativePayload?) throws -> UTType {
        let fields = NSFileProviderItemFields(rawValue: requestedFields)
        guard fields.contains(.fileSystemFlags) == (flags != nil), !fields.contains(.favoriteRank), favoriteRank == nil,
              (fields.contains(.creationDate) || createdAt == nil),
              (fields.contains(.contentModificationDate) || modifiedAt == nil),
              (fields.contains(.lastUsedDate) || lastUsedAt == nil),
              (fields.contains(.tagData) || tags == nil),
              (fields.contains(.extendedAttributes) || extendedAttributes.isEmpty),
              (fields.contains(.typeAndCreator) || (finderType == 0 && finderCreator == 0)),
              !parentID.isEmpty, !parentID.contains("\0"),
              !name.isEmpty, !name.contains("/"), !name.contains("\0"),
              name != ".", name != "..", !contentTypeIdentifier.isEmpty,
              let type = UTType(contentTypeIdentifier), !type.conforms(to: .symbolicLink), !type.conforms(to: .aliasFile),
              !type.conforms(to: .package),
              (size == nil || size! >= 0), (tags?.count ?? 0) <= 1_048_576,
              extendedAttributes.count <= 1024,
              extendedAttributes.allSatisfy({ !$0.key.isEmpty && !$0.key.contains("\0") && $0.key.utf8.count <= 1024 }),
              extendedAttributes.values.reduce(0, { $0 + $1.count }) <= 1_048_576,
              [createdAt, modifiedAt, lastUsedAt].compactMap({ $0 }).allSatisfy({ $0.timeIntervalSinceReferenceDate.isFinite }) else { throw KernelError.invalidInput }
        switch body {
        case .directory: guard type == .folder, size == nil else { throw KernelError.conflict }
        case .dataless: guard !type.conforms(to: .directory), size != nil else { throw KernelError.conflict }
        case .protectedFile:
            guard !type.conforms(to: .directory), let payload, size == payload.byteCount else { throw KernelError.conflict }
        }
        return type
    }
}

/// Presents a real, durable local reservation to File Provider without
/// asserting that a corresponding NAS object exists or can be evicted.
final class RebuildProvisionalItem: NSObject, NSFileProviderItem {
    let itemIdentifier, parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType
    let itemVersion: NSFileProviderItemVersion
    let documentSize: NSNumber?
    let creationDate, contentModificationDate, lastUsedDate: Date?
    let tagData: Data?
    let fileSystemFlags: NSFileProviderFileSystemFlags
    let extendedAttributes: [String: Data]
    let typeAndCreator: NSFileProviderTypeAndCreator
    let contentPolicy: NSFileProviderContentPolicy
    let pendingFields: NSFileProviderItemFields
    let hasLocalBody: Bool
    private let declaredFields: NSFileProviderItemFields
    var isUploaded: Bool { false }
    var isUploading: Bool { false }
    var isDownloaded: Bool { contentType == .folder || hasLocalBody }
    var isMostRecentVersionDownloaded: Bool { isDownloaded }
    var capabilities: NSFileProviderItemCapabilities {
        contentType == .folder ? [.allowsReading, .allowsContentEnumerating, .allowsAddingSubItems] : [.allowsReading]
    }

    /// Optional metadata omitted by the system is not a request to clear it.
    /// Avoid advertising an Objective-C optional property with a fabricated
    /// zero/empty value, which File Provider could propagate back to disk.
    override func responds(to selector: Selector!) -> Bool {
        let field: NSFileProviderItemFields?
        switch NSStringFromSelector(selector) {
        case "fileSystemFlags": field = .fileSystemFlags
        case "creationDate": field = .creationDate
        case "contentModificationDate": field = .contentModificationDate
        case "lastUsedDate": field = .lastUsedDate
        case "tagData": field = .tagData
        case "extendedAttributes": field = .extendedAttributes
        case "typeAndCreator": field = .typeAndCreator
        default: field = nil
        }
        if let field, !declaredFields.contains(field) { return false }
        return super.responds(to: selector)
    }

    static func versions(provisionalID: String, bodyVersion: String, template: Data,
                         effectivePolicy: AvailabilityPolicy) -> NSFileProviderItemVersion {
        let metadataSeed = Data("provisional-metadata-v1\0\(provisionalID)\0\(effectivePolicy.rawValue)\0".utf8) + template
        return NSFileProviderItemVersion(contentVersion: RebuildProvisionalStore.contentVersion(provisionalID: provisionalID, bodyVersion: bodyVersion),
                                         metadataVersion: Data(SHA256.hash(data: metadataSeed)))
    }

    /// The protected staging clone alone does not prove that the user's
    /// original path is still resident. Only a fresh system observation can
    /// supply `localBodyObserved` after the response has been associated.
    init(reservation: RebuildProvisionalReservation, localBodyObserved: Bool = false) throws {
        let template = try JSONDecoder().decode(RebuildProvisionalTemplate.self, from: reservation.template)
        guard try template.encoded() == reservation.template else { throw KernelError.invalidInput }
        let type = try template.validated(for: reservation)
        itemIdentifier = .init(reservation.provisionalID); parentItemIdentifier = .init(reservation.parentID)
        filename = template.name; contentType = type; documentSize = template.size.map(NSNumber.init(value:))
        creationDate = template.createdAt; contentModificationDate = template.modifiedAt; lastUsedDate = template.lastUsedAt
        tagData = template.tags
        fileSystemFlags = .init(rawValue: template.flags ?? 0); extendedAttributes = template.extendedAttributes
        typeAndCreator = .init(type: template.finderType, creator: template.finderCreator)
        pendingFields = .init(rawValue: template.requestedFields)
        declaredFields = .init(rawValue: template.requestedFields)
        hasLocalBody = reservation.body == .protectedFile && localBodyObserved
        // Match the existing lazy pin policy: an unverified file or folder
        // must not start an eager recursive hydration wave during import.
        let desired = template.policy ?? .availableEvictable
        let policy = desired == .keepDownloaded && (type == .folder || !hasLocalBody)
            ? AvailabilityPolicy.availableEvictable : desired
        contentPolicy = NSFileProviderContentPolicy(rawValue: policy.contentPolicyRawValue) ?? .inherited
        let bodyVersion = reservation.protectedPayload?.sha256 ?? reservation.body.rawValue
        itemVersion = Self.versions(provisionalID: reservation.provisionalID, bodyVersion: bodyVersion,
                                    template: reservation.template, effectivePolicy: policy)
    }
}
