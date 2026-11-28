import Foundation

/// A historical directory observation, not a mutation or proof of deletion.
/// Before acting on it, callers must obtain fresh, complete local and NAS
/// evidence and reconcile it against a committed common baseline.
public struct NASDirectoryDiscoveryEvent: Codable, Equatable, Sendable {
    public let sequence: Int64
    public let directory, name, kind: String
    public let before, after: NASInventoryEntry?

    func validate() throws {
        guard sequence > 0, directory.isEmpty || KernelEncoding.validPath(directory),
              KernelEncoding.validToken(name), !name.contains("/"), name != ".", name != ".." else {
            throw KernelError.unverifiedReceipt
        }
        if let before { try before.validate(); guard before.name == name else { throw KernelError.unverifiedReceipt } }
        if let after { try after.validate(); guard after.name == name else { throw KernelError.unverifiedReceipt } }
        switch kind {
        case "appeared": guard before == nil, after != nil else { throw KernelError.unverifiedReceipt }
        case "changed": guard before != nil, after != nil, before != after else { throw KernelError.unverifiedReceipt }
        case "missing": guard before != nil, after == nil else { throw KernelError.unverifiedReceipt }
        default: throw KernelError.unverifiedReceipt
        }
    }
}

public struct NASDirectoryDiscoveryPage: Codable, Equatable, Sendable {
    public let after, next: Int64
    public let events: [NASDirectoryDiscoveryEvent]

    public func validate(after expectedAfter: Int64, limit: Int) throws {
        guard after == expectedAfter, after >= 0, (1...512).contains(limit), events.count <= limit,
              next == (events.last?.sequence ?? after) else { throw KernelError.unverifiedReceipt }
        var cursor = after
        for event in events {
            try event.validate()
            guard event.sequence > cursor else { throw KernelError.unverifiedReceipt }
            cursor = event.sequence
        }
    }
}

public protocol NASDirectoryDiscoveryTransport: Sendable {
    func discoveryChanges(scope: String, client: String, after: Int64, limit: Int) async throws -> NASDirectoryDiscoveryPage
}

public enum NASDirectoryDiscoveryReceiver {
    /// Transport responses are not durable until the same ledger transaction
    /// records both every hint and the corresponding cursor.
    public static func receiveNext(scope: String, client: String, limit: Int = 128,
                                   ledger: SyncKernelStore, transport: any NASDirectoryDiscoveryTransport) async throws -> Int {
        guard await ledger.scopeID == scope else { throw KernelError.wrongScope }
        let cursor = try await ledger.discoveryCursor(clientID: client)
        try Task.checkCancellation()
        let page = try await transport.discoveryChanges(scope: scope, client: client, after: cursor, limit: limit)
        try Task.checkCancellation()
        try page.validate(after: cursor, limit: limit)
        try await ledger.receiveDiscoveryChanges(page, clientID: client, limit: limit)
        return page.events.count
    }
}

extension SyncKernelStore {
    /// The checkpoint must identify the retained NAS discovery snapshot that
    /// produced the initial namespace. A missing checkpoint never means zero.
    public func initializeDiscoveryCursor(clientID: String, sequence: Int64, sourceDigest: String) throws {
        guard NASObjectWire.token(clientID), sequence >= 0, KernelEncoding.validHash(sourceDigest) else { throw KernelError.invalidInput }
        try db.transaction {
            if let existing = try db.rows("SELECT initial_sequence,source_digest FROM discovery_cursors WHERE client=?", [.text(clientID)]).first {
                guard existing == [String(sequence), sourceDigest] else { throw KernelError.conflict }
                return
            }
            guard try db.scalar("SELECT COUNT(*) FROM discovery_inbox WHERE client=?", [.text(clientID)]) == "0" else { throw KernelError.conflict }
            try db.execute("INSERT INTO discovery_cursors VALUES(?,?,?,?)", [.text(clientID), .integer(sequence), .text(sourceDigest), .integer(sequence)])
        }
    }

    public func discoveryCursor(clientID: String) throws -> Int64 {
        guard NASObjectWire.token(clientID) else { throw KernelError.invalidInput }
        guard let value = try db.scalar("SELECT sequence FROM discovery_cursors WHERE client=?", [.text(clientID)]), let cursor = Int64(value) else { throw KernelError.notReady }
        return cursor
    }

    /// Store every hint and the new cursor atomically. A received hint is
    /// deliberately not a namespace operation or authorization to delete.
    public func receiveDiscoveryChanges(_ page: NASDirectoryDiscoveryPage, clientID: String, limit: Int) throws {
        try page.validate(after: page.after, limit: limit)
        try db.transaction {
            let cursor = try discoveryCursor(clientID: clientID)
            guard page.after == cursor || (page.after < cursor && page.next <= cursor) else { throw KernelError.conflict }
            for event in page.events {
                let value = try KernelEncoding.encode(event)
                if let old = try db.scalar("SELECT payload FROM discovery_inbox WHERE client=? AND sequence=?", [.text(clientID), .integer(event.sequence)]) {
                    guard old == value else { throw KernelError.conflict }
                } else {
                    guard page.after == cursor else { throw KernelError.conflict }
                    try db.execute("INSERT INTO discovery_inbox(client,sequence,payload) VALUES(?,?,?)", [.text(clientID), .integer(event.sequence), .text(value)])
                }
            }
            if page.after == cursor {
                try db.execute("UPDATE discovery_cursors SET sequence=? WHERE client=?", [.integer(page.next), .text(clientID)])
            }
        }
    }

    public func pendingDiscoveryChanges(clientID: String, afterSequence: Int64 = 0, limit: Int = 128,
                                        wrapAround: Bool = false) throws -> [NASDirectoryDiscoveryEvent] {
        guard NASObjectWire.token(clientID), afterSequence >= 0, (1...512).contains(limit) else { throw KernelError.invalidInput }
        _ = try discoveryCursor(clientID: clientID)
        let sql = "SELECT payload FROM discovery_inbox WHERE client=? AND admitted=0 AND sequence>? ORDER BY sequence LIMIT ?"
        var rows = try db.rows(sql, [.text(clientID), .integer(afterSequence), .integer(Int64(limit))])
        if rows.isEmpty, wrapAround, afterSequence > 0 {
            rows = try db.rows(sql, [.text(clientID), .integer(0), .integer(Int64(limit))])
        }
        return try rows.map {
            guard let value = $0[0] else { throw KernelError.schemaMismatch }
            return try JSONDecoder().decode(NASDirectoryDiscoveryEvent.self, from: Data(value.utf8))
        }
    }

    /// Directory listings are change notifications. Once a later observation
    /// of this exact name is settled, keep the older hints as history. Never
    /// consume an import intent, infer a deletion, or write a file here.
    @discardableResult
    public func coalesceSettledFileHints(clientID: String) throws -> Int {
        let candidates = try db.rows("""
            WITH page AS (
                SELECT sequence,admitted,json_extract(payload,'$.directory') AS dir,
                       json_extract(payload,'$.name') AS name FROM discovery_inbox
                WHERE client=? AND sequence>=(SELECT MIN(sequence) FROM discovery_inbox WHERE client=? AND admitted=0)
                ORDER BY sequence LIMIT 8192
            ), ranked AS (
                SELECT *,MAX(sequence) OVER (PARTITION BY dir,name) AS last FROM page
            )
            SELECT p.sequence,p.last FROM ranked p JOIN discovery_resolutions r ON r.client=? AND r.sequence=p.last
            WHERE p.admitted=0 AND p.sequence<p.last AND r.kind IN ('current','committed-delete','committed-move')
            AND NOT EXISTS (SELECT 1 FROM discovery_imports f WHERE f.client=r.client AND f.sequence=p.sequence)
            ORDER BY p.sequence LIMIT 128
            """, [.text(clientID), .text(clientID), .text(clientID)])
        guard !candidates.isEmpty else { return 0 }
        return try db.transaction {
            var count = 0
            for row in candidates {
                guard let seq = row[0].flatMap(Int64.init), let last = row[1].flatMap(Int64.init) else { throw KernelError.schemaMismatch }
                let key: [SQLValue] = [.text(clientID), .integer(seq)]
                guard let pair = try db.rows("""
                    SELECT i.payload,w.payload,r.kind,r.payload FROM discovery_inbox i
                    JOIN discovery_inbox w ON w.client=i.client AND w.sequence=? AND w.admitted=1
                    JOIN discovery_resolutions r ON r.client=w.client AND r.sequence=w.sequence
                    WHERE i.client=? AND i.sequence=? AND i.admitted=0
                      AND NOT EXISTS (SELECT 1 FROM discovery_imports f WHERE f.client=i.client AND f.sequence=i.sequence)
                    """, [.integer(last)] + key).first, let raw = pair[0], let laterRaw = pair[1], let proof = pair[3] else { continue }
                let hint = try JSONDecoder().decode(NASDirectoryDiscoveryEvent.self, from: Data(raw.utf8))
                let later = try JSONDecoder().decode(NASDirectoryDiscoveryEvent.self, from: Data(laterRaw.utf8))
                guard hint.sequence < later.sequence, hint.directory.utf8.elementsEqual(later.directory.utf8),
                      hint.name.utf8.elementsEqual(later.name.utf8),
                      [hint.before,hint.after,later.before,later.after].compactMap({ $0 }).allSatisfy({ $0.kind == "file" && $0.links == 1 }) else { continue }
                let path = [hint.directory,hint.name].filter { !$0.isEmpty }.joined(separator: "/")
                let live = try liveObjectVersion(path: path)
                switch pair[2] {
                case "current":
                    let record = try JSONDecoder().decode(NASObjectRecord.self, from: Data(proof.utf8))
                    guard later.after != nil, record.client == clientID, live?.record == record else { continue }
                    let state = try objectState(record.native_id)
                    guard state == nil || (state!.remoteConfirmed && !state!.pendingProjection) else { continue }
                case "committed-move", "committed-delete":
                    guard later.kind == "missing", live == nil else { continue }
                default: continue
                }
                try db.execute("INSERT INTO discovery_resolutions VALUES(?,?,?,?)", key + [.text("coalesced"), .text(String(last))])
                try db.execute("UPDATE discovery_inbox SET admitted=1 WHERE client=? AND sequence=? AND admitted=0", key)
                guard db.changes == 1 else { throw KernelError.conflict }
                count += 1
            }
            return count
        }
    }

    /// Suggestions for one pass over the inbox. A later resolution on the same
    /// exact NAS name is only a lookup key; admission checks the full chain.
    public func laterDiscoveryResolutions(clientID: String) throws -> [Int64: Int64] {
        let rows = try db.rows("""
            WITH scoped AS (
              SELECT i.sequence,i.admitted,json_extract(i.payload,'$.directory') AS dir,
                     json_extract(i.payload,'$.name') AS name,json_extract(i.payload,'$.kind') AS event_kind,r.kind,r.payload AS proof
              FROM discovery_inbox i LEFT JOIN discovery_resolutions r USING(client,sequence)
              WHERE i.client=? AND i.sequence>=(SELECT MIN(sequence) FROM discovery_inbox WHERE client=? AND admitted=0)
            ), history AS (
              SELECT s.sequence,s.admitted,s.event_kind,
                MIN(CASE WHEN s.admitted=1 AND s.kind='current'
                    AND json_extract(s.proof,'$.id')=v.remote_id
                    AND json_extract(s.proof,'$.native_id')=v.object_id
                    AND json_extract(s.proof,'$.observation.path')=v.path THEN s.sequence END)
                OVER (PARTITION BY s.dir,s.name ORDER BY s.sequence
                      ROWS BETWEEN 1 FOLLOWING AND UNBOUNDED FOLLOWING) AS historical,
                MIN(CASE WHEN s.admitted=1 AND (
                  (s.kind='current' AND json_extract(s.proof,'$.id')=v.remote_id
                    AND json_extract(s.proof,'$.revision')=json_extract(v.payload,'$.record.revision'))
                  OR (s.kind='refresh' AND EXISTS (
                    SELECT 1 FROM json_each(s.proof,'$.after') a
                    WHERE json_extract(a.value,'$.id')=v.remote_id
                      AND json_extract(a.value,'$.revision')=json_extract(v.payload,'$.record.revision')))
                ) THEN s.sequence END)
                OVER (PARTITION BY s.dir,s.name ORDER BY s.sequence
                      ROWS BETWEEN 1 FOLLOWING AND UNBOUNDED FOLLOWING) AS witness
              FROM scoped s LEFT JOIN object_versions v ON v.deleted=0
                AND v.path=CASE WHEN s.dir='' THEN s.name ELSE s.dir || '/' || s.name END
            )
            SELECT sequence,CASE WHEN event_kind IN ('appeared','changed') AND historical IS NOT NULL
                THEN MIN(historical,COALESCE(witness,historical)) ELSE witness END AS candidate
            FROM history WHERE admitted=0 AND candidate IS NOT NULL
            """, [.text(clientID), .text(clientID)])
        var result: [Int64: Int64] = [:]
        for row in rows {
            guard let seq = row[0].flatMap(Int64.init), let witness = row[1].flatMap(Int64.init) else { throw KernelError.schemaMismatch }
            result[seq] = witness
        }
        return result
    }

    public func resolveSupersededDiscovery(_ event: NASDirectoryDiscoveryEvent, through witness: Int64,
                                           head: NASObjectRecord) throws -> Bool {
        let o = head.observation
        guard witness > event.sequence, !head.deleted, o.kind == "file",
              o.physical_id.map(KernelEncoding.validHash) == true,
              ["appeared","changed","missing"].contains(event.kind),
              var previous = event.kind == "missing" ? event.before : event.after,
              previous.kind == "file", previous.links == 1,
              [event.directory,event.name].filter({ !$0.isEmpty }).joined(separator: "/").utf8.elementsEqual(o.path.utf8)
        else { return false }
        // Accepted pages are append-only; a past sequence cannot be inserted
        // or have its payload replaced. Read the interval outside the writer.
        let rows = try db.rows("""
            SELECT payload FROM discovery_inbox WHERE client=? AND sequence>? AND sequence<=?
              AND json_extract(payload,'$.directory')=? AND json_extract(payload,'$.name')=?
            ORDER BY sequence
            """, [.text(head.client), .integer(event.sequence), .integer(witness), .text(event.directory), .text(event.name)])
        var last = event.sequence
        for row in rows {
            guard let raw = row[0] else { throw KernelError.schemaMismatch }
            let next = try JSONDecoder().decode(NASDirectoryDiscoveryEvent.self, from: Data(raw.utf8))
            guard let after = next.after, after.kind == "file", after.links == 1 else { return false }
            if event.kind == "missing", last == event.sequence {
                guard next.kind == "appeared", next.before == nil,
                      after.device == previous.device, after.inode == previous.inode,
                      after.device == o.device, after.inode == o.inode else { return false }
            } else {
                guard next.kind == "changed", next.before == previous else { return false }
            }
            previous = after
            last = next.sequence
        }
        guard last == witness else { return false }
        let key: [SQLValue] = [.text(head.client), .integer(event.sequence)]
        return try db.transaction {
            guard let row = try db.rows("SELECT payload,admitted FROM discovery_inbox WHERE client=? AND sequence=?", key).first,
                  row[0] == (try KernelEncoding.encode(event)), row[1] == "0",
                  try objectVersion(head.native_id)?.record == head,
                  let proof = try db.rows("""
                    SELECT r.kind,r.payload FROM discovery_resolutions r JOIN discovery_inbox i USING(client,sequence)
                    WHERE r.client=? AND r.sequence=? AND i.admitted=1
                    """, [.text(head.client), .integer(witness)]).first, let raw = proof[1] else { return false }
            let state = try objectState(head.native_id)
            guard state == nil || (state!.remoteConfirmed && !state!.pendingProjection) else { return false }
            let observed: NASObjectObservation
            switch proof[0] {
            case "current":
                let record = try JSONDecoder().decode(NASObjectRecord.self, from: Data(raw.utf8))
                guard record.id == head.id, record.native_id == head.native_id, record.client == head.client,
                      !record.deleted, record.observation.kind == "file",
                      record.observation.path.utf8.elementsEqual(o.path.utf8),
                      record.observation.physical_id.map(KernelEncoding.validHash) == true,
                      event.kind != "missing" || record == head else { return false }
                observed = record.observation
            case "refresh":
                let receipt = try JSONDecoder().decode(NASObjectRefreshReceipt.self, from: Data(raw.utf8))
                guard receipt.after.contains(head) else { return false }
                observed = o
            default: return false
            }
            guard previous.device == observed.device, previous.inode == observed.inode,
                  previous.size == observed.size, previous.mtime_ns == observed.mtime_ns,
                  previous.ctime_ns == observed.ctime_ns else { return false }
            try db.execute("INSERT INTO discovery_resolutions VALUES(?,?,?,?)", key + [.text("superseded"), .text(String(witness))])
            try db.execute("UPDATE discovery_inbox SET admitted=1 WHERE client=? AND sequence=? AND admitted=0", key)
            guard db.changes == 1 else { throw KernelError.conflict }
            return true
        }
    }

    /// A committed content replacement explains disappearance of the old inode.
    /// Only acknowledge the observation; Finder and both file bodies are untouched.
    public func resolveReplacedGeneration(_ event: NASDirectoryDiscoveryEvent, clientID: String) throws -> Bool {
        guard ["missing", "appeared", "changed"].contains(event.kind),
              let hint = event.kind == "missing" ? event.before : event.after,
              hint.kind == "file", hint.links == 1 else { return false }
        let path = [event.directory, event.name].filter { !$0.isEmpty }.joined(separator: "/")
        guard let current = try liveObjectVersion(path: path), current.record.client == clientID,
              current.record.observation.kind == "file", current.record.observation.inode != hint.inode,
              let state = try objectState(current.record.native_id), state.remoteConfirmed, !state.pendingProjection else { return false }
        let head = current.record
        let ids = try db.rows("SELECT id FROM operations WHERE object_id=? AND action='uploadChange' AND state='committed' ORDER BY sequence DESC",
                              [.text(head.native_id)])
        for row in ids {
            guard let id = row[0], let change = try nativeChange(operationID: id), change.contentID == id else { continue }
            let old = change.original.record, original = old.observation
            guard old.id == head.id, old.native_id == head.native_id, old.client == clientID,
                  original.path.utf8.elementsEqual(path.utf8), original.kind == hint.kind,
                  original.device == hint.device, original.inode == hint.inode, original.size == hint.size,
                  original.ctime_ns == hint.ctime_ns, original.mtime_ns == hint.mtime_ns,
                  let request = try boundObjectMutation(operationID: id), request.scope == scopeID,
                  request.action == "replace", request.expected_revision == old.revision,
                  let receipt = try objectMutationReceipt(operationID: id) else { continue }
            try receipt.validate(for: request)
            let replacement = receipt.object.observation, live = head.observation
            guard receipt.object.id == head.id, receipt.object.native_id == head.native_id,
                  receipt.object.client == clientID, replacement.path.utf8.elementsEqual(path.utf8),
                  replacement.physical_id != nil, replacement.physical_id == live.physical_id,
                  replacement.device == live.device, replacement.inode == live.inode,
                  replacement.sha256 == live.sha256, replacement.size == live.size else { continue }
            let key: [SQLValue] = [.text(clientID), .integer(event.sequence)]
            return try db.transaction {
                guard try objectVersion(head.native_id)?.record == head,
                      let state = try objectState(head.native_id), state.remoteConfirmed, !state.pendingProjection,
                      try db.scalar("SELECT payload FROM discovery_inbox WHERE client=? AND sequence=? AND admitted=0", key)
                        == (try KernelEncoding.encode(event)) else { return false }
                try db.execute("INSERT INTO discovery_resolutions VALUES(?,?,?,?)", key + [.text("committed-replace"), .text(try KernelEncoding.encode(id))])
                try db.execute("UPDATE discovery_inbox SET admitted=1 WHERE client=? AND sequence=? AND admitted=0", key)
                guard db.changes == 1 else { throw KernelError.conflict }
                return true
            }
        }
        return false
    }

    /// A native rename records the old path and version before submission.
    /// Match the exact old observation and its committed move receipt. An
    /// appearance additionally needs a fresh NAS listing proving old-path absence.
    public func resolveDiscoveryCommittedMove(_ event: NASDirectoryDiscoveryEvent, clientID: String,
                                              authoritativeAbsence: NASMissingDescendantProof? = nil) throws {
        try event.validate()
        guard ["missing", "appeared"].contains(event.kind),
              let hint = event.kind == "missing" ? event.before : event.after else { throw KernelError.conflict }
        let path = [event.directory, event.name].filter { !$0.isEmpty }.joined(separator: "/")
        if event.kind == "appeared", authoritativeAbsence == nil { throw KernelError.notReady }
        struct Proof: Codable {
            let change: KernelNativeChange
            let receipt: NASObjectMutationReceipt
            let absence: NASMissingDescendantProof?
        }
        try db.transaction {
            let key: [SQLValue] = [.text(clientID), .integer(event.sequence)]
            guard let row = try db.rows("SELECT payload,admitted FROM discovery_inbox WHERE client=? AND sequence=?", key).first,
                  row[0] == (try KernelEncoding.encode(event)) else { throw KernelError.conflict }
            if row[1] == "1" {
                guard try db.scalar("SELECT kind FROM discovery_resolutions WHERE client=? AND sequence=?", key)
                    == "committed-move" else { throw KernelError.conflict }
                return
            }
            guard row[1] == "0" else { throw KernelError.schemaMismatch }
            if let authoritativeAbsence {
                try requireDiscoveryAbsence(authoritativeAbsence, path: path, clientID: clientID)
            }
            let candidates = try db.rows("""
                SELECT c.payload FROM native_changes c
                JOIN operations o ON o.id=c.id || '-move' AND o.object_id=c.object_id
                WHERE o.action='moveRemote' AND o.state='committed'
                  AND json_extract(c.payload,'$.original.record.observation.path')=?
                """, [.text(path)])
            var match: Proof?
            for candidate in candidates {
                guard let raw = candidate[0] else { throw KernelError.schemaMismatch }
                let change = try JSONDecoder().decode(KernelNativeChange.self, from: Data(raw.utf8))
                let before = change.original.record, old = before.observation
                guard change.action == "modify", before.client == clientID, !before.deleted,
                      old.path == path, change.relativePath != path,
                      old.kind == hint.kind, old.device == hint.device, old.inode == hint.inode,
                      old.kind == "directory" || (old.mtime_ns == hint.mtime_ns && old.ctime_ns == hint.ctime_ns && old.size == hint.size),
                      let identity = old.physical_id, KernelEncoding.validHash(identity),
                      let request = try boundObjectMutation(operationID: change.moveID), request.action == "move",
                      request.scope == scopeID, request.client == clientID, request.native_id == before.native_id,
                      request.object_id == before.id, request.expected_revision == before.revision,
                      let receipt = try objectMutationReceipt(operationID: change.moveID) else { continue }
                try receipt.validate(for: request)
                let moved = receipt.object.observation
                guard moved.path == change.relativePath, moved.kind == old.kind, moved.device == old.device,
                      moved.inode == old.inode, moved.physical_id == identity else { continue }
                if old.kind == "directory" {
                    // Adding children inside a directory advances its mtime/ctime before
                    // rename, and rename(2) advances ctime again. Bound pre-move hints
                    // within [old, moved] so post-move reused inodes stay rejected.
                    guard old.mtime_ns <= hint.mtime_ns, hint.mtime_ns <= moved.mtime_ns,
                          old.ctime_ns <= hint.ctime_ns, hint.ctime_ns <= moved.ctime_ns else { continue }
                }
                guard match == nil else { throw KernelError.conflict }
                match = .init(change: change, receipt: receipt, absence: authoritativeAbsence)
            }
            guard let match else { throw KernelError.notReady }
            try db.execute("INSERT INTO discovery_resolutions VALUES(?,?,?,?)", key + [.text("committed-move"), .text(try KernelEncoding.encode(match))])
            try db.execute("UPDATE discovery_inbox SET admitted=1 WHERE client=? AND sequence=? AND admitted=0", key)
            guard db.changes == 1 else { throw KernelError.conflict }
        }
    }

    /// The old name selects a candidate only. The receipt chain below proves identity.
    public func movedFileHead(from path: String, clientID: String) throws -> NASObjectRecord? {
        guard try liveObjectVersion(path: path) == nil else { return nil }
        let rows = try db.rows("""
            SELECT DISTINCT c.object_id FROM native_changes c
            JOIN operations o ON o.id=c.id || '-move' AND o.object_id=c.object_id
            WHERE o.action='moveRemote' AND o.state='committed'
              AND json_extract(c.payload,'$.original.record.observation.path')=? LIMIT 2
            """, [.text(path)])
        guard rows.count == 1, let id = rows[0][0], let head = try objectVersion(id)?.record,
              head.client == clientID, !head.deleted, head.observation.kind == "file",
              head.observation.path != path else { return nil }
        return head
    }

    /// A directory scan can sample an intermediate edit before a later move.
    /// Walk committed CAS receipts backwards from the authenticated current head.
    /// No filesystem mutation or journal replay is involved.
    public func resolveHistoricalFileMove(_ event: NASDirectoryDiscoveryEvent, head: NASObjectRecord,
                                           absence: NASMissingDescendantProof) throws -> Bool {
        try event.validate()
        let path = [event.directory, event.name].filter { !$0.isEmpty }.joined(separator: "/")
        guard ["appeared", "changed", "missing"].contains(event.kind),
              let hint = event.kind == "missing" ? event.before : event.after,
              hint.kind == "file", hint.links == 1, !head.deleted, head.observation.path != path else { return false }
        let key: [SQLValue] = [.text(head.client), .integer(event.sequence)]
        var revision = head.revision
        var chain = [String]()
        var before = Int64.max
        // Read existing immutable receipts in bounded pages. Only admission of
        // the resolved event needs the writer lock and a current head.
        while true {
            try Task.checkCancellation()
            let rows = try db.rows("""
                SELECT o.sequence,o.id,r.payload,b.payload FROM operations o
                JOIN object_receipts r ON r.operation_id=o.id
                JOIN transport_bindings b ON b.operation_id=o.id AND b.protocol='object-v2'
                WHERE o.object_id=? AND o.state='committed' AND o.sequence<?
                ORDER BY o.sequence DESC LIMIT 128
                """, [.text(head.native_id), .integer(before)])
            guard !rows.isEmpty else { return false }
            for row in rows {
                guard let sequence = row[0].flatMap(Int64.init), let id = row[1], let raw = row[2] else { throw KernelError.schemaMismatch }
                before = sequence
                let receipt = try JSONDecoder().decode(NASObjectMutationReceipt.self, from: Data(raw.utf8))
                guard receipt.object.revision == revision else { continue }
                guard let rawRequest = row[3] else { return false }
                let request = try JSONDecoder().decode(NASObjectMutation.self, from: Data(rawRequest.utf8))
                guard request.scope == scopeID,
                      request.client == head.client, request.object_id == head.id, request.native_id == head.native_id,
                      ["move","replace","set-mtime","create-file"].contains(request.action) else { return false }
                try receipt.validate(for: request)
                if chain.isEmpty && receipt.object != head { return false }
                chain.append(id)
                let o = receipt.object.observation
                if o.kind == "file", o.physical_id != nil, o.path.utf8.elementsEqual(path.utf8),
                   o.device == hint.device, o.inode == hint.inode, o.size == hint.size,
                   o.mtime_ns == hint.mtime_ns, o.ctime_ns == hint.ctime_ns {
                    struct Proof: Codable { let head: NASObjectRecord; let operations: [String]; let absence: NASMissingDescendantProof }
                    let proof = try KernelEncoding.encode(Proof(head: head, operations: chain, absence: absence))
                    return try db.transaction {
                        try requireDiscoveryAbsence(absence, path: path, clientID: head.client)
                        guard try objectVersion(head.native_id)?.record == head,
                              let state = try objectState(head.native_id), state.remoteConfirmed, !state.pendingProjection,
                              try db.scalar("SELECT payload FROM discovery_inbox WHERE client=? AND sequence=? AND admitted=0", key)
                                == (try KernelEncoding.encode(event)),
                              try db.scalar("SELECT 1 FROM discovery_imports WHERE client=? AND sequence=?", key) == nil else { return false }
                        try db.execute("INSERT INTO discovery_resolutions VALUES(?,?,?,?)", key + [.text("historical-move"), .text(proof)])
                        try db.execute("UPDATE discovery_inbox SET admitted=1 WHERE client=? AND sequence=? AND admitted=0", key)
                        guard db.changes == 1 else { throw KernelError.conflict }
                        return true
                    }
                }
                revision = request.expected_revision
            }
        }
    }

    public func hasDiscoveryCommittedMove(from path: String, clientID: String) throws -> Bool {
        guard KernelEncoding.validPath(path), NASObjectWire.token(clientID) else { throw KernelError.invalidInput }
        return try db.scalar("""
            SELECT 1 FROM operations o JOIN native_changes c ON c.id || '-move'=o.id AND c.object_id=o.object_id
            WHERE o.action='moveRemote' AND o.state='committed'
              AND json_extract(c.payload,'$.original.record.client')=?
              AND json_extract(c.payload,'$.original.record.observation.path')=? LIMIT 1
            """, [.text(clientID), .text(path)]) != nil
    }

    /// A discovery change may be consumed once its independently validated NAS
    /// refresh receipt is in the durable remote inbox. Projection can remain
    /// pending there if a local edit or other conflict needs attention.
    public func resolveDiscoveryChange(_ event: NASDirectoryDiscoveryEvent, clientID: String,
                                       receipt: NASObjectRefreshReceipt) throws {
        try event.validate(); try receipt.validate()
        let path = [event.directory, event.name].filter { !$0.isEmpty }.joined(separator: "/")
        guard ["appeared", "changed"].contains(event.kind), let afterHint = event.after,
              let beforeHint = event.before ?? (event.kind == "appeared" ? afterHint : nil),
              receipt.request.scope == scopeID, receipt.request.client == clientID,
              let position = receipt.before.firstIndex(where: { $0.id == receipt.request.object_id }),
              receipt.before.indices.contains(position), receipt.after.indices.contains(position) else { throw KernelError.conflict }
        let old = receipt.before[position].observation, fresh = receipt.after[position].observation
        guard old.path == path, fresh.path == path, old.kind == beforeHint.kind, old.kind == afterHint.kind,
              old.device == beforeHint.device, old.device == afterHint.device,
              old.inode == beforeHint.inode, old.inode == afterHint.inode,
              let physical = old.physical_id, KernelEncoding.validHash(physical), fresh.physical_id == physical else { throw KernelError.conflict }
        try db.transaction {
            guard let row = try db.rows("SELECT payload,admitted FROM discovery_inbox WHERE client=? AND sequence=?", [.text(clientID), .integer(event.sequence)]).first,
                  row[0] == (try KernelEncoding.encode(event)),
                  try db.scalar("SELECT payload FROM remote_inbox WHERE client=? AND sequence=?", [.text(clientID), .integer(receipt.sequence)]) == (try KernelEncoding.encode(receipt)) else { throw KernelError.notReady }
            let proof = try KernelEncoding.encode(receipt)
            if row[1] == "1" {
                guard try db.rows("SELECT kind,payload FROM discovery_resolutions WHERE client=? AND sequence=?", [.text(clientID), .integer(event.sequence)]).first == ["refresh", proof] else { throw KernelError.conflict }
                return
            }
            guard row[1] == "0" else { throw KernelError.schemaMismatch }
            try db.execute("INSERT INTO discovery_resolutions VALUES(?,?,?,?)", [.text(clientID), .integer(event.sequence), .text("refresh"), .text(proof)])
            try db.execute("UPDATE discovery_inbox SET admitted=1 WHERE client=? AND sequence=? AND admitted=0", [.text(clientID), .integer(event.sequence)])
            guard db.changes == 1 else { throw KernelError.conflict }
        }
    }

    /// An older hint can also be consumed when a fresh NAS observation exactly
    /// matches the current committed object. This never publishes or deletes.
    public func resolveDiscoveryAlreadyCurrent(_ event: NASDirectoryDiscoveryEvent, clientID: String,
                                               nativeID: String, current: NASObjectObservation,
                                               directoryHead: NASObjectRecord?) throws {
        guard directoryHead == nil || current.kind == "directory" else { throw KernelError.conflict }
        try resolveDiscoveryAlreadyCurrent(event, clientID: clientID, nativeID: nativeID, current: current,
                                           confirmedHead: directoryHead)
    }

    public func resolveDiscoveryAlreadyCurrent(_ event: NASDirectoryDiscoveryEvent, clientID: String,
                                               nativeID: String, current: NASObjectObservation,
                                               confirmedHead: NASObjectRecord? = nil) throws {
        try event.validate(); try current.validate()
        let path = [event.directory, event.name].filter { !$0.isEmpty }.joined(separator: "/")
        guard ["changed", "appeared"].contains(event.kind), let after = event.after,
              current.path == path, current.kind == after.kind,
              current.device == after.device, current.inode == after.inode,
              current.physical_id.map(KernelEncoding.validHash) == true else { throw KernelError.conflict }
        if event.kind == "changed" {
            guard let before = event.before,
                  (current.kind == before.kind && current.device == before.device && current.inode == before.inode) ||
                  (current.kind == "file" && confirmedHead?.observation == current) else { throw KernelError.conflict }
        }
        try db.transaction {
            guard let row = try db.rows("SELECT payload,admitted FROM discovery_inbox WHERE client=? AND sequence=?", [.text(clientID), .integer(event.sequence)]).first,
                  row[0] == (try KernelEncoding.encode(event)),
                  let version = try objectVersion(nativeID), version.record.client == clientID,
                  !version.record.deleted else { throw KernelError.conflict }
            if let confirmedHead {
                guard confirmedHead == version.record, current == confirmedHead.observation || current.isSameDirectoryIgnoringTimes(as: confirmedHead.observation) else { throw KernelError.conflict }
            } else {
                guard version.record.observation == current else { throw KernelError.conflict }
            }
            let state = try objectState(nativeID)
            guard state == nil || (state!.remoteConfirmed && !state!.pendingProjection) else { throw KernelError.inFlight }
            let proof = try KernelEncoding.encode(version.record)
            if row[1] == "1" {
                guard try db.rows("SELECT kind,payload FROM discovery_resolutions WHERE client=? AND sequence=?", [.text(clientID), .integer(event.sequence)]).first == ["current", proof] else { throw KernelError.conflict }
                return
            }
            guard row[1] == "0" else { throw KernelError.schemaMismatch }
            try db.execute("INSERT INTO discovery_resolutions VALUES(?,?,?,?)", [.text(clientID), .integer(event.sequence), .text("current"), .text(proof)])
            try db.execute("UPDATE discovery_inbox SET admitted=1 WHERE client=? AND sequence=? AND admitted=0", [.text(clientID), .integer(event.sequence)])
            guard db.changes == 1 else { throw KernelError.conflict }
        }
    }

    /// Consume only a historical hint already covered by an exact,
    /// committed delete receipt and its persisted tombstone. This performs no
    /// deletion and cannot turn an unproven NAS absence into one.
    public func resolveDiscoveryCommittedDeletion(_ event: NASDirectoryDiscoveryEvent, clientID: String,
                                                  authoritativeAbsence: NASMissingDescendantProof? = nil) throws {
        try event.validate()
        guard ["missing", "appeared", "changed"].contains(event.kind),
              let hint = event.kind == "missing" ? event.before : event.after else { throw KernelError.conflict }
        let path = [event.directory, event.name].filter { !$0.isEmpty }.joined(separator: "/")
        if event.kind != "missing", authoritativeAbsence == nil { throw KernelError.notReady }
        struct Proof: Codable {
            let version: KernelObjectVersion
            let receipt: NASObjectMutationReceipt
            let absence: NASMissingDescendantProof?
        }
        try db.transaction {
            guard let row = try db.rows("SELECT payload,admitted FROM discovery_inbox WHERE client=? AND sequence=?", [.text(clientID), .integer(event.sequence)]).first,
                  row[0] == (try KernelEncoding.encode(event)) else { throw KernelError.conflict }
            if let absence = authoritativeAbsence {
                try requireDiscoveryAbsence(absence, path: path, clientID: clientID)
            }
            var matches: [Proof] = []
            for candidate in try db.rows("SELECT payload FROM object_versions WHERE path=? AND deleted=1", [.text(path)]) {
                guard let raw = candidate[0] else { throw KernelError.schemaMismatch }
                let version = try JSONDecoder().decode(KernelObjectVersion.self, from: Data(raw.utf8))
                let record = version.record, observation = record.observation
                guard record.client == clientID, record.deleted, observation.path == path,
                      observation.kind == hint.kind, observation.device == hint.device, observation.inode == hint.inode,
                      observation.physical_id.map(KernelEncoding.validHash) == true,
                      observation.kind == "directory" || (observation.size == hint.size && observation.mtime_ns == hint.mtime_ns),
                      let id = version.operationID, let operation = try operation(id), operation.action == .deleteRemote,
                      try operationState(id) == "committed", let request = try boundObjectMutation(operationID: id), request.action == "delete",
                      let receipt = try objectMutationReceipt(operationID: id), receipt.object.deleted,
                      record.revision == receipt.object.revision else { continue }
                try receipt.validate(for: request)
                let root = receipt.object.observation.path
                guard (record.id == receipt.object.id && path == root) ||
                    (receipt.object.observation.kind == "directory" && !root.isEmpty && path.hasPrefix(root + "/")) else { continue }
                matches.append(.init(version: version, receipt: receipt, absence: authoritativeAbsence))
            }
            guard matches.count == 1 else { throw KernelError.notReady }
            let proof = try KernelEncoding.encode(matches[0])
            if row[1] == "1" {
                guard try db.rows("SELECT kind,payload FROM discovery_resolutions WHERE client=? AND sequence=?", [.text(clientID), .integer(event.sequence)]).first == ["committed-delete", proof] else { throw KernelError.conflict }
                return
            }
            guard row[1] == "0" else { throw KernelError.schemaMismatch }
            try db.execute("INSERT INTO discovery_resolutions VALUES(?,?,?,?)", [.text(clientID), .integer(event.sequence), .text("committed-delete"), .text(proof)])
            try db.execute("UPDATE discovery_inbox SET admitted=1 WHERE client=? AND sequence=? AND admitted=0", [.text(clientID), .integer(event.sequence)])
            guard db.changes == 1 else { throw KernelError.conflict }
        }
    }

    private func requireDiscoveryAbsence(_ absence: NASMissingDescendantProof, path: String, clientID: String) throws {
        try absence.validate(target: path)
        let ancestor: KernelObjectVersion?
        if absence.ancestorPath.isEmpty {
            guard let raw = try db.scalar("SELECT payload FROM object_versions WHERE path='' AND deleted=0") else { throw KernelError.notReady }
            ancestor = try JSONDecoder().decode(KernelObjectVersion.self, from: Data(raw.utf8))
        } else {
            ancestor = try liveObjectVersion(path: absence.ancestorPath)
        }
        guard let record = ancestor?.record, record.client == clientID,
              record.observation.kind == "directory", record.observation.device == absence.ancestorDevice,
              record.observation.inode == absence.ancestorInode,
              try liveObjectVersion(path: path) == nil else { throw KernelError.conflict }
    }

    public func hasDiscoveryTombstone(path: String, clientID: String) throws -> Bool {
        guard KernelEncoding.validPath(path), NASObjectWire.token(clientID) else { throw KernelError.invalidInput }
        return try db.scalar("SELECT 1 FROM object_versions WHERE path=? AND deleted=1 AND json_extract(payload,'$.record.client')=? LIMIT 1",
                             [.text(path), .text(clientID)]) != nil
    }

    /// State-based reconciliation fallback (absent): settles a historical
    /// discovery hint when both the local kernel ledger and a fresh NAS
    /// ancestor proof independently agree that `path` does not exist.
    /// Performs no deletion and never consumes an event while a live object
    /// or active discovery import exists at `path`.
    public func resolveDiscoveryByAbsentState(_ event: NASDirectoryDiscoveryEvent, clientID: String,
                                              absence: NASMissingDescendantProof) throws -> Bool {
        try event.validate()
        let path = [event.directory, event.name].filter { !$0.isEmpty }.joined(separator: "/")
        guard !path.isEmpty else { return false }
        let key: [SQLValue] = [.text(clientID), .integer(event.sequence)]
        return try db.transaction {
            guard let row = try db.rows("SELECT payload,admitted FROM discovery_inbox WHERE client=? AND sequence=?", key).first,
                  row[0] == (try KernelEncoding.encode(event)) else { throw KernelError.conflict }
            if row[1] == "1" {
                return try db.scalar("SELECT kind FROM discovery_resolutions WHERE client=? AND sequence=?", key) == "state-absent"
            }
            guard row[1] == "0" else { throw KernelError.schemaMismatch }
            guard try db.scalar("SELECT 1 FROM discovery_imports WHERE client=? AND sequence=?", key) == nil else {
                return false
            }
            // requireDiscoveryAbsence verifies ancestor device/inode AND liveObjectVersion(path) == nil.
            try requireDiscoveryAbsence(absence, path: path, clientID: clientID)
            let proof = try KernelEncoding.encode(absence)
            try db.execute("INSERT INTO discovery_resolutions VALUES(?,?,?,?)", key + [.text("state-absent"), .text(proof)])
            try db.execute("UPDATE discovery_inbox SET admitted=1 WHERE client=? AND sequence=? AND admitted=0", key)
            guard db.changes == 1 else { throw KernelError.conflict }
            return true
        }
    }

    /// State-based reconciliation fallback (present): settles a stale
    /// historical discovery hint (including superseded missing/replaced-inode
    /// hints) once a fresh live NAS observation and fresh NAS object head both
    /// match the settled Mac kernel object record bit-for-bit.
    public func resolveDiscoveryByConvergedState(_ event: NASDirectoryDiscoveryEvent, clientID: String,
                                                 nativeID: String, fresh: NASObjectObservation,
                                                 confirmedHead: NASObjectRecord) throws -> Bool {
        try event.validate()
        try fresh.validate()
        let path = [event.directory, event.name].filter { !$0.isEmpty }.joined(separator: "/")
        guard !path.isEmpty,
              !confirmedHead.deleted,
              confirmedHead.client == clientID,
              confirmedHead.native_id == nativeID,
              confirmedHead.observation.path.utf8.elementsEqual(path.utf8),
              confirmedHead.observation.physical_id.map(KernelEncoding.validHash) == true,
              fresh.path.utf8.elementsEqual(path.utf8),
              fresh == confirmedHead.observation
                || fresh.receiptFormat(of: confirmedHead.observation) == confirmedHead.observation
                || fresh.isSameDirectoryIgnoringTimes(as: confirmedHead.observation)
        else { return false }
        let key: [SQLValue] = [.text(clientID), .integer(event.sequence)]
        return try db.transaction {
            guard let row = try db.rows("SELECT payload,admitted FROM discovery_inbox WHERE client=? AND sequence=?", key).first,
                  row[0] == (try KernelEncoding.encode(event)) else { throw KernelError.conflict }
            let proof = try KernelEncoding.encode(confirmedHead)
            if row[1] == "1" {
                return try db.rows("SELECT kind,payload FROM discovery_resolutions WHERE client=? AND sequence=?", key).first == ["state-current", proof]
            }
            guard row[1] == "0" else { throw KernelError.schemaMismatch }
            guard try db.scalar("SELECT 1 FROM discovery_imports WHERE client=? AND sequence=?", key) == nil,
                  let version = try objectVersion(nativeID),
                  version.record == confirmedHead else { return false }
            let state = try objectState(nativeID)
            guard state == nil || (state!.remoteConfirmed && !state!.pendingProjection) else { return false }
            try db.execute("INSERT INTO discovery_resolutions VALUES(?,?,?,?)", key + [.text("state-current"), .text(proof)])
            try db.execute("UPDATE discovery_inbox SET admitted=1 WHERE client=? AND sequence=? AND admitted=0", key)
            guard db.changes == 1 else { throw KernelError.conflict }
            return true
        }
    }

    /// Reclaims old admitted discovery inbox & resolution rows while keeping
    /// the most recent `keepRecent` admitted entries and never touching any
    /// row at or above the earliest pending (`admitted=0`) event or referenced
    /// by `discovery_imports`.
    @discardableResult
    public func pruneSettledDiscoveryHistory(clientID: String, keepRecent: Int = 2_000,
                                             batchLimit: Int = 2_000) throws -> Int {
        guard NASObjectWire.token(clientID), keepRecent >= 0, batchLimit > 0 else {
            throw KernelError.invalidInput
        }
        return try db.transaction {
            let keepFloor: Int64
            if keepRecent == 0 {
                keepFloor = Int64.max
            } else {
                guard let raw = try db.scalar(
                    "SELECT sequence FROM discovery_inbox WHERE client=? AND admitted=1 ORDER BY sequence DESC LIMIT 1 OFFSET ?",
                    [.text(clientID), .integer(Int64(keepRecent - 1))]
                ), let seq = Int64(raw) else {
                    return 0
                }
                keepFloor = seq
            }
            let minPending = try db.scalar(
                "SELECT MIN(sequence) FROM discovery_inbox WHERE client=? AND admitted=0",
                [.text(clientID)]
            ).flatMap(Int64.init) ?? Int64.max
            let ceiling = min(keepFloor, minPending)
            guard ceiling > 0 else { return 0 }
            let victims = try db.rows("""
                SELECT i.sequence FROM discovery_inbox i
                WHERE i.client=? AND i.admitted=1 AND i.sequence < ?
                  AND NOT EXISTS (SELECT 1 FROM discovery_imports f WHERE f.client=i.client AND f.sequence=i.sequence)
                ORDER BY i.sequence ASC LIMIT ?
                """, [.text(clientID), .integer(ceiling), .integer(Int64(batchLimit))])
            guard !victims.isEmpty else { return 0 }
            var deleted = 0
            for row in victims {
                guard let seq = row[0].flatMap(Int64.init) else { throw KernelError.schemaMismatch }
                let key: [SQLValue] = [.text(clientID), .integer(seq)]
                try db.execute("DELETE FROM discovery_resolutions WHERE client=? AND sequence=?", key)
                try db.execute("DELETE FROM discovery_inbox WHERE client=? AND sequence=? AND admitted=1", key)
                deleted += db.changes
            }
            return deleted
        }
    }
}
