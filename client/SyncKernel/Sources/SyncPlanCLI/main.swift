import Foundation
import CryptoKit
import BinDriveSyncKernel

private actor CleanupHoldCount {
    private var held = 0
    private var clear = 0
    func add(_ value: Bool) { if value { held += 1 } else { clear += 1 } }
    func summary() -> (Int, Int) { (held, clear) }
}

/// A streaming, offline shadow-plan builder. No NAS credentials, network code,
/// native domain calls, activation, queue deletion or body retirement exist here.
@main struct SyncPlanCLI {
    static func lines(_ url: URL, consume: @Sendable (Data) async throws -> Void) async throws -> (String, Int) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var buffer = Data(), hash = SHA256(), count = 0
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            hash.update(data: chunk); buffer.append(chunk)
            while let end = buffer.firstIndex(of: 10) {
                let line = Data(buffer[..<end]); buffer.removeSubrange(...end)
                guard !line.isEmpty, line.count <= 1_048_576 else { throw KernelError.invalidInput }
                try await consume(line); count += 1
            }
            guard buffer.count <= 1_048_576 else { throw KernelError.invalidInput }
        }
        if !buffer.isEmpty { try await consume(buffer); count += 1 }
        return (hash.finalize().map { String(format: "%02x", $0) }.joined(), count)
    }

    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            if arguments == ["--verify-directory-deletion"] {
                struct Evidence: Decodable {
                    let request: NASObjectMutation
                    let receipt: NASObjectMutationReceipt
                    let prior: [NASObjectRecord]
                }
                let data = FileHandle.standardInput.readDataToEndOfFile()
                let evidence = try JSONDecoder().decode(Evidence.self, from: data)
                try evidence.receipt.validateDirectoryDeletion(for: evidence.request, prior: evidence.prior)
                print("Verified committed directory deletion against \(evidence.prior.count) frozen objects.")
                return
            }
            if arguments.count == 5, arguments[0] == "--inspect-local", arguments[1] == "--root", arguments[3] == "--input" {
                struct Entry: Decodable { let path: String }
                let root = URL(fileURLWithPath: arguments[2])
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                _ = try await lines(URL(fileURLWithPath: arguments[4])) { line in
                    let entry = try JSONDecoder().decode(Entry.self, from: line)
                    let result = LocalInventory.inspect(root: root, relativePath: entry.path)
                    let data = try encoder.encode(result) + Data([10])
                    try FileHandle.standardOutput.write(contentsOf: data)
                }
                return
            }
            if arguments.count == 9, ["--inspect-cleanup-holds", "--inspect-cleanup-overlaps"].contains(arguments[0]), arguments[1] == "--plan",
               arguments[3] == "--scope", arguments[5] == "--root-identity", arguments[7] == "--input" {
                struct Entry: Decodable { let path: String }
                let url = URL(fileURLWithPath: arguments[2])
                let planHash = SHA256.hash(data: try Data(contentsOf: url)).map { String(format:"%02x",$0) }.joined()
                let plan = try RebuildImportPlan(url:url,scope:arguments[4],rootIdentity:arguments[6],sourceSHA256:planHash)
                let counts = CleanupHoldCount()
                _ = try await lines(URL(fileURLWithPath:arguments[8])) { line in
                    let entry = try JSONDecoder().decode(Entry.self, from:line)
                    let value = arguments[0] == "--inspect-cleanup-overlaps"
                        ? try await plan.overlapsCleanupHold(path:entry.path)
                        : try await plan.isCleanupHeld(path:entry.path)
                    await counts.add(value)
                }
                let (held, clear) = await counts.summary()
                let summary: [String:Any] = ["held":held,"clear":clear,"planHasHolds":plan.hasCleanupHolds,"mode":"offline-read-only"]
                print(String(decoding:try JSONSerialization.data(withJSONObject:summary,options:[.sortedKeys]),as:UTF8.self))
                return
            }
            if arguments == ["--help"] {
                print("bindrive-sync-plan --input observations.jsonl --database shadow.sqlite --scope SCOPE --domain DOMAIN --scan-id ID")
                print("Offline, read-only input; creates/resumes only its own private shadow ledger. No production activation.")
                print("Read-only: --verify-directory-deletion (JSON request, receipt and prior records on stdin)")
                print("Metadata only: --inspect-local --root ROOT --input paths.jsonl (private per-item output on stdout)")
                print("Read-only: --inspect-cleanup-holds --plan PLAN --scope SCOPE --root-identity ID --input paths.jsonl")
                print("Read-only: --inspect-cleanup-overlaps --plan PLAN --scope SCOPE --root-identity ID --input paths.jsonl")
                return
            }
            guard arguments.count == 10 else { throw KernelError.invalidInput }
            var options: [String: String] = [:]
            for i in stride(from: 0, to: arguments.count, by: 2) {
                guard ["--input", "--database", "--scope", "--domain", "--scan-id"].contains(arguments[i]), options[arguments[i]] == nil else { throw KernelError.invalidInput }
                options[arguments[i]] = arguments[i + 1]
            }
            guard let input = options["--input"], let database = options["--database"],
                  let scope = options["--scope"], let domain = options["--domain"], let scanID = options["--scan-id"] else { throw KernelError.invalidInput }
            let inputURL = URL(fileURLWithPath: input), databaseURL = URL(fileURLWithPath: database)
            guard inputURL.standardizedFileURL != databaseURL.standardizedFileURL else { throw KernelError.invalidInput }
            let before = try await lines(inputURL) { _ in }
            let store = try SyncKernelStore(url: databaseURL, scopeID: scope, domainID: domain,
                                            create: !FileManager.default.fileExists(atPath: databaseURL.path))
            try await store.beginScan(id: scanID, sourceDigest: before.0, expectedCount: before.1)
            let after = try await lines(inputURL) { line in
                let input = try JSONDecoder().decode(ReconciliationInput.self, from: line)
                try await store.recordPlan(scanID: scanID, input: input)
            }
            guard before == after else { throw KernelError.conflict }
            try await store.finishScan(id: scanID)
            let output: [String: Any] = ["schema": 1, "mode": "shadow", "scanComplete": true,
                "observations": after.1, "sourceSHA256": after.0, "actions": try await store.planSummary(scanID: scanID),
                "productionActivated": false, "remoteWrites": 0]
            print(String(decoding: try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys]), as: UTF8.self))
        } catch {
            // Keep paths and data out of command-line diagnostics.
            fputs("Shadow planning failed; input and partial ledger retained (\(String(describing: type(of: error)))).\n", stderr)
            exit(1)
        }
    }
}
