import Foundation
import XCTest
import SQLite3
import CryptoKit
import BinDriveCore
#if canImport(BinDrive)
@testable import BinDrive
#else
@testable import BinDriveLaunchSupport
#endif

final class BinDriveLaunchTests: XCTestCase {
    private let counts = ["--help": 0, "--validate-cli-contract": 0, "--agent-status": 0,
        "--get-nas-availability-for-validation": 1, "--set-nas-availability-for-validation": 2,
        "--diagnose-menu-bar-layout": 0, "--validate-menu-move-transaction": 0,
        "--menu-bar-smoke-test": 1, "--arrange-menu-bar-once": 0]

    private func route(_ arguments: [String], store: Bool = false, testHost: Bool = false) -> BinDriveLaunchRoute {
        BinDriveLaunchPolicy.route(arguments: arguments, commandArgumentCounts: counts,
            isAppStore: store, isTestHost: testHost)
    }

    func testOrdinaryCLIAndReadOnlyMenuDiagnosticsNeverChooseGUI() {
        XCTAssertEqual(route(["--agent-status"]), .commandLine)
        XCTAssertEqual(route(["--get-nas-availability-for-validation", "synthetic.txt"]), .commandLine)
        XCTAssertEqual(route(["--set-nas-availability-for-validation", "synthetic.txt", "cloud_only"]), .commandLine)
        XCTAssertEqual(route(["--diagnose-menu-bar-layout"]), .commandLine)
    }

    func testHelpAndInvalidArgumentsDoNotNeedModelOrGUI() {
        XCTAssertEqual(route(["--help"]), .help)
        XCTAssertEqual(route(["--validate-cli-contract"]), .help)
        XCTAssertEqual(route(["--unknown"]), .rejected(.invalidArguments))
        XCTAssertEqual(route(["--get-nas-availability-for-validation"]), .rejected(.invalidArguments))
        XCTAssertEqual(route(["--agent-status", "unexpected"]), .rejected(.invalidArguments))
        XCTAssertEqual(route(["--help", "--agent-status"]), .rejected(.invalidArguments))
    }

    func testOnlyThreeExplicitMaintenanceCommandsNeedApplicationLifetime() {
        XCTAssertEqual(route(["--validate-menu-move-transaction"]), .menuMaintenance)
        XCTAssertEqual(route(["--menu-bar-smoke-test", "synthetic.bundle"]), .menuMaintenance)
        XCTAssertEqual(route(["--arrange-menu-bar-once"]), .menuMaintenance)
        XCTAssertEqual(BinDriveLaunchPolicy.menuMaintenanceCommands.count, 3)
    }

    func testStoreDoesNotGainCLIAndTestHostKeepsSideEffectFreeApplicationPath() {
        XCTAssertEqual(route([], store: true), .application)
        XCTAssertEqual(route(["--help"], store: true), .rejected(.storeArgumentsUnsupported))
        XCTAssertEqual(route(["--agent-status"], store: true), .rejected(.storeArgumentsUnsupported))
        XCTAssertEqual(route([]), .application)
        XCTAssertEqual(route(["-XCTest", "unknown-to-production"], store: true, testHost: true), .application)
    }

    #if canImport(BinDrive) && !APP_STORE
    func testProvisionalMigrationPreflightRejectsWrongOwnerUncertainWorkAndSymlink() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("kernel.sqlite")
        FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        let db = try XCTUnwrap(raw)
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE adapter_identity(slot INTEGER,ledger_id TEXT); INSERT INTO adapter_identity VALUES(1,'ledger'); CREATE TABLE kernel_identity(slot INTEGER,scope TEXT,domain TEXT); INSERT INTO kernel_identity VALUES(1,'scope','domain'); CREATE TABLE operations(state TEXT); INSERT INTO operations VALUES('committed'); PRAGMA user_version=11;", nil, nil, nil), SQLITE_OK)
        let owner = KernelCatalogOwner(scopeID: "scope", domainID: "domain", ledgerID: "ledger")
        XCTAssertEqual(try AppCLI.provisionalMigrationPreflight(url: url, owner: owner), 11)
        XCTAssertThrowsError(try AppCLI.provisionalMigrationPreflight(url: url, owner: .init(scopeID: "scope", domainID: "domain", ledgerID: "other")))
        XCTAssertEqual(sqlite3_exec(db, "INSERT INTO operations VALUES('uncertain');", nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try AppCLI.provisionalMigrationPreflight(url: url, owner: owner))
        XCTAssertEqual(sqlite3_exec(db, "DELETE FROM operations WHERE state='uncertain'; PRAGMA user_version=12;", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(try AppCLI.provisionalMigrationPreflight(url: url, owner: owner), 12)
        sqlite3_close(db)
        let link = directory.appendingPathComponent("link.sqlite")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        XCTAssertThrowsError(try AppCLI.provisionalMigrationPreflight(url: link, owner: owner))
    }

    func testDiscoveryMigrationRequiresFrozenSnapshotAndCorrectScope() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("discovery.sqlite")
        FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        let db = try XCTUnwrap(raw)
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE identity(slot INTEGER,scope TEXT); INSERT INTO identity VALUES(1,'scope'); CREATE TABLE events(sequence INTEGER); INSERT INTO events VALUES(3),(8);", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let digest = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(try AppCLI.discoveryFileHash(url), digest)
        XCTAssertEqual(try AppCLI.discoverySnapshotCheckpoint(url, scope: "scope"), 8)
        XCTAssertThrowsError(try AppCLI.discoverySnapshotCheckpoint(url, scope: "other"))
        try Data("not-checkpointed".utf8).write(to: URL(fileURLWithPath: url.path + "-wal"))
        XCTAssertThrowsError(try AppCLI.discoverySnapshotCheckpoint(url, scope: "scope"))
        let link = directory.appendingPathComponent("link.sqlite")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        XCTAssertThrowsError(try AppCLI.discoveryFileHash(link))
    }

    func testEveryRegisteredCLICommandHasAnEarlyRoute() {
        for (command, count) in AppCLI.argumentCounts {
            let arguments = [command] + Array(repeating: "synthetic", count: count)
            let result = BinDriveLaunchPolicy.route(arguments: arguments,
                commandArgumentCounts: AppCLI.argumentCounts, isAppStore: false, isTestHost: false)
            if BinDriveLaunchPolicy.menuMaintenanceCommands.contains(command) {
                XCTAssertEqual(result, .menuMaintenance, command)
            } else if command == "--help" || command == "--validate-cli-contract" {
                XCTAssertEqual(result, .help, command)
            } else {
                XCTAssertEqual(result, .commandLine, command)
            }
        }
    }
    #endif

    @MainActor
    func testFoundationRunLoopRetainsModelAndServicesMainActorAndCallbacks() {
        final class Probe { var callback = false; var task = false }
        let probe = Probe()
        weak var retainedOwner: NSObject?
        var starts = 0
        let lifetime = BinDriveCommandLineLifetime {
            starts += 1
            let object = NSObject()
            retainedOwner = object
            return object
        }
        XCTAssertEqual(starts, 1)
        XCTAssertNotNil(retainedOwner)
        DispatchQueue.main.async { probe.callback = true }
        Task { @MainActor in probe.task = true }
        let deadline = Date().addingTimeInterval(1)
        while (!probe.callback || !probe.task), Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(probe.callback, "File Provider style main queue callbacks must be serviced without NSApplication.run")
        XCTAssertTrue(probe.task, "CLI dispatch uses MainActor tasks")
        lifetime.invalidate()
        XCTAssertNil(retainedOwner)
    }
}
