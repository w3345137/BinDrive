import XCTest
@testable import BinDriveCore

final class RuntimeContractTests: XCTestCase {
    func testTailscaleRuntimeDecodesIndependentSMBProxy() throws {
        let data = Data(#"""
        {
          "schema": 2,
          "status": "ready",
          "listen": "127.0.0.1:41001",
          "target": "nas.example.ts.net:5001",
          "smb_listen": "127.0.0.1:41002",
          "smb_target": "nas.example.ts.net:445",
          "backend_state": "Running",
          "updated_at": "2026-08-23T00:00:00Z"
        }
        """#.utf8)
        let runtime = try JSONDecoder().decode(BinDriveTailscaleRuntime.self, from: data)
        XCTAssertEqual(runtime.remoteBaseURL?.absoluteString, "https://127.0.0.1:41001")
        XCTAssertEqual(runtime.smbProxyAddress, "127.0.0.1:41002")
        XCTAssertEqual(runtime.smbTarget, "nas.example.ts.net:445")
    }

    func testTailscaleRuntimeKeepsLegacySchemaCompatible() throws {
        let data = Data(#"""
        {
          "schema": 1,
          "status": "ready",
          "listen": "127.0.0.1:41001",
          "target": "nas.example.ts.net:5001",
          "updated_at": "2026-08-23T00:00:00Z"
        }
        """#.utf8)
        let runtime = try JSONDecoder().decode(BinDriveTailscaleRuntime.self, from: data)
        XCTAssertNil(runtime.smbProxyAddress)
        XCTAssertNil(runtime.smbTarget)
    }

    func testTailscaleMonitorChecksProcessBeforeAcceptingAStaleReadySnapshot() throws {
        let projectDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: projectDirectory.appendingPathComponent("Sources/MenuBarApp/NASAppModel+RemoteAccess.swift"),
            encoding: .utf8
        )
        let monitor = try XCTUnwrap(source.range(of: "func monitorTailscaleRuntime()"))
        // Build 382 replaced the single guard with a liveness branch inside the
        // loop. The invariant is unchanged: a stale ready snapshot is only read
        // after the helper process was confirmed alive.
        let liveness = try XCTUnwrap(source.range(
            of: "self.tailscaleHelperProcess?.isRunning != true",
            range: monitor.lowerBound..<source.endIndex
        ))
        let runtimeLoad = try XCTUnwrap(source.range(
            of: "BinDriveTailscaleRuntimeStore.load()",
            range: monitor.lowerBound..<source.endIndex
        ))
        XCTAssertLessThan(liveness.lowerBound, runtimeLoad.lowerBound)
        XCTAssertTrue(source.contains("self.scheduleTailscaleRestart()"))
        XCTAssertTrue(source.contains("environment.removeValue(forKey: key)"))
        XCTAssertTrue(source.contains("environment[\"NO_PROXY\"] = \"*\""))
        XCTAssertFalse(source.contains("http://127.0.0.1:7897"))
        XCTAssertTrue(source.contains("runtime.connectionSummary"))
        // The restart budget moved into TailscaleRecoveryPolicy with Build 382;
        // the call site still has to ask that policy before every restart.
        XCTAssertTrue(source.contains("tailscaleRecovery.reserveRestart(now:"))
    }

    func testFinderOpenKeepsSecurityScopeAliveForAsynchronousHandoff() throws {
        let projectDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appModel = try String(
            contentsOf: projectDirectory
                .appendingPathComponent("Sources/MenuBarApp/NASAppModel.swift"),
            encoding: .utf8
        )

        guard let openRange = appModel.range(
            of: "NSWorkspace.shared.activateFileViewerSelecting([url])"
        ), let waitRange = appModel.range(
            of: "try? await Task.sleep(for: .seconds(2))",
            range: openRange.upperBound..<appModel.endIndex
        ), let stopRange = appModel.range(
            of: "url.stopAccessingSecurityScopedResource()",
            range: waitRange.upperBound..<appModel.endIndex
        ) else {
            return XCTFail("Finder 打开链路必须在延迟窗口之后释放安全范围权限")
        }

        XCTAssertLessThan(openRange.lowerBound, waitRange.lowerBound)
        XCTAssertLessThan(waitRange.lowerBound, stopRange.lowerBound)
    }

    func testFileProviderRootValidationIsAvailableAsCLIAsset() throws {
        let projectDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appModel = try String(
            contentsOf: projectDirectory
                .appendingPathComponent("Sources/MenuBarApp/NASAppModel.swift"),
            encoding: .utf8
        )
        let script = try String(
            contentsOf: projectDirectory
                .appendingPathComponent("scripts/validate-file-provider-roots.sh"),
            encoding: .utf8
        )

        XCTAssertTrue(appModel.contains("--validate-file-provider-roots"))
        XCTAssertTrue(appModel.contains("securityScopeGranted"))
        XCTAssertTrue(appModel.contains("rootReachable"))
        XCTAssertTrue(script.contains("--validate-file-provider-roots"))
    }

    func testFileProviderValidationCLIAssetsArePresentAndLive() throws {
        let projectDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appModel = try String(
            contentsOf: projectDirectory
                .appendingPathComponent("Sources/MenuBarApp/NASAppModel.swift"),
            encoding: .utf8
        )
        let suite = try String(
            contentsOf: projectDirectory
                .appendingPathComponent("scripts/validate-cli-suite.sh"),
            encoding: .utf8
        )
        let rootValidator = try String(
            contentsOf: projectDirectory
                .appendingPathComponent("scripts/validate-file-provider-roots.sh"),
            encoding: .utf8
        )

        // Every CLI flag referenced by the validation scripts must still exist
        // in the app. A flag dropped during a refactor turns the script into
        // dead weight that only fails when someone needs it months later.
        XCTAssertTrue(appModel.contains("--validate-file-provider-roots"))
        XCTAssertTrue(appModel.contains("--list-visible-file-provider-domains"))
        XCTAssertTrue(appModel.contains("--reset-nas-cloud-only-baseline"))
        XCTAssertTrue(appModel.contains("--configure-nas-from-stdin"))
        XCTAssertTrue(appModel.contains("securityScopeGranted"))
        XCTAssertTrue(appModel.contains("rootReachable"))
        XCTAssertTrue(rootValidator.contains("--validate-file-provider-roots"))
        XCTAssertTrue(suite.contains("validate-nas-fileprovider-only.sh"))
        XCTAssertTrue(suite.contains("--validate-file-provider-roots"))
        XCTAssertTrue(suite.contains("--list-visible-file-provider-domains"))
        XCTAssertTrue(suite.contains("verify-installed.sh"))
        XCTAssertTrue(suite.contains("installed.json"))
    }

    func testFinderActionsUsePerItemEligibilityAndRejectTrashed() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Configuration/FileProvider-Info.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let ext = try XCTUnwrap(plist["NSExtension"] as? [String: Any])
        let actions = try XCTUnwrap(ext["NSExtensionFileProviderActions"] as? [[String: Any]])
        XCTAssertEqual(actions.count, 3)
        for action in actions {
            let rule = try XCTUnwrap(action["NSExtensionFileProviderActionActivationRule"] as? String)
            let predicate = NSPredicate(format: rule)
            let key: String
            if rule.contains("bindriveCanDownload") {
                key = "bindriveCanDownload"
            } else if rule.contains("bindriveCanPin") {
                key = "bindriveCanPin"
            } else {
                key = "bindriveCanRelease"
            }
            let allowed: [String: Any] = ["isTrashed": false, "userInfo": [key: true]]
            let denied: [String: Any] = ["isTrashed": false, "userInfo": [key: false]]
            let missing: [String: Any] = ["isTrashed": false, "userInfo": [:]]
            let trashed: [String: Any] = ["isTrashed": true, "userInfo": [key: true]]
            XCTAssertTrue(predicate.evaluate(with: ["fileproviderItems": [allowed]]))
            XCTAssertTrue(predicate.evaluate(with: ["fileproviderItems": [allowed, allowed]]))
            XCTAssertFalse(predicate.evaluate(with: ["fileproviderItems": [allowed, denied]]))
            XCTAssertFalse(predicate.evaluate(with: ["fileproviderItems": [denied]]))
            XCTAssertFalse(predicate.evaluate(with: ["fileproviderItems": [missing]]))
            XCTAssertFalse(predicate.evaluate(with: ["fileproviderItems": [trashed]]))
            if key == "bindriveCanDownload" {
                let legacyCloudFile: [String: Any] = [
                    "isTrashed": false,
                    "isFolder": false,
                    "userInfo": ["bindriveCanPin": true, "bindriveSyncing": false, "bindriveLocallyComplete": false]
                ]
                let legacyLocalFile: [String: Any] = [
                    "isTrashed": false,
                    "isFolder": false,
                    "userInfo": ["bindriveCanPin": true, "bindriveSyncing": false, "bindriveLocallyComplete": true]
                ]
                let legacyCloudFolder: [String: Any] = [
                    "isTrashed": false,
                    "isFolder": true,
                    "userInfo": ["bindriveCanPin": true, "bindriveSyncing": false, "bindriveLocallyComplete": true]
                ]
                let legacyPinnedFolder: [String: Any] = [
                    "isTrashed": false,
                    "isFolder": true,
                    "userInfo": ["bindriveCanPin": false, "bindriveSyncing": false, "bindriveLocallyComplete": true]
                ]
                XCTAssertTrue(predicate.evaluate(with: ["fileproviderItems": [legacyCloudFile]]))
                XCTAssertFalse(predicate.evaluate(with: ["fileproviderItems": [legacyLocalFile]]))
                XCTAssertTrue(predicate.evaluate(with: ["fileproviderItems": [legacyCloudFolder]]))
                XCTAssertFalse(predicate.evaluate(with: ["fileproviderItems": [legacyPinnedFolder]]))
            }
        }
        XCTAssertFalse(NSPredicate(format: try XCTUnwrap(
            (actions.first?["NSExtensionFileProviderActionActivationRule"] as? String)
        )).evaluate(with: ["fileproviderItems": []]))
    }

    func testNASRemoteRouteOverrideExpiresAutomatically() {
        let now = Date(timeIntervalSince1970: 1_000)
        let active = BinDriveNASRouteOverride(expiresAt: now.addingTimeInterval(60))
        let expired = BinDriveNASRouteOverride(expiresAt: now.addingTimeInterval(-1))
        let otherMode = BinDriveNASRouteOverride(mode: "automatic", expiresAt: now.addingTimeInterval(60))

        XCTAssertTrue(active.isRemoteOnlyActive(at: now))
        XCTAssertFalse(expired.isRemoteOnlyActive(at: now))
        XCTAssertFalse(otherMode.isRemoteOnlyActive(at: now))
    }
}
