import Foundation

public struct ObjectFeedRequest: Codable, Equatable, Sendable {
    public let epoch: String
    public let through: Int64
    public let after_id: String
    public let after_sequence: Int64
    public let limit: Int
}

public struct ObjectFeedPage: Decodable, Sendable {
    public struct Row: Decodable, Sendable {
        public let id: String
        public let sequence: Int64?
        public let record: NASObjectRecord?
    }
    public let epoch: String
    public let through: Int64
    public let next_id: String?
    public let next_sequence: Int64
    public let complete: Bool
    public let rows: [Row]?
}

public protocol ObjectFeedTransport: Sendable {
    func feedHead(scope: String, client: String) async throws -> ObjectFeedPage
    func feedPage(scope: String, client: String, request: ObjectFeedRequest, snapshot: Bool) async throws -> ObjectFeedPage
}

/// A separate metadata projection. Receiving a tombstone here cannot submit a
/// deletion, retire a protected body, signal Finder, or acknowledge an operation.
public actor ObjectFeedShadow {
    private let db: SQLiteConnection
    private let scope: String
    private let client: String

    public init(url: URL, scope: String, client: String) throws {
        let create = !FileManager.default.fileExists(atPath: url.path)
        db = try SQLiteConnection(url: url, create: create)
        self.scope = scope
        self.client = client
        if create {
            try db.transaction {
                try db.execute("CREATE TABLE feed_binding(scope TEXT NOT NULL,client TEXT NOT NULL)")
                try db.execute("INSERT INTO feed_binding VALUES(?,?)", [.text(scope),.text(client)])
                try db.execute("CREATE TABLE shadow_rows(id TEXT PRIMARY KEY,native TEXT NOT NULL UNIQUE,payload TEXT NOT NULL,retired INTEGER NOT NULL)")
                try db.execute("CREATE TABLE feed_cursor(slot INTEGER PRIMARY KEY CHECK(slot=1),epoch TEXT NOT NULL,phase TEXT NOT NULL,water INTEGER NOT NULL,id TEXT NOT NULL,seq INTEGER NOT NULL)")
            }
        }
        guard try db.rows("SELECT scope,client FROM feed_binding") == [[scope,client]] else { throw KernelError.wrongScope }
    }

    /// Finish any interrupted window, then catch up through the head observed
    /// at entry. Concurrent writes cannot keep this call paging indefinitely.
    public func receive(_ source: any ObjectFeedTransport) async throws -> Int64 {
        let head = try await source.feedHead(scope: scope, client: client)
        guard KernelEncoding.validHash(head.epoch), head.through >= 0 else { throw KernelError.unverifiedReceipt }
        try db.transaction {
            try db.execute("INSERT OR IGNORE INTO feed_cursor VALUES(1,?,'snapshot',?,'',0)", [.text(head.epoch),.integer(head.through)])
        }
        while true {
            try Task.checkCancellation()
            guard let row = try db.rows("SELECT epoch,phase,water,id,seq FROM feed_cursor WHERE slot=1").first,
                  row[0] == head.epoch, let phase = row[1], let water = row[2].flatMap(Int64.init),
                  water <= head.through, let id = row[3], let seq = row[4].flatMap(Int64.init) else { throw KernelError.conflict }
            if phase == "caught" {
                guard seq == water else { throw KernelError.conflict }
                if water == head.through { return water }
                try db.execute("UPDATE feed_cursor SET phase='delta',water=? WHERE slot=1 AND epoch=? AND phase='caught' AND water=? AND seq=?",
                               [.integer(head.through),.text(head.epoch),.integer(water),.integer(seq)])
                guard db.changes == 1 else { throw KernelError.staleLease }
                continue
            }
            let snapshot = phase == "snapshot"
            guard snapshot || phase == "delta" else { throw KernelError.schemaMismatch }
            let request = ObjectFeedRequest(epoch: head.epoch, through: water, after_id: id, after_sequence: seq, limit: 256)
            let page = try await source.feedPage(scope: scope, client: client, request: request, snapshot: snapshot)
            guard page.epoch == request.epoch, page.through == water, let entries = page.rows,
                  entries.count <= request.limit else { throw KernelError.unverifiedReceipt }
            try db.transaction {
                var lastID = id
                var lastSeq = seq
                for entry in entries {
                    if snapshot {
                        guard entry.id > lastID, entry.sequence == nil, entry.record != nil else { throw KernelError.unverifiedReceipt }
                        lastID = entry.id
                    } else {
                        guard let n = entry.sequence, n > lastSeq, n <= water else { throw KernelError.unverifiedReceipt }
                        lastSeq = n
                    }
                    if let record = entry.record {
                        try record.validateReference(scope: scope, client: client, objectID: entry.id)
                        let payload = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
                        let insert = "INSERT INTO shadow_rows VALUES(?,?,?,?)"
                        let replace = " ON CONFLICT(id) DO UPDATE SET payload=excluded.payload,retired=excluded.retired WHERE native=excluded.native"
                        try db.execute(snapshot ? insert : insert + replace, [.text(entry.id),.text(record.native_id),.text(payload),.integer(record.deleted ? 1 : 0)])
                        guard db.changes == 1 else { throw KernelError.conflict }
                    } else {
                        try db.execute("UPDATE shadow_rows SET retired=1 WHERE id=?", [.text(entry.id)])
                        guard db.changes == 1 else { throw KernelError.conflict }
                    }
                }
                let nextID = page.next_id ?? ""
                if snapshot {
                    guard page.next_sequence == 0, nextID >= lastID, page.complete || nextID > id else { throw KernelError.unverifiedReceipt }
                } else {
                    guard nextID.isEmpty, page.next_sequence == (page.complete ? water : lastSeq),
                          page.complete || lastSeq > seq else { throw KernelError.unverifiedReceipt }
                }
                let nextPhase = page.complete ? "caught" : phase
                try db.execute("UPDATE feed_cursor SET phase=?,id=?,seq=? WHERE slot=1 AND epoch=? AND phase=? AND water=? AND id=? AND seq=?",
                               [.text(nextPhase),.text(page.complete ? "" : nextID),.integer(page.complete ? water : page.next_sequence),
                                .text(head.epoch),.text(phase),.integer(water),.text(id),.integer(seq)])
                guard db.changes == 1 else { throw KernelError.staleLease }
            }
        }
    }
}
