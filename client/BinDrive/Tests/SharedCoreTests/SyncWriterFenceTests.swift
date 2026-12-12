import XCTest
import Darwin
@testable import BinDriveCore

final class SyncWriterFenceTests: XCTestCase {
    var root: URL!
    var fence: SyncWriterFence { .init(directory: root) }
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    func testCurrentWriterLeasesTheSelectedEpochAndBlocksWhileQuiescing() throws {
        let previous = try fence.state()
        var current: SyncWriterPermit? = try fence.acquireCurrent()
        XCTAssertEqual(current?.state, previous)
        XCTAssertThrowsError(try fence.transition(from: previous, to: .quiescing))
        current = nil
        let idle = try fence.transition(from: previous, to: .quiescing)
        XCTAssertThrowsError(try fence.acquireCurrent())
        let active = try fence.transition(from: idle, to: .kernel)
        XCTAssertEqual(try fence.acquireCurrent().state, active)
    }
    func testTransitionWaitsForAllNestedWritersAndRejectsStaleEpoch() throws {
        let old = try fence.state()
        var first: SyncWriterPermit? = try fence.acquire(.legacy)
        var second: SyncWriterPermit? = try fence.acquire(.legacy)
        XCTAssertEqual(first?.state, old); XCTAssertEqual(second?.state, old)
        XCTAssertThrowsError(try fence.transition(from: old, to: .quiescing))
        first = nil
        XCTAssertThrowsError(try fence.transition(from: old, to: .quiescing))
        second = nil
        let drained = try fence.transition(from: old, to: .quiescing)
        XCTAssertThrowsError(try fence.acquire(.legacy)); XCTAssertThrowsError(try fence.acquire(.kernel))
        XCTAssertThrowsError(try fence.transition(from: old, to: .kernel))
        let active = try fence.transition(from: drained, to: .kernel)
        XCTAssertEqual(try fence.acquire(.kernel).state, active)
        XCTAssertThrowsError(try fence.acquire(.legacy))
        XCTAssertThrowsError(try fence.transition(from: active, to: .legacy))
    }
    func testExistingEmptyCorruptLinkedAndSymlinkRecordsFailClosed() throws {
        try Data().write(to: fence.url)
        XCTAssertThrowsError(try fence.acquire(.legacy))
        try Data("partial".utf8).write(to: fence.url)
        XCTAssertThrowsError(try fence.acquire(.legacy))
        try FileManager.default.removeItem(at: fence.url)
        let state = try fence.state()
        let alias = root.appendingPathComponent("alias")
        XCTAssertEqual(link(fence.url.path, alias.path), 0)
        XCTAssertThrowsError(try fence.acquire(.legacy))
        try FileManager.default.removeItem(at: alias)
        XCTAssertEqual(try fence.state(), state)
        try FileManager.default.moveItem(at: fence.url, to: alias)
        try FileManager.default.createSymbolicLink(at: fence.url, withDestinationURL: alias)
        XCTAssertThrowsError(try fence.acquire(.legacy))
    }
    func testExternalProcessLockPreventsTransitionAndExitReleasesIt() throws {
        let old = try fence.state()
        let child = Process(), output = Pipe(), input = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-c", "import sys,fcntl; f=open(sys.argv[1],'r+b'); fcntl.flock(f,fcntl.LOCK_SH); print('locked',flush=True); sys.stdin.read(1)", fence.url.path]
        child.standardOutput = output; child.standardInput = input
        try child.run()
        defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
        XCTAssertEqual(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self), "locked\n")
        XCTAssertThrowsError(try fence.transition(from: old, to: .quiescing))
        try input.fileHandleForWriting.write(contentsOf: Data("x".utf8))
        child.waitUntilExit(); XCTAssertEqual(child.terminationStatus, 0)
        XCTAssertEqual(try fence.transition(from: old, to: .quiescing).mode, .quiescing)
    }
    func testQuiescencePermitPreventsResumeUntilMigrationFinishes() throws {
        let initial = try fence.state()
        XCTAssertThrowsError(try fence.acquireQuiescent())
        let drained = try fence.transition(from: initial, to: .quiescing)
        var permit: SyncQuiescencePermit? = try fence.acquireQuiescent()
        XCTAssertEqual(permit?.state, drained)
        XCTAssertThrowsError(try fence.transition(from: drained, to: .kernel))
        XCTAssertThrowsError(try fence.acquire(.legacy))
        XCTAssertThrowsError(try fence.acquire(.kernel))
        permit = nil
        XCTAssertEqual(try fence.transition(from: drained, to: .kernel).mode, .kernel)
    }
    func testDurableDirectoryBoundaryUsesRealDirectoryAndRejectsFileAndSymlink() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try SyncFileDurability.synchronizeDirectory(root)
        let file = root.appendingPathComponent("file")
        try Data("record".utf8).write(to: file)
        XCTAssertThrowsError(try SyncFileDurability.synchronizeDirectory(file))
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        XCTAssertThrowsError(try SyncFileDurability.synchronizeDirectory(link))
    }

}
