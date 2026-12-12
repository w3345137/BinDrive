import XCTest
@testable import BinDriveMobile

final class NASFileTests: XCTestCase {
    private func file(_ name: String, isdir: Bool = false) -> NASFile {
        NASFile(name: name, path: "/share/" + name, isdir: isdir, additional: nil)
    }

    func testKindMapping() {
        XCTAssertEqual(file("a", isdir: true).kind, .folder)
        XCTAssertEqual(file("照片.HEIC").kind, .image)
        XCTAssertEqual(file("电影.MP4").kind, .video)
        XCTAssertEqual(file("movie.mkv").kind, .video)
        XCTAssertEqual(file("old.rmvb").kind, .video)
        XCTAssertEqual(file("歌.flac").kind, .audio)
        XCTAssertEqual(file("报告.PDF").kind, .pdf)
        XCTAssertEqual(file("笔记.md").kind, .document)
        XCTAssertEqual(file("数据.bin").kind, .other)
        XCTAssertEqual(file("无扩展名").kind, .other)
    }

    func testStreamable() {
        XCTAssertTrue(file("a.mp4").streamable)
        XCTAssertFalse(file("a.rmvb").nativeStreamable)
        XCTAssertTrue(file("a.mp3").streamable)
        XCTAssertFalse(file("a.pdf").streamable)
        XCTAssertFalse(file("dir", isdir: true).streamable)
    }

    func testSizeDefaultsToNegativeOneWhenMissing() {
        XCTAssertEqual(file("a.bin").size, -1)
        var withSize = file("b.bin")
        withSize.additional = NASFile.Additional(size: 42)
        XCTAssertEqual(withSize.size, 42)
    }
}

final class ListingDecodingTests: XCTestCase {
    func testDecodesFileStationResponse() throws {
        let json = """
        {"data":{"files":[
          {"name":"文档","path":"/share/文档","isdir":true},
          {"name":"视频.mp4","path":"/share/视频.mp4","isdir":false,"additional":{"size":123456}}
        ],"total":2},"success":true}
        """
        let payload = try JSONDecoder().decode(Listing.self, from: Data(json.utf8)).data
        XCTAssertEqual(payload.total, 2)
        XCTAssertEqual(payload.files.count, 2)
        XCTAssertTrue(payload.files[0].isdir)
        XCTAssertEqual(payload.files[0].size, -1)
        XCTAssertFalse(payload.files[1].isdir)
        XCTAssertEqual(payload.files[1].size, 123456)
        XCTAssertEqual(payload.files[1].id, "/share/视频.mp4")
    }
}

final class NASSettingsTests: XCTestCase {
    func testCredentialKeyFormat() {
        var settings = NASSettings()
        settings.peer = "100.64.0.1:5001"
        settings.serverName = "nas.example.com"
        settings.account = "someone"
        XCTAssertEqual(settings.credentialKey, "100.64.0.1:5001|nas.example.com|someone")
    }

    func testSaveLoadRoundtrip() throws {
        let suite = UserDefaults(suiteName: "NASSettingsTests")!
        defer { suite.removePersistentDomain(forName: "NASSettingsTests") }
        var settings = NASSettings()
        settings.peer = "100.64.0.9:5001"
        settings.root = "/share/子目录"
        try settings.save(to: suite)
        XCTAssertEqual(NASSettings.load(from: suite), settings)
    }

    func testDecodesLegacySettingsWithoutUpdatedAt() throws {
        let legacy = #"{"peer":"100.64.0.1:5001","serverName":"nas.example.com","root":"/share","account":"a"}"#
        let settings = try JSONDecoder().decode(NASSettings.self, from: Data(legacy.utf8))
        XCTAssertEqual(settings.peer, "100.64.0.1:5001")
    }
}

final class MobilePairingTests: XCTestCase {
    private let valid = #"{"bindrivePair":1,"peer":"100.64.0.5:5001","serverName":"nas.example.com","root":"/share","account":"share","password":"secret"}"#

    func testParsesValidPayload() throws {
        let pairing = try XCTUnwrap(MobilePairing.parse(valid))
        XCTAssertEqual(pairing.peer, "100.64.0.5:5001")
        let settings = pairing.settings
        XCTAssertEqual(settings.serverName, "nas.example.com")
        XCTAssertEqual(settings.root, "/share")
        XCTAssertEqual(settings.account, "share")
        XCTAssertEqual(pairing.password, "secret")
        XCTAssertNil(pairing.authKey)
    }

    func testParsesOptionalAuthKey() throws {
        let withKey = #"{"bindrivePair":1,"peer":"100.64.0.5:5001","serverName":"nas.example.com","root":"/share","account":"share","password":"secret","authKey":"tskey-auth-abc"}"#
        XCTAssertEqual(try XCTUnwrap(MobilePairing.parse(withKey)).authKey, "tskey-auth-abc")
    }

    func testIgnoresLegacyMacLicenseFields() throws {
        let legacy = #"{"bindrivePair":1,"peer":"100.64.0.5:5001","serverName":"nas.example.com","root":"/share","account":"share","password":"secret","entitlementToken":"payload.signature","trialStartedAt":1790000000}"#
        let pairing = try XCTUnwrap(MobilePairing.parse(legacy))
        XCTAssertEqual(pairing.peer, "100.64.0.5:5001")
        XCTAssertEqual(pairing.account, "share")
    }

    func testRejectsForeignQRAndBrokenPayloads() {
        XCTAssertNil(MobilePairing.parse("https://example.com"))
        XCTAssertNil(MobilePairing.parse(#"{"bindrivePair":2,"peer":"a","serverName":"b","root":"/r","account":"a","password":"p"}"#))
        XCTAssertNil(MobilePairing.parse(#"{"bindrivePair":1,"peer":"","serverName":"b","root":"/r","account":"a","password":"p"}"#))
        XCTAssertNil(MobilePairing.parse(#"{"bindrivePair":1,"peer":"a","serverName":"b","root":"/r","account":"a"}"#))
    }
}

final class ReviewDemoCodeTests: XCTestCase {
    func testAcceptsOnlyStaticReviewMarkerWithoutCredentials() {
        XCTAssertTrue(ReviewDemoCode.matches(ReviewDemoCode.payload))
        XCTAssertEqual(ReviewDemoCode.payload, "bindrive://review-demo/v1")
        XCTAssertFalse(ReviewDemoCode.matches("bindrive://review-demo/v2"))
        XCTAssertFalse(ReviewDemoCode.matches("https://github.com/w3345137/BinDrive/"))
        XCTAssertNil(MobilePairing.parse(ReviewDemoCode.payload))
        XCTAssertNil(PairingInvitation.parse(ReviewDemoCode.payload))
    }
}

final class OfflineFileTests: XCTestCase {
    func testCacheRequiresMatchingRemoteVersionAndSize() throws {
        let json = #"{"name":"a.pdf","path":"/share/a.pdf","isdir":false,"additional":{"size":10,"time":{"mtime":123}}}"#
        var remote = try JSONDecoder().decode(NASFile.self, from: Data(json.utf8))
        var cached = OfflineFile(id: "id", name: "a.pdf", remotePath: remote.path,
            localPath: "id/a.pdf", size: 10, savedAt: Date(), remoteModifiedAt: 123)
        XCTAssertTrue(cached.matches(remote))
        remote.additional?.time?.mtime = 124
        XCTAssertFalse(cached.matches(remote), "Same byte count is not the same version")
        remote.additional?.time?.mtime = 123
        remote.additional?.size = 11
        XCTAssertFalse(cached.matches(remote))
        cached.remoteModifiedAt = nil
        remote.additional?.size = 10
        XCTAssertFalse(cached.matches(remote), "Legacy offline files require revalidation")
        remote.additional?.time = nil
        XCTAssertFalse(cached.matches(remote))
    }
    func testOfflinePublicationRetainsOldBodyOnIndexFailure() throws {
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage) }
        func entry(_ revision: String) throws -> OfflineFile {
            let path = revision + "/a.pdf"
            try FileManager.default.createDirectory(at: storage.appendingPathComponent(revision), withIntermediateDirectories: true)
            try Data(revision.utf8).write(to: storage.appendingPathComponent(path))
            return OfflineFile(id: "file", name: "a.pdf", remotePath: "/a.pdf", localPath: path, size: 3, savedAt: Date(), readerRevision: revision)
        }
        let old = try entry("old"), new = try entry("new")
        let index = storage.appendingPathComponent("index.json")
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: true)
        try Data().write(to: index.appendingPathComponent("block"))
        XCTAssertThrowsError(try new.publish(replacing: [old], storage: storage))
        XCTAssertEqual(try Data(contentsOf: storage.appendingPathComponent(old.localPath)), Data("old".utf8))
        try FileManager.default.removeItem(at: index)
        _ = try new.publish(replacing: [old], storage: storage)
        let saved = try JSONDecoder().decode([OfflineFile].self, from: Data(contentsOf: index))
        XCTAssertEqual(saved.map(\.localPath), [new.localPath])
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.appendingPathComponent(old.localPath).path))
    }

    func testIndexRoundtrip() throws {
        let files = [
            OfflineFile(id: "k1", name: "a.pdf", remotePath: "/share/a.pdf", localPath: "k1/a.pdf", size: 10, savedAt: Date(timeIntervalSince1970: 1000)),
            OfflineFile(id: "k2", name: "b.mp4", remotePath: "/share/b.mp4", localPath: "k2/b.mp4", size: 20, savedAt: Date(timeIntervalSince1970: 2000)),
        ]
        let data = try JSONEncoder().encode(files)
        let decoded = try JSONDecoder().decode([OfflineFile].self, from: data)
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].id, "k1")
        XCTAssertEqual(decoded[1].localPath, "k2/b.mp4")
        XCTAssertEqual(decoded[1].size, 20)
    }
}
