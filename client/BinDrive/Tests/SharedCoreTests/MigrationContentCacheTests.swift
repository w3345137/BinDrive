import Foundation
import CryptoKit
import SQLite3
import Darwin
import XCTest
@testable import BinDriveCore
final class MigrationContentCacheTests: XCTestCase {
 func testVerifiedCloneAndRejections() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("bindrive-cache-test-" + UUID().uuidString)
  try FileManager.default.createDirectory(at: root.appendingPathComponent("data/folder"), withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let bytes = Data("local resident content".utf8)
  let sha = SHA256.hash(data: bytes).map { String(format:"%02x", $0) }.joined()
  let source = root.appendingPathComponent("data/folder/file")
  try bytes.write(to: source)
  var db: OpaquePointer?
  XCTAssertTrue(sqlite3_open(root.appendingPathComponent("index.sqlite").path, &db) == SQLITE_OK)
  XCTAssertTrue(sqlite3_exec(db, "CREATE TABLE identity(slot INTEGER PRIMARY KEY,scope TEXT); INSERT INTO identity VALUES(1,'newscope'); CREATE TABLE bodies(sha256 TEXT PRIMARY KEY,size INTEGER,path TEXT); INSERT INTO bodies VALUES('\(sha)',\(bytes.count),'folder/file');", nil,nil,nil) == SQLITE_OK)
  sqlite3_close(db)
  func restore(_ scope: String = "newscope", _ filename: String = "result") throws -> Bool {
   try MigrationContentCache.restore(root:root,scope:scope,sha256:sha,size:Int64(bytes.count),to:root.appendingPathComponent(filename))
  }
  XCTAssertTrue(try restore("oldscope") == false)
  XCTAssertTrue(try restore())
  XCTAssertTrue(try Data(contentsOf:root.appendingPathComponent("result")) == bytes)
  XCTAssertTrue(try restore() == false) // never overwrite an existing destination
  XCTAssertTrue(try Data(contentsOf:source) == bytes)
  try Data(repeating: 120, count:bytes.count).write(to:source)
  XCTAssertTrue(try restore("newscope","corrupt") == false)
  XCTAssertTrue(!FileManager.default.fileExists(atPath:root.appendingPathComponent("corrupt").path))
  try FileManager.default.removeItem(at:source)
  try FileManager.default.createSymbolicLink(at:source,withDestinationURL:root.appendingPathComponent("result"))
  XCTAssertTrue(try restore("newscope","symlink") == false)
  print("PASS: exact bytes, scope isolation, APFS clone, existing destination protection, corruption rejection, symlink rejection")
 }
}
