import Foundation
import CoreServices

/// Read-only event source. An event is a candidate for classification, not
/// permission to read a placeholder, upload, rename or remove anything.
public final class LocalFileEventWatcher: @unchecked Sendable {
    public typealias Delivery = @Sendable ([LocalFileEvent], UInt64, Bool) -> Void
    private final class Context: @unchecked Sendable {
        let root: String
        let deliver: Delivery
        init(root: String, deliver: @escaping Delivery) { self.root = root; self.deliver = deliver }
    }
    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    private let context: Context
    private let queue = DispatchQueue(label: "com.workbuddy.bindrive.local-file-events", qos: .utility)

    public init(root: URL, since eventID: UInt64?, deliver: @escaping Delivery) throws {
        guard let physical = realpath(root.path, nil) else { throw CocoaError(.fileReadNoSuchFile) }
        let rootPath = String(cString: physical); free(physical)
        context = Context(root: rootPath, deliver: deliver)
        var eventContext = FSEventStreamContext(version: 0,
            info: Unmanaged.passUnretained(context).toOpaque(),
            retain: { raw in
                guard let raw else { return nil }
                _ = Unmanaged<Context>.fromOpaque(raw).retain()
                return raw
            }, release: { raw in
                if let raw { Unmanaged<Context>.fromOpaque(raw).release() }
            }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, raw, count, paths, flags, ids in
            guard let raw else { return }
            let context = Unmanaged<Context>.fromOpaque(raw).takeUnretainedValue()
            let names = unsafeBitCast(paths, to: NSArray.self) as! [String]
            var events: [LocalFileEvent] = [], through: UInt64 = 0, rescan = false
            let lostMask = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped |
                kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged)
            for index in 0..<count {
                through = max(through, ids[index])
                if flags[index] & lostMask != 0 { rescan = true }
                let path = names[index].hasSuffix("/") ? String(names[index].dropLast()) : names[index]
                let relative: String
                if path == context.root { relative = "" }
                else if path.hasPrefix(context.root + "/") { relative = String(path.dropFirst(context.root.count + 1)) }
                else { continue }
                events.append(LocalFileEvent(relativePath: relative, eventID: ids[index], flags: flags[index]))
                // Persist bounded batches; the checkpoint for each batch covers
                // only events already included in that delivery.
                if events.count == 2_000 {
                    context.deliver(events, through, rescan)
                    events.removeAll(keepingCapacity: true); rescan = false
                }
            }
            if !events.isEmpty || rescan { context.deliver(events, through, rescan) }
        }
        let options = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer)
        guard let created = FSEventStreamCreate(kCFAllocatorDefault, callback, &eventContext,
            [rootPath] as CFArray, eventID ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.25, options) else {
            throw CocoaError(.featureUnsupported)
        }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created); FSEventStreamRelease(created)
            throw CocoaError(.fileReadNoPermission)
        }
        stream = created
    }

    public static var currentEventID: UInt64 { FSEventsGetCurrentEventId() }

    public func stop() {
        let old = lock.withLock { let old = stream; stream = nil; return old }
        if let old { FSEventStreamStop(old); FSEventStreamInvalidate(old); FSEventStreamRelease(old) }
    }
    deinit { stop() }
}
