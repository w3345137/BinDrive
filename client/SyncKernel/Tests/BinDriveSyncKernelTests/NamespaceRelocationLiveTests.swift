import XCTest
@testable import BinDriveSyncKernel
final class NamespaceRelocationLiveTests: XCTestCase {
 func testCopiedAuditLedgerReopens() async throws {
  guard let base = ProcessInfo.processInfo.environment["BINDRIVE_REOPEN_FIXTURE"] else { throw XCTSkip("Isolated audit fixture required") }
  let url=URL(fileURLWithPath:base)
  let m=try JSONSerialization.jsonObject(with:Data(contentsOf:url.appendingPathComponent("manifest.json"))) as! [String:Any]
  for _ in 0..<2 {
   let store=try SyncKernelStore(url:url.appendingPathComponent("kernel.sqlite"),scopeID:m["scope"] as! String,domainID:m["domain"] as! String)
   let version=try await store.objectVersion("nas-remote-d60139f0cd3846d7a9ddd1cb4e2c5fa7bf4cfc7e9d99023c644009c6fad82cc7")
   XCTAssertEqual(version?.record.observation.path,"发票/验收单.xlsx")
  }
 }
 func testCopiedPendingIntentRelocation() async throws {
  guard let base = ProcessInfo.processInfo.environment["BINDRIVE_RELOCATION_FIXTURE"] else { throw XCTSkip("Isolated fixture required") }
  let url=URL(fileURLWithPath:base)
  let m=try JSONSerialization.jsonObject(with:Data(contentsOf:url.appendingPathComponent("manifest.json"))) as! [String:Any]
  let s=try SyncKernelStore(url:url.appendingPathComponent("kernel.sqlite"),scopeID:m["scope"] as! String,domainID:m["domain"] as! String)
  let id="nas-remote-d60139f0cd3846d7a9ddd1cb4e2c5fa7bf4cfc7e9d99023c644009c6fad82cc7"
  guard let old=try await s.baselineIntent(objectID:id) else { throw XCTSkip("Pending fixture absent") }
  let o=old.observation, r=old.request, e=r.expected
  let path="发票/验收单.xlsx"
  let observation=KernelBaselineObservation(domainID:o.domainID,rootIdentity:o.rootIdentity,parentID:o.parentID,
    local:.init(objectID:id,path:path,kind:.file,presence:.placeholder,generation:o.local.generation),namespaceBase:o.namespaceBase)
  func request(_ hash:String) throws -> NASBaselineImport {
   .init(scope:r.scope,client:r.client,decision:UUID().uuidString,nativeID:id,parent:r.parent,
    localGeneration:r.local_generation,localPresence:r.local_presence,localSHA256:r.local_sha256,evidenceDigest:try observation.evidenceDigest(),
    expected:.init(path:path,kind:e.kind,device:e.device,inode:e.inode,size:e.size,mtime_ns:e.mtime_ns,ctime_ns:e.ctime_ns,sha256:hash,md5:e.md5,physical_id:e.physical_id))
  }
  do { try await s.relocatePendingNamespaceImport(from:old,to:.init(observation:observation,request:request(String(repeating:"a",count:64)))); XCTFail("Changed body accepted") } catch {}
  let fresh=KernelBaselineIntent(observation:observation,request:try request(e.sha256))
  try await s.relocatePendingNamespaceImport(from:old,to:fresh)
  let saved=try await s.baselineIntent(objectID:id);XCTAssertEqual(saved,fresh)
  let reopened=try SyncKernelStore(url:url.appendingPathComponent("kernel.sqlite"),scopeID:m["scope"] as! String,domainID:m["domain"] as! String)
  let replay=try await reopened.baselineIntent(objectID:id);XCTAssertEqual(replay,fresh)
 }
 func testCopiedLedgerRelocation() async throws {
  guard let base = ProcessInfo.processInfo.environment["BINDRIVE_RELOCATION_FIXTURE"] else { throw XCTSkip("Explicit isolated ledger fixture required") }
  let url = URL(fileURLWithPath: base)
  let m = try JSONSerialization.jsonObject(with: Data(contentsOf: url.appendingPathComponent("manifest.json"))) as! [String:Any]
  let s = try SyncKernelStore(url: url.appendingPathComponent("kernel.sqlite"),scopeID:m["scope"] as! String,domainID:m["domain"] as! String)
  let epoch=m["epoch"] as! String, hash=m["sourceNamespaceSHA256"] as! String
  let moved = try await s.relocatedNamespacePath("0-Now/发票/a/b.pdf",epoch:epoch,sourceSHA256:hash)
  XCTAssertEqual(moved,"发票/a/b.pdf")
  let neighbor = try await s.relocatedNamespacePath("0-Now/发票其他/a.pdf",epoch:epoch,sourceSHA256:hash)
  XCTAssertEqual(neighbor,"0-Now/发票其他/a.pdf")
  let stale = try await s.relocatedNamespacePath("0-Now/发票/a.pdf",epoch:"other-epoch",sourceSHA256:hash)
  XCTAssertEqual(stale,"0-Now/发票/a.pdf")
 }
}
