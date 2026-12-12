import Foundation
import BinDriveCore
import BinDriveSyncKernel

/// A system lookup can outlive the create callback that requested it. Keep a
/// bounded set of real outstanding calls and retain their evidence for a
/// retry; a timeout must not pretend that an underlying call was cancelled.
final class RebuildSourceResolver: @unchecked Sendable {
    struct Key: Hashable, Sendable {
        let domain, rootPath, parentID, parentPath, ownerRequestID, lookupID: String
    }
    enum Decision {
        case launch(UUID)
        case waiting
        case unavailable
        case ready(RebuildResolvedSource)
    }
    private enum State {
        case pending(UUID)
        case ready(RebuildResolvedSource, TimeInterval)
        case failed(TimeInterval)
    }
    private struct ParentKey: Hashable {
        let domain, rootPath, parentID: String
        init(_ key: Key) { domain = key.domain; rootPath = key.rootPath; parentID = key.parentID }
    }
    private let lock = NSLock()
    private let maximumPending: Int
    private let maximumPerParent: Int
    private let maximumReady: Int
    private let failureTTL: TimeInterval
    private var states: [Key: State] = [:]
    private var pendingCount = 0
    private var pendingByParent: [ParentKey: Int] = [:]
    private var eventCounts: [String: Int] = [:]

    init(maximumPending: Int = 8, maximumReady: Int = 1024, failureTTL: TimeInterval = 2, maximumPerParent: Int? = nil) {
        let perParent = maximumPerParent ?? maximumPending
        precondition(maximumPending > 0 && maximumReady > 0 && failureTTL > 0 && perParent > 0 && perParent <= maximumPending)
        self.maximumPending = maximumPending; self.maximumPerParent = perParent; self.maximumReady = maximumReady; self.failureTTL = failureTTL
    }

    func prepare(_ key: Key, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Decision {
        lock.withLock {
            states = states.filter { _, state in
                switch state { case .pending: return true; case .ready(_, let until), .failed(let until): return until > now }
            }
            if let state = states[key] {
                switch state {
                case .pending: return .waiting
                case .failed: return .unavailable
                case .ready(let proof, _): return .ready(proof)
                }
            }
            let parent = ParentKey(key)
            guard pendingCount < maximumPending, pendingByParent[parent, default: 0] < maximumPerParent else { return .waiting }
            let token = UUID(); states[key] = .pending(token); pendingCount += 1
            pendingByParent[parent, default: 0] += 1
            return .launch(token)
        }
    }

    func finish(_ key: Key, token: UUID, proof: RebuildResolvedSource?, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            guard case .pending(let current) = states[key], current == token else { return }
            pendingCount -= 1
            let parent = ParentKey(key), remaining = pendingByParent[parent, default: 0] - 1
            if remaining == 0 { pendingByParent.removeValue(forKey: parent) } else { pendingByParent[parent] = remaining }
            let settled = states.compactMap { (key, state) -> (Key, TimeInterval)? in
                switch state { case .ready(_, let until), .failed(let until): return (key, until); case .pending: return nil }
            }
            if settled.count >= maximumReady, let oldest = settled.min(by: { $0.1 < $1.1 }) { states.removeValue(forKey: oldest.0) }
            if let proof, proof.requestID == key.lookupID, proof.parentID == key.parentID {
                states[key] = .ready(proof, now + 300)
            } else { states[key] = .failed(now + failureTTL) }
        }
    }

    func invalidateReady(_ key: Key) {
        lock.withLock { if case .ready = states[key] { states.removeValue(forKey: key) } }
    }

    /// Aggregate diagnostics without recording filenames or flooding logs
    /// during a large import.
    func sampledCount(_ event: String) -> Int? {
        lock.withLock {
            let count = eventCounts[event, default: 0] + 1; eventCounts[event] = count
            return count <= 8 || count.isMultiple(of: 1000) ? count : nil
        }
    }
}

/// The internal temporary-ID spelling is not a public contract. General
/// existing-file use is enabled only after two distinct system URL answers in
/// this process corroborate it; any contradiction fences the entire scope.
final class RebuildTemporaryIDCorrelation<Value: Hashable & Sendable>: @unchecked Sendable {
    struct Key: Hashable, Sendable { let domain, rootPath: String }
    private struct Evidence { var matched = Set<Value>(); var contradicted = false }
    private let lock = NSLock()
    private var scopes: [Key: Evidence] = [:]
    func record(key: Key, requestID: Value, actualID: Value) {
        lock.withLock {
            if scopes[key] == nil, scopes.count >= 16 { return }
            var value = scopes[key] ?? Evidence()
            if requestID == actualID { if value.matched.count < 8 { value.matched.insert(requestID) } }
            else { value.contradicted = true }
            scopes[key] = value
        }
    }
    func allowsExisting(key: Key) -> Bool {
        lock.withLock { guard let value = scopes[key] else { return false }; return !value.contradicted && value.matched.count >= 2 }
    }
}
typealias RebuildDocumentIDCorrelation = RebuildTemporaryIDCorrelation<UInt32>
typealias RebuildDirectoryIDCorrelation = RebuildTemporaryIDCorrelation<UInt64>
