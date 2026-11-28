import Foundation
import FileProvider
import CryptoKit
import BinDriveAuth
import BinDriveCore

extension AppCLI {
    struct ConflictCopyBatch: Codable {
        struct File: Codable {
            let originalID: String
            let sourceSnapshotPath: String
            let sourceSHA256: String
            let expectedOriginalMD5: String
            let name: String
        }
        let parentID: String
        let folderName: String
        let files: [File]
    }

    static func isValidConflictCopyBatch(_ batch: ConflictCopyBatch) -> Bool {
        func hash(_ s: String, count: Int) -> Bool {
            s.count == count && s.allSatisfy { "0123456789abcdef".contains($0) }
        }
        func name(_ s: String) -> Bool {
            !s.isEmpty && s != "." && s != ".." && !s.contains("/") && !s.contains("\0")
                && SynologyNASService.fileStationSafeName(s) == s
        }
        return batch.parentID.hasPrefix("nas-")
            && batch.folderName.hasPrefix("BinDrive-Conflict-Recovery-") && name(batch.folderName)
            && (1...8).contains(batch.files.count)
            && Set(batch.files.map(\.originalID)).count == batch.files.count
            && Set(batch.files.map(\.name)).count == batch.files.count
            && batch.files.allSatisfy { $0.originalID.hasPrefix("nas-")
                && $0.originalID != SynologyNASService.rootID && name($0.name)
                && $0.sourceSnapshotPath.hasPrefix("/") && !$0.sourceSnapshotPath.contains("\0")
                && hash($0.sourceSHA256, count: 64) && hash($0.expectedOriginalMD5, count: 32) }
    }

    /// Explicit keep-both recovery. Original native jobs/versions are untouched.
    /// All input/remote checks precede the first write; every body write forbids
    /// overwrite and must have a matching independent NAS hash before success.
    @MainActor static func preserveNASConflictCopies() async throws {
        let batch = try JSONDecoder().decode(ConflictCopyBatch.self,
            from: FileHandle.standardInput.readDataToEndOfFile())
        guard isValidConflictCopyBatch(batch), !SyncPauseState.isPaused else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        let store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL())
        let service = try SynologyNASService.makeConfigured()
        guard let parent = try await store.item(id: batch.parentID), parent.isFolder,
              let actualParent = try await service.itemAtExactPath(relativePath: parent.relativePath),
              actualParent.isFolder else { throw CocoaError(.fileNoSuchFile) }
        let destination = [parent.relativePath, batch.folderName].filter { !$0.isEmpty }.joined(separator: "/")
        guard try await store.item(relativePath: destination) == nil,
              try await service.itemAtExactPath(relativePath: destination) == nil else {
            throw CocoaError(.fileWriteFileExists)
        }
        var prepared: [(ConflictCopyBatch.File, URL, String, RemoteDriveItem)] = []
        for file in batch.files {
            let url = URL(fileURLWithPath: file.sourceSnapshotPath).standardizedFileURL
            guard url.resolvingSymlinksInPath() == url else { throw CocoaError(.fileReadNoPermission) }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, (values.fileSize ?? Int.max) <= 64 * 1_024 * 1_024 else {
                throw CocoaError(.fileReadTooLarge)
            }
            let bytes = try Data(contentsOf: url)
            let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard sha == file.sourceSHA256,
                  let original = try await store.item(id: file.originalID), !original.isFolder,
                  let current = try await service.itemAtExactPath(relativePath: original.relativePath),
                  !current.isFolder,
                  try await service.serverMD5(item: current) == file.expectedOriginalMD5 else {
                throw CocoaError(.fileReadUnknown)
            }
            let md5 = Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            prepared.append((file, url, md5, current))
        }
        let folder = try await service.createFolder(in: parent.isRoot ? nil : parent,
            name: batch.folderName).rebased(parentID: parent.id, policy: .cloudOnly)
        try await store.applyRemoteCreation(folder)
        var results: [[String: Any]] = []
        for (file, source, localMD5, original) in prepared {
            var transferID: String?
            do {
                let size = Int64(try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                let path = folder.relativePath + "/" + file.name
                let transfer = try await store.startTransfer(direction: .upload, relativePath: path, totalBytes: size)
                transferID = transfer
                let created = try await service.uploadStreaming(in: folder, name: file.name,
                    contents: source, overwrite: false, progressHandler: { done, total in
                        Task { try? await store.updateTransfer(id: transfer, transferredBytes: done, totalBytes: total) }
                    }).rebased(parentID: folder.id, policy: .cloudOnly)
                guard try await service.serverMD5(item: created) == localMD5 else { throw CocoaError(.fileReadCorruptFile) }
                try await store.applyRemoteCreation(created, completingTransferID: transfer)
                let preservedHash = try? await service.serverMD5(item: original)
                results.append(["originalID": file.originalID, "copyID": created.id, "copyPath": created.relativePath,
                    "copyMD5": localMD5, "originalUnchanged": preservedHash == file.expectedOriginalMD5,
                    "state": "copiedAndHashVerified"])
            } catch {
                if let transferID { try? await store.failTransfer(id: transferID, error: error) }
                let failure = error as NSError
                results.append(["originalID": file.originalID, "state": "preservedForReview",
                    "errorDomain": failure.domain, "errorCode": failure.code])
            }
        }
        if let manager = NSFileProviderManager(for: AppModel.nasDomain) {
            manager.signalEnumerator(for: .workingSet, completionHandler: { _ in })
            manager.signalEnumerator(for: parent.isRoot ? .rootContainer : .init(parent.id), completionHandler: { _ in })
        }
        let report: [String: Any] = ["folderPath": folder.relativePath, "items": results,
            "originalNativeJobsModified": false]
        print(String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), as: UTF8.self))
    }
}
