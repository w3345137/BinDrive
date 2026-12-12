import XCTest
import FileProvider
import UniformTypeIdentifiers
import BinDriveSyncKernel
@testable import BinDriveCore

final class FileProviderContractTests: XCTestCase {
    func testProvisionalProjectionPreservesMetadataAndCannotClaimUploadOrEvict() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let hash = String(repeating: "a", count: 64), md5 = String(repeating: "b", count: 32)
        let ledger = try SyncKernelStore(url: directory.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let journal = try await RebuildProvisionalStore(ledger: ledger, epoch: "epoch", rootIdentity: "root", backingSHA256: hash, planSHA256: hash)
        let fields: NSFileProviderItemFields = [.filename, .parentItemIdentifier, .contents, .tagData, .fileSystemFlags,
                                                .creationDate, .contentModificationDate, .extendedAttributes, .typeAndCreator]
        let template = RebuildProvisionalTemplate(parentID: "parent", name: "file.txt", contentTypeIdentifier: UTType.plainText.identifier,
            requestedFields: fields.rawValue, size: 7, createdAt: Date(timeIntervalSince1970: 10),
            modifiedAt: Date(timeIntervalSince1970: 20), lastUsedAt: nil, tags: Data("tags".utf8), favoriteRank: nil,
            flags: NSFileProviderFileSystemFlags.userReadable.rawValue, extendedAttributes: ["user.test": Data("value".utf8)],
            finderType: 123, finderCreator: 456, policy: .keepDownloaded)
        let payload = KernelNativePayload(id: "body", requestID: "request", captureID: "body", sha256: hash, md5: md5, byteCount: 7)
        try await ledger.retainNativePayload(payload)
        let lock = try await journal.acquireRequestLock(requestID: "request")
        let reservation = try await journal.reserve(requestID: "request", parentID: "parent", name: "file.txt", body: .protectedFile,
            protectedPayload: payload, template: template.encoded(), lock: lock)
        let item = try RebuildProvisionalItem(reservation: reservation)
        XCTAssertEqual(item.itemVersion.contentVersion, RebuildProvisionalStore.contentVersion(for: reservation))
        try await journal.preparePresentation(requestID: reservation.requestID, contentVersion: item.itemVersion.contentVersion,
                                              metadataVersion: item.itemVersion.metadataVersion)
        XCTAssertEqual(item.itemIdentifier.rawValue, reservation.provisionalID)
        XCTAssertEqual(item.parentItemIdentifier.rawValue, "parent")
        XCTAssertEqual(item.filename, "file.txt")
        XCTAssertEqual(item.documentSize?.intValue, 7)
        XCTAssertEqual(item.tagData, Data("tags".utf8))
        XCTAssertEqual(item.extendedAttributes["user.test"], Data("value".utf8))
        XCTAssertEqual(item.typeAndCreator.type, 123)
        XCTAssertEqual(item.pendingFields, fields)
        XCTAssertFalse(item.isUploaded)
        XCTAssertFalse(item.isDownloaded)
        XCTAssertEqual(item.capabilities, [.allowsReading])
        let observed = try RebuildProvisionalItem(reservation: reservation, localBodyObserved: true)
        XCTAssertTrue(observed.isDownloaded)
        XCTAssertEqual(item.itemVersion.contentVersion, observed.itemVersion.contentVersion)
        XCTAssertNotEqual(item.itemVersion.metadataVersion, observed.itemVersion.metadataVersion)
        XCTAssertEqual(item.contentPolicy.rawValue, AvailabilityPolicy.availableEvictable.contentPolicyRawValue)
        XCTAssertEqual(observed.contentPolicy.rawValue, AvailabilityPolicy.keepDownloaded.contentPolicyRawValue)
        let changedTags = RebuildProvisionalTemplate(parentID: "parent", name: "file.txt", contentTypeIdentifier: UTType.plainText.identifier,
            requestedFields: fields.rawValue, size: 7, createdAt: Date(timeIntervalSince1970: 10),
            modifiedAt: Date(timeIntervalSince1970: 20), lastUsedAt: nil, tags: Data("other-tags".utf8), favoriteRank: nil,
            flags: NSFileProviderFileSystemFlags.userReadable.rawValue, extendedAttributes: ["user.test": Data("value".utf8)],
            finderType: 123, finderCreator: 456, policy: .keepDownloaded)
        let changedVersion = RebuildProvisionalItem.versions(provisionalID: reservation.provisionalID, bodyVersion: payload.sha256,
            template: try changedTags.encoded(), effectivePolicy: .availableEvictable)
        XCTAssertEqual(item.itemVersion.contentVersion, changedVersion.contentVersion)
        XCTAssertNotEqual(item.itemVersion.metadataVersion, changedVersion.metadataVersion)
    }

    func testProvisionalTemplateReadsDeclaredSystemFieldsAndRejectsSizeMismatch() throws {
        let system = FileProviderItem(identifier: .init("system-request"), parentIdentifier: .init("parent"), filename: "file.txt",
            contentType: .plainText, version: "v1", policy: .keepDownloaded, size: 7,
            modifiedAt: Date(timeIntervalSince1970: 20), createdAt: Date(timeIntervalSince1970: 10))
        let fields: NSFileProviderItemFields = [.filename, .parentItemIdentifier, .contents, .creationDate,
                                                .contentModificationDate, .fileSystemFlags]
        let payload = KernelNativePayload(id: "body", requestID: "system-request", captureID: "body",
            sha256: String(repeating: "a", count: 64), md5: String(repeating: "b", count: 32), byteCount: 7)
        let snapshot = try RebuildProvisionalTemplate.capture(system, fields: fields, body: .protectedFile, payload: payload, policy: .keepDownloaded)
        XCTAssertEqual(snapshot.parentID, "parent")
        XCTAssertEqual(snapshot.name, "file.txt")
        XCTAssertEqual(snapshot.size, 7)
        XCTAssertEqual(snapshot.createdAt, Date(timeIntervalSince1970: 10))
        XCTAssertEqual(snapshot.modifiedAt, Date(timeIntervalSince1970: 20))
        XCTAssertEqual(snapshot.requestedFields, fields.rawValue)
        XCTAssertEqual(try snapshot.encoded(), try JSONDecoder().decode(RebuildProvisionalTemplate.self, from: snapshot.encoded()).encoded())
        let wrong = KernelNativePayload(id: "other", requestID: "system-request", captureID: "other",
            sha256: payload.sha256, md5: payload.md5, byteCount: 8)
        XCTAssertThrowsError(try RebuildProvisionalTemplate.capture(system, fields: fields, body: .protectedFile, payload: wrong, policy: .keepDownloaded))
        let sparse = try RebuildProvisionalTemplate.capture(system, fields: [.filename], body: .protectedFile, payload: payload, policy: .keepDownloaded)
        XCTAssertNil(sparse.flags)
        let link = FileProviderItem(identifier: .init("symlink"), parentIdentifier: .init("parent"), filename: "shortcut",
            contentType: .symbolicLink, version: "v1", policy: .cloudOnly, size: 7)
        XCTAssertThrowsError(try RebuildProvisionalTemplate.capture(link, fields: fields, body: .dataless, payload: nil, policy: .cloudOnly))
    }

    func testProvisionalDatalessAndFolderNeverPretendToBeUploaded() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let hash = String(repeating: "d", count: 64)
        let ledger = try SyncKernelStore(url: directory.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let journal = try await RebuildProvisionalStore(ledger: ledger, epoch: "epoch", rootIdentity: "root", backingSHA256: hash, planSHA256: hash)
        let fields: NSFileProviderItemFields = [.filename, .parentItemIdentifier, .fileSystemFlags]
        for (name, type, body, size) in [("cloud.txt", UTType.plainText, RebuildProvisionalReservation.Body.dataless, Int64?(100)),
                                        ("folder", UTType.folder, .directory, nil)] {
            let source = FileProviderItem(identifier: .init("request-" + name), parentIdentifier: .init("parent"), filename: name,
                contentType: type, version: "v1", policy: .cloudOnly, size: size)
            let snapshot = try RebuildProvisionalTemplate.capture(source, fields: fields, body: body, payload: nil, policy: .cloudOnly)
            let lock = try await journal.acquireRequestLock(requestID: "request-" + name)
            let reservation = try await journal.reserve(requestID: "request-" + name, parentID: "parent", name: name,
                body: body, protectedPayload: nil, template: snapshot.encoded(), lock: lock)
            let item = try RebuildProvisionalItem(reservation: reservation, localBodyObserved: true)
            XCTAssertFalse(item.isUploaded)
            XCTAssertEqual(item.capabilities, body == .directory ? [.allowsReading, .allowsContentEnumerating, .allowsAddingSubItems] : [.allowsReading])
            XCTAssertEqual(item.isDownloaded, body == .directory)
            XCTAssertEqual(item.capabilities.contains(.allowsAddingSubItems), body == .directory)
        }
        let source = FileProviderItem(identifier: .init("unknown-policy"), parentIdentifier: .init("parent"), filename: "unknown.txt",
                                      contentType: .plainText, version: "v1", policy: .cloudOnly, size: 100)
        let unknown = try RebuildProvisionalTemplate.capture(source, fields: fields, body: .dataless, payload: nil, policy: nil)
        XCTAssertNil(unknown.policy)
        let lock = try await journal.acquireRequestLock(requestID: "unknown-policy")
        let reserved = try await journal.reserve(requestID: "unknown-policy", parentID: "parent", name: "unknown.txt", body: .dataless,
                                                 protectedPayload: nil, template: unknown.encoded(), lock: lock)
        let pending = try RebuildProvisionalItem(reservation: reserved)
        XCTAssertFalse(pending.isUploaded)
        XCTAssertEqual(pending.capabilities, [.allowsReading])
        XCTAssertEqual(pending.contentPolicy.rawValue, AvailabilityPolicy.availableEvictable.contentPolicyRawValue)
        XCTAssertTrue(pending.responds(to: NSSelectorFromString("fileSystemFlags")))
        XCTAssertFalse(pending.responds(to: NSSelectorFromString("tagData")))
        XCTAssertFalse(pending.responds(to: NSSelectorFromString("extendedAttributes")))
        let sparseTemplate = try RebuildProvisionalTemplate.capture(source, fields: [.filename], body: .dataless, payload: nil, policy: nil)
        let sparseLock = try await journal.acquireRequestLock(requestID: "sparse-policy")
        let sparseReservation = try await journal.reserve(requestID: "sparse-policy", parentID: "parent", name: "unknown.txt", body: .dataless,
                                                           protectedPayload: nil, template: sparseTemplate.encoded(), lock: sparseLock)
        let sparseItem = try RebuildProvisionalItem(reservation: sparseReservation)
        XCTAssertFalse(sparseItem.responds(to: NSSelectorFromString("fileSystemFlags")))
        XCTAssertFalse(sparseItem.responds(to: NSSelectorFromString("typeAndCreator")))
    }

    func testExistingContentReuseRequiresVersionHashAndSize() {
        let current = Data("remote-v1".utf8)
        func eligible(_ version: String, hash: String = "abc", size: Int64 = 4,
                      expected: String? = "abc") -> Bool {
            FileProviderItem.canReuseExistingContent(
                existingVersion: Data(version.utf8), currentVersion: current,
                expectedMD5: expected, actualMD5: hash, expectedSize: 4, actualSize: size)
        }
        XCTAssertTrue(eligible("remote-v1"))
        XCTAssertTrue(eligible("remote-v1|md5=abc"))
        XCTAssertFalse(eligible("remote-v0|md5=abc"))
        XCTAssertFalse(eligible("remote-v1|md5=different"))
        XCTAssertFalse(eligible("remote-v1", hash: "modified-local-copy"))
        XCTAssertFalse(eligible("remote-v1", size: 3))
        XCTAssertFalse(eligible("remote-v1", expected: nil))
    }

    func testUnchangedFileNamespaceReplayDoesNotRequireEqualContentBaseline() {
        func file(_ name: String = "yo.d.cts", parent: String = "locales", version: String = "old", folder: Bool = false) -> FileProviderItem {
            FileProviderItem(identifier: .init("yo"), parentIdentifier: .init(parent), filename: name,
                contentType: folder ? .folder : .data, version: version, policy: .cloudOnly)
        }
        let current = file(version: "remote-v2")
        let old = file()
        XCTAssertNotEqual(old.itemVersion.contentVersion, current.itemVersion.contentVersion)
        func accepts(_ request: FileProviderItem, fields: NSFileProviderItemFields = [.filename], body: Bool = false) -> Bool {
            FileProviderItem.canAcknowledgeUnchangedFileNamespace(requested: request, current: current,
                changedFields: fields, hasNewContents: body)
        }
        XCTAssertTrue(accepts(old))
        XCTAssertTrue(accepts(file(version: ""), fields: [.filename, .parentItemIdentifier]))
        XCTAssertFalse(accepts(file("renamed.d.cts")))
        XCTAssertFalse(accepts(file(parent: "elsewhere"), fields: [.parentItemIdentifier]))
        XCTAssertFalse(accepts(file(parent: NSFileProviderItemIdentifier.trashContainer.rawValue), fields: [.parentItemIdentifier]))
        XCTAssertFalse(accepts(old, body: true))
        XCTAssertFalse(accepts(old, fields: [.filename, .contents]))
        XCTAssertFalse(accepts(old, fields: [.filename, .contentModificationDate]))
        XCTAssertFalse(FileProviderItem.canAcknowledgeUnchangedFileNamespace(requested: file(folder: true),
            current: file(folder: true), changedFields: [.filename], hasNewContents: false))
    }

    func testLocalDateFieldsNeverConsumeBodyMoveOrFileModificationTime() {
        XCTAssertTrue(FileProviderItem.areLocalDateFields([.lastUsedDate]))
        XCTAssertTrue(FileProviderItem.areLocalDateFields([.creationDate, .lastUsedDate]))
        for field: NSFileProviderItemFields in [.contents, .filename, .parentItemIdentifier, .contentModificationDate] {
            XCTAssertFalse(FileProviderItem.areLocalDateFields([.lastUsedDate, field]))
        }
        XCTAssertFalse(FileProviderItem.areLocalDateFields([]))
    }

    func testFolderTimestampNotificationDoesNotBecomeAMutationOrConsumeRealChanges() {
        func folder(_ name: String = "dir", parent: String = "root", version: String = "old", isFolder: Bool = true, id: String = "id") -> FileProviderItem {
            FileProviderItem(identifier: .init(id), parentIdentifier: .init(parent), filename: name,
                contentType: isFolder ? .folder : .data, version: version, policy: .cloudOnly)
        }
        let current = folder(version: "after-child-created")
        func accepts(_ request: FileProviderItem, fields: NSFileProviderItemFields = [.contentModificationDate], contents: Bool = false) -> Bool {
            FileProviderItem.canAcknowledgeFolderTimestamp(requested: request, current: current, changedFields: fields, hasNewContents: contents)
        }
        XCTAssertTrue(accepts(folder()))
        XCTAssertFalse(accepts(folder("renamed")))
        XCTAssertFalse(accepts(folder(parent: "other-parent")))
        XCTAssertFalse(accepts(folder(id: "other-id")))
        XCTAssertFalse(accepts(folder(), fields: [.filename, .contentModificationDate]))
        XCTAssertFalse(accepts(folder(), fields: [.parentItemIdentifier, .contentModificationDate]))
        XCTAssertFalse(accepts(folder(), fields: [.contents, .contentModificationDate]))
        XCTAssertFalse(accepts(folder(), contents: true))
        XCTAssertFalse(accepts(folder(), fields: []))
        XCTAssertFalse(FileProviderItem.canAcknowledgeFolderTimestamp(requested: folder(isFolder: false), current: folder(isFolder: false), changedFields: [.contentModificationDate], hasNewContents: false))
    }

    func testOnlyFinderMetadataFileIsExcludedFromUpload() {
        XCTAssertTrue(NASUploadPolicy.keepsLocalOnly(name: ".DS_Store", isFolder: false))
        XCTAssertFalse(NASUploadPolicy.keepsLocalOnly(name: ".DS_Store", isFolder: true))
        XCTAssertFalse(NASUploadPolicy.keepsLocalOnly(name: ".env", isFolder: false))
        XCTAssertFalse(NASUploadPolicy.keepsLocalOnly(name: "report.docx", isFolder: false))
    }

    private func item(_ policy: AvailabilityPolicy = .availableEvictable, local: Bool = false,
                      folder: Bool = false, activity: FileProviderActivityState = .idle) -> FileProviderItem {
        FileProviderItem(identifier: .init("contract"), parentIdentifier: .rootContainer,
                         filename: folder ? "folder" : "file.pdf", contentType: folder ? .folder : .pdf,
                         version: "remote-v1", policy: policy, activity: activity, isLocallyComplete: local)
    }

    func testCloudOnlyFilesReportThemselvesAsNotDownloaded() {
        // Finder only draws the cloud/download badge when the item says it is
        // not downloaded; the protocol default reports true and hides the
        // difference between a local file and a cloud placeholder.
        XCTAssertFalse(item(local: false).isDownloaded)
        XCTAssertTrue(item(local: true).isDownloaded)
        XCTAssertFalse(item(local: false).isMostRecentVersionDownloaded)
        XCTAssertTrue(item(folder: true).isDownloaded, "文件夹没有正文，始终视为已下载")
    }

    func testDirectoriesCanBeEnteredAndOrdinaryFilesCannotExecute() {
        XCTAssertTrue(item(folder: true).fileSystemFlags.contains(.userExecutable))
        XCTAssertFalse(item().fileSystemFlags.contains(.userExecutable))
        XCTAssertTrue(FileProviderItem.root(domainName: "NAS").fileSystemFlags.contains(.userExecutable))
    }

    func testLegacyOneDrivePackageArchiveIsPresentedAsOrdinaryTarWithoutRemoteRename() {
        let remote = RemoteDriveItem(
            id: "pkgf", parentID: "nas-root", name: "Tests.xctest.pkgf",
            relativePath: "Build/Tests.xctest.pkgf", isFolder: false, isRoot: false,
            isDeleted: false, size: 123, modifiedAt: nil, eTag: "v1", cTag: "v1",
            quickXorHash: nil
        )
        let presented = FileProviderItem.remote(remote, rootID: "nas-root")
        XCTAssertEqual(presented.filename, "Tests.xctest.pkgf.tar")
        XCTAssertEqual(presented.contentType, UTType(filenameExtension: "tar"))
        XCTAssertFalse(presented.contentType.conforms(to: .package))
        XCTAssertEqual(
            FileProviderItem.remoteFilename(fromPresentedName: presented.filename, original: remote),
            remote.name
        )
        XCTAssertEqual(
            FileProviderItem.remoteFilename(fromPresentedName: "Renamed.pkgf.tar", original: remote),
            "Renamed.pkgf.tar"
        )
    }

    func testPolicyDoesNotPretendAnUndownloadedFileIsLocal() {
        for policy: AvailabilityPolicy in [.cloudOnly, .availableEvictable, .keepDownloaded] {
            XCTAssertNil(item(policy).decorations)
            XCTAssertNotEqual(item(policy).decorations, item(policy, local: true).decorations)
            XCTAssertEqual(item(policy, local: true).decorations?.count, 1)
        }
    }

    func testCloudOnlyEvictsOnRemoteUpdateWithoutChangingBodyVersion() {
        let cloud = item(.cloudOnly, local: true)
        let cached = item(.availableEvictable, local: true)
        XCTAssertEqual(cloud.contentPolicy, .downloadLazilyAndEvictOnRemoteUpdate)
        XCTAssertEqual(cached.contentPolicy, .downloadLazily)
        XCTAssertEqual(cloud.itemVersion.contentVersion, cached.itemVersion.contentVersion)
        XCTAssertNotEqual(cloud.itemVersion.metadataVersion, cached.itemVersion.metadataVersion)
        XCTAssertEqual(item(.cloudOnly).contentPolicy, .downloadLazilyAndEvictOnRemoteUpdate)
    }

    func testTemporaryAndPinnedDownloadsHaveDistinctLocalAndPinnedBadges() {
        XCTAssertEqual(
            item(.availableEvictable, local: true).decorations,
            [NSFileProviderItemDecorationIdentifier(rawValue: "com.workbuddy.bindrive.fileprovider.v4.local")]
        )
        XCTAssertEqual(
            item(.keepDownloaded, local: true).decorations,
            [NSFileProviderItemDecorationIdentifier(rawValue: "com.workbuddy.bindrive.fileprovider.v5.pinned")]
        )
        XCTAssertNotEqual(item(.availableEvictable, local: true).decorations, item(.keepDownloaded, local: true).decorations)
        XCTAssertNotEqual(item(.keepDownloaded).contentPolicy.rawValue, 3)
        XCTAssertEqual(item(.keepDownloaded, local: true).contentPolicy.rawValue, 3)
        XCTAssertNotEqual(item(.keepDownloaded, folder: true).contentPolicy.rawValue, 3)
        XCTAssertNotEqual(item(.keepDownloaded, local: true, folder: true).contentPolicy.rawValue, 3)
        XCTAssertNotEqual(item(.availableEvictable).contentPolicy.rawValue, 3)
    }

    func testActivityAndErrorBadgesTakePriorityOverLocalBadge() {
        let local = item(local: true).decorations
        let active = item(local: true, activity: .uploading).decorations
        let error = item(local: true, activity: .uploadFailed("test")).decorations
        XCTAssertNotEqual(local, active)
        XCTAssertNotEqual(active, error)
        XCTAssertEqual(active?.count, 1)
        XCTAssertFalse(item(activity: .uploading).isUploaded)
        XCTAssertNotNil(item(activity: .downloadFailed("offline")).downloadingError)
    }

    func testBadgeAndPolicyChangesNeverChangeFileContentVersion() {
        let cloud = item(.cloudOnly)
        let local = item(.keepDownloaded, local: true)
        XCTAssertEqual(cloud.itemVersion.contentVersion, local.itemVersion.contentVersion)
        XCTAssertNotEqual(cloud.itemVersion.metadataVersion, local.itemVersion.metadataVersion)
        let a = item(activity: .uploadFailed("first"))
        let b = item(activity: .uploadFailed("retry"))
        XCTAssertEqual(a.itemVersion.metadataVersion, b.itemVersion.metadataVersion)
    }

    func testVerifiedLocalHashDoesNotChangeRemoteContentVersion() {
        let remote = RemoteDriveItem(
            id: "hash-test", parentID: "nas-root", name: "report.pdf",
            relativePath: "report.pdf", isFolder: false, isRoot: false,
            isDeleted: false, size: 42, modifiedAt: nil, eTag: "server-v1",
            cTag: nil, quickXorHash: nil
        )
        let verified = remote.rebased(fingerprint: "local-md5")
        XCTAssertEqual(
            FileProviderItem.remote(remote, rootID: "nas-root").itemVersion.contentVersion,
            FileProviderItem.remote(verified, rootID: "nas-root").itemVersion.contentVersion
        )
    }

    func testNamespaceChangesOnlyMetadataVersion() {
        func make(_ name: String, _ parent: NSFileProviderItemIdentifier, folder: Bool) -> FileProviderItem {
            FileProviderItem(identifier: .init("namespace"), parentIdentifier: parent,
                filename: name, contentType: folder ? .folder : .plainText, version: "same-remote-tag", policy: .cloudOnly)
        }
        for folder in [true, false] {
            let before = make("before", .init("parent-a"), folder: folder)
            let renamed = make("after", .init("parent-a"), folder: folder)
            let moved = make("before", .init("parent-b"), folder: folder)
            XCTAssertEqual(before.itemVersion.contentVersion, renamed.itemVersion.contentVersion)
            XCTAssertEqual(before.itemVersion.contentVersion, moved.itemVersion.contentVersion)
            XCTAssertNotEqual(before.itemVersion.metadataVersion, renamed.itemVersion.metadataVersion)
            XCTAssertNotEqual(before.itemVersion.metadataVersion, moved.itemVersion.metadataVersion)
        }
    }

    func testDirectoryDeletionIgnoresLocalBadgeButRejectsRemoteChanges() {
        let before = item(.keepDownloaded, local: true, folder: true)
        let afterEviction = item(.cloudOnly, local: false, folder: true)
        XCTAssertNotEqual(before.itemVersion.metadataVersion, afterEviction.itemVersion.metadataVersion)
        XCTAssertTrue(afterEviction.matchesRemoteVersionForDeletion(before.itemVersion))
        let remoteChange = FileProviderItem(identifier: .init("contract"), parentIdentifier: .rootContainer,
            filename: "folder", contentType: .folder, version: "remote-v2", policy: .cloudOnly)
        XCTAssertFalse(remoteChange.matchesRemoteVersionForDeletion(before.itemVersion))
        let changedFileVersion = NSFileProviderItemVersion(contentVersion: Data("remote-v2".utf8), metadataVersion: Data())
        XCTAssertFalse(item().matchesRemoteVersionForDeletion(changedFileVersion))
    }

    func testFolderNamespaceWritesIgnorePresentationButRejectUnknownAndChangedServerRevision() {
        let before = item(.keepDownloaded, local: true, folder: true).itemVersion.metadataVersion
        let after = item(.cloudOnly, folder: true, activity: .uploading).itemVersion.metadataVersion
        XCTAssertNotEqual(before, after)
        XCTAssertTrue(FileProviderItem.sameRemoteFolderMetadata(before, after))
        let changed = FileProviderItem(identifier: .init("contract"), parentIdentifier: .rootContainer,
            filename: "folder", contentType: .folder, version: "remote-v2", policy: .cloudOnly)
        XCTAssertFalse(FileProviderItem.sameRemoteFolderMetadata(before, changed.itemVersion.metadataVersion))
        XCTAssertFalse(FileProviderItem.sameRemoteFolderMetadata(
            NSFileProviderItemVersion.beforeFirstSyncComponent, after))
        XCTAssertFalse(FileProviderItem.sameRemoteFolderMetadata(
            NSFileProviderItemVersion.beforeFirstSyncComponent, NSFileProviderItemVersion.beforeFirstSyncComponent))
    }

    func testFirstSyncFolderNamespaceRecoveryNeverAdmitsDeletionContentsOrKnownConflicts() {
        func folder(_ name: String, parent: NSFileProviderItemIdentifier = .rootContainer) -> FileProviderItem {
            FileProviderItem(identifier: .init("contract"), parentIdentifier: parent,
                filename: name, contentType: .folder, version: "remote-v1", policy: .cloudOnly)
        }
        let current = folder("before")
        let unknown = NSFileProviderItemVersion(contentVersion: current.itemVersion.contentVersion,
            metadataVersion: NSFileProviderItemVersion.beforeFirstSyncComponent)
        func eligible(_ requested: FileProviderItem, base: NSFileProviderItemVersion? = nil,
                      fields: NSFileProviderItemFields = [.filename, .parentItemIdentifier], contents: Bool = false) -> Bool {
            FileProviderItem.canRebaseUnsyncedFolderNamespace(requested: requested, current: current,
                base: base ?? unknown, fields: fields, hasNewContents: contents)
        }
        XCTAssertTrue(eligible(folder("after")))
        XCTAssertTrue(eligible(folder("before", parent: .init("destination"))))
        XCTAssertTrue(eligible(folder("after"), fields: [.filename, .contentModificationDate]))
        XCTAssertFalse(eligible(folder("before", parent: .trashContainer)))
        XCTAssertFalse(eligible(folder("after"), contents: true))
        XCTAssertFalse(eligible(folder("after"), fields: [.filename, .contents]))
        XCTAssertFalse(eligible(folder("after"), base: current.itemVersion))
        XCTAssertFalse(eligible(current))
        XCTAssertFalse(current.matchesRemoteVersionForDeletion(unknown))
        let queuedDuringCreate = NSFileProviderItemVersion(contentVersion: unknown.contentVersion,
            metadataVersion: unknown.metadataVersion + current.itemVersion.metadataVersion)
        let other = FileProviderItem(identifier: current.itemIdentifier, parentIdentifier: .rootContainer,
            filename: "before", contentType: .folder, version: "different-revision", policy: .cloudOnly)
        let stale = NSFileProviderItemVersion(contentVersion: unknown.contentVersion,
            metadataVersion: unknown.metadataVersion + other.itemVersion.metadataVersion)
        XCTAssertTrue(eligible(folder("after"), base: queuedDuringCreate))
        XCTAssertFalse(eligible(folder("after"), base: stale))
        XCTAssertFalse(eligible(folder("before", parent: .trashContainer), base: queuedDuringCreate))
        XCTAssertFalse(current.matchesRemoteVersionForDeletion(queuedDuringCreate))
    }

    func testStaleDeletionErrorCarriesCurrentItemForSystemRestoration() {
        let current = item(folder: true)
        let error = rejectedNASDeletion(of: current)
        XCTAssertTrue(error.localizedDescription.contains("远端原件已保留"))
        XCTAssertEqual(error.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(error.code, NSFileProviderError.deletionRejected.rawValue)
        XCTAssertTrue((error.userInfo[NSFileProviderErrorItemKey] as? FileProviderItem) === current)
    }

    func testFolderDateUpdatesMetadataWithoutChangingRemoteDeletionVersion() {
        func dated(_ time: TimeInterval) -> FileProviderItem {
            FileProviderItem(identifier: .init("folder"), parentIdentifier: .rootContainer,
                filename: "folder", contentType: .folder, version: "stable-folder-tag",
                policy: .cloudOnly, modifiedAt: Date(timeIntervalSince1970: time))
        }
        let original = dated(1_700_000_000)
        let updated = dated(1_780_000_000)
        XCTAssertEqual(updated.contentModificationDate, Date(timeIntervalSince1970: 1_780_000_000))
        XCTAssertNotEqual(original.itemVersion.metadataVersion, updated.itemVersion.metadataVersion)
        XCTAssertEqual(original.itemVersion.contentVersion, updated.itemVersion.contentVersion)
        XCTAssertTrue(updated.matchesRemoteVersionForDeletion(original.itemVersion))
    }

    func testOpaqueVersionComponentsStayWithinAppleLimitForLongUnicodeTags() {
        let tag = String(repeating: "版本🌍", count: 200)
        func make(_ policy: AvailabilityPolicy, local: Bool, folder: Bool) -> FileProviderItem {
            FileProviderItem(identifier: .init("long"), parentIdentifier: .rootContainer,
                filename: "test", contentType: folder ? .folder : .data,
                version: tag, policy: policy, modifiedAt: Date(timeIntervalSince1970: 1792191830),
                activity: .downloadFailed("diagnostic"), isLocallyComplete: local)
        }
        for folder in [true, false] {
            let cloud = make(.cloudOnly, local: false, folder: folder)
            let withACL = FileProviderItem(identifier: .init("long"), parentIdentifier: .rootContainer,
                filename: "test", contentType: folder ? .folder : .data,
                version: tag, policy: .cloudOnly, modifiedAt: Date(timeIntervalSince1970: 1792191830),
                permissions: NASItemPermissions(), activity: .downloadFailed("diagnostic"),
                isLocallyComplete: false)
            XCTAssertNotEqual(withACL.itemVersion.metadataVersion, cloud.itemVersion.metadataVersion)
            let pinned = make(.keepDownloaded, local: true, folder: folder)
            XCTAssertLessThanOrEqual(cloud.itemVersion.contentVersion.count, 128)
            XCTAssertEqual(cloud.itemVersion.metadataVersion.count, 69)
            XCTAssertEqual(pinned.itemVersion.metadataVersion.count, 69)
            XCTAssertEqual(cloud.itemVersion.contentVersion, pinned.itemVersion.contentVersion)
            XCTAssertNotEqual(cloud.itemVersion.metadataVersion, pinned.itemVersion.metadataVersion)
            XCTAssertEqual(cloud.itemVersion.metadataVersion, make(.cloudOnly, local: false, folder: folder).itemVersion.metadataVersion)
        }
    }

    func testCompactFolderMetadataAcceptsLegacyDeletionBaseWithoutAcceptingDifferentRemoteTag() {
        let folder = item(.keepDownloaded, local: true, folder: true)
        let legacy = NSFileProviderItemVersion(contentVersion: Data("bindrive-folder-content-v1".utf8),
            metadataVersion: Data("remote-v1|capabilities-v41|availability=cloud_only|activity=idle|local=false|modified=unknown".utf8))
        XCTAssertTrue(folder.matchesRemoteVersionForDeletion(legacy))
        let different = NSFileProviderItemVersion(contentVersion: legacy.contentVersion,
            metadataVersion: Data("remote-v2|capabilities-v41|availability=cloud_only".utf8))
        XCTAssertFalse(folder.matchesRemoteVersionForDeletion(different))
    }

    func testNormalContentVersionStaysStableAndOnlyOversizedTagsUseDigest() {
        func make(_ tag: String) -> FileProviderItem {
            FileProviderItem(identifier: .init("boundary"), parentIdentifier: .rootContainer,
                filename: "test", contentType: .data, version: tag, policy: .cloudOnly)
        }
        XCTAssertEqual(item().itemVersion.contentVersion, Data("remote-v1".utf8))
        let exact = String(repeating: "a", count: 128)
        XCTAssertEqual(make(exact).itemVersion.contentVersion, Data(exact.utf8))
        let long = make(exact + "a").itemVersion.contentVersion
        XCTAssertEqual(long.count, 37)
        XCTAssertNotEqual(long, make(exact + "b").itemVersion.contentVersion)
        XCTAssertEqual(long, make(exact + "a").itemVersion.contentVersion)
    }

    func testAvailabilityActionsFollowPolicyLocalStateAndUploadState() {
        let cloud = item(.cloudOnly, local: false)
        XCTAssertEqual(cloud.userInfo?["bindriveCanPin"] as? Bool, true)
        XCTAssertEqual(cloud.userInfo?["bindriveCanRelease"] as? Bool, false)
        XCTAssertEqual(cloud.userInfo?["bindriveReleaseReason"] as? String, "已在云端且没有本地内容")

        let localCloud = item(.cloudOnly, local: true)
        XCTAssertEqual(localCloud.userInfo?["bindriveCanRelease"] as? Bool, true)

        let pinned = item(.keepDownloaded, local: true)
        XCTAssertEqual(pinned.userInfo?["bindriveCanPin"] as? Bool, false)
        XCTAssertEqual(pinned.userInfo?["bindriveCanRelease"] as? Bool, true)
        XCTAssertEqual(pinned.userInfo?["bindriveKeepReason"] as? String, "已设置为始终保留")

        // A release request while the body is still uploading must not appear;
        // keeping is still meaningful and safe.
        let uploading = item(.availableEvictable, local: true, activity: .uploading)
        XCTAssertEqual(uploading.userInfo?["bindriveCanPin"] as? Bool, true)
        XCTAssertEqual(uploading.userInfo?["bindriveCanRelease"] as? Bool, false)
        XCTAssertEqual(uploading.userInfo?["bindriveReleaseReason"] as? String, "正在上传，完成后再释放")
    }

    func testRootAndTrashDoNotOfferAvailabilityActions() {
        let root = FileProviderItem.root(domainName: "NAS")
        XCTAssertEqual(root.userInfo?["bindriveCanPin"] as? Bool, false)
        XCTAssertEqual(root.userInfo?["bindriveCanRelease"] as? Bool, false)
        let trash = FileProviderItem.trash()
        XCTAssertEqual(trash.userInfo?["bindriveCanPin"] as? Bool, false)
        XCTAssertEqual(trash.userInfo?["bindriveCanRelease"] as? Bool, false)
        let childInTrash = FileProviderItem(
            identifier: .init("trashed-child"), parentIdentifier: .trashContainer,
            filename: "old.pdf", contentType: .pdf, version: "v1", policy: .cloudOnly)
        XCTAssertTrue(childInTrash.isInTrash)
        XCTAssertEqual(childInTrash.userInfo?["bindriveCanPin"] as? Bool, false)
        XCTAssertEqual(childInTrash.userInfo?["bindriveCanRelease"] as? Bool, false)
    }

    func testAvailabilityEligibilityIsPureAndReusable() {
        let uploading = AvailabilityActionEligibility.evaluate(
            policy: .availableEvictable, isFolder: false,
            isUploading: true, isLocallyComplete: true)
        XCTAssertTrue(uploading.canKeep)
        XCTAssertFalse(uploading.canRelease)
        XCTAssertEqual(uploading.releaseReason, "正在上传，完成后再释放")

        let cloud = AvailabilityActionEligibility.evaluate(
            policy: .cloudOnly, isFolder: false,
            isUploading: false, isLocallyComplete: false)
        XCTAssertTrue(cloud.canKeep)
        XCTAssertFalse(cloud.canRelease)
        XCTAssertEqual(cloud.releaseReason, "已在云端且没有本地内容")

        let folder = AvailabilityActionEligibility.evaluate(
            policy: .cloudOnly, isFolder: true,
            isUploading: false, isLocallyComplete: false)
        XCTAssertTrue(folder.canRelease, "folders may still release descendants")
    }

    func testCreationDateAndRebasePreserveNASMetadata() {
        let created = Date(timeIntervalSince1970: 1_700_000_123)
        let remote = RemoteDriveItem(
            id: "created", parentID: "nas-root", name: "report.pdf",
            relativePath: "report.pdf", isFolder: false, isRoot: false,
            isDeleted: false, size: 42, modifiedAt: nil, eTag: "v1", cTag: "v1",
            quickXorHash: nil, createdAt: created
        )
        let item = FileProviderItem.remote(remote, rootID: "nas-root")
        XCTAssertEqual(item.creationDate, created)
        XCTAssertEqual(remote.rebased(id: "renamed").createdAt, created)
        XCTAssertEqual(remote.applying(policy: .cloudOnly).createdAt, created)
    }

    func testProviderActionsUsePerItemEligibilityInsteadOfAlwaysShowing() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Configuration/FileProvider-Info.plist"))
        let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let extensionInfo = try XCTUnwrap(info["NSExtension"] as? [String: Any])
        let actions = try XCTUnwrap(extensionInfo["NSExtensionFileProviderActions"] as? [[String: Any]])
        let rules = actions.compactMap { $0["NSExtensionFileProviderActionActivationRule"] as? String }
        XCTAssertEqual(rules.count, 3)
        XCTAssertTrue(rules.contains { $0.contains("bindriveCanDownload") })
        XCTAssertTrue(rules.contains { $0.contains("bindriveCanPin") })
        XCTAssertTrue(rules.contains { $0.contains("bindriveCanRelease") })
        XCTAssertFalse(rules.contains { $0.contains("$item.isTrashed == NO ).@count") && !$0.contains("bindriveCan") })
    }

    func testRegisteredArtworkMatchesTheRealProviderDeclaration() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for file in ["App-Info.plist", "FileProvider-Info.plist"] {
            let data = try Data(contentsOf: root.appendingPathComponent("Configuration/" + file))
            let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            let declarations = try XCTUnwrap(info["UTExportedTypeDeclarations"] as? [[String: Any]])
            for badgeID in [
                "com.workbuddy.bindrive.icon-decoration.badge.local",
                "com.workbuddy.bindrive.icon-decoration.badge.pinned",
            ] {
                let exported = try XCTUnwrap(declarations.first { $0["UTTypeIdentifier"] as? String == badgeID })
                XCTAssertEqual(exported["UTTypeConformsTo"] as? [String], ["com.apple.icon-decoration.badge"])
                if let iconFile = exported["UTTypeIconFile"] as? String {
                    let candidates = [
                        root.appendingPathComponent("Resources/FileProvider/" + iconFile),
                        root.appendingPathComponent("Resources/" + iconFile),
                    ]
                    XCTAssertTrue(candidates.contains { FileManager.default.fileExists(atPath: $0.path) },
                                  "缺少徽标图标：\(iconFile)")
                } else {
                    let glyph = try XCTUnwrap(exported["UTTypeGlyphName"] as? String)
                    let imageset = root.appendingPathComponent("Resources/Assets.xcassets/\(glyph).imageset/Contents.json")
                    XCTAssertTrue(FileManager.default.fileExists(atPath: imageset.path), "缺少徽标资源：\(glyph)")
                }
            }
        }
    }

    func testACLPermissionsRemoveFinderCapabilities() {
        let permissions = NASItemPermissions(
            canRead: true, canWrite: false, canDelete: false,
            canAppend: false, canExecute: false)
        let file = FileProviderItem(
            identifier: .init("readonly-file"), parentIdentifier: .init("parent"),
            filename: "readonly.txt", contentType: .plainText, version: "v1",
            policy: .cloudOnly, permissions: permissions)
        XCTAssertTrue(file.capabilities.contains(.allowsReading))
        XCTAssertFalse(file.capabilities.contains(.allowsWriting))
        XCTAssertFalse(file.capabilities.contains(.allowsRenaming))
        XCTAssertFalse(file.capabilities.contains(.allowsReparenting))
        XCTAssertFalse(file.capabilities.contains(.allowsDeleting))
        XCTAssertFalse(file.capabilities.contains(.allowsTrashing))
        XCTAssertFalse(file.fileSystemFlags.contains(.userWritable))

        let folder = FileProviderItem(
            identifier: .init("readonly-folder"), parentIdentifier: .init("parent"),
            filename: "readonly", contentType: .folder, version: "v1",
            policy: .cloudOnly, permissions: permissions)
        XCTAssertFalse(folder.capabilities.contains(.allowsAddingSubItems))
        XCTAssertFalse(folder.fileSystemFlags.contains(.userExecutable))
    }
}

extension FileProviderContractTests {
    func testDeferredSourceResolutionIsBoundedAndKeepsLateEvidenceForRetry() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("file")
        try Data("fixture".utf8).write(to: source)
        let resolver = RebuildSourceResolver(maximumPending: 2, maximumReady: 2)
        func key(_ request: String) -> RebuildSourceResolver.Key {
            .init(domain: "domain", rootPath: root.path, parentID: "parent", parentPath: "", ownerRequestID: request, lookupID: request)
        }
        let first = key("first"), second = key("second"), third = key("third")
        guard case .launch(let firstToken) = resolver.prepare(first, now: 0),
              case .launch = resolver.prepare(second, now: 0) else { return XCTFail("expected two real lookup slots") }
        guard case .waiting = resolver.prepare(first, now: 10_000), case .waiting = resolver.prepare(third, now: 10_000) else {
            return XCTFail("retry or another request exceeded outstanding system-call bound")
        }
        // An unrelated or stale callback must not release an outstanding slot.
        resolver.finish(first, token: UUID(), proof: nil, now: 10)
        guard case .waiting = resolver.prepare(third, now: 10) else { return XCTFail("stale completion released a slot") }
        let proof = try XCTUnwrap(RebuildResolvedSource(requestID: "first", parentID: "parent", root: root, parentRelativePath: "", sourceURL: source))
        resolver.finish(first, token: firstToken, proof: proof, now: 11)
        guard case .ready(let recovered) = resolver.prepare(first, now: 12),
              case .launch = resolver.prepare(third, now: 12) else { return XCTFail("late result or next slot unavailable") }
        XCTAssertTrue(recovered.matches(requestID: "first", parentID: "parent", root: root, relativePath: "file", current: LocalInventory.inspect(root: root, relativePath: "file")))
        // The same evidence can be needed across a second async candidate-ID
        // lookup; it is not consumed until expiry or explicit invalidation.
        guard case .ready = resolver.prepare(first, now: 13) else { return XCTFail("proof consumed too early") }
        resolver.invalidateReady(first)
        guard case .waiting = resolver.prepare(first, now: 13) else { return XCTFail("two pending calls must still hold capacity") }
    }

    func testDeferredSourceResolutionLimitsConcurrentSystemCalls() {
        final class Count: @unchecked Sendable {
            let lock = NSLock(); var value = 0
            func increment() { lock.withLock { value += 1 } }
        }
        let resolver = RebuildSourceResolver(maximumPending: 4, maximumReady: 4), admitted = Count()
        DispatchQueue.concurrentPerform(iterations: 64) { index in
            let request = "request-\(index)"
            let key = RebuildSourceResolver.Key(domain: "domain", rootPath: "/root", parentID: "parent", parentPath: "", ownerRequestID: request, lookupID: request)
            if case .launch = resolver.prepare(key) { admitted.increment() }
        }
        XCTAssertEqual(admitted.value, 4)
    }

    func testBlockedParentCannotConsumeAnotherParentsSystemLookupSlots() {
        let resolver = RebuildSourceResolver(maximumPending: 4, maximumReady: 4, maximumPerParent: 2)
        func key(_ id: String, _ parent: String) -> RebuildSourceResolver.Key {
            .init(domain:"domain",rootPath:"/root",parentID:parent,parentPath:parent,ownerRequestID:id,lookupID:id)
        }
        let first = key("first","a"), second = key("second","a"), third = key("third","a"), elsewhere = key("other","b")
        guard case .launch(let token) = resolver.prepare(first,now:0), case .launch = resolver.prepare(second,now:0),
              case .waiting = resolver.prepare(third,now:0), case .launch = resolver.prepare(elsewhere,now:0) else {
            return XCTFail("a blocked parent must not monopolize the global slots")
        }
        resolver.finish(first,token:UUID(),proof:nil,now:1)
        guard case .waiting = resolver.prepare(third,now:1) else { return XCTFail("stale completion released a parent slot") }
        resolver.finish(first,token:token,proof:nil,now:2)
        guard case .launch = resolver.prepare(third,now:2) else { return XCTFail("real completion must release the parent slot") }
    }

    func testReviewedOrphanLookupHasIndependentBoundAndCanFallBackAfterMiss() {
        let system = RebuildSourceResolver(maximumPending: 1, maximumReady: 2)
        let reviewed = RebuildSourceResolver(maximumPending: 1, maximumReady: 2, failureTTL: 30)
        func key(_ id: String) -> RebuildSourceResolver.Key {
            .init(domain: "domain", rootPath: "/root", parentID: "parent", parentPath: "", ownerRequestID: id, lookupID: id)
        }
        guard case .launch = system.prepare(key("stalled-system"), now: 0),
              case .launch(let token) = reviewed.prepare(key("reviewed"), now: 0) else {
            return XCTFail("a stalled system lookup must not consume the reviewed-orphan slot")
        }
        guard case .waiting = reviewed.prepare(key("another"), now: 0) else { return XCTFail("reviewed work must remain bounded") }
        reviewed.finish(key("reviewed"), token: token, proof: nil, now: 1)
        guard case .unavailable = reviewed.prepare(key("reviewed"), now: 2),
              case .waiting = system.prepare(key("reviewed"), now: 2),
              case .launch = reviewed.prepare(key("another"), now: 2) else {
            return XCTFail("a miss must allow system fallback without cancelling its outstanding call")
        }
    }

    func testDocumentIDCorrelationNeedsTwoDistinctSystemResultsAndFencesContradiction() {
        let gate = RebuildDocumentIDCorrelation()
        let key = RebuildDocumentIDCorrelation.Key(domain: "domain", rootPath: "/root")
        let other = RebuildDocumentIDCorrelation.Key(domain: "domain", rootPath: "/other")
        XCTAssertFalse(gate.allowsExisting(key: key))
        gate.record(key: key, requestID: 1, actualID: 1)
        gate.record(key: key, requestID: 1, actualID: 1)
        XCTAssertFalse(gate.allowsExisting(key: key), "retries of one item are not independent evidence")
        gate.record(key: key, requestID: 2, actualID: 2)
        XCTAssertTrue(gate.allowsExisting(key: key))
        XCTAssertFalse(gate.allowsExisting(key: other))
        gate.record(key: key, requestID: 3, actualID: 4)
        XCTAssertFalse(gate.allowsExisting(key: key), "one contradiction fences this process and domain")
    }

    func testDirectoryIDCorrelationRequiresDistinctSystemResultsAndFencesContradiction() {
        let gate = RebuildDirectoryIDCorrelation()
        let key = RebuildDirectoryIDCorrelation.Key(domain: "domain", rootPath: "/root")
        gate.record(key: key, requestID: 123, actualID: 123)
        gate.record(key: key, requestID: 123, actualID: 123)
        XCTAssertFalse(gate.allowsExisting(key: key))
        gate.record(key: key, requestID: 456, actualID: 456)
        XCTAssertTrue(gate.allowsExisting(key: key))
        gate.record(key: key, requestID: 789, actualID: 790)
        XCTAssertFalse(gate.allowsExisting(key: key))
    }

    func testNativeDeferredContentsCannotClaimUploadedOrAllowRelease() {
        let item = FileProviderItem(identifier: .init("owned"), parentIdentifier: .rootContainer,
            filename: "file.txt", contentType: .data, version: "v2", policy: .cloudOnly,
            activity: .uploading, isLocallyComplete: true)
        XCTAssertFalse(item.isUploaded)
        XCTAssertFalse(item.availabilityEligibility.canRelease)
    }

    func testNativeWriteCompletionIsDeliveredOnlyOnceAfterLateFailure() {
        var delivered = 0
        var pending: NSFileProviderItemFields = []
        var firstError: Error?
        let completion = FileProviderWriteCompletion { _, fields, _, error in
            delivered += 1; pending = fields; firstError = error
        }
        XCTAssertTrue(completion.value(nil, [.contents], false, nil))
        XCTAssertFalse(completion.value(nil, [], false, URLError(.cancelled)))
        XCTAssertEqual(delivered, 1)
        XCTAssertEqual(pending, [.contents])
        XCTAssertNil(firstError)
        XCTAssertTrue(completion.hasReplied)
    }

    func testNativeWriteSuccessAfterTransientReplyIsNotReportedDelivered() {
        var delivered = 0
        let completion = FileProviderWriteCompletion { _, _, _, _ in delivered += 1 }
        XCTAssertTrue(completion.value(nil, [], false, URLError(.timedOut)))
        XCTAssertFalse(completion.value(nil, [], false, nil))
        XCTAssertEqual(delivered, 1)
    }

    func testThreeWayAvailabilityActionsAndPinnedVsLocalBadges() {
        let cloudFile = FileProviderItem(
            identifier: .init("f-cloud"), parentIdentifier: .rootContainer,
            filename: "a.pdf", contentType: .pdf, version: "v1",
            policy: .cloudOnly, isLocallyComplete: false
        )
        XCTAssertEqual(cloudFile.userInfo?["bindriveCanDownload"] as? Bool, true)
        XCTAssertEqual(cloudFile.userInfo?["bindriveCanPin"] as? Bool, true)
        XCTAssertEqual(cloudFile.userInfo?["bindriveCanRelease"] as? Bool, false)
        XCTAssertNil(cloudFile.decorations)

        let tempLocal = FileProviderItem(
            identifier: .init("f-temp"), parentIdentifier: .rootContainer,
            filename: "b.pdf", contentType: .pdf, version: "v1",
            policy: .availableEvictable, isLocallyComplete: true
        )
        XCTAssertEqual(tempLocal.userInfo?["bindriveCanDownload"] as? Bool, false)
        XCTAssertEqual(tempLocal.userInfo?["bindriveCanPin"] as? Bool, true)
        XCTAssertEqual(tempLocal.userInfo?["bindriveCanRelease"] as? Bool, true)
        XCTAssertEqual(tempLocal.decorations?.map(\.rawValue), ["com.workbuddy.bindrive.fileprovider.v4.local"])

        let pinnedLocal = FileProviderItem(
            identifier: .init("f-pin"), parentIdentifier: .rootContainer,
            filename: "c.pdf", contentType: .pdf, version: "v1",
            policy: .keepDownloaded, isLocallyComplete: true
        )
        XCTAssertEqual(pinnedLocal.userInfo?["bindriveCanDownload"] as? Bool, false)
        XCTAssertEqual(pinnedLocal.userInfo?["bindriveCanPin"] as? Bool, false)
        XCTAssertEqual(pinnedLocal.userInfo?["bindriveCanRelease"] as? Bool, true)
        XCTAssertEqual(pinnedLocal.decorations?.map(\.rawValue), ["com.workbuddy.bindrive.fileprovider.v5.pinned"])

        let pinnedFolder = FileProviderItem(
            identifier: .init("dir-pin"), parentIdentifier: .rootContainer,
            filename: "PinnedDir", contentType: .folder, version: "v1",
            policy: .keepDownloaded, isLocallyComplete: false
        )
        XCTAssertEqual(pinnedFolder.decorations?.map(\.rawValue), ["com.workbuddy.bindrive.fileprovider.v5.pinned"])
    }

    func testSharedFetchRequiresCallerRevisionAndNeverUsesSizeAsSharedIdentity() throws {
        func file(tag: String?) -> RemoteDriveItem {
            RemoteDriveItem(id: "item", parentID: "root", name: "A", relativePath: "A", isFolder: false,
                isRoot: false, isDeleted: false, size: 42, modifiedAt: nil, eTag: tag, cTag: tag, quickXorHash: nil)
        }
        let caller = UUID()
        typealias Key = FileProviderFetchFlightCoordinator.Key
        let current = file(tag: "v2")
        XCTAssertThrowsError(try Key.forRequest(current, rootID: "root", requested: Data("v1".utf8), requestID: caller)) {
            XCTAssertEqual(($0 as NSError).code, NSFileProviderError.versionNoLongerAvailable.rawValue)
        }
        XCTAssertEqual(try Key.forRequest(current, rootID: "root", requested: Data("v2".utf8), requestID: caller),
                       try Key.forRequest(current, rootID: "root", requested: nil, requestID: UUID()))
        XCTAssertNotEqual(try Key.forRequest(file(tag: nil), rootID: "root", requested: nil, requestID: caller),
                          try Key.forRequest(file(tag: nil), rootID: "root", requested: nil, requestID: UUID()))
    }

    func testFetchCompletionOnceGuardAndFlightCoordinatorDedup() async throws {
        var delivered = 0
        let completion = FileProviderFetchCompletion { _, _, _ in delivered += 1 }
        XCTAssertTrue(completion.value(nil, nil, URLError(.cancelled)))
        XCTAssertFalse(completion.value(nil, nil, nil))
        XCTAssertEqual(delivered, 1)

        let coordinator = FileProviderFetchFlightCoordinator()
        let key = FileProviderFetchFlightCoordinator.Key(itemID: "item-1", versionKey: "v1")
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let leaderURL = tempDir.appendingPathComponent("leader.bin")
        let followerURL = tempDir.appendingPathComponent("follower.bin")
        let owner = UUID()
        let leaderRole = try await coordinator.join(key: key, destinationURL: leaderURL, requestID: owner)
        guard case .leader = leaderRole else { return XCTFail("First caller must be leader") }

        let cancelledURL = tempDir.appendingPathComponent("cancelled.bin")
        let abandoned = Task { try await coordinator.join(key: key, destinationURL: cancelledURL) }
        try await Task.sleep(for: .milliseconds(20))
        abandoned.cancel()
        do { _ = try await abandoned.value; XCTFail("Cancelled follower returned valid content") }
        catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: cancelledURL.path))
        let followerTask = Task {
            try await coordinator.join(key: key, destinationURL: followerURL)
        }
        try await Task.sleep(for: .milliseconds(30))
        await coordinator.cancelRequest(owner) { XCTFail("A live follower still needs the transport") }
        try Data("hello-nas".utf8).write(to: leaderURL)
        let settled = expectation(description: "live follower settles the shared download")
        let result = await coordinator.finishSuccess(key: key, sourceURL: leaderURL) { accepted in
            XCTAssertTrue(accepted)
            settled.fulfill()
        }
        await result.delivered(false)

        let followerRole = try await followerTask.value
        guard case .follower(let url) = followerRole else { return XCTFail("Second caller must be follower") }
        await url.outcome.delivered(true)
        await fulfillment(of: [settled], timeout: 1)
        XCTAssertEqual(url.url, followerURL)
        XCTAssertEqual(try Data(contentsOf: followerURL), Data("hello-nas".utf8))
    }

    func testCancelledDeliveryDefersOnlyWhenNoRequestAccepted() async {
        let settled = expectation(description: "deferred once")
        let outcome = FileProviderFetchFlightCoordinator.Outcome(requests: 2) { accepted in
            XCTAssertFalse(accepted)
            settled.fulfill()
        }
        await outcome.delivered(false)
        await outcome.delivered(false)
        await outcome.delivered(true)
        await fulfillment(of: [settled], timeout: 1)
    }

    func testPersistedMaterializedAnchorDownloadNowAndAutoReleaseRules() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("meta.sqlite")

        let store = try await MetadataStore.open(databaseURL: dbURL)
        let root = RemoteDriveItem(
            id: "nas-root", parentID: nil, name: "BinDrive", relativePath: "",
            isFolder: true, isRoot: true, isDeleted: false, size: 0,
            modifiedAt: nil, eTag: "r1", cTag: "r1", quickXorHash: nil, availabilityPolicy: .cloudOnly
        )
        let pinnedFolder = RemoteDriveItem(
            id: "dir-pin", parentID: "nas-root", name: "Pinned", relativePath: "Pinned",
            isFolder: true, isRoot: false, isDeleted: false, size: 0,
            modifiedAt: nil, eTag: "d1", cTag: "d1", quickXorHash: nil, availabilityPolicy: .cloudOnly
        )
        let cloudFolder = RemoteDriveItem(
            id: "dir-cloud", parentID: "nas-root", name: "Cloud", relativePath: "Cloud",
            isFolder: true, isRoot: false, isDeleted: false, size: 0,
            modifiedAt: nil, eTag: "d2", cTag: "d2", quickXorHash: nil, availabilityPolicy: .cloudOnly
        )
        let cloudFile = RemoteDriveItem(
            id: "file-cloud", parentID: "dir-cloud", name: "doc.pdf", relativePath: "Cloud/doc.pdf",
            isFolder: false, isRoot: false, isDeleted: false, size: 100,
            modifiedAt: nil, eTag: "f1", cTag: "f1", quickXorHash: nil, availabilityPolicy: .cloudOnly
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, pinnedFolder, cloudFolder, cloudFile])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "nas-root")
        try await store.setUserAvailabilityPolicy(itemIDs: ["dir-pin"], policy: .keepDownloaded)

        // 1. DownloadNow on a cloud-only file sets availableEvictable without pinning.
        try await store.setUserAvailabilityPolicy(itemIDs: ["file-cloud"], policy: .availableEvictable)
        let downloaded = try await store.item(id: "file-cloud")
        XCTAssertEqual(downloaded?.availabilityPolicy, .availableEvictable)
        let pendingKeep = try await store.pendingKeepDownloadedActionIDs()
        XCTAssertTrue(pendingKeep.contains("file-cloud"))

        // 2. Materialized anchor persists across reopen and clears cleanly.
        let anchorBytes = Data([0x0A, 0x0B, 0x0C])
        let oldTime = Date(timeIntervalSince1970: 1_000)
        _ = try await store.replaceLocalMaterializedSet(
            fileIDs: ["file-cloud"], directoryIDs: ["dir-cloud"],
            observedAt: oldTime, anchorData: anchorBytes
        )
        let reopened = try await MetadataStore.open(databaseURL: dbURL)
        let persisted = try await reopened.persistedMaterializedSetState()
        XCTAssertEqual(persisted.anchorData, anchorBytes)
        XCTAssertEqual(persisted.fileIDs, ["file-cloud"])
        XCTAssertEqual(persisted.directoryIDs, ["dir-cloud"])

        // 3. Idle temporary local candidates include old non-pinned file and skip pinned files.
        let pinnedFile = RemoteDriveItem(
            id: "file-pin", parentID: "dir-pin", name: "keep.txt", relativePath: "Pinned/keep.txt",
            isFolder: false, isRoot: false, isDeleted: false, size: 50,
            modifiedAt: nil, eTag: "p1", cTag: "p1", quickXorHash: nil, availabilityPolicy: .cloudOnly
        )
        try await reopened.applyRemoteCreation(
            pinnedFile,
            completingTransferID: "t-pin",
            autoReleaseUploadedInCloudOnlyFolders: true
        )
        let effectivePinned = try await reopened.item(id: "file-pin")
        XCTAssertEqual(effectivePinned?.availabilityPolicy, .keepDownloaded)
        let releaseTokenForPinned = try await reopened.availabilityActionToken(itemID: "file-pin", kind: "release")
        XCTAssertNil(releaseTokenForPinned, "File dragged into keepDownloaded folder must stay pinned")

        // 4. Dragging a new file into a non-pinned folder queues deferred auto-release when enabled.
        let uploadedToCloud = RemoteDriveItem(
            id: "file-auto-rel", parentID: "dir-cloud", name: "drop.bin", relativePath: "Cloud/drop.bin",
            isFolder: false, isRoot: false, isDeleted: false, size: 200,
            modifiedAt: nil, eTag: "u1", cTag: "u1", quickXorHash: nil, availabilityPolicy: .cloudOnly
        )
        try await reopened.applyRemoteCreation(
            uploadedToCloud,
            completingTransferID: "t-cloud",
            autoReleaseUploadedInCloudOnlyFolders: true
        )
        let autoReleaseToken = try await reopened.availabilityActionToken(itemID: "file-auto-rel", kind: "release")
        XCTAssertNotNil(autoReleaseToken, "File dragged into cloud-only folder must queue auto-release")

        // 5. Idle candidate query selects old temporary local file and never selects pinned file.
        let keepToken = try await reopened.availabilityActionToken(itemID: "file-cloud", kind: "keep")
        try await reopened.completeKeepDownloadedAction(itemID: "file-cloud", token: try XCTUnwrap(keepToken))
        _ = try await reopened.replaceLocalMaterializedSet(
            fileIDs: ["file-cloud", "file-pin"], directoryIDs: ["dir-cloud", "dir-pin"],
            observedAt: oldTime, anchorData: anchorBytes
        )
        let idle = try await reopened.idleTemporaryLocalCandidates(olderThan: Date(timeIntervalSince1970: 2_000))
        XCTAssertEqual(idle.map(\.id), ["file-cloud"])

        try await reopened.touchLocalMaterializedObservedAt(itemID: "file-cloud", observedAt: Date(timeIntervalSince1970: 5_000))
        let idleAfterTouch = try await reopened.idleTemporaryLocalCandidates(olderThan: Date(timeIntervalSince1970: 2_000))
        XCTAssertTrue(idleAfterTouch.isEmpty)

        try await reopened.clearPersistedMaterializedAnchor()
        let cleared = try await reopened.persistedMaterializedSetState()
        XCTAssertNil(cleared.anchorData)
    }

    func testManualRetryRetiresFailedDownloadsWithoutDroppingHistoryOrFailedUploads() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bindrive-manual-retry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try await MetadataStore.open(databaseURL: dir.appendingPathComponent("meta.sqlite"))

        let failedDownloadID = try await store.startTransfer(
            direction: .download, relativePath: "Reports/Deck.pptx", totalBytes: 100_000_000, requestSource: .application
        )
        try await store.failTransfer(
            id: failedDownloadID, error: "内核指定版本下载失败：NAS 链路短暂波动，请稍后重试"
        )
        let failedUploadID = try await store.startTransfer(
            direction: .upload, relativePath: "Reports/Draft.docx", totalBytes: 4_096
        )
        try await store.failTransfer(
            id: failedUploadID, error: "远端冲突"
        )

        let before = try await store.transfersForFileProviderBadges(includeCompleted: false)
        XCTAssertEqual(before.filter(\.requiresAttention).count, 2)

        let retryPaths = try await store.retireFailedDownloadsForManualRetry(before: Date().addingTimeInterval(5), limit: 20)
        XCTAssertEqual(retryPaths, ["Reports/Deck.pptx"])

        let after = try await store.transfersForFileProviderBadges(includeCompleted: false)
        XCTAssertEqual(after.filter { $0.direction == .download && $0.requiresAttention }.count, 0)
        XCTAssertEqual(after.filter { $0.direction == .upload && $0.requiresAttention }.count, 1)

        let history = try await store.recentTransfers(direction: .download, limit: 10, reconcileRetiredStatus: false)
        XCTAssertTrue(history.contains(where: { $0.id == failedDownloadID && $0.status == .failed }))

        // Also confirm friendly Chinese retry message retires via reconcileRecoveredTransportPresentation.
        let dl2 = try await store.startTransfer(
            direction: .download, relativePath: "Reports/Deck2.pptx", totalBytes: 100, requestSource: .application
        )
        try await store.failTransfer(id: dl2, error: "内核指定版本下载失败：NAS 链路短暂波动，请稍后重试")
        let retired = try await store.reconcileRecoveredTransportPresentation(before: Date().addingTimeInterval(5))
        XCTAssertEqual(retired, 1)
    }
}

extension FileProviderContractTests {
    func testSimultaneousCompletionClaimsCallbackOnce() {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var calls = 0
            func record() { lock.withLock { calls += 1 } }
            var count: Int { lock.withLock { calls } }
        }
        let counter = Counter()
        let completion = FileProviderFetchCompletion { _, _, _ in counter.record() }
        DispatchQueue.concurrentPerform(iterations: 64) { index in
            completion.value(nil, nil, index.isMultiple(of: 2) ? CancellationError() : nil)
        }
        XCTAssertEqual(counter.count, 1)
        XCTAssertTrue(completion.hasReplied)
        XCTAssertFalse(completion.value(nil, nil, nil))
    }
}
