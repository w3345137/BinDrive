import XCTest
import CryptoKit
import SQLite3
import BinDriveCore
@testable import BinDriveSyncKernel
@testable import BinDriveAuth

private actor MissingSourceProofGate {
    private var checks = 0
    func failAfterHiddenProjection() throws {
        checks += 1
        if checks == 2 { throw KernelError.conflict }
    }
}

private actor DeferredBaselineProbe {
    private(set) var calls = 0
    func reject() throws { calls += 1; throw KernelError.conflict }
}

extension NASKernelObjectSessionTests {
    func testRejectedDeletionPreservesDifferentBytesAndReusesVerifiedCapture() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let root = temp.appendingPathComponent("domain")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storage = temp.appendingPathComponent("captures")
        let path = "sample.pdf", localBytes = Data("local".utf8)
        try localBytes.write(to: root.appendingPathComponent(path))
        let local = LocalInventory.inspect(root: root, relativePath: path)
        let rootID = try XCTUnwrap(local.rootIdentity), generation = try XCTUnwrap(local.generation)
        let ledger = try SyncKernelStore(url: temp.appendingPathComponent("kernel.sqlite"),
                                        scopeID: "scope", domainID: "domain", create: true)
        func protect(_ bytes: Data) async throws {
            let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let remote = NASObjectObservation(path: path, kind: "file", device: 1, inode: 2,
                size: Int64(bytes.count), mtime_ns: 1, ctime_ns: 1, sha256: sha, md5: "")
            try await NASKernelSession.protectRejectedDeletionBody(itemID: "item", root: root, path: path,
                rootID: rootID, generation: generation, observation: remote, storage: storage, ledger: ledger)
        }
        func bodies() throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: storage, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "body" }
        }
        try await protect(localBytes)
        XCTAssertTrue(try bodies().isEmpty)
        let otherBytes = Data("cloud".utf8)
        try await protect(otherBytes)
        try await protect(otherBytes)
        XCTAssertEqual(try bodies().count, 1)
        let sha = SHA256.hash(data: localBytes).map { String(format: "%02x", $0) }.joined()
        let retained = try await ledger.hasRejectedDeletionBody(objectID: "item", sha256: sha, size: 5)
        let wrongOwner = try await ledger.hasRejectedDeletionBody(objectID: "other", sha256: sha, size: 5)
        let wrongSize = try await ledger.hasRejectedDeletionBody(objectID: "item", sha256: sha, size: 6)
        XCTAssertTrue(retained)
        XCTAssertFalse(wrongOwner)
        XCTAssertFalse(wrongSize)
        let copy = try XCTUnwrap(bodies().first)
        XCTAssertEqual(try Data(contentsOf: copy), localBytes)
        try FileManager.default.removeItem(at: copy)
        do {
            try await protect(otherBytes)
            XCTFail("A missing capture must not authorize recovery")
        } catch { XCTAssertTrue(error is LocalUploadCaptureError) }
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), localBytes)
    }

    func testContentRetryKeepsObjectIdentityAndSizeAcrossClockChanges() {
        let old = "dev=1;ino=4;birth=5.1;size=7;mtime=8.1;ctime=9.1"
        let later = old.replacingOccurrences(of: "mtime=8.1", with: "mtime=10.2")
        XCTAssertTrue(NASKernelSession.onlyFileTimesChanged(old, later))
        for field in ["dev=1", "ino=4", "birth=5.1", "size=7"] {
            XCTAssertFalse(NASKernelSession.onlyFileTimesChanged(old, later.replacingOccurrences(of: field, with: field + "1")))
        }
        XCTAssertFalse(NASKernelSession.onlyFileTimesChanged(old, old))
        XCTAssertFalse(NASKernelSession.onlyFileTimesChanged("legacy", later))
    }

    func testCleanupHoldStopsDirectoryCreateBeforeAnyNASWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let localDir = root.appendingPathComponent("duplicate 2")
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true, attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:root) }
        let local = LocalInventory.inspect(root:root,relativePath:"duplicate 2")
        let rootIdentity = try XCTUnwrap(local.rootIdentity), sourceHash = String(repeating:"a",count:64), namespaceHash = String(repeating:"b",count:64)
        let storage = root.appendingPathComponent("prepared")
        try FileManager.default.createDirectory(at:storage,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let holds:[[String:String]] = [["path":"duplicate 2","kind":"directory","decision":"remove_confirmed_duplicate","systemState":"not_requested"],
            ["path":"Parent/nested 2","kind":"file","decision":"remove_confirmed_duplicate","systemState":"not_requested"]]
        let payload=try JSONSerialization.data(withJSONObject:holds,options:[.sortedKeys]);let sha=SHA256.hash(data:payload).map{String(format:"%02x",$0)}.joined()
        let source:[String:Any] = ["scope":"scope","domain":"domain","epoch":"epoch","rootID":"root",
            "sourceNamespaceSHA256":namespaceHash,"preserveResidencyRequired":true,"sourceReconciliationSHA256":sourceHash,"rootIdentity":rootIdentity,
            "cleanupHoldCount":2,"cleanupHoldSHA256":sha]
        try JSONSerialization.data(withJSONObject:source).write(to:storage.appendingPathComponent("rebuild-source.json"))
        let rootObs = NASObjectObservation(path:"",kind:"directory",device:1,inode:2,size:0,mtime_ns:1,ctime_ns:1,sha256:"",md5:"")
        let record = NASObjectRecord(id:NASObjectWire.remoteID(scope:"scope",client:"client",nativeID:"root"),client:"client",native_id:"root",parent:"",
            revision:String(repeating:"d",count:64),observation:rootObs,deleted:false)
        func quote(_ data:Data)->String { "'" + String(decoding:data,as:UTF8.self).replacingOccurrences(of:"'",with:"''") + "'" }
        func createDB(_ name:String,_ sql:String)throws {
            let url=storage.appendingPathComponent(name);FileManager.default.createFile(atPath:url.path,contents:Data(),attributes:[.posixPermissions:0o600])
            var handle:OpaquePointer?;XCTAssertEqual(sqlite3_open(url.path,&handle),SQLITE_OK);let db=try XCTUnwrap(handle)
            defer{sqlite3_close(db)};XCTAssertEqual(sqlite3_exec(db,sql,nil,nil,nil),SQLITE_OK)
        }
        try createDB("namespace.sqlite", """
            CREATE TABLE identity(slot INTEGER,epoch TEXT,scope TEXT); INSERT INTO identity VALUES(1,'epoch','scope');
            CREATE TABLE namespace(path TEXT,native_id TEXT,parent_path TEXT,kind TEXT,observation TEXT,version_hint TEXT,nas_reference TEXT);
            INSERT INTO namespace VALUES('','root',NULL,'directory',\(quote(try JSONEncoder().encode(rootObs))),'hint',\(quote(try JSONEncoder().encode(record))));
            """)
        let manifest:[String:Any] = ["rootIdentity":rootIdentity,"NASScope":"scope","preserveResidencyRequired":true,"executableOperations":0,"legacyJobsImported":0,"cleanupHoldCount":2,"cleanupHoldSHA256":sha]
        try createDB("reconciliation.sqlite", """
            CREATE TABLE manifest(slot INTEGER,payload TEXT); INSERT INTO manifest VALUES(1,\(quote(try JSONSerialization.data(withJSONObject:manifest))));
            CREATE TABLE cleanup_hold_snapshot(slot INTEGER,payload TEXT); INSERT INTO cleanup_hold_snapshot VALUES(1,\(quote(payload)));
            CREATE TABLE plan(path TEXT,action TEXT,policy TEXT,residency TEXT,local TEXT,nas TEXT,catalog TEXT);
            """)
        let namespace=try PreparedNamespaceStore(directory:storage,scope:"scope",domain:"domain",client:"client")
        let ledger=try SyncKernelStore(url:root.appendingPathComponent("kernel.sqlite"),scopeID:"scope",domainID:"domain",create:true)
        let catalog=try MetadataStore(databaseURL:root.appendingPathComponent("catalog.sqlite"))
        let parent=RemoteDriveItem(id:"root",parentID:nil,name:"NAS",relativePath:"",isFolder:true,isRoot:true,isDeleted:false,size:0,modifiedAt:nil,eTag:"root",cTag:"root",quickXorHash:nil)
        let otherParent=RemoteDriveItem(id:"other-parent",parentID:"root",name:"Parent",relativePath:"Parent",isFolder:true,isRoot:false,isDeleted:false,size:0,modifiedAt:nil,eTag:"v1",cTag:"v1",quickXorHash:nil)
        let heldFile=RemoteDriveItem(id:"held-file",parentID:"other-parent",name:"nested 2",relativePath:"Parent/nested 2",isFolder:false,isRoot:false,isDeleted:false,size:0,modifiedAt:nil,eTag:"v1",cTag:"v1",quickXorHash:nil)
        let ordinary=RemoteDriveItem(id:"ordinary-file",parentID:"other-parent",name:"ordinary",relativePath:"Parent/ordinary",isFolder:false,isRoot:false,isDeleted:false,size:0,modifiedAt:nil,eTag:"v1",cTag:"v1",quickXorHash:nil)
        try await catalog.beginRefresh(copyCurrentSnapshot:false);try await catalog.ingestIntoStaging([parent,otherParent,heldFile,ordinary])
        _ = try await catalog.commitRefresh(deltaLink:URL(string:"https://example.test/")!,rootID:"root")
        let fence=SyncWriterFence(directory:root);_ = try fence.transition(from:fence.transition(from:fence.state(),to:.quiescing),to:.kernel)
        let permit=try fence.acquire(.kernel),endpoint=ObjectEndpoint(objects:[],md5:"")
        let profile=NASServicePairingProfile(schema:1,scope:"scope",clientID:"client",serviceID:"service",host:"127.0.0.1",serverName:"fixture",port:9443,serverCertificate:Data(),clientCertificateSHA256:"unused",expiresAt:"unused")
        let session=try NASKernelSession(ledger:ledger,catalog:catalog,permit:permit,client:endpoint,profile:profile,captures:root,root:root,namespace:namespace,mayRun:{true})
        do { _ = try await session.createCallbackDirectory(requestID:"request",parentID:"root",name:"duplicate 2",root:root);XCTFail("held directory recreated") }
        catch { XCTAssertEqual(error as? KernelError,.notReady) }
        for path in ["duplicate 2/new", "PARENT"] {
            do { try await session.requireCleanupClear(paths:[path]);XCTFail("held path or ancestor allowed") }
            catch { XCTAssertEqual(error as? KernelError,.notReady) }
        }
        try await session.requireCleanupClear(paths:["Parent/ordinary"])
        let move = KernelOperation(id:"move-held",objectID:"held-file",generation:"g1",action:.moveRemote,parentID:"root",name:"ordinary")
        do { try await session.requireCleanupClear(operation:move);XCTFail("held source moved to unheld destination") }
        catch { XCTAssertEqual(error as? KernelError,.notReady) }
        let clearMove = KernelOperation(id:"move-ordinary",objectID:"ordinary-file",generation:"g1",action:.moveRemote,parentID:"root",name:"ordinary")
        try await session.requireCleanupClear(operation:clearMove)
        let unknownMove = KernelOperation(id:"move-unknown",objectID:"unknown-file",generation:"g1",action:.moveRemote,parentID:"root",name:"ordinary")
        do { try await session.requireCleanupClear(operation:unknownMove);XCTFail("move without a known source allowed") }
        catch { XCTAssertEqual(error as? KernelError,.notReady) }
        do { _ = try await session.modify(nativeID:"held-file",baseToken:"v1",matchesCurrentVersion:true,parentID:"root",name:"ordinary",payload:nil,root:root);XCTFail("held source moved") }
        catch { XCTAssertEqual(error as? KernelError,.notReady) }
        do { _ = try await session.delete(nativeID:"other-parent",baseToken:"v1",matchesCurrentVersion:true,recursive:true,root:root);XCTFail("held ancestor deleted") }
        catch { XCTAssertEqual(error as? KernelError,.notReady) }
        let before = NASInventoryEntry(name:"duplicate 2",kind:"directory",device:1,inode:2,size:0,mtime_ns:1,ctime_ns:1,links:1)
        let after = NASInventoryEntry(name:"duplicate 2",kind:"directory",device:1,inode:2,size:0,mtime_ns:2,ctime_ns:2,links:1)
        let event = NASDirectoryDiscoveryEvent(sequence:1,directory:"",name:"duplicate 2",kind:"changed",before:before,after:after)
        do { try await session.reconcileDiscoveredChange(event);XCTFail("held discovery projected") }
        catch { XCTAssertEqual(error as? KernelError,.notReady) }
        let calls=await endpoint.counts(),item=try await catalog.item(relativePath:"duplicate 2")
        XCTAssertTrue(calls.0.isEmpty);XCTAssertNil(item);XCTAssertTrue(FileManager.default.fileExists(atPath:localDir.path))
        var stripped=source;stripped.removeValue(forKey:"cleanupHoldCount");stripped.removeValue(forKey:"cleanupHoldSHA256")
        try JSONSerialization.data(withJSONObject:stripped).write(to:storage.appendingPathComponent("rebuild-source.json"),options:.atomic)
        XCTAssertThrowsError(try PreparedNamespaceStore(directory:storage,scope:"scope",domain:"domain",client:"client"))
    }
    func testSystemTrashCollisionIsHeldBeforeOrdinaryNetworkMutationsOrDownload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try SyncKernelStore(url: root.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let catalog = try MetadataStore(databaseURL: root.appendingPathComponent("catalog.sqlite"))
        func row(_ id: String, parent: String?, path: String, folder: Bool) -> RemoteDriveItem {
            .init(id: id, parentID: parent, name: id, relativePath: path, isFolder: folder, isRoot: parent == nil,
                  isDeleted: false, size: 0, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        }
        let rootItem = row("root", parent: nil, path: "", folder: true)
        let trash = row("trash", parent: "root", path: ".Trash", folder: true)
        let file = row("file", parent: "trash", path: ".Trash/file", folder: false)
        let normal = row("normal", parent: "root", path: "normal", folder: false)
        try await catalog.beginRefresh(copyCurrentSnapshot: false)
        try await catalog.ingestIntoStaging([rootItem, trash, file, normal])
        _ = try await catalog.commitRefresh(deltaLink: URL(string: "https://example.test/")!, rootID: "root")
        let fence = SyncWriterFence(directory: root)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel)
        let endpoint = ObjectEndpoint(objects: [], md5: "")
        let profile = NASServicePairingProfile(schema: 1, scope: "scope", clientID: "client", serviceID: "service", host: "127.0.0.1",
            serverName: "fixture", port: 9443, serverCertificate: Data(), clientCertificateSHA256: "unused", expiresAt: "unused")
        let session = try NASKernelSession(ledger: ledger, catalog: catalog, permit: permit, client: endpoint, profile: profile, captures: root, mayRun: { true })
        do { try await session.download(file, to: root.appendingPathComponent("download")); XCTFail("trash collision downloaded") }
        catch { XCTAssertEqual(error as? KernelError, .notReady) }
        do { _ = try await session.modify(nativeID: file.id, baseToken: "v1", matchesCurrentVersion: true, parentID: rootItem.id,
                                          name: "file", payload: nil, root: root); XCTFail("trash collision moved") }
        catch { XCTAssertEqual(error as? KernelError, .notReady) }
        do { _ = try await session.modify(nativeID: normal.id, baseToken: "v1", matchesCurrentVersion: true, parentID: trash.id,
                                          name: "normal", payload: nil, root: root); XCTFail("ordinary file moved into the collision") }
        catch { XCTAssertEqual(error as? KernelError, .notReady) }
        do { _ = try await session.delete(nativeID: trash.id, baseToken: "v1", matchesCurrentVersion: true, recursive: true, root: root); XCTFail("trash collision deleted") }
        catch { XCTAssertEqual(error as? KernelError, .notReady) }
        let calls = await endpoint.counts()
        XCTAssertTrue(calls.0.isEmpty)
    }

    func testOrphanAncestorUsesBoundPhysicalIdentityAndRechecksAfterInventory() async throws {
        let physical = String(repeating: "a", count: 64)
        let ancestor = NASObjectObservation(path: "parent", kind: "directory", device: 1, inode: 2, size: 0,
            mtime_ns: 3, ctime_ns: 4, sha256: "", md5: "", physical_id: physical)
        // NAS directory inventory does not carry the physical_id, so the
        // separate authenticated observe calls supply that identity.
        let inventoryDirectory = NASObjectObservation(path: "parent", kind: "directory", device: 1, inode: 2, size: 0,
            mtime_ns: 3, ctime_ns: 4, sha256: "", md5: "")
        let manifest = NASDirectoryManifest(path: "parent", directory: inventoryDirectory, entries: [], snapshot: "")
        let endpoint = ObjectEndpoint(objects: [], md5: "")
        await endpoint.installFresh(ancestor)
        await endpoint.installManifest(manifest)
        let proof = try await NASKernelRecoveryAncestor.read(targetPath: "parent/missing/file", ancestor: ancestor,
                                                             scope: "scope", clientID: "client", transport: endpoint)
        XCTAssertEqual(proof?.missingComponent, "missing")
        let unbound = NASObjectObservation(path: "parent", kind: "directory", device: 1, inode: 2, size: 0,
            mtime_ns: 3, ctime_ns: 4, sha256: "", md5: "")
        do {
            _ = try await NASKernelRecoveryAncestor.read(targetPath: "parent/missing/file", ancestor: unbound,
                                                         scope: "scope", clientID: "client", transport: endpoint)
            XCTFail("an inode without a bound physical ID is not enough")
        } catch { XCTAssertEqual(error as? KernelError, .notReady) }
        let changed = NASObjectObservation(path: "parent", kind: "directory", device: 1, inode: 2, size: 0,
            mtime_ns: 5, ctime_ns: 4, sha256: "", md5: "", physical_id: physical)
        await endpoint.changeAfterInventory(changed)
        do {
            _ = try await NASKernelRecoveryAncestor.read(targetPath: "parent/missing/file", ancestor: ancestor,
                                                         scope: "scope", clientID: "client", transport: endpoint)
            XCTFail("a changed directory cannot prove absence")
        } catch { XCTAssertEqual(error as? KernelError, .conflict) }
    }

    func testDirectoryIdentitySurvivesChildChangesButRejectsReplacement() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory:true)
        let parent = root.appendingPathComponent("parent",isDirectory:true)
        try FileManager.default.createDirectory(at:parent,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let before = try LocalUploadSnapshotter.metadata(root:root,relativePath:"parent")
        try Data("child".utf8).write(to:parent.appendingPathComponent("child"))
        let afterChild = try LocalUploadSnapshotter.metadata(root:root,relativePath:"parent")
        XCTAssertTrue(RebuildDirectoryIdentity.matches(before,afterChild))
        try FileManager.default.moveItem(at:parent,to:root.appendingPathComponent("old"))
        try FileManager.default.createDirectory(at:parent,withIntermediateDirectories:false)
        let replacement = try LocalUploadSnapshotter.metadata(root:root,relativePath:"parent")
        XCTAssertFalse(RebuildDirectoryIdentity.matches(before,replacement))
    }

    @MainActor func testParentIdentityTimeoutKeepsRealCallBoundedAndCoalescesWaiters() async throws {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            private var callback: NativeIdentityQueryCoordinator.Completion?
            private var starts = 0
            func capture(_ value: @escaping NativeIdentityQueryCoordinator.Completion) {
                lock.withLock { starts += 1; callback = value }
            }
            func count() -> Int { lock.withLock { starts } }
            func finish() { let call = lock.withLock { callback }; call?(.init(item: "parent", domain: "domain"), nil) }
        }
        let resolver = NativeIdentityQueryCoordinator(maximumPending: 1), recorder = Recorder()
        let url = URL(fileURLWithPath: "/tmp/parent")
        let key = NativeIdentityQueryCoordinator.Key(rootPath: "/root", parentPath: "parent", parentIdentity: "inode", domain: "domain")
        let other = NativeIdentityQueryCoordinator.Key(rootPath: "/root", parentPath: "other", parentIdentity: "inode2", domain: "domain")
        let first = Task { @MainActor in try await resolver.resolve(key: key, url: url, seconds: 0.1) { recorder.capture($0) } }
        let second = Task { @MainActor in try await resolver.resolve(key: key, url: url, seconds: 0.1) { recorder.capture($0) } }
        for task in [first, second] {
            do { _ = try await task.value; XCTFail("unanswered system call must time out") }
            catch { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
        }
        XCTAssertEqual(recorder.count(), 1, "same-parent waiters share one real call")
        do { _ = try await resolver.resolve(key: other, url: url, seconds: 0.1) { _ in XCTFail("a timeout must not release the real call") }; XCTFail("capacity must remain held") }
        catch { XCTAssertTrue(error is KernelError) }
        recorder.finish()
        let resolved = try await resolver.resolve(key: other, url: url, seconds: 0.1) { $0(.init(item:"parent",domain:"domain"), nil) }
        XCTAssertEqual(resolved.item, "parent")
    }
}

private actor ObjectEndpoint: NASKernelTransport {
    var objects: [String: NASObjectRecord]
    var receipts = [String: NASObjectMutationReceipt]()
    var applications = [String](), queries = [String]()
    var downloadBody: Data?
    var loseDownload = false
    var transientRetriesBeforeSuccess = 0
    var downloadAttempts = 0
    func configureDownload(_ bytes: Data, transientRetries: Int = 0, loseFirst: Bool = true) {
        downloadBody = bytes; loseDownload = loseFirst; transientRetriesBeforeSuccess = transientRetries; downloadAttempts = 0
    }
    func downloadObject(_ expected: NASObjectRecord, scope: String, client: String, to destination: URL) throws -> NASObjectRecord {
        downloadAttempts += 1
        if transientRetriesBeforeSuccess > 0 {
            transientRetriesBeforeSuccess -= 1
            throw NASServiceError.retry
        }
        if loseDownload { loseDownload = false; throw URLError(.networkConnectionLost) }
        guard let bytes = downloadBody, objects[expected.id] == expected,
              Int64(bytes.count) == expected.observation.size,
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == expected.observation.sha256 else { throw KernelError.conflict }
        try bytes.write(to: destination)
        return expected
    }
    var loseMove = true
    var loseCreate = false
    var manifest: NASDirectoryManifest?
    var metadataReads = 0, bodyObservations = 0
    var discoveryFresh = [String: NASObjectObservation]()
    var freshAfterInventory: NASObjectObservation?
    var refreshReceipts = [NASObjectRefreshReceipt]()
    let md5: String
    init(objects: [NASObjectRecord], md5: String) { self.objects = Dictionary(uniqueKeysWithValues: objects.map { ($0.id, $0) }); self.md5 = md5 }
    func counts() -> ([String], [String]) { (applications, queries) }
    func installManifest(_ value: NASDirectoryManifest) { manifest = value }
    func loseNextCreateReply() { loseCreate = true }
    func installFresh(_ value: NASObjectObservation) { discoveryFresh[value.path] = value }
    func changeAfterInventory(_ value: NASObjectObservation) { freshAfterInventory = value }
    func recognitionCounts() -> (Int, Int) { (metadataReads, bodyObservations) }
    func inventoryDirectory(scope: String, client: String, path: String, snapshot: String, offset: Int, limit: Int) throws -> NASDirectoryInventoryPage {
        metadataReads += 1
        guard let manifest, path == manifest.path, offset == 0, manifest.entries.count <= limit else { throw KernelError.invalidInput }
        if let changed = freshAfterInventory { discoveryFresh[changed.path] = changed; freshAfterInventory = nil }
        return .init(path: path, directory: manifest.directory, snapshot: try manifest.digest(), offset: 0,
                     total: manifest.entries.count, entries: manifest.entries, next: -1)
    }
    func observeObject(scope: String, client: String, path: String) throws -> NASObjectObservation {
        bodyObservations += 1
        guard let result = discoveryFresh[path] else { throw KernelError.notReady }
        return result
    }
    func objectRecord(scope: String, client: String, objectID: String) async throws -> NASObjectRecord {
        guard let value = objects[objectID], value.client == client else { throw KernelError.notReady }
        return value
    }
    func refreshObject(_ request: NASObjectRefresh) async throws -> NASObjectRefreshReceipt {
        guard let old = objects[request.object_id], old.revision == request.expected_revision,
              discoveryFresh[request.expected.path] == request.expected else { throw KernelError.conflict }
        let digest = try request.requestDigest()
        let new = NASObjectRecord(id: old.id, client: old.client, native_id: old.native_id, parent: old.parent,
            revision: digest, observation: request.expected, deleted: false)
        let receipt = NASObjectRefreshReceipt(sequence: Int64(refreshReceipts.count + 1), request: request,
            request_digest: digest, before: [old], after: [new])
        objects[new.id] = new; refreshReceipts.append(receipt)
        return receipt
    }
    func objectChanges(scope: String, client: String, after: Int64, limit: Int) -> NASObjectChangePage {
        let events = Array(refreshReceipts.filter { $0.sequence > after }.prefix(limit))
        return .init(after: after, next: events.last?.sequence ?? after, events: events)
    }
    func health(scopeID: String, clientID: String, expectedServiceID: String) -> NASServiceHealth {
        .init(protocolVersion: 1, serviceID: expectedServiceID, scope: scopeID, writeEnabled: true,
            capabilities: ["object-baselines", "conditional-object-mutations", "operation-status-v2", "object-versioned-content"])
    }
    func createDirectory(_ request: NASDirectoryRequest) throws -> NASDirectoryReceipt { throw NASServiceError.retry }
    func directoryStatus(_ request: NASDirectoryRequest) throws -> NASDirectoryReceipt { throw NASServiceError.unknown }
    func createFile(_ request: NASFileRequest, snapshot: NASFileSnapshot) throws -> NASFileReceipt { throw NASServiceError.retry }
    func fileStatus(_ request: NASFileRequest) throws -> NASFileReceipt { throw NASServiceError.unknown }
    func downloadFile(_ request: NASFileRequest, revision: String, to destination: URL) throws -> NASFileReceipt { throw NASServiceError.retry }
    func applyObjectMutation(_ request: NASObjectMutation, snapshot: NASFileSnapshot?) throws -> NASObjectMutationReceipt {
        applications.append(request.action)
        if request.action == "create-file", objects[request.object_id] == nil {
            guard receipts[request.operation] == nil, let snapshot, snapshot.sha256 == request.sha256,
                  snapshot.byteCount == request.size, let parent = objects[request.parent] else { throw KernelError.conflict }
            let path = [parent.observation.path, request.name].filter { !$0.isEmpty }.joined(separator: "/")
            let observation = NASObjectObservation(path:path,kind:"file",device:1,inode:999,size:request.size,
                mtime_ns:3,ctime_ns:4,sha256:request.sha256,md5:md5)
            let record = NASObjectRecord(id:request.object_id,client:request.client,native_id:request.native_id,
                parent:request.parent,revision:try request.requestDigest(),observation:observation,deleted:false)
            let receipt = NASObjectMutationReceipt(operation:request.operation,request_digest:try request.requestDigest(),object:record)
            objects[record.id] = record; receipts[request.operation] = receipt
            if loseCreate { loseCreate = false; throw URLError(.networkConnectionLost) }
            return receipt
        }
        guard receipts[request.operation] == nil, let old = objects[request.object_id], old.revision == request.expected_revision else { throw KernelError.conflict }
        let observation: NASObjectObservation
        if request.action == "replace" {
            guard snapshot?.sha256 == request.sha256 else { throw KernelError.conflict }
            observation = .init(path: old.observation.path, kind: "file", device: 1, inode: 999, size: request.size,
                mtime_ns: 3, ctime_ns: 4, sha256: request.sha256, md5: md5)
        } else { observation = old.observation }
        let path = request.action == "delete" ? old.observation.path : [objects[request.parent]!.observation.path, request.name].filter { !$0.isEmpty }.joined(separator: "/")
        let record = NASObjectRecord(id: old.id, client: old.client, native_id: old.native_id,
            parent: request.action == "delete" ? old.parent : request.parent, revision: try request.requestDigest(),
            observation: observation, deleted: request.action == "delete").relocating(path: path)
        let proof = NASObjectMutationReceipt(operation: request.operation, request_digest: try request.requestDigest(), object: record)
        objects[record.id] = record; receipts[request.operation] = proof
        if request.action == "move", loseMove { loseMove = false; throw URLError(.networkConnectionLost) }
        return proof
    }
    func objectMutationStatus(_ request: NASObjectMutation) throws -> NASObjectMutationStatus {
        queries.append(request.action)
        guard let proof = receipts[request.operation] else { throw NASServiceError.unknown }
        return .init(state: "committed", receipt: proof)
    }
}

final class NASKernelObjectSessionTests: XCTestCase {
    func testNamespaceGenerationSurvivesAnEditButRejectsReplacement() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("a")
        try Data("first".utf8).write(to: file)
        func token(_ namespaceOnly: Bool) throws -> String {
            try XCTUnwrap(KernelNativeIdentityCheck.modificationGeneration(
                LocalInventory.inspect(root: root, relativePath: "a"), namespaceOnly: namespaceOnly))
        }
        let namespace = try token(true), body = try token(false)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("edit".utf8))
        try handle.close()
        XCTAssertEqual(try token(true), namespace)
        XCTAssertNotEqual(try token(false), body)
        XCTAssertNotEqual(try token(false), namespace)
        try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("old"))
        try Data("first".utf8).write(to: file)
        XCTAssertNotEqual(try token(true), namespace)
    }

    func testConflictCallbackCreatesOneHiddenVersionWithoutChangingOriginal() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = workspace.appendingPathComponent("root"), storage = workspace.appendingPathComponent("store")
        let captures = workspace.appendingPathComponent("captures"), staged = workspace.appendingPathComponent("staged")
        for path in [root, storage, captures] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        defer { try? FileManager.default.removeItem(at: workspace) }
        let localBody = Data("local conflict body".utf8), remoteBody = Data("different remote body".utf8)
        let source = root.appendingPathComponent("file.txt"); try localBody.write(to: source); try localBody.write(to: staged)
        let local = LocalInventory.inspect(root: root, relativePath: "file.txt")
        let rootIdentity = try XCTUnwrap(local.rootIdentity), requestID = "__fp/fs/docID(42)"
        let proof = try XCTUnwrap(RebuildResolvedSource(requestID: requestID, parentID: "root", root: root, parentRelativePath: "", sourceURL: source))
        func hash(_ body: Data) -> String { SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined() }
        func md5(_ body: Data) -> String { Insecure.MD5.hash(data: body).map { String(format: "%02x", $0) }.joined() }
        let rootObs = NASObjectObservation(path: "", kind: "directory", device: 1, inode: 1, size: 0, mtime_ns: 1, ctime_ns: 1, sha256: "", md5: "")
        let remoteObs = NASObjectObservation(path: "file.txt", kind: "file", device: 1, inode: 2, size: Int64(remoteBody.count), mtime_ns: 2, ctime_ns: 2, sha256: hash(remoteBody), md5: md5(remoteBody))
        func baseline(id: String, parent: KernelImportedBaseline?, observation: NASObjectObservation) throws -> KernelImportedBaseline {
            let folder = id == "root"
            let observed = KernelBaselineObservation(domainID: "domain", rootIdentity: rootIdentity, parentID: parent?.request.native_id,
                local: .init(objectID: id, path: observation.path, kind: folder ? .directory : .file, presence: folder ? .materialized : .placeholder, generation: "base"))
            let request = NASBaselineImport(scope: "scope", client: "client", decision: "baseline-" + id, nativeID: id, parent: parent?.receipt.object.id ?? "",
                localGeneration: "base", localPresence: folder ? "materialized" : "placeholder", localSHA256: "", evidenceDigest: try observed.evidenceDigest(), expected: observation)
            let record = NASObjectRecord(id: request.remoteID, client: "client", native_id: id, parent: request.parent,
                revision: try request.requestDigest(), observation: observation, deleted: false)
            return .init(observation: observed, request: request, receipt: .init(decision: request.decision, request_digest: try request.requestDigest(), object: record))
        }
        let rootBase = try baseline(id: "root", parent: nil, observation: rootObs)
        let fileBase = try baseline(id: "original", parent: rootBase, observation: remoteObs)
        let sourceHash = String(repeating: "a", count: 64), namespaceHash = String(repeating: "b", count: 64)
        let emptyHolds = Data("[]".utf8), emptyHoldSHA = SHA256.hash(data:Data("[]".utf8)).map { String(format:"%02x",$0) }.joined()
        let manifest: [String: Any] = ["scope":"scope", "domain":"domain", "epoch":"epoch", "rootID":"root", "sourceNamespaceSHA256":namespaceHash,
                                       "preserveResidencyRequired":true, "sourceReconciliationSHA256":sourceHash, "rootIdentity":rootIdentity,
                                       "cleanupHoldCount":0,"cleanupHoldSHA256":emptyHoldSHA]
        try JSONSerialization.data(withJSONObject: manifest).write(to: storage.appendingPathComponent("rebuild-source.json"))
        func quote(_ data: Data) -> String { "'" + String(decoding: data, as: UTF8.self).replacingOccurrences(of: "'", with: "''") + "'" }
        func createDB(_ file: String, _ sql: String) throws {
            let path = storage.appendingPathComponent(file); FileManager.default.createFile(atPath: path.path, contents: Data(), attributes: [.posixPermissions: 0o600])
            var db: OpaquePointer?; XCTAssertEqual(sqlite3_open(path.path, &db), SQLITE_OK); let raw = try XCTUnwrap(db)
            defer { sqlite3_close(raw) }; XCTAssertEqual(sqlite3_exec(raw, sql, nil, nil, nil), SQLITE_OK)
        }
        try createDB("namespace.sqlite", """
            CREATE TABLE identity(slot INTEGER,epoch TEXT,scope TEXT); INSERT INTO identity VALUES(1,'epoch','scope');
            CREATE TABLE namespace(path TEXT,native_id TEXT,parent_path TEXT,kind TEXT,observation TEXT,version_hint TEXT,nas_reference TEXT);
            INSERT INTO namespace VALUES('','root',NULL,'directory',\(quote(try JSONEncoder().encode(rootObs))),'root-hint',\(quote(try JSONEncoder().encode(rootBase.receipt.object))));
            """)
        let planManifest: [String: Any] = ["rootIdentity":rootIdentity, "NASScope":"scope", "preserveResidencyRequired":true, "executableOperations":0, "legacyJobsImported":0,"cleanupHoldCount":0,"cleanupHoldSHA256":emptyHoldSHA]
        try createDB("reconciliation.sqlite", """
            CREATE TABLE manifest(slot INTEGER,payload TEXT); INSERT INTO manifest VALUES(1,\(quote(try JSONSerialization.data(withJSONObject: planManifest))));
            CREATE TABLE cleanup_hold_snapshot(slot INTEGER,payload TEXT); INSERT INTO cleanup_hold_snapshot VALUES(1,\(quote(emptyHolds)));
            CREATE TABLE plan(path TEXT,action TEXT,policy TEXT,residency TEXT,local TEXT,nas TEXT);
            INSERT INTO plan VALUES('file.txt','preserveBoth','keep_downloaded','materialized',\(quote(try JSONEncoder().encode(local))),NULL);
            CREATE TABLE policy_rules(path TEXT,kind TEXT,policy TEXT,recursive INTEGER,updated_at REAL,mapping TEXT,source_remote_id TEXT);
            """)
        let namespace = try PreparedNamespaceStore(directory: storage, scope: "scope", domain: "domain", client: "client")
        let ledger = try SyncKernelStore(url: storage.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        for item in [rootBase, fileBase] { try await ledger.prepareBaselineImport(.init(observation: item.observation, request: item.request)); try await ledger.importBaseline(item) }
        let catalog = try MetadataStore(databaseURL: storage.appendingPathComponent("catalog.sqlite"))
        let oldRoot = RemoteDriveItem(id: "root", parentID: nil, name: "NAS", relativePath: "", isFolder: true, isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: "old", cTag: "old", quickXorHash: nil)
        let oldFile = RemoteDriveItem(id: "original", parentID: "root", name: "file.txt", relativePath: "file.txt", isFolder: false, isRoot: false, isDeleted: false, size: Int64(remoteBody.count), modifiedAt: nil, eTag: "old", cTag: "old", quickXorHash: nil, availabilityPolicy: .keepDownloaded)
        try await catalog.beginRefresh(copyCurrentSnapshot: false); try await catalog.ingestIntoStaging([oldRoot, oldFile])
        _ = try await catalog.commitRefresh(deltaLink: URL(string: "bindrive-rebuild://test")!, rootID: "root")
        let rebuild = RebuildCatalogContext(epoch: "epoch", sourceSHA256: sourceHash)
        try await catalog.prepareRebuildImport(rebuild, items: [.init(id: "original", path: "file.txt")])
        let fence = SyncWriterFence(directory: storage); _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel), owner = await KernelCatalogOwner(scopeID: "scope", domainID: "domain", ledgerID: ledger.ledgerID)
        try await catalog.activateKernelCatalog(owner, permit: permit)
        let parent = try await NASKernelObjectAdapter.publishBaseline(nativeID: "root", expected: oldRoot, ledger: ledger, catalog: catalog, permit: permit)
        let original = try await NASKernelObjectAdapter.publishBaseline(nativeID: "original", expected: oldFile, ledger: ledger, catalog: catalog, permit: permit)
        try await catalog.reserveRebuildNativeClaim(original, context: rebuild, owner: owner, permit: permit, requestID: requestID, rootIdentity: rootIdentity, localIdentity: try XCTUnwrap(local.identity))
        let endpoint = ObjectEndpoint(objects: [rootBase.receipt.object, fileBase.receipt.object], md5: md5(localBody))
        await endpoint.installFresh(remoteObs)
        await endpoint.installManifest(.init(path: "", directory: rootObs, entries: [.init(name: "file.txt", kind: "file", device: 1, inode: 2, size: Int64(remoteBody.count), mtime_ns: 2, ctime_ns: 2, links: 1)], snapshot: ""))
        let profile = NASServicePairingProfile(schema: 1, scope: "scope", clientID: "client", serviceID: "service", host: "127.0.0.1", serverName: "fixture", port: 9443, serverCertificate: Data(), clientCertificateSHA256: "unused", expiresAt: "unused")
        let session = try NASKernelSession(ledger: ledger, catalog: catalog, permit: permit, client: endpoint, profile: profile, captures: captures, root: root, namespace: namespace, mayRun: { true })
        let (payload, _, checked) = try await NASKernelNativeAdapter.protectMatchingReimportEvidence(contents: staged, requestID: requestID, root: root, relativePath: "file.txt", local: local, storage: captures, ledger: ledger, permit: permit)
        let planEntry = try await namespace.importPlan?.entry(path: "file.txt"), entry = try XCTUnwrap(planEntry)
        let originalVersion = try await ledger.objectVersion("original"), version = try XCTUnwrap(originalVersion)
        await endpoint.loseNextCreateReply()
        do {
            _ = try await session.admitRebuildConflict(entry: entry, local: checked, proof: proof, payload: payload, candidate: original, original: version, parent: parent, requestID: requestID, root: root, correlationValid: { true })
            XCTFail("lost server reply should leave the original operation uncertain")
        } catch let error as URLError { XCTAssertEqual(error.code, .networkConnectionLost) }
        let ownerValue = try await ledger.nativeIdentityOwner(rootIdentity: rootIdentity, localIdentity: try XCTUnwrap(local.identity))
        let conflictOwner = try XCTUnwrap(ownerValue), pendingValue = try await ledger.objectState(conflictOwner)
        let pending = try XCTUnwrap(pendingValue)
        try await ledger.deferRetry(operationID: pending.currentOperation, now: Date(timeIntervalSince1970: 0))
        let ready = try await session.admitRebuildConflict(entry: entry, local: checked, proof: proof, payload: payload, candidate: original, original: version, parent: parent, requestID: requestID, root: root, correlationValid: { true })
        let conflict = try XCTUnwrap(ready.item); XCTAssertTrue(conflict.name.contains("本机冲突")); XCTAssertEqual(conflict.availabilityPolicy, .keepDownloaded)
        let hidden = try await catalog.unclaimedRebuildItemIDs(["original", conflict.id]); XCTAssertEqual(hidden, Set(["original", conflict.id]))
        let remoteOriginal = try await endpoint.objectRecord(scope: "scope", client: "client", objectID: fileBase.receipt.object.id)
        XCTAssertEqual(remoteOriginal, fileBase.receipt.object)
        let replay = try await session.admitRebuildConflict(entry: entry, local: checked, proof: proof, payload: payload, candidate: original, original: version, parent: parent, requestID: requestID, root: root, correlationValid: { true })
        XCTAssertEqual(replay.item?.id, conflict.id)
        let counts = await endpoint.counts(); XCTAssertEqual(counts.0, ["create-file"]); XCTAssertEqual(counts.1, ["create-file"])
        try Data("later local edit".utf8).write(to: source)
        do { _ = try await session.admitRebuildConflict(entry: entry, local: checked, proof: proof, payload: payload, candidate: original, original: version, parent: parent, requestID: requestID, root: root, correlationValid: { true }); XCTFail("changed source admitted") } catch { }
        let finalCounts = await endpoint.counts(); XCTAssertEqual(finalCounts.0, ["create-file"])
    }
    func testHistoricalIdentityReviewBlocksDirectoryCreateBeforeAnyNASWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let localDir = root.appendingPathComponent("new-name")
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let local = LocalInventory.inspect(root: root, relativePath: "new-name")
        let identity = try XCTUnwrap(local.identity), rootIdentity = try XCTUnwrap(local.rootIdentity)
        let plan = String(repeating: "a", count: 64), archive = String(repeating: "b", count: 64)
        let identityPrefix = try XCTUnwrap(identity.range(of: ";birth="))
        let differentBirth = String(identity[..<identityPrefix.upperBound]) + (identity.hasSuffix(";birth=0.0") ? "1.0" : "0.0")
        let value: [String: Any] = ["schema": 1, "scope": "scope", "domain": "domain", "epoch": "epoch",
            "rootIdentity": rootIdentity, "planSHA256": plan, "archiveManifestSHA256": archive,
            "entries": [["kind": "directory", "localIdentity": differentBirth, "oldPath": "old-name"]]]
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        let reviewURL = root.appendingPathComponent("review.json")
        FileManager.default.createFile(atPath: reviewURL.path, contents: data, attributes: [.posixPermissions: 0o600])
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let review = try RebuildHistoricalIdentityReview.load(url: reviewURL,
            descriptor: .init(sha256: hash, archiveManifestSHA256: archive, count: 1),
            scope: "scope", domain: "domain", epoch: "epoch", rootIdentity: rootIdentity, planSHA256: plan)
        let ledger = try SyncKernelStore(url: root.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let catalog = try MetadataStore(databaseURL: root.appendingPathComponent("catalog.sqlite"))
        let parent = RemoteDriveItem(id: "root", parentID: nil, name: "NAS", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: "root", cTag: "root", quickXorHash: nil)
        try await catalog.beginRefresh(copyCurrentSnapshot: false); try await catalog.ingestIntoStaging([parent])
        _ = try await catalog.commitRefresh(deltaLink: URL(string: "https://example.test/")!, rootID: "root")
        let fence = SyncWriterFence(directory: root)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel)
        let endpoint = ObjectEndpoint(objects: [], md5: "")
        let profile = NASServicePairingProfile(schema: 1, scope: "scope", clientID: "client", serviceID: "service", host: "127.0.0.1",
            serverName: "fixture", port: 9443, serverCertificate: Data(), clientCertificateSHA256: "unused", expiresAt: "unused")
        let session = try NASKernelSession(ledger: ledger, catalog: catalog, permit: permit, client: endpoint, profile: profile,
            captures: root, root: root, historicalIdentityReview: review, mayRun: { true })
        do { _ = try await session.createCallbackDirectory(requestID: "request", parentID: "root", name: "new-name", root: root); XCTFail("historical alias created") }
        catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let entry = RebuildImportEntry(path: "new-name", action: "createLocalDirectoryCandidate", policy: "cloud_only", residency: "materialized", local: local)
        let source = try XCTUnwrap(RebuildResolvedSource(requestID: "request", parentID: "root", root: root, parentRelativePath: "", sourceURL: localDir))
        do {
            _ = try await session.resumeObservedRebuildCreate(entry: entry, local: local, proof: source, contents: nil,
                requestID: "request", parentID: "root", name: "new-name", root: root, correlationValid: { true })
            XCTFail("historical alias resumed")
        } catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let calls = await endpoint.counts(), item = try await catalog.item(relativePath: "new-name")
        XCTAssertTrue(calls.0.isEmpty); XCTAssertNil(item); XCTAssertTrue(FileManager.default.fileExists(atPath: localDir.path))
    }
    func testDirectoryClockChangeConsumesOnlyTheDiscoveryHint() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try SyncKernelStore(url: root.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let catalog = try MetadataStore(databaseURL: root.appendingPathComponent("catalog.sqlite"))
        var baselines = [KernelImportedBaseline](), rows = [RemoteDriveItem]()
        for (id, path) in [("root", ""), ("dir", "dir")] {
            let isRoot = path.isEmpty
            let observation = NASObjectObservation(path: path, kind: "directory", device: 1, inode: isRoot ? 1 : 2,
                size: 0, mtime_ns: 1, ctime_ns: 2, sha256: "", md5: "", physical_id: String(repeating: isRoot ? "a" : "b", count: 64))
            let local = KernelBaselineObservation(domainID: "domain", rootIdentity: "root-inode", parentID: isRoot ? nil : "root",
                local: .init(objectID: id, path: path, kind: .directory, presence: isRoot ? .materialized : .placeholder, generation: "g1"))
            let request = NASBaselineImport(scope: "scope", client: "client", decision: "import-" + id, nativeID: id,
                parent: baselines.first?.receipt.object.id ?? "", localGeneration: "g1", localPresence: isRoot ? "materialized" : "placeholder",
                localSHA256: "", evidenceDigest: try local.evidenceDigest(), expected: observation)
            let record = NASObjectRecord(id: request.remoteID, client: "client", native_id: id, parent: request.parent,
                revision: try request.requestDigest(), observation: observation, deleted: false)
            let baseline = KernelImportedBaseline(observation: local, request: request,
                receipt: .init(decision: request.decision, request_digest: try request.requestDigest(), object: record))
            try await ledger.prepareBaselineImport(.init(observation: local, request: request)); try await ledger.importBaseline(baseline)
            baselines.append(baseline)
            rows.append(.init(id: id, parentID: isRoot ? nil : "root", name: isRoot ? "NAS" : path, relativePath: path,
                isFolder: true, isRoot: isRoot, isDeleted: false, size: 0, modifiedAt: nil, eTag: "legacy", cTag: "legacy", quickXorHash: nil))
        }
        try await catalog.beginRefresh(copyCurrentSnapshot: false); try await catalog.ingestIntoStaging(rows)
        _ = try await catalog.commitRefresh(deltaLink: URL(string: "https://example.test/")!, rootID: "root")
        let fence = SyncWriterFence(directory: root)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel)
        try await catalog.activateKernelCatalog(.init(scopeID: "scope", domainID: "domain", ledgerID: ledger.ledgerID), permit: permit)
        for row in rows { _ = try await NASKernelObjectAdapter.publishBaseline(nativeID: row.id, expected: row, ledger: ledger, catalog: catalog, permit: permit) }
        let old = baselines[1].receipt.object, o = old.observation
        let fresh = NASObjectObservation(path: o.path, kind: o.kind, device: o.device, inode: o.inode, size: o.size,
            mtime_ns: o.mtime_ns + 1, ctime_ns: o.ctime_ns + 1, sha256: "", md5: "", physical_id: o.physical_id)
        let entry = NASInventoryEntry(name: "dir", kind: "directory", device: o.device, inode: o.inode, size: 4096,
            mtime_ns: o.mtime_ns, ctime_ns: o.ctime_ns, links: 1)
        let event = NASDirectoryDiscoveryEvent(sequence: 1, directory: "", name: "dir", kind: "appeared", before: nil, after: entry)
        try await ledger.initializeDiscoveryCursor(clientID: "client", sequence: 0, sourceDigest: String(repeating: "e", count: 64))
        try await ledger.receiveDiscoveryChanges(.init(after: 0, next: 1, events: [event]), clientID: "client", limit: 1)
        let endpoint = ObjectEndpoint(objects: baselines.map { $0.receipt.object }, md5: "")
        await endpoint.installFresh(fresh)
        let profile = NASServicePairingProfile(schema: 1, scope: "scope", clientID: "client", serviceID: "service", host: "127.0.0.1",
            serverName: "fixture", port: 9443, serverCertificate: Data(), clientCertificateSHA256: "unused", expiresAt: "unused")
        let session = try NASKernelSession(ledger: ledger, catalog: catalog, permit: permit, client: endpoint, profile: profile, captures: root, mayRun: { true })
        try await session.reconcileDiscoveredChange(event)
        let hints = try await ledger.pendingDiscoveryChanges(clientID: "client"), feed = try await ledger.pendingRemoteChanges(clientID: "client")
        let version = try await ledger.objectVersion("dir")
        XCTAssertTrue(hints.isEmpty); XCTAssertTrue(feed.isEmpty)
        XCTAssertEqual(version?.record, old, "a durable hint must not skip native conflict checks or projection")
        let next = NASDirectoryDiscoveryEvent(sequence: 2, directory: "", name: "dir", kind: "appeared", before: nil, after: entry)
        try await ledger.receiveDiscoveryChanges(.init(after: 1, next: 2, events: [next]), clientID: "client", limit: 1)
        let replacement = NASObjectObservation(path: o.path, kind: o.kind, device: o.device, inode: o.inode + 1, size: o.size,
            mtime_ns: o.mtime_ns + 2, ctime_ns: o.ctime_ns + 2, sha256: "", md5: "", physical_id: String(repeating: "c", count: 64))
        await endpoint.installFresh(replacement)
        do { try await session.reconcileDiscoveredChange(next); XCTFail("replacement must not become a refresh of the old object") }
        catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let held = try await ledger.pendingDiscoveryChanges(clientID: "client")
        let pending = try await ledger.pendingRemoteChanges(clientID: "client")
        XCTAssertEqual(held, [next]); XCTAssertTrue(pending.isEmpty)
        // An identical inode/path is insufficient if another client operation
        // already issued a newer directory revision.
        await endpoint.installFresh(fresh)
        let remoteRefresh = NASObjectRefresh(scope: "scope", client: "client", operation: "external-refresh",
            objectID: old.id, expectedRevision: old.revision, parent: old.parent, expected: fresh)
        _ = try await endpoint.refreshObject(remoteRefresh)
        do { try await session.reconcileDiscoveredChange(next); XCTFail("stale directory head accepted") }
        catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let unresolved = try await ledger.pendingDiscoveryChanges(clientID: "client")
        XCTAssertEqual(unresolved, [next])
    }
    func testCommittedRebuildCallbackProjectsWithItsLiveProofAndFencesInvalidation() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = workspace.appendingPathComponent("root"), store = workspace.appendingPathComponent("store")
        let captures = workspace.appendingPathComponent("captures"), staged = workspace.appendingPathComponent("staged")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let body = Data("real callback body".utf8), file = root.appendingPathComponent("file")
        try body.write(to: file); try body.write(to: staged)
        let secondFile = root.appendingPathComponent("second")
        try body.write(to: secondFile)
        let local = LocalInventory.inspect(root: root, relativePath: "file")
        let secondLocal = LocalInventory.inspect(root: root, relativePath: "second")
        let rootID = try XCTUnwrap(local.rootIdentity), identity = try XCTUnwrap(local.identity), generation = try XCTUnwrap(local.generation)
        let sourceID = "__fp/fs/docID(42)", sourceHash = String(repeating: "a", count: 64), namespaceHash = String(repeating: "b", count: 64)
        let sourceProof = try XCTUnwrap(RebuildResolvedSource(requestID: sourceID, parentID: "root", root: root, parentRelativePath: "", sourceURL: file))
        let rootObservation = NASObjectObservation(path: "", kind: "directory", device: 1, inode: 1, size: 0, mtime_ns: 1, ctime_ns: 1, sha256: "", md5: "")
        let localRoot = KernelBaselineObservation(domainID: "domain", rootIdentity: rootID, parentID: nil,
            local: .init(objectID: "root", path: "", kind: .directory, presence: .materialized, generation: rootID))
        let baselineRequest = NASBaselineImport(scope: "scope", client: "client", decision: "root", nativeID: "root", parent: "", localGeneration: rootID, localPresence: "materialized", localSHA256: "", evidenceDigest: try localRoot.evidenceDigest(), expected: rootObservation)
        let rootRecord = NASObjectRecord(id: baselineRequest.remoteID, client: "client", native_id: "root", parent: "", revision: try baselineRequest.requestDigest(), observation: rootObservation, deleted: false)
        let emptyHolds = Data("[]".utf8), emptyHoldSHA = SHA256.hash(data:Data("[]".utf8)).map { String(format:"%02x",$0) }.joined()
        let manifest: [String: Any] = ["scope":"scope", "domain":"domain", "epoch":"epoch", "rootID":"root", "sourceNamespaceSHA256":namespaceHash, "sourceReconciliationSHA256":sourceHash, "rootIdentity":rootID, "preserveResidencyRequired":true,"cleanupHoldCount":0,"cleanupHoldSHA256":emptyHoldSHA]
        try JSONSerialization.data(withJSONObject: manifest).write(to: store.appendingPathComponent("rebuild-source.json"))
        func quote(_ data: Data) -> String { "'" + String(decoding: data, as: UTF8.self).replacingOccurrences(of: "'", with: "''") + "'" }
        func createDB(_ file: String, _ sql: String) throws {
            let url = store.appendingPathComponent(file); FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o600])
            var db: OpaquePointer?; XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK); let raw = try XCTUnwrap(db)
            defer { sqlite3_close(raw) }; XCTAssertEqual(sqlite3_exec(raw, sql, nil, nil, nil), SQLITE_OK)
        }
        try createDB("namespace.sqlite", """
            CREATE TABLE identity(slot INTEGER,epoch TEXT,scope TEXT); INSERT INTO identity VALUES(1,'epoch','scope');
            CREATE TABLE namespace(path TEXT,native_id TEXT,parent_path TEXT,kind TEXT,observation TEXT,version_hint TEXT,nas_reference TEXT);
            INSERT INTO namespace VALUES('','root',NULL,'directory',\(quote(try JSONEncoder().encode(rootObservation))),'root-hint',\(quote(try JSONEncoder().encode(rootRecord))));
            """)
        let planManifest: [String: Any] = ["rootIdentity":rootID, "NASScope":"scope", "preserveResidencyRequired":true, "executableOperations":0, "legacyJobsImported":0,"cleanupHoldCount":0,"cleanupHoldSHA256":emptyHoldSHA]
        try createDB("reconciliation.sqlite", """
            CREATE TABLE manifest(slot INTEGER,payload TEXT); INSERT INTO manifest VALUES(1,\(quote(try JSONSerialization.data(withJSONObject: planManifest))));
            CREATE TABLE cleanup_hold_snapshot(slot INTEGER,payload TEXT); INSERT INTO cleanup_hold_snapshot VALUES(1,\(quote(emptyHolds)));
            CREATE TABLE plan(path TEXT,action TEXT,policy TEXT,residency TEXT,local TEXT,nas TEXT);
            INSERT INTO plan VALUES('file','uploadLocalOnlyCandidate','cloud_only','materialized',\(quote(try JSONEncoder().encode(local))),NULL);
            INSERT INTO plan VALUES('second','uploadLocalOnlyCandidate','cloud_only','materialized',\(quote(try JSONEncoder().encode(secondLocal))),NULL);
            CREATE TABLE policy_rules(path TEXT,kind TEXT,policy TEXT,recursive INTEGER,updated_at REAL,mapping TEXT,source_remote_id TEXT);
            """)
        let namespace = try PreparedNamespaceStore(directory: store, scope: "scope", domain: "domain", client: "client")
        let ledger = try SyncKernelStore(url: store.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        try await ledger.prepareBaselineImport(.init(observation: localRoot, request: baselineRequest))
        try await ledger.importBaseline(.init(observation: localRoot, request: baselineRequest, receipt: .init(decision: "root", request_digest: try baselineRequest.requestDigest(), object: rootRecord)))
        let catalog = try MetadataStore(databaseURL: store.appendingPathComponent("catalog.sqlite"))
        let rootItem = RemoteDriveItem(id:"root",parentID:nil,name:"NAS",relativePath:"",isFolder:true,isRoot:true,isDeleted:false,size:0,modifiedAt:nil,eTag:"old",cTag:"old",quickXorHash:nil)
        try await catalog.beginRefresh(copyCurrentSnapshot:false); try await catalog.ingestIntoStaging([rootItem])
        _ = try await catalog.commitRefresh(deltaLink: URL(string:"bindrive-rebuild://test")!, rootID:"root")
        let context = RebuildCatalogContext(epoch:"epoch",sourceSHA256:sourceHash)
        try await catalog.prepareRebuildImport(context,items:[])
        let fence = SyncWriterFence(directory: store); _ = try fence.transition(from:fence.transition(from:fence.state(),to:.quiescing),to:.kernel)
        let permit = try fence.acquire(.kernel), owner = await KernelCatalogOwner(scopeID:"scope",domainID:"domain",ledgerID:ledger.ledgerID)
        try await catalog.activateKernelCatalog(owner,permit:permit)
        _ = try await NASKernelObjectAdapter.publishBaseline(nativeID:"root",expected:rootItem,ledger:ledger,catalog:catalog,permit:permit)
        let sha = SHA256.hash(data:body).map { String(format:"%02x",$0) }.joined(), md5 = Insecure.MD5.hash(data:body).map { String(format:"%02x",$0) }.joined()
        let observation = KernelNativePayload(id:"observed",requestID:"observation",captureID:"capture",sha256:sha,md5:md5,byteCount:Int64(body.count),origin:.localObservation)
        try await ledger.retainNativePayload(observation)
        let operation = KernelOperation(id:"rebuild-local-test",objectID:"new",generation:generation,action:.uploadNew,parentID:"root",name:"file",contentSHA256:sha,captureID:"capture",sourceNativeID:sourceID)
        _ = try await ledger.admitObjectMutation(operation,clientID:"client",requestAlias:"observation",payloadID:observation.id,context:.init(relativePath:"file",byteCount:Int64(body.count),md5:md5),expectedCurrentOperationID:nil,nativeIdentity:.init(rootIdentity:rootID,localIdentity:identity,nativeID:"new"))
        let leaseValue = try await ledger.claim(owner:"test",operationID:operation.id), requestValue = try await ledger.boundObjectMutation(operationID:operation.id)
        let lease = try XCTUnwrap(leaseValue), request = try XCTUnwrap(requestValue), digest = try request.requestDigest()
        let remote = NASObjectObservation(path:"file",kind:"file",device:1,inode:2,size:Int64(body.count),mtime_ns:2,ctime_ns:2,sha256:sha,md5:md5)
        let record = NASObjectRecord(id:request.object_id,client:"client",native_id:"new",parent:request.parent,revision:digest,observation:remote,deleted:false)
        try await ledger.markSent(lease); try await ledger.confirmObjectMutation(lease,receipt:.init(operation:operation.id,request_digest:digest,object:record))
        let endpoint = ObjectEndpoint(objects:[rootRecord,record],md5:md5)
        let profile = NASServicePairingProfile(schema:1,scope:"scope",clientID:"client",serviceID:"service",host:"127.0.0.1",serverName:"fixture",port:9443,serverCertificate:Data(),clientCertificateSHA256:"unused",expiresAt:"unused")
        let session = try NASKernelSession(ledger:ledger,catalog:catalog,permit:permit,client:endpoint,profile:profile,captures:captures,root:root,namespace:namespace,mayRun:{true})
        let entryValue = try await namespace.importPlan?.entry(path:"file")
        let entry = try XCTUnwrap(entryValue)
        do {
            _ = try await session.resumeObservedRebuildCreate(entry:entry,local:local,proof:sourceProof,contents:staged,requestID:sourceID,parentID:"root",name:"file",root:root,correlationValid:{false})
            XCTFail("an invalidated callback proof must not project")
        } catch let error as KernelError { XCTAssertEqual(error,.notReady) }
        let pending = try await ledger.objectState("new"); XCTAssertTrue(try XCTUnwrap(pending).pendingProjection)
        let ready = try await session.resumeObservedRebuildCreate(entry:entry,local:local,proof:sourceProof,contents:staged,requestID:sourceID,parentID:"root",name:"file",root:root,correlationValid:{true})
        XCTAssertEqual(ready?.item?.id,"new")
        let projected = try await ledger.objectState("new"); XCTAssertFalse(try XCTUnwrap(projected).pendingProjection)
        XCTAssertFalse(try XCTUnwrap(projected).systemConfirmed, "callback completion has not been delivered")
        let network = await endpoint.counts(); XCTAssertTrue(network.0.isEmpty); XCTAssertTrue(network.1.isEmpty)

        let secondIdentity = try XCTUnwrap(secondLocal.identity), secondGeneration = try XCTUnwrap(secondLocal.generation)
        let secondID = "__fp/fs/docID(43)"
        let secondProof = try XCTUnwrap(RebuildResolvedSource(requestID:secondID,parentID:"root",root:root,parentRelativePath:"",sourceURL:secondFile))
        let snapshot = try LocalUploadSnapshotter.capture(scopeID:"scope",root:root,relativePath:"second",storage:captures,expectedRootIdentity:rootID)
        let observed = try await NASKernelNativeAdapter.retain(snapshot,requestID:"second-observation",origin:.localObservation,storage:captures,ledger:ledger)
        let second = KernelOperation(id:"rebuild-local-second",objectID:"second-object",generation:secondGeneration,action:.uploadNew,parentID:"root",name:"second",contentSHA256:observed.sha256,captureID:observed.captureID,sourceNativeID:secondID)
        _ = try await ledger.admitObjectMutation(second,clientID:"client",requestAlias:"second-observation",payloadID:observed.id,context:.init(relativePath:"second",byteCount:observed.byteCount,md5:observed.md5),expectedCurrentOperationID:nil,nativeIdentity:.init(rootIdentity:rootID,localIdentity:secondIdentity,nativeID:"second-object"))
        try await ledger.deferRetry(operationID:second.id,waitingForSourceIdentity:true)
        let secondEntryValue = try await namespace.importPlan?.entry(path:"second"), secondEntry = try XCTUnwrap(secondEntryValue)
        do {
            _ = try await session.resumeObservedRebuildCreate(entry:secondEntry,local:secondLocal,proof:secondProof,contents:staged,requestID:secondID,parentID:"root",name:"second",root:root,correlationValid:{false})
            XCTFail("an invalid proof must not send the pending create")
        } catch let error as KernelError { XCTAssertEqual(error,.notReady) }
        let beforeSend = await endpoint.counts(); XCTAssertTrue(beforeSend.0.isEmpty)
        let secondReady = try await session.resumeObservedRebuildCreate(entry:secondEntry,local:secondLocal,proof:secondProof,contents:staged,requestID:secondID,parentID:"root",name:"second",root:root,correlationValid:{true})
        XCTAssertEqual(secondReady?.item?.id,"second-object")
        let sent = await endpoint.counts(); XCTAssertEqual(sent.0,["create-file"])
        let secondState = try await ledger.objectState("second-object"); XCTAssertFalse(try XCTUnwrap(secondState).pendingProjection)
        try Data("changed after proof".utf8).write(to:secondFile)
        do {
            _ = try await session.resumeObservedRebuildCreate(entry:secondEntry,local:secondLocal,proof:secondProof,contents:staged,requestID:secondID,parentID:"root",name:"second",root:root,correlationValid:{true})
            XCTFail("a changed source must not reuse callback proof")
        } catch let error as KernelError { XCTAssertEqual(error,.conflict) }
        let afterChange = await endpoint.counts(); XCTAssertEqual(afterChange.0,["create-file"])
    }

    func testReviewedDirectoryCandidateRequiresFrozenIdentityAndExactCallbackName() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("folder"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let local = LocalInventory.inspect(root: root, relativePath: "folder")
        let rootIdentity = try XCTUnwrap(local.rootIdentity), localIdentity = try XCTUnwrap(local.identity)
        let inode = try XCTUnwrap(RebuildSourceIdentity.inode(fromLocalIdentity: localIdentity))
        let sourceHash = String(repeating: "a", count: 64), namespaceHash = String(repeating: "b", count: 64)
        let rootObservation = NASObjectObservation(path: "", kind: "directory", device: 1, inode: 1, size: 0, mtime_ns: 1, ctime_ns: 1, sha256: "", md5: "")
        let rootRecord = NASObjectRecord(id: NASObjectWire.remoteID(scope: "scope", client: "client", nativeID: "root"), client: "client",
            native_id: "root", parent: "", revision: String(repeating: "c", count: 64), observation: rootObservation, deleted: false)
        let manifest: [String: Any] = ["scope":"scope", "domain":"domain", "epoch":"epoch", "rootID":"root",
            "sourceNamespaceSHA256":namespaceHash, "sourceReconciliationSHA256":sourceHash,
            "rootIdentity":rootIdentity, "preserveResidencyRequired":true]
        try JSONSerialization.data(withJSONObject: manifest).write(to: root.appendingPathComponent("rebuild-source.json"))
        func quote(_ data: Data) -> String { "'" + String(decoding: data, as: UTF8.self).replacingOccurrences(of: "'", with: "''") + "'" }
        func createDB(_ file: String, _ sql: String) throws {
            let path = root.appendingPathComponent(file); FileManager.default.createFile(atPath: path.path, contents: Data(), attributes: [.posixPermissions: 0o600])
            var db: OpaquePointer?; XCTAssertEqual(sqlite3_open(path.path, &db), SQLITE_OK); let raw = try XCTUnwrap(db)
            defer { sqlite3_close(raw) }; XCTAssertEqual(sqlite3_exec(raw, sql, nil, nil, nil), SQLITE_OK)
        }
        try createDB("namespace.sqlite", """
            CREATE TABLE identity(slot INTEGER,epoch TEXT,scope TEXT); INSERT INTO identity VALUES(1,'epoch','scope');
            CREATE TABLE namespace(path TEXT,native_id TEXT,parent_path TEXT,kind TEXT,observation TEXT,version_hint TEXT,nas_reference TEXT);
            INSERT INTO namespace VALUES('','root',NULL,'directory',\(quote(try JSONEncoder().encode(rootObservation))),'root-hint',\(quote(try JSONEncoder().encode(rootRecord))));
            """)
        let planManifest: [String: Any] = ["rootIdentity":rootIdentity, "NASScope":"scope", "preserveResidencyRequired":true, "executableOperations":0, "legacyJobsImported":0]
        try createDB("reconciliation.sqlite", """
            CREATE TABLE manifest(slot INTEGER,payload TEXT); INSERT INTO manifest VALUES(1,\(quote(try JSONSerialization.data(withJSONObject:planManifest))));
            CREATE TABLE plan(path TEXT,action TEXT,policy TEXT,residency TEXT,local TEXT,nas TEXT);
            INSERT INTO plan VALUES('folder','preserveBoth','cloud_only','materialized',\(quote(try JSONEncoder().encode(local))),NULL);
            """)
        let namespace = try PreparedNamespaceStore(directory: root, scope: "scope", domain: "domain", client: "client")
        let ledger = try SyncKernelStore(url: root.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let catalog = try MetadataStore(databaseURL: root.appendingPathComponent("catalog.sqlite"))
        let rootItem = RemoteDriveItem(id:"root",parentID:nil,name:"NAS",relativePath:"",isFolder:true,isRoot:true,isDeleted:false,size:0,modifiedAt:nil,eTag:rootRecord.revision,cTag:rootRecord.revision,quickXorHash:nil)
        let item = RemoteDriveItem(id:"folder-id",parentID:"root",name:"folder",relativePath:"folder",isFolder:true,isRoot:false,isDeleted:false,size:0,modifiedAt:nil,eTag:"hint",cTag:"hint",quickXorHash:nil,availabilityPolicy:.cloudOnly)
        try await catalog.beginRefresh(copyCurrentSnapshot:false); try await catalog.ingestIntoStaging([rootItem,item])
        _ = try await catalog.commitRefresh(deltaLink: URL(string:"bindrive-rebuild://test")!, rootID:"root")
        try await catalog.prepareRebuildImport(.init(epoch:"epoch",sourceSHA256:sourceHash), items:[.init(id:"folder-id",path:"folder")])
        let fence = SyncWriterFence(directory: root); _ = try fence.transition(from:fence.transition(from:fence.state(),to:.quiescing),to:.kernel)
        let permit = try fence.acquire(.kernel)
        try await catalog.activateKernelCatalog(.init(scopeID:"scope",domainID:"domain",ledgerID:ledger.ledgerID),permit:permit)
        let endpoint = ObjectEndpoint(objects:[rootRecord],md5:"")
        let profile = NASServicePairingProfile(schema:1,scope:"scope",clientID:"client",serviceID:"service",host:"127.0.0.1",serverName:"fixture",port:9443,serverCertificate:Data(),clientCertificateSHA256:"unused",expiresAt:"unused")
        let session = try NASKernelSession(ledger:ledger,catalog:catalog,permit:permit,client:endpoint,profile:profile,captures:root,namespace:namespace,mayRun:{true})
        do { try await session.requireCleanupClear(paths:["unrelated"]);XCTFail("legacy plan without cleanup snapshot authorized writes") }
        catch { XCTAssertEqual(error as? KernelError,.notReady) }
        let requestID = "__fp/fs/fileID(\(inode))"
        let valid = try await session.resolveApprovedExistingDirectory(requestID:requestID,parentID:"root",expectedName:"folder",root:root)
        XCTAssertEqual(valid?.verifiedDirectoryFileID,inode)
        do {
            _ = try await session.reimportCallback(contents:nil,sourceURL:root.appendingPathComponent("folder"),sourceProof:try XCTUnwrap(valid),existingCandidateURL:nil,
                requestID:requestID,parentID:"root",name:"folder",isFolder:true,root:root,backingStoreIdentity:nil,allowMissingPlaceholderRemoval:false)
            XCTFail("legacy reimport proceeded without a cleanup snapshot")
        } catch { XCTAssertEqual(error as? KernelError,.notReady) }
        try await catalog.reserveRebuildNativeClaim(item, context: .init(epoch:"epoch",sourceSHA256:sourceHash),
            owner: .init(scopeID:"scope",domainID:"domain",ledgerID:ledger.ledgerID), permit: permit,
            requestID: requestID, rootIdentity: rootIdentity, localIdentity: localIdentity)
        let probe = DeferredBaselineProbe()
        try await session.drainReservedRebuildBaselines(root: root, prepare: { _ in try await probe.reject() })
        try await session.drainReservedRebuildBaselines(root: root, prepare: { _ in try await probe.reject() })
        try await session.drainReservedRebuildBaselines(root: root, prepare: { _ in try await probe.reject() })
        let attempts = await probe.calls
        XCTAssertEqual(attempts, 1, "a rejected remote baseline must back off across cursor wrap")
        let afterDeferred = try await catalog.unclaimedRebuildItemIDs([item.id])
        XCTAssertEqual(afterDeferred, [item.id], "baseline preparation cannot claim a native object")
        let wrongName = try await session.resolveApprovedExistingDirectory(requestID:requestID,parentID:"root",expectedName:"folder 2",root:root)
        XCTAssertNil(wrongName)
        try FileManager.default.moveItem(at:root.appendingPathComponent("folder"),to:root.appendingPathComponent("moved"))
        let moved = try await session.resolveApprovedExistingDirectory(requestID:requestID,parentID:"root",expectedName:"folder",root:root)
        XCTAssertNil(moved)
        let stillHidden = try await catalog.unclaimedRebuildItemIDs(["folder-id"]); XCTAssertEqual(stillHidden,["folder-id"])
    }

    func testNativeCallbackDoesNotOpenOrScanBackgroundDiscoveryIndex() throws {
        var reads = 0
        let skipped: Int? = try NASKernelSessionRole.nativeCallback.loadForBackground {
            reads += 1
            throw KernelError.notReady
        }
        XCTAssertNil(skipped); XCTAssertEqual(reads, 0)
        let loaded = NASKernelSessionRole.background.loadForBackground { reads += 1; return 42 }
        XCTAssertEqual(loaded, 42); XCTAssertEqual(reads, 1)
        XCTAssertThrowsError(try NASKernelSessionRole.background.loadForBackground { throw KernelError.notReady } as Int?)
    }

    func testRebuildProjectionRemainsHiddenAcrossRetryUntilNativeClaim() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try SyncKernelStore(url: root.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let catalog = try MetadataStore(databaseURL: root.appendingPathComponent("catalog.sqlite"))
        let remote = NASObjectObservation(path: "", kind: "directory", device: 1, inode: 1, size: 0, mtime_ns: 1, ctime_ns: 1, sha256: "", md5: "")
        let local = KernelBaselineObservation(domainID: "domain", rootIdentity: "root-identity", parentID: nil,
            local: .init(objectID: "root", path: "", kind: .directory, presence: .materialized, generation: "root-identity"))
        let request = NASBaselineImport(scope: "scope", client: "client", decision: "root", nativeID: "root", parent: "", localGeneration: "root-identity", localPresence: "materialized", localSHA256: "", evidenceDigest: try local.evidenceDigest(), expected: remote)
        let rootRecord = NASObjectRecord(id: request.remoteID, client: "client", native_id: "root", parent: "", revision: try request.requestDigest(), observation: remote, deleted: false)
        let baseline = KernelImportedBaseline(observation: local, request: request, receipt: .init(decision: request.decision, request_digest: try request.requestDigest(), object: rootRecord))
        try await ledger.prepareBaselineImport(.init(observation: local, request: request)); try await ledger.importBaseline(baseline)
        let rootItem = RemoteDriveItem(id: "root", parentID: nil, name: "NAS", relativePath: "", isFolder: true, isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: "old", cTag: "old", quickXorHash: nil)
        try await catalog.beginRefresh(copyCurrentSnapshot: false); try await catalog.ingestIntoStaging([rootItem])
        _ = try await catalog.commitRefresh(deltaLink: URL(string: "bindrive-rebuild://test")!, rootID: "root")
        let context = RebuildCatalogContext(epoch: "epoch", sourceSHA256: String(repeating: "a", count: 64))
        try await catalog.prepareRebuildImport(context, items: [])
        let fence = SyncWriterFence(directory: root); _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel), owner = await KernelCatalogOwner(scopeID: "scope", domainID: "domain", ledgerID: ledger.ledgerID)
        try await catalog.activateKernelCatalog(owner, permit: permit)
        _ = try await NASKernelObjectAdapter.publishBaseline(nativeID: "root", expected: rootItem, ledger: ledger, catalog: catalog, permit: permit)
        let sha = String(repeating: "c", count: 64), md5 = String(repeating: "d", count: 32)
        let payload = KernelNativePayload(id: "body", requestID: "observed", captureID: "capture", sha256: sha, md5: md5, byteCount: 3, origin: .localObservation)
        try await ledger.retainNativePayload(payload)
        let op = KernelOperation(id: "rebuild-local-test", objectID: "new", generation: "g1", action: .uploadNew, parentID: "root", name: "new", contentSHA256: sha, captureID: "capture", sourceNativeID: "native-source")
        _ = try await ledger.admitObjectMutation(op, clientID: "client", requestAlias: "observed", payloadID: payload.id, context: .init(relativePath: "new", byteCount: 3, md5: md5), expectedCurrentOperationID: nil)
        let leaseValue = try await ledger.claim(owner: "test", operationID: op.id), mutationValue = try await ledger.boundObjectMutation(operationID: op.id)
        let lease = try XCTUnwrap(leaseValue), mutation = try XCTUnwrap(mutationValue), digest = try mutation.requestDigest()
        let file = NASObjectObservation(path: "new", kind: "file", device: 1, inode: 2, size: 3, mtime_ns: 2, ctime_ns: 2, sha256: sha, md5: md5)
        let record = NASObjectRecord(id: mutation.object_id, client: mutation.client, native_id: mutation.native_id, parent: mutation.parent, revision: digest, observation: file, deleted: false)
        try await ledger.markSent(lease); try await ledger.confirmObjectMutation(lease, receipt: .init(operation: op.id, request_digest: digest, object: record))
        do {
            _ = try await NASKernelObjectAdapter.project(operationID: op.id, ledger: ledger, catalog: catalog, permit: permit, rebuildHidden: context,
                beforeAcknowledge: { _ in throw KernelError.notReady })
            XCTFail("projection unexpectedly acknowledged")
        } catch { XCTAssertEqual(error as? KernelError, .notReady) }
        let hidden = try await catalog.unclaimedRebuildItemIDs(["new"]), pending = try await ledger.objectState("new")
        XCTAssertEqual(hidden, ["new"]); XCTAssertTrue(pending?.pendingProjection == true)
        let reopenedCatalog = try MetadataStore(databaseURL: root.appendingPathComponent("catalog.sqlite"))
        let projected = try await NASKernelObjectAdapter.project(operationID: op.id, ledger: ledger, catalog: reopenedCatalog, permit: permit, rebuildHidden: context)
        let stillHidden = try await reopenedCatalog.unclaimedRebuildItemIDs(["new"])
        XCTAssertEqual(stillHidden, ["new"])
        try await reopenedCatalog.claimRebuildItem(projected, context: context, owner: owner, permit: permit, resident: true)
        let afterClaim = try await reopenedCatalog.unclaimedRebuildItemIDs(["new"])
        XCTAssertTrue(afterClaim.isEmpty)

        let vanishedPayload = KernelNativePayload(id: "gone-body", requestID: "observed-gone", captureID: "gone-capture",
            sha256: sha, md5: md5, byteCount: 3, origin: .localObservation)
        try await ledger.retainNativePayload(vanishedPayload)
        let vanished = KernelOperation(id: "rebuild-local-gone", objectID: "gone", generation: "g2", action: .uploadNew,
            parentID: "root", name: "gone", contentSHA256: sha, captureID: "gone-capture")
        _ = try await ledger.admitObjectMutation(vanished, clientID: "client", requestAlias: "observed-gone", payloadID: vanishedPayload.id,
            context: .init(relativePath: "gone", byteCount: 3, md5: md5), expectedCurrentOperationID: nil)
        let goneLeaseValue = try await ledger.claim(owner: "test", operationID: vanished.id)
        let goneRequestValue = try await ledger.boundObjectMutation(operationID: vanished.id)
        let goneLease = try XCTUnwrap(goneLeaseValue), goneRequest = try XCTUnwrap(goneRequestValue)
        let goneDigest = try goneRequest.requestDigest()
        let goneObservation = NASObjectObservation(path: "gone", kind: "file", device: 1, inode: 3, size: 3,
            mtime_ns: 3, ctime_ns: 3, sha256: sha, md5: md5)
        let goneRecord = NASObjectRecord(id: goneRequest.object_id, client: goneRequest.client, native_id: goneRequest.native_id,
            parent: goneRequest.parent, revision: goneDigest, observation: goneObservation, deleted: false)
        try await ledger.markSent(goneLease)
        try await ledger.confirmObjectMutation(goneLease, receipt: .init(operation: vanished.id, request_digest: goneDigest, object: goneRecord))
        let gate = MissingSourceProofGate()
        do {
            _ = try await NASKernelObjectAdapter.projectMissingRebuildSource(operationID: vanished.id, record: goneRecord,
                ledger: ledger, catalog: reopenedCatalog, permit: permit, context: context, owner: owner,
                verify: { try await gate.failAfterHiddenProjection() }, restore: { $0 })
            XCTFail("lost source proof published an item")
        } catch let error as KernelError { XCTAssertEqual(error, .conflict) }
        let hiddenGone = try await reopenedCatalog.unclaimedRebuildItemIDs(["gone"])
        XCTAssertEqual(hiddenGone, ["gone"])

        // Simulate process termination after visibility commits but before
        // the separate outbox ACK; a later user policy must win on replay.
        do {
            _ = try await NASKernelObjectAdapter.project(operationID: vanished.id, ledger: ledger, catalog: reopenedCatalog,
                permit: permit, rebuildHidden: context, beforeAcknowledge: { item in
                    let restored = try await reopenedCatalog.restoreRebuildCreatedPolicy(item, policy: .keepDownloaded,
                        rule: nil, context: context, owner: owner, permit: permit, resident: false)
                    try await reopenedCatalog.claimRebuildItem(restored, context: context, owner: owner, permit: permit, resident: false)
                    throw KernelError.busy
                })
            XCTFail("simulated interruption did not interrupt")
        } catch let error as KernelError { XCTAssertEqual(error, .busy) }
        try await reopenedCatalog.setUserAvailabilityPolicy(itemIDs: ["gone"], policy: .cloudOnly)
        let resumed = try await NASKernelObjectAdapter.projectMissingRebuildSource(operationID: vanished.id, record: goneRecord,
            ledger: ledger, catalog: reopenedCatalog, permit: permit, context: context, owner: owner,
            verify: { throw KernelError.conflict }, restore: { _ in throw KernelError.conflict })
        XCTAssertEqual(resumed.availabilityPolicy, .cloudOnly)
        let resumedState = try await ledger.objectState("gone")
        XCTAssertFalse(try XCTUnwrap(resumedState).pendingProjection)
        XCTAssertFalse(try XCTUnwrap(resumedState).systemConfirmed)
    }

    func testReimportNamespaceMetadataDoesNotReadBodyOrCreateContentBaseline() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let directory = NASObjectObservation(path:"",kind:"directory",device:1,inode:2,size:0,mtime_ns:1,ctime_ns:2,sha256:"",md5:"")
        let reference = NASObjectRecord(id:NASObjectWire.remoteID(scope:"scope",client:"client",nativeID:"root"),client:"client",native_id:"root",parent:"",revision:String(repeating:"a",count:64),observation:directory,deleted:false)
        let hint = "nas-observed-"+String(repeating:"b",count:64)
        let source:[String:String] = ["scope":"scope","domain":"domain","epoch":"epoch","rootID":"root","sourceNamespaceSHA256":String(repeating:"c",count:64)]
        try JSONEncoder().encode(source).write(to:root.appendingPathComponent("rebuild-source.json"))
        let sourceURL = root.appendingPathComponent("namespace.sqlite")
        FileManager.default.createFile(atPath:sourceURL.path,contents:Data(),attributes:[.posixPermissions:0o600])
        var handle: OpaquePointer?;XCTAssertEqual(sqlite3_open(sourceURL.path,&handle),SQLITE_OK)
        let raw = try XCTUnwrap(handle)
        func quote(_ data:Data) -> String { "'"+String(decoding:data,as:UTF8.self).replacingOccurrences(of:"'",with:"''")+"'" }
        let entry = NASInventoryEntry(name:"file",kind:"file",device:1,inode:3,size:6,mtime_ns:4,ctime_ns:5,links:1)
        let sql = """
          CREATE TABLE identity(slot INTEGER,epoch TEXT,scope TEXT);INSERT INTO identity VALUES(1,'epoch','scope');
          CREATE TABLE namespace(path TEXT,native_id TEXT,parent_path TEXT,kind TEXT,observation TEXT,version_hint TEXT,nas_reference TEXT);
          INSERT INTO namespace VALUES('','root',NULL,'directory',\(quote(try JSONEncoder().encode(directory))),'root-hint',\(quote(try JSONEncoder().encode(reference))));
          INSERT INTO namespace VALUES('file','file','','file',\(quote(try JSONEncoder().encode(entry))),'\(hint)',NULL);
          """
        XCTAssertEqual(sqlite3_exec(raw,sql,nil,nil,nil),SQLITE_OK);sqlite3_close(raw)
        let namespace = try PreparedNamespaceStore(directory:root,scope:"scope",domain:"domain",client:"client")
        let ledger = try SyncKernelStore(url:root.appendingPathComponent("ledger.sqlite"),scopeID:"scope",domainID:"domain",create:true)
        let catalog = try MetadataStore(databaseURL:root.appendingPathComponent("catalog.sqlite"))
        let parent = RemoteDriveItem(id:"root",parentID:nil,name:"NAS",relativePath:"",isFolder:true,isRoot:true,isDeleted:false,size:0,modifiedAt:nil,eTag:reference.revision,cTag:reference.revision,quickXorHash:nil)
        let file = RemoteDriveItem(id:"file",parentID:"root",name:"file",relativePath:"file",isFolder:false,isRoot:false,isDeleted:false,size:6,modifiedAt:nil,eTag:hint,cTag:hint,quickXorHash:nil)
        try await catalog.beginRefresh(copyCurrentSnapshot:false);try await catalog.ingestIntoStaging([parent,file])
        _ = try await catalog.commitRefresh(deltaLink:URL(string:"bindrive-rebuild://test")!,rootID:"root")
        let fence = SyncWriterFence(directory:root)
        _ = try fence.transition(from:fence.transition(from:fence.state(),to:.quiescing),to:.kernel)
        let permit = try fence.acquire(.kernel)
        let endpoint = ObjectEndpoint(objects:[reference],md5:"")
        await endpoint.installManifest(.init(path:"",directory:directory,entries:[entry],snapshot:""))
        let profile = NASServicePairingProfile(schema:1,scope:"scope",clientID:"client",serviceID:"service",host:"127.0.0.1",serverName:"fixture",port:9443,serverCertificate:Data(),clientCertificateSHA256:"unused",expiresAt:"unused")
        let session = try NASKernelSession(ledger:ledger,catalog:catalog,permit:permit,client:endpoint,profile:profile,captures:root,namespace:namespace)
        try await session.recognizePreparedReimportMetadata(file,parent:parent)
        let cachedRecognition = await endpoint.recognitionCounts()
        XCTAssertEqual(cachedRecognition.0, 0);XCTAssertEqual(cachedRecognition.1, 0)
        try await session.verifyReimportMetadata(file,parent:parent)
        try await session.verifyReimportMetadata(file,parent:parent,requireUniquePresentation:true)
        let version = try await ledger.objectVersion("file"), baseline = try await ledger.importedBaseline(objectID:"file")
        XCTAssertNil(version);XCTAssertNil(baseline)
        let competing = NASInventoryEntry(name:"FILE",kind:"file",device:1,inode:98,size:6,mtime_ns:4,ctime_ns:5,links:1)
        await endpoint.installManifest(.init(path:"",directory:directory,entries:[competing,entry],snapshot:""))
        do { try await session.verifyReimportMetadata(file,parent:parent,requireUniquePresentation:true);XCTFail("a second Finder-equivalent NAS name must remain held") } catch {}
        let changed = NASInventoryEntry(name:"file",kind:"file",device:1,inode:99,size:6,mtime_ns:4,ctime_ns:5,links:1)
        await endpoint.installManifest(.init(path:"",directory:directory,entries:[changed],snapshot:""))
        do { try await session.verifyReimportMetadata(file,parent:parent);XCTFail("replaced NAS file was recognized as the old namespace") } catch {}
        let counts = await endpoint.recognitionCounts();XCTAssertEqual(counts.0,4);XCTAssertEqual(counts.1,0)
        let mutations = await endpoint.counts();XCTAssertTrue(mutations.0.isEmpty)
    }

    func testSystemRecoveryAdoptsOnlyUnchangedRemoteIdentityWithoutWrites() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let directory = NASObjectObservation(path:"",kind:"directory",device:1,inode:2,size:0,mtime_ns:1,ctime_ns:2,sha256:"",md5:"")
        let reference = NASObjectRecord(id:NASObjectWire.remoteID(scope:"scope",client:"client",nativeID:"root"),client:"client",native_id:"root",parent:"",revision:String(repeating:"a",count:64),observation:directory,deleted:false)
        let hint = "nas-observed-"+String(repeating:"b",count:64)
        let source:[String:Any] = ["freshRemoteNamespace":true,"preserveResidencyRequired":false,"legacyJobsImported":0,"scope":"scope","domain":"domain","epoch":"epoch","rootID":"root","sourceNamespaceSHA256":String(repeating:"c",count:64)]
        try JSONSerialization.data(withJSONObject:source).write(to:root.appendingPathComponent("rebuild-source.json"))
        let sourceURL = root.appendingPathComponent("namespace.sqlite")
        FileManager.default.createFile(atPath:sourceURL.path,contents:Data(),attributes:[.posixPermissions:0o600])
        var handle: OpaquePointer?;XCTAssertEqual(sqlite3_open(sourceURL.path,&handle),SQLITE_OK)
        let raw = try XCTUnwrap(handle)
        func quote(_ data:Data) -> String { "'"+String(decoding:data,as:UTF8.self).replacingOccurrences(of:"'",with:"''")+"'" }
        let entry = NASInventoryEntry(name:"file",kind:"file",device:1,inode:3,size:6,mtime_ns:4,ctime_ns:5,links:1)
        let sql = """
          CREATE TABLE identity(slot INTEGER,epoch TEXT,scope TEXT);INSERT INTO identity VALUES(1,'epoch','scope');
          CREATE TABLE namespace(path TEXT,native_id TEXT,parent_path TEXT,kind TEXT,observation TEXT,version_hint TEXT,nas_reference TEXT);
          INSERT INTO namespace VALUES('','root',NULL,'directory',\(quote(try JSONEncoder().encode(directory))),'root-hint',\(quote(try JSONEncoder().encode(reference))));
          INSERT INTO namespace VALUES('file','file','','file',\(quote(try JSONEncoder().encode(entry))),'\(hint)',NULL);
          """
        XCTAssertEqual(sqlite3_exec(raw,sql,nil,nil,nil),SQLITE_OK);sqlite3_close(raw)
        let namespace = try PreparedNamespaceStore(directory:root,scope:"scope",domain:"domain",client:"client")
        let ledger = try SyncKernelStore(url:root.appendingPathComponent("ledger.sqlite"),scopeID:"scope",domainID:"domain",create:true)
        let catalog = try MetadataStore(databaseURL:root.appendingPathComponent("catalog.sqlite"))
        let parent = RemoteDriveItem(id:"root",parentID:nil,name:"NAS",relativePath:"",isFolder:true,isRoot:true,isDeleted:false,size:0,modifiedAt:nil,eTag:reference.revision,cTag:reference.revision,quickXorHash:nil)
        let file = RemoteDriveItem(id:"file",parentID:"root",name:"file",relativePath:"file",isFolder:false,isRoot:false,isDeleted:false,size:6,modifiedAt:nil,eTag:hint,cTag:hint,quickXorHash:nil)
        try await catalog.beginRefresh(copyCurrentSnapshot:false);try await catalog.ingestIntoStaging([parent,file])
        _ = try await catalog.commitRefresh(deltaLink:URL(string:"bindrive-rebuild://test")!,rootID:"root")
        let fence = SyncWriterFence(directory:root)
        _ = try fence.transition(from:fence.transition(from:fence.state(),to:.quiescing),to:.kernel)
        let permit = try fence.acquire(.kernel)
        let endpoint = ObjectEndpoint(objects:[reference],md5:"")
        await endpoint.installManifest(.init(path:"",directory:directory,entries:[entry],snapshot:""))
        let profile = NASServicePairingProfile(schema:1,scope:"scope",clientID:"client",serviceID:"service",host:"127.0.0.1",serverName:"fixture",port:9443,serverCertificate:Data(),clientCertificateSHA256:"unused",expiresAt:"unused")
        let session = try NASKernelSession(ledger:ledger,catalog:catalog,permit:permit,client:endpoint,profile:profile,captures:root,namespace:namespace)
        let recovered = try await session.verifiedSystemRecoveryItem(parentID:"root",name:"file",isFolder:false)
        XCTAssertEqual(recovered, file)
        let absent = try await session.verifiedSystemRecoveryItem(parentID:"root",name:"missing",isFolder:false)
        XCTAssertNil(absent)
        do { _ = try await session.verifiedSystemRecoveryItem(parentID:"root",name:"file",isFolder:true); XCTFail("type mismatch adopted") } catch {}
        let version = try await ledger.objectVersion("file"), baseline = try await ledger.importedBaseline(objectID:"file")
        XCTAssertNil(version);XCTAssertNil(baseline)
        let competing = NASInventoryEntry(name:"FILE",kind:"file",device:1,inode:98,size:6,mtime_ns:4,ctime_ns:5,links:1)
        await endpoint.installManifest(.init(path:"",directory:directory,entries:[competing,entry],snapshot:""))
        do { _ = try await session.verifiedSystemRecoveryItem(parentID:"root",name:"file",isFolder:false);XCTFail("a second Finder-equivalent NAS name must remain held") } catch {}
        let changed = NASInventoryEntry(name:"file",kind:"file",device:1,inode:99,size:6,mtime_ns:4,ctime_ns:5,links:1)
        await endpoint.installManifest(.init(path:"",directory:directory,entries:[changed],snapshot:""))
        do { _ = try await session.verifiedSystemRecoveryItem(parentID:"root",name:"file",isFolder:false);XCTFail("replaced NAS file was recognized as the old namespace") } catch {}
        let counts = await endpoint.recognitionCounts();XCTAssertEqual(counts.0,3);XCTAssertEqual(counts.1,0)
        let mutations = await endpoint.counts();XCTAssertTrue(mutations.0.isEmpty)
    }

    func testNamespaceContentVersionRemainsStableWhenHashIsLearnedAndFileMoves() throws {
        let hint = "nas-observed-" + String(repeating: "c", count: 64)
        let owner = KernelCatalogOwner(scopeID: "scope", domainID: "domain", ledgerID: UUID().uuidString)
        func version(path: String, sha: String, operation: String?) -> KernelObjectVersion {
            let observation = NASObjectObservation(path: path, kind: "file", device: 1, inode: 2, size: 3, mtime_ns: 3, ctime_ns: 4,
                sha256: sha, md5: String(repeating: "b", count: 32))
            return .init(record: .init(id: NASObjectWire.remoteID(scope: "scope", client: "client", nativeID: "file"), client: "client", native_id: "file", parent: "remote-root",
                revision: String(repeating: "e", count: 64), observation: observation, deleted: false), parentID: "root", localGeneration: operation ?? "namespace:" + hint, operationID: operation)
        }
        let sha = String(repeating: "a", count: 64)
        let imported = NASKernelObjectAdapter.catalogState(version: version(path: "file", sha: sha, operation: nil), owner: owner, sequence: 0,
            previous: nil, namespaceContentTag: hint)
        XCTAssertEqual(imported.item.cTag, hint); XCTAssertEqual(imported.sha256, sha)
        let moved = NASKernelObjectAdapter.catalogState(version: version(path: "renamed", sha: sha, operation: "move"), owner: owner, sequence: 1,
            previous: imported.item, previousVerifiedState: imported)
        XCTAssertEqual(moved.item.cTag, hint)
        let pinned = try KernelDownloadContent(state: imported, requested: imported.item)
        XCTAssertNoThrow(try pinned.validate(moved))
        XCTAssertNoThrow(try pinned.validate(version(path: "another-parent/renamed", sha: sha, operation: "move").record))
        XCTAssertNoThrow(try KernelDownloadContent(state: moved, requested: imported.item))
        let changed = String(repeating: "d", count: 64)
        let edited = NASKernelObjectAdapter.catalogState(version: version(path: "renamed", sha: changed, operation: "edit"), owner: owner, sequence: 2,
            previous: moved.item, previousVerifiedState: moved)
        XCTAssertEqual(edited.item.cTag, changed)
        XCTAssertThrowsError(try pinned.validate(edited))
        XCTAssertThrowsError(try pinned.validate(version(path: "renamed", sha: changed, operation: "edit").record))
        XCTAssertThrowsError(try KernelDownloadContent(state: edited, requested: imported.item))
        let replacement = KernelCatalogObject(owner: owner, sequence: 0, operationID: nil,
            generation: "replacement", remoteID: "different-object", sha256: sha, item: moved.item)
        XCTAssertThrowsError(try pinned.validate(replacement))
        let wrongOwner = KernelCatalogObject(owner: .init(scopeID: "other-disk", domainID: "domain", ledgerID: owner.ledgerID),
            sequence: 0, operationID: nil, generation: "g", remoteID: imported.remoteID, sha256: sha, item: moved.item)
        XCTAssertThrowsError(try pinned.validate(wrongOwner))
        let originalRecord = version(path: "file", sha: sha, operation: nil).record
        let tombstone = NASObjectRecord(id: originalRecord.id, client: originalRecord.client, native_id: originalRecord.native_id,
            parent: originalRecord.parent, revision: originalRecord.revision, observation: originalRecord.observation, deleted: true)
        XCTAssertThrowsError(try pinned.validate(tombstone))
        let unverified = NASKernelObjectAdapter.catalogState(version: version(path: "renamed", sha: sha, operation: "move"), owner: owner, sequence: 1, previous: imported.item)
        XCTAssertEqual(unverified.item.cTag, sha, "an unverified row alone must not bind an opaque version to content")
    }
    func testCombinedMoveAndContentResumesOriginalIntentAfterLostReplyAndReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("kernel.sqlite")
        let ledger = try SyncKernelStore(url: ledgerURL, scopeID: "scope", domainID: "domain", create: true)
        let catalog = try MetadataStore(databaseURL: root.appendingPathComponent("catalog.sqlite"))
        var baselines = [KernelImportedBaseline](), rows = [RemoteDriveItem]()
        for (id, path) in [("root", ""), ("file", "old")] {
            let folder = path.isEmpty
            let observation = NASObjectObservation(path: path, kind: folder ? "directory" : "file", device: 1, inode: folder ? 1 : 2,
                size: folder ? 0 : 3, mtime_ns: 1, ctime_ns: 2, sha256: folder ? "" : String(repeating: "a", count: 64), md5: folder ? "" : String(repeating: "b", count: 32))
            let local = KernelBaselineObservation(domainID: "domain", rootIdentity: "root-inode", parentID: folder ? nil : "root",
                local: .init(objectID: id, path: path, kind: folder ? .directory : .file, presence: folder ? .materialized : .placeholder, generation: "g1"))
            let request = NASBaselineImport(scope: "scope", client: "client", decision: "import-" + id, nativeID: id, parent: baselines.first?.receipt.object.id ?? "",
                localGeneration: "g1", localPresence: folder ? "materialized" : "placeholder", localSHA256: "", evidenceDigest: try local.evidenceDigest(), expected: observation)
            let record = NASObjectRecord(id: request.remoteID, client: "client", native_id: id, parent: request.parent,
                revision: try request.requestDigest(), observation: observation, deleted: false)
            let baseline = KernelImportedBaseline(observation: local, request: request,
                receipt: .init(decision: request.decision, request_digest: try request.requestDigest(), object: record))
            try await ledger.prepareBaselineImport(.init(observation: local, request: request)); try await ledger.importBaseline(baseline); baselines.append(baseline)
            rows.append(.init(id: id, parentID: folder ? nil : "root", name: folder ? "NAS" : path, relativePath: path, isFolder: folder,
                isRoot: folder, isDeleted: false, size: observation.size, modifiedAt: nil, eTag: "legacy", cTag: "legacy", quickXorHash: nil))
        }
        try await catalog.beginRefresh(copyCurrentSnapshot: false); try await catalog.ingestIntoStaging(rows)
        _ = try await catalog.commitRefresh(deltaLink: URL(string: "https://example.test/")!, rootID: "root")
        let fence = SyncWriterFence(directory: root)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel)
        try await catalog.activateKernelCatalog(.init(scopeID: "scope", domainID: "domain", ledgerID: ledger.ledgerID), permit: permit)
        for row in rows where row.isRoot { _ = try await NASKernelObjectAdapter.publishBaseline(nativeID: row.id, expected: row, ledger: ledger, catalog: catalog, permit: permit) }
        let bytes = Data("new-body".utf8)
        try bytes.write(to: root.appendingPathComponent("body"))
        let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), md5 = Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let payload = KernelNativePayload(id: "body", requestID: "callback", captureID: "body", sha256: sha, md5: md5, byteCount: Int64(bytes.count), origin: .localObservation)
        try await ledger.retainNativePayload(payload)
        let baseToken = Data("legacy".utf8).base64EncodedString()
        let key = try KernelNativeChange.requestKey(nativeID: "file", baseToken: baseToken, action: "modify", parentID: "root", name: "renamed", sha256: sha)
        let original = try await ledger.objectVersion("file")!
        let change = KernelNativeChange(id: "change", key: key, baseToken: baseToken, action: "modify", generation: "g2", rootIdentity: "root-inode",
            original: original, parentID: "root", name: "renamed", relativePath: "renamed", payloadID: "body")
        try await ledger.prepareNativeChange(change)
        let moveIntent = try await ledger.nativeChange(operationID: change.moveID)
        let contentIntent = try await ledger.nativeChange(operationID: change.contentID)
        XCTAssertEqual(moveIntent, change); XCTAssertEqual(contentIntent, change)
        let endpoint = ObjectEndpoint(objects: baselines.map { $0.receipt.object }, md5: md5)
        let profile = NASServicePairingProfile(schema: 1, scope: "scope", clientID: "client", serviceID: "service", host: "127.0.0.1",
            serverName: "fixture", port: 9443, serverCertificate: Data(), clientCertificateSHA256: "unused", expiresAt: "unused")
        let unpublished = try await catalog.kernelObject(itemID: "file"); XCTAssertNil(unpublished)
        let beforePublicationRestart = try SyncKernelStore(url: ledgerURL, scopeID: "scope", domainID: "domain")
        var session = try NASKernelSession(ledger: beforePublicationRestart, catalog: catalog, permit: permit, client: endpoint, profile: profile, captures: root, mayRun: { true })
        do { _ = try await session.resumeNativeChange(change); XCTFail("lost move reply") } catch let error as URLError { XCTAssertEqual(error.code, .networkConnectionLost) }
        let interim = try await catalog.item(id: "file"); XCTAssertEqual(interim?.relativePath, "old")
        let bodyPending = try await ledger.operation(change.contentID); XCTAssertNil(bodyPending)
        let reopened = try SyncKernelStore(url: ledgerURL, scopeID: "scope", domainID: "domain")
        try await reopened.deferRetry(operationID: change.moveID, now: Date(timeIntervalSince1970: 0))
        session = try NASKernelSession(ledger: reopened, catalog: catalog, permit: permit, client: endpoint, profile: profile, captures: root, mayRun: { true })
        try await session.drain(committed: { _ in })
        let completed = try await catalog.item(id: "file"), version = try await reopened.objectVersion("file")
        let recoveredIntent = try await reopened.nativeChange(operationID: change.moveID)
        XCTAssertEqual(recoveredIntent?.original.record.observation.path, "old")
        XCTAssertEqual(completed?.relativePath, "renamed"); XCTAssertEqual(version?.record.observation.sha256, sha)
        let collision = try await session.confirmedCreationCollision(requestID: "another-request", parentID: "root", name: "renamed")
        let sameObject = try await session.confirmedCreationCollision(requestID: "file", parentID: "root", name: "renamed")
        let oldPath = try await session.confirmedCreationCollision(requestID: "another-request", parentID: "root", name: "old")
        XCTAssertEqual(collision?.id, "file")
        XCTAssertNil(sameObject)
        XCTAssertNil(oldPath)
        let pending = try await reopened.pendingNativeChanges(); XCTAssertTrue(pending.isEmpty)
        let replayed = try await session.resumeNativeChange(change); XCTAssertEqual(replayed.eTag, completed?.eTag)
        let counts = await endpoint.counts(); XCTAssertEqual(counts.0, ["move", "replace"]); XCTAssertEqual(counts.1, ["move"])
        do { _ = try await reopened.prepareNativeResponse(payloadID: "body", objectID: "file", observedGeneration: "g2"); XCTFail("local observation became native acknowledgement") }
        catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let callback = KernelNativePayload(id: "callback-body", requestID: "real-callback", captureID: "callback-body", sha256: sha, md5: md5, byteCount: Int64(bytes.count))
        try bytes.write(to: root.appendingPathComponent(callback.captureID)); try await reopened.retainNativePayload(callback)
        do { try await reopened.attachNativeChangeCallback(change, payloadID: callback.id, observedGeneration: "g3"); XCTFail("newer generation adopted") }
        catch { XCTAssertEqual(error as? KernelError, .conflict) }
        try await reopened.attachNativeChangeCallback(change, payloadID: callback.id, observedGeneration: "g2")
        let ready = try await reopened.prepareNativeResponse(payloadID: callback.id, objectID: "file", observedGeneration: "g2")
        XCTAssertEqual(ready.revision, completed?.eTag)
        let captures = try await reopened.retainedCaptureIDs(); XCTAssertTrue(captures.contains("body")); XCTAssertTrue(captures.contains("callback-body"))
        // A callback carrying an old location but the same content version
        // resolves by object ID, survives a connection loss, and returns the
        // canonical current metadata without creating another object.
        let currentForDownload = try XCTUnwrap(completed)
        let oldLocation = RemoteDriveItem(id: currentForDownload.id, parentID: "root", name: "old", relativePath: "old",
            isFolder: false, isRoot: false, isDeleted: false, size: currentForDownload.size, modifiedAt: nil,
            eTag: "outdated-metadata", cTag: currentForDownload.cTag, quickXorHash: nil)
        await endpoint.configureDownload(bytes)
        let downloaded = root.appendingPathComponent("downloaded")
        do { _ = try await session.downloadResponse(oldLocation, to: downloaded); XCTFail("network loss hidden") }
        catch let error as URLError { XCTAssertEqual(error.code, .networkConnectionLost) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloaded.path))
        let downloadedResponse = try await session.downloadResponse(oldLocation, to: downloaded)
        XCTAssertEqual(downloadedResponse.item.relativePath, "renamed")
        XCTAssertEqual(downloadedResponse.item.id, "file")
        XCTAssertEqual(try Data(contentsOf: downloaded), bytes)
        // Transient NASServiceError.retry (e.g. brief tunnel/503 hiccup) recovers within downloadResponse.
        try FileManager.default.removeItem(at: downloaded)
        await endpoint.configureDownload(bytes, transientRetries: 1, loseFirst: false)
        let retriedResponse = try await session.downloadResponse(oldLocation, to: downloaded)
        XCTAssertEqual(retriedResponse.item.id, "file")
        XCTAssertEqual(try Data(contentsOf: downloaded), bytes)
        let retryAttempts = await endpoint.downloadAttempts
        XCTAssertEqual(retryAttempts, 2)
        let afterDownloads = await endpoint.counts()
        XCTAssertEqual(afterDownloads.0, counts.0, "download retry must not submit any mutation")
        let beforeDeletion = try await session.committedDeletion(nativeID: "file")
        XCTAssertNil(beforeDeletion)
        let currentVersion = try await reopened.objectVersion("file")
        let deletion = KernelOperation(id:"delete-file",objectID:"file",generation:"delete-generation",action:.deleteRemote,
            parentID:"root",name:"renamed",expectedRemoteRevision:try XCTUnwrap(currentVersion).record.revision)
        _ = try await reopened.admitObjectMutation(deletion,clientID:"client",requestAlias:"delete-file",
            context:.init(relativePath:"renamed",byteCount:Int64(bytes.count),md5:md5),expectedCurrentOperationID:change.contentID)
        let claimedDeletion = try await reopened.claim(owner:"delete-owner",operationID:deletion.id)
        try await NASObjectExecution.run(try XCTUnwrap(claimedDeletion),store:reopened,protectedBody:nil,transport:endpoint,checkWriterFence:{})
        do { _ = try await session.committedDeletion(nativeID:"file");XCTFail("unpublished deletion acknowledged") }
        catch { XCTAssertEqual(error as? KernelError,.notReady) }
        do {
            _ = try await NASKernelObjectAdapter.project(operationID:deletion.id,ledger:reopened,catalog:catalog,permit:permit,
                beforeAcknowledge: { _ in throw KernelError.notReady })
            XCTFail("projection acknowledged before dependent work")
        } catch { XCTAssertEqual(error as? KernelError, .notReady) }
        let stillPending = try await reopened.objectState("file")
        XCTAssertTrue(stillPending?.pendingProjection == true)
        _ = try await NASKernelObjectAdapter.project(operationID:deletion.id,ledger:reopened,catalog:catalog,permit:permit)
        let terminal = try await session.committedDeletion(nativeID:"file"),unknown = try await session.committedDeletion(nativeID:"missing")
        XCTAssertTrue(terminal?.isDeleted == true);XCTAssertNil(unknown)
        // A migration cleanup hold must also fence a previously committed
        // tombstone, otherwise Finder could be told an unresolved deletion
        // succeeded merely because a legacy receipt exists.
        let prepared = root.appendingPathComponent("held-namespace")
        try FileManager.default.createDirectory(at:prepared,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let holds = [["path":"renamed","kind":"file","decision":"remove_confirmed_duplicate","systemState":"system_outcome_unknown"]]
        let holdData = try JSONSerialization.data(withJSONObject:holds,options:[.sortedKeys])
        let holdSHA = SHA256.hash(data:holdData).map{String(format:"%02x",$0)}.joined()
        let sourceHash = String(repeating:"a",count:64), namespaceHash = String(repeating:"b",count:64)
        let source:[String:Any] = ["scope":"scope","domain":"domain","epoch":"epoch","rootID":"root",
            "sourceNamespaceSHA256":namespaceHash,"preserveResidencyRequired":true,"sourceReconciliationSHA256":sourceHash,"rootIdentity":"root-inode",
            "cleanupHoldCount":1,"cleanupHoldSHA256":holdSHA]
        try JSONSerialization.data(withJSONObject:source).write(to:prepared.appendingPathComponent("rebuild-source.json"))
        func sqlQuote(_ data:Data)->String { "'" + String(decoding:data,as:UTF8.self).replacingOccurrences(of:"'",with:"''") + "'" }
        func writeDB(_ name:String,_ sql:String)throws {
            let url=prepared.appendingPathComponent(name);FileManager.default.createFile(atPath:url.path,contents:Data(),attributes:[.posixPermissions:0o600])
            var raw:OpaquePointer?;XCTAssertEqual(sqlite3_open(url.path,&raw),SQLITE_OK);let db=try XCTUnwrap(raw)
            defer{sqlite3_close(db)};XCTAssertEqual(sqlite3_exec(db,sql,nil,nil,nil),SQLITE_OK)
        }
        let rootReference = try JSONEncoder().encode(baselines[0].receipt.object)
        try writeDB("namespace.sqlite", """
            CREATE TABLE identity(slot INTEGER,epoch TEXT,scope TEXT); INSERT INTO identity VALUES(1,'epoch','scope');
            CREATE TABLE namespace(path TEXT,native_id TEXT,nas_reference TEXT);
            INSERT INTO namespace VALUES('','root',\(sqlQuote(rootReference)));
            """)
        let manifest:[String:Any] = ["rootIdentity":"root-inode","NASScope":"scope","preserveResidencyRequired":true,
            "executableOperations":0,"legacyJobsImported":0,"cleanupHoldCount":1,"cleanupHoldSHA256":holdSHA]
        try writeDB("reconciliation.sqlite", """
            CREATE TABLE manifest(slot INTEGER,payload TEXT); INSERT INTO manifest VALUES(1,\(sqlQuote(try JSONSerialization.data(withJSONObject:manifest))));
            CREATE TABLE cleanup_hold_snapshot(slot INTEGER,payload TEXT); INSERT INTO cleanup_hold_snapshot VALUES(1,\(sqlQuote(holdData)));
            """)
        let heldNamespace = try PreparedNamespaceStore(directory:prepared,scope:"scope",domain:"domain",client:"client")
        let heldSession = try NASKernelSession(ledger:reopened,catalog:catalog,permit:permit,client:endpoint,profile:profile,captures:root,namespace:heldNamespace,mayRun:{true})
        do { _ = try await heldSession.committedDeletion(nativeID:"file");XCTFail("held deletion acknowledged") }
        catch { XCTAssertEqual(error as? KernelError,.notReady) }
        let removedRow = try await catalog.item(id:"file");XCTAssertNil(removedRow)
        let replay = try await session.delete(nativeID:"file",baseToken:"old-system-base",matchesCurrentVersion:false,recursive:false,root:root)
        XCTAssertTrue(replay.isDeleted)
        let finalCounts = await endpoint.counts();XCTAssertEqual(finalCounts.0,["move","replace","delete"])
        let visibleRoot = root.appendingPathComponent("visible-root")
        try FileManager.default.createDirectory(at:visibleRoot,withIntermediateDirectories:false)
        let staleImport = try await session.finishDeletedReimport(contents:nil,requestID:"stale-create",nativeID:"file",path:"renamed",isFolder:false,root:visibleRoot)
        XCTAssertTrue(staleImport)
        let stagedImport = try await session.finishDeletedReimport(contents:root.appendingPathComponent("body"),requestID:"stale-body",nativeID:"file",path:"renamed",isFolder:false,root:visibleRoot)
        XCTAssertTrue(stagedImport)
        let differentBody = root.appendingPathComponent("newer-edit");try Data("newer unsaved edit".utf8).write(to:differentBody)
        do { _ = try await session.finishDeletedReimport(contents:differentBody,requestID:"newer-edit",nativeID:"file",path:"renamed",isFolder:false,root:visibleRoot);XCTFail("newer staged edit discarded") }
        catch { XCTAssertEqual(error as? KernelError,.conflict) }
        try bytes.write(to:visibleRoot.appendingPathComponent("renamed"))
        let stillPresent = try await session.finishDeletedReimport(contents:nil,requestID:"new-file-at-path",nativeID:"file",path:"renamed",isFolder:false,root:visibleRoot)
        XCTAssertFalse(stillPresent)
    }
}

extension NASKernelObjectSessionTests {
    func testRemoteEditAndMoveUseUnifiedProjectionAndReplayAfterCatalogCommit() async throws {
        let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let ledgerURL = rootURL.appendingPathComponent("kernel.sqlite")
        let ledger = try SyncKernelStore(url: ledgerURL, scopeID: "scope", domainID: "domain", create: true)
        let catalog = try MetadataStore(databaseURL: rootURL.appendingPathComponent("catalog.sqlite"))
        var baselines: [KernelImportedBaseline] = [], rows: [RemoteDriveItem] = []
        for (id, path, parentID) in [("root", "", ""), ("dir", "dir", "root"), ("file", "dir/file.pkgf", "dir")] {
            let folder = id != "file", hash = String(repeating: "a", count: 64), md5 = String(repeating: "b", count: 32)
            let observation = NASObjectObservation(path: path, kind: folder ? "directory" : "file", device: 1, inode: UInt64(baselines.count + 1), size: folder ? 0 : 3,
                mtime_ns: 1, ctime_ns: 2, sha256: folder ? "" : hash, md5: folder ? "" : md5, physical_id: String(repeating: String(baselines.count + 1), count: 64))
            let local = KernelBaselineObservation(domainID: "domain", rootIdentity: "native-root", parentID: parentID.isEmpty ? nil : parentID,
                local: .init(objectID: id, path: path, kind: folder ? .directory : .file, presence: .placeholder, generation: "g1"))
            let parent = baselines.first(where: { $0.request.native_id == parentID })?.receipt.object.id ?? ""
            let request = NASBaselineImport(scope: "scope", client: "client", decision: "baseline-" + id, nativeID: id, parent: parent,
                localGeneration: "g1", localPresence: "placeholder", localSHA256: "", evidenceDigest: try local.evidenceDigest(), expected: observation)
            let record = NASObjectRecord(id: request.remoteID, client: "client", native_id: id, parent: parent, revision: try request.requestDigest(), observation: observation, deleted: false)
            let baseline = KernelImportedBaseline(observation: local, request: request, receipt: .init(decision: request.decision, request_digest: try request.requestDigest(), object: record))
            try await ledger.prepareBaselineImport(.init(observation: local, request: request)); try await ledger.importBaseline(baseline); baselines.append(baseline)
            rows.append(.init(id: id, parentID: parentID.isEmpty ? nil : parentID, name: path.isEmpty ? "NAS" : (path as NSString).lastPathComponent,
                relativePath: path, isFolder: folder, isRoot: path.isEmpty, isDeleted: false, size: observation.size, modifiedAt: nil,
                eTag: "legacy", cTag: "legacy", quickXorHash: nil, availabilityPolicy: .keepDownloaded))
        }
        try await catalog.beginRefresh(copyCurrentSnapshot: false); try await catalog.ingestIntoStaging(rows)
        _ = try await catalog.commitRefresh(deltaLink: URL(string: "https://example.test")!, rootID: "root")
        let fence = SyncWriterFence(directory: rootURL.appendingPathComponent("fence"))
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel)
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        try await catalog.activateKernelCatalog(owner, permit: permit)
        for row in rows { _ = try await NASKernelObjectAdapter.publishBaseline(nativeID: row.id, expected: row, ledger: ledger, catalog: catalog, permit: permit) }
        func proof(_ record: NASObjectRecord, head: String? = nil) -> KernelRemoteLocalEvidence {
            .init(domainID: "domain", rootIdentity: "native-root", nativeID: record.native_id, path: record.observation.path, generation: "g1", presence: .placeholder,
                kind: record.observation.kind == "file" ? .file : .directory, protectedPayloadID: nil, expectedCurrentOperationID: head)
        }
        let file = baselines[2].receipt.object, dir = baselines[1].receipt.object
        let edited = NASObjectObservation(path: file.observation.path, kind: "file", device: 1, inode: file.observation.inode, size: 4,
            mtime_ns: 3, ctime_ns: 4, sha256: String(repeating: "c", count: 64), md5: String(repeating: "d", count: 32), physical_id: file.observation.physical_id)
        let request = NASObjectRefresh(scope: "scope", client: "client", operation: "external-edit", objectID: file.id, expectedRevision: file.revision, parent: file.parent, expected: edited)
        let current = NASObjectRecord(id: file.id, client: file.client, native_id: file.native_id, parent: file.parent, revision: try request.requestDigest(), observation: edited, deleted: false)
        let event = NASObjectRefreshReceipt(sequence: 1, request: request, request_digest: try request.requestDigest(), before: [file], after: [current])
        try await ledger.receiveRemoteChanges(.init(after: 0, next: 1, events: [event]), clientID: "client", limit: 1)
        let operations = try await ledger.admitRemoteChange(event, local: [proof(file)])
        let publicationValue = try await ledger.publication(operationID: operations[0])
        let publication = try XCTUnwrap(publicationValue)
        // Commit catalog but leave outbox undelivered, simulating the crash gap.
        let state = NASKernelObjectAdapter.catalogState(version: .init(record: current, parentID: "dir", localGeneration: "g1", operationID: operations[0]),
            owner: owner, sequence: publication.projection.sequence, previous: rows[2])
        _ = try await catalog.applyKernelObject(state, expectedRevision: file.revision, permit: permit)
        let reopened = try SyncKernelStore(url: ledgerURL, scopeID: "scope", domainID: "domain")
        let published = try await NASKernelObjectAdapter.projectRemote(operationID: operations[0], ledger: reopened, catalog: catalog, permit: permit)
        XCTAssertEqual(published.cTag, edited.sha256); XCTAssertEqual(published.eTag, current.revision)
        XCTAssertEqual(published.availabilityPolicy, .keepDownloaded); XCTAssertEqual(published.fileProviderRelativePath, "dir/file.pkgf.tar")
        let oldDir = dir.observation
        let moved = NASObjectObservation(path: "moved", kind: "directory", device: oldDir.device, inode: oldDir.inode, size: 0,
            mtime_ns: 5, ctime_ns: 6, sha256: "", md5: "", physical_id: oldDir.physical_id)
        let move = NASObjectRefresh(scope: "scope", client: "client", operation: "external-move", objectID: dir.id, expectedRevision: dir.revision, parent: dir.parent, expected: moved)
        let digest = try move.requestDigest(), before = [dir, current].sorted { $0.id < $1.id }
        let after = try before.map { old -> NASObjectRecord in
            if old.id == dir.id { return .init(id: old.id, client: old.client, native_id: old.native_id, parent: old.parent, revision: digest, observation: moved, deleted: false) }
            let relocated = old.relocating(path: "moved/file.pkgf")
            let revision = KernelEncoding.hash(try NASObjectWire.join([("refresh", NASObjectWire.value(digest)), ("object", NASObjectWire.value(old.id)), ("observation", relocated.observation.wire())]))
            return relocated.relocating(path: relocated.observation.path, revision: revision)
        }
        let moveEvent = NASObjectRefreshReceipt(sequence: 2, request: move, request_digest: digest, before: before, after: after)
        try await reopened.receiveRemoteChanges(.init(after: 1, next: 2, events: [moveEvent]), clientID: "client", limit: 1)
        let moveIDs = try await reopened.admitRemoteChange(moveEvent, local: [proof(dir), proof(current, head: operations[0])])
        for id in moveIDs { _ = try await NASKernelObjectAdapter.projectRemote(operationID: id, ledger: reopened, catalog: catalog, permit: permit) }
        let relocatedValue = try await catalog.item(id: "file"), relocated = try XCTUnwrap(relocatedValue)
        XCTAssertEqual(relocated.relativePath, "moved/file.pkgf"); XCTAssertEqual(relocated.fileProviderRelativePath, "moved/file.pkgf.tar")
        XCTAssertEqual(relocated.cTag, published.cTag); XCTAssertNotEqual(relocated.eTag, published.eTag)
        let stale = try await NASKernelObjectAdapter.projectRemote(operationID: operations[0], ledger: reopened, catalog: catalog, permit: permit)
        XCTAssertEqual(stale, relocated)
        let pending = try await reopened.pendingProjections(); XCTAssertTrue(pending.isEmpty)
        let native = try await reopened.objectState("file"); XCTAssertFalse(native!.systemConfirmed)
    }

    func testReclaimCommittedCapturesRemovesAgedCommittedAndPreservesYoungUnboundAndSymlinks() async throws {
        let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let ledger = try SyncKernelStore(url: rootURL.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let captures = rootURL.appendingPathComponent("Captures", isDirectory: true)
        try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fence = SyncWriterFence(directory: rootURL.appendingPathComponent("fence"))
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel)

        let sha = String(repeating: "a", count: 64)
        func writeCapture(_ name: String, content: String, ageSeconds: TimeInterval) throws {
            let fileURL = captures.appendingPathComponent(name)
            try Data(content.utf8).write(to: fileURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o600, .modificationDate: Date().addingTimeInterval(-ageSeconds)], ofItemAtPath: fileURL.path)
            let sidecarURL = captures.appendingPathComponent(name + ".json")
            try Data("{}".utf8).write(to: sidecarURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o600, .modificationDate: Date().addingTimeInterval(-ageSeconds)], ofItemAtPath: sidecarURL.path)
        }
        func commitDelivered(opID: String, objectID: String, captureID: String) async throws {
            try await ledger.registerConfirmedParent(objectID: "root", revision: "root-r1")
            let op = KernelOperation(id: opID, objectID: objectID, generation: "g1", action: .uploadNew,
                parentID: "root", name: objectID, contentSHA256: sha, captureID: captureID)
            try await ledger.enqueue(op, requestAlias: "alias-" + opID)
            let claimed = try await ledger.claim(owner: "w1", operationID: opID)
            let lease = try XCTUnwrap(claimed)
            try await ledger.markSent(lease)
            let digest = try await ledger.requestDigest(op)
            try await ledger.confirmRemote(lease, evidence: .init(operationID: opID, requestDigest: digest, remoteID: "r-" + objectID, revision: "rev-1", contentSHA256: sha))
            let pending = try await ledger.pendingProjections()
            let row = try XCTUnwrap(pending.first(where: { $0.operation.id == opID }))
            try await ledger.acknowledgeProjection(sequence: row.sequence, operationID: opID)
        }

        // 1. Aged committed capture -> should be reclaimed
        try writeCapture("cap-aged", content: "aged-committed-body", ageSeconds: 10 * 86_400)
        try await commitDelivered(opID: "op-aged", objectID: "obj-aged", captureID: "cap-aged")

        // 2. Young committed capture (1 hour old) -> must be preserved
        try writeCapture("cap-young", content: "young-committed-body", ageSeconds: 3_600)
        try await commitDelivered(opID: "op-young", objectID: "obj-young", captureID: "cap-young")

        // 3. Aged uncommitted capture -> must be preserved
        try writeCapture("cap-ready", content: "uncommitted-body", ageSeconds: 10 * 86_400)
        try await ledger.enqueue(KernelOperation(id: "op-ready", objectID: "obj-ready", generation: "g1", action: .uploadNew,
            parentID: "root", name: "obj-ready", contentSHA256: sha, captureID: "cap-ready"), requestAlias: "alias-ready")

        // 4. Aged symlink -> must be ignored
        let outside = rootURL.appendingPathComponent("outside.txt")
        try Data("do-not-delete".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: captures.appendingPathComponent("cap-link"), withDestinationURL: outside)

        // Dry run first: nothing deleted on disk
        let dry = try await NASKernelNativeAdapter.reclaimCommittedCaptures(
            storage: captures, ledger: ledger, permit: permit, minimumAge: 7 * 86_400, limit: 100, dryRun: true
        )
        XCTAssertTrue(dry.report.dryRun)
        XCTAssertEqual(dry.report.reclaimed, 1)
        XCTAssertEqual(dry.report.skippedTooYoung, 1)
        XCTAssertEqual(dry.report.skippedUnsafe, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: captures.appendingPathComponent("cap-aged").path))

        // Apply: only cap-aged + sidecar removed; young, ready, symlink & outside preserved; audit row stays
        let applied = try await NASKernelNativeAdapter.reclaimCommittedCaptures(
            storage: captures, ledger: ledger, permit: permit, minimumAge: 7 * 86_400, limit: 100, dryRun: false
        )
        XCTAssertFalse(applied.report.dryRun)
        XCTAssertEqual(applied.report.reclaimed, 1)
        XCTAssertGreaterThan(applied.report.reclaimedBytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: captures.appendingPathComponent("cap-aged").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: captures.appendingPathComponent("cap-aged.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: captures.appendingPathComponent("cap-young").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: captures.appendingPathComponent("cap-ready").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
        let opState = try await ledger.operationState("op-aged")
        XCTAssertEqual(opState, "committed")
    }
}
