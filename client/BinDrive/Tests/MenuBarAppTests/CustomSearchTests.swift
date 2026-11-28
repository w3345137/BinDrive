import XCTest
@testable import BinDrive

final class CustomSearchTests: XCTestCase {
    func testCustomKeywordParsingHasNoBuiltInEnterpriseKeyword() throws {
        let provider = CustomSearchProvider(version: 1, id: "docs", name: "Documents", keyword: "docs", enabled: true,
            executable: "adapter", arguments: [], minQueryLength: 1, secrets: [])
        XCTAssertEqual(LauncherQuery(rawValue: "DOCS  张", providers: [provider]), .custom(providerID: "docs", term: "张"))
        XCTAssertEqual(LauncherQuery(rawValue: "docs", providers: [provider]), .custom(providerID: "docs", term: ""))
        XCTAssertEqual(LauncherQuery(rawValue: "docs report", providers: []), .name("docs report"))
        XCTAssertEqual(LauncherQuery(rawValue: "in 合同", providers: [provider]), .contents("合同"))
    }
    func testExecutableEscapeAndSymlinkEscapeRejected() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("escape"), withDestinationURL: URL(fileURLWithPath: "/bin/echo"))
        for name in ["/bin/echo", "../echo", "escape"] {
            let provider = CustomSearchProvider(version: 1, id: "test", name: "test", keyword: "test", enabled: true,
                executable: name, arguments: [], minQueryLength: 1, secrets: [])
            XCTAssertThrowsError(try CustomSearchStore.executableURL(for: provider, directory: root))
        }
    }
    func testStdinIsDataRatherThanShellCode() throws {
        let input = Data("$(touch /tmp/do-not-run); `echo unsafe`".utf8)
        let output = try CustomSearchService.run(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [],
            input: input, cancellation: MetadataQueryCancellation(), timeout: 2)
        XCTAssertEqual(output, input)
    }
    func testTimeoutWorksEvenWhenChildIgnoresTermination() {
        let start = Date()
        XCTAssertThrowsError(try CustomSearchService.run(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap '' TERM; while :; do :; done"], input: Data(),
            cancellation: MetadataQueryCancellation(), timeout: 0.1))
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }
    func testCancellationDoesNotStartExecutable() {
        let cancellation = MetadataQueryCancellation(); cancellation.cancel()
        XCTAssertThrowsError(try CustomSearchService.run(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [],
            input: Data(), cancellation: cancellation, timeout: 2))
    }
    func testEmptyStoreIsUsableForFreshInstall() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertTrue(try CustomSearchStore.load(at: directory).isEmpty)
    }
    func testConfigurationReloadAndManualAction() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("adapter")
        let marker = root.appendingPathComponent("action-ran")
        let script = """
        #!/bin/sh
        input=$(cat)
        case "$input" in
          *'"operation":"action"'*) touch '\(marker.path)'; printf '%s' '{"version":1,"message":"done"}' ;;
          *) printf '%s' '{"version":1,"items":[{"id":"1","title":"Document","subtitle":"Folder","actionTitle":"Download"}]}' ;;
        esac
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let manifest = root.appendingPathComponent("docs.json")
        var config = """
        {"version":1,"id":"docs","name":"Documents","keyword":"docs","enabled":true,"executable":"adapter","arguments":[],"minQueryLength":1,"secrets":[]}
        """
        try Data(config.utf8).write(to: manifest)
        let service = CustomSearchService(directory: root)
        let response = try await service.request(providerID: "docs", operation: "search", query: "report")
        XCTAssertEqual(response.items?.first?.title, "Document")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        let action = try await service.request(providerID: "docs", operation: "action", item: response.items!.first!)
        XCTAssertEqual(action.message, "done")
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        config = config.replacingOccurrences(of: "\"enabled\":true", with: "\"enabled\":false")
        try Data(config.utf8).write(to: manifest)
        // Disabled configurations need no executable and take effect without restart.
        try FileManager.default.removeItem(at: executable)
        XCTAssertTrue(try CustomSearchStore.load(at: root).isEmpty)
        do { _ = try await service.request(providerID: "docs", operation: "search", query: "report"); XCTFail("Disabled provider ran") }
        catch { XCTAssertTrue(error is CustomSearchFailure) }
    }
    func testOversizedManifestRejectedBeforeDecode() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 0x20, count: 65_537).write(to: root.appendingPathComponent("oversized.json"))
        XCTAssertThrowsError(try CustomSearchStore.load(at: root))
    }


    func testInvalidExtensionDoesNotDisableOtherQueries() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("{".utf8).write(to: root.appendingPathComponent("broken.json"))
        let executable = root.appendingPathComponent("adapter")
        try Data("#!/bin/sh\nexit 0".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let good = CustomSearchProvider(version: 1, id: "docs", name: "Docs", keyword: "docs", enabled: true,
            executable: "adapter", arguments: [], minQueryLength: 1, secrets: [])
        try JSONEncoder().encode(good).write(to: root.appendingPathComponent("docs.json"))
        let snapshot = CustomSearchStore.scan(at: root)
        XCTAssertEqual(snapshot.providers.map(\.id), ["docs"])
        XCTAssertEqual(snapshot.errors.count, 1)
        XCTAssertNil(snapshot.error(for: "in report"))
        XCTAssertEqual(LauncherQuery(rawValue: "in report", providers: snapshot.providers), .contents("report"))
        XCTAssertEqual(LauncherQuery(rawValue: "report", providers: snapshot.providers), .name("report"))
        XCTAssertEqual(LauncherQuery(rawValue: "docs report", providers: snapshot.providers), .custom(providerID: "docs", term: "report"))
    }

    func testTimeoutKillsDescendantAfterLeaderExits() throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        XCTAssertThrowsError(try CustomSearchService.run(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "/bin/sleep 30 & echo $! > \(marker.path); exit 0"], input: Data(),
            cancellation: MetadataQueryCancellation(), timeout: 0.15))
        let pid = try XCTUnwrap(Int32(String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { if kill(pid, 0) == 0 { kill(pid, SIGKILL) } }
        for _ in 0..<100 where kill(pid, 0) == 0 { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertNotEqual(kill(pid, 0), 0, "Descendant must not outlive the adapter job")
    }
}
