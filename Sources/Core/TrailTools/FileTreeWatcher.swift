import Foundation
import TrailLogging
#if canImport(CoreServices)
import CoreServices
#endif

/// Watches a folder on the Mac with an FSEvents stream: one kernel-level stream per folder, no
/// process spawned and no read in between. A signal means "read
/// again"; the observation drops an unchanged reading. Where FSEvents does not exist (Linux) there
/// is no watcher: `changes` answers nil and the topic keeps its safety read.
public enum FileTreeWatcher {
    /// What the stream reports.
    public enum Depth: Sendable {
        /// Every file below the folder; `ignoring` drops paths under those relative prefixes
        /// (`"tmp/"`). For a folder an app writes into (App Data).
        case files(ignoring: [String])
        /// Only the folder's own entries: an item added, removed or renamed in it, not a write
        /// inside one of them. For a gallery whose items are written while they record (Captures).
        case entries
    }

    /// False where the host has no folder events (Linux): a topic keeps a short safety read there.
    public static var isAvailable: Bool {
        #if canImport(CoreServices)
        true
        #else
        false
        #endif
    }

    /// The path FSEvents reports for `folder`: `realpath`, because Foundation's symlink resolution
    /// keeps `/var` where FSEvents says `/private/var`. A folder that does not exist yet keeps its
    /// standardized path.
    static func canonicalPath(_ folder: URL) -> String {
        let path = folder.standardizedFileURL.path
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Whether a batch of FSEvents `paths` under `root` (canonical, ending with `/`) is worth a
    /// signal at `depth`.
    static func isRelevant(_ paths: [String], root: String, depth: Depth) -> Bool {
        paths.contains { path in
            // A path outside the folder is the folder itself moved or removed: read again.
            guard path.hasPrefix(root) else { return true }
            let relative = String(path.dropFirst(root.count))
            switch depth {
            case let .files(ignoring):
                return !ignoring.contains { relative.hasPrefix($0) }
            case .entries:
                // Without file events FSEvents names the folder that changed: the root itself
                // ("" or the root without its slash) when an entry came or went.
                return relative.isEmpty
            }
        }
    }

    /// Signals until the returned stream is dropped or its consumer is cancelled; nil without
    /// FSEvents. A stream that cannot start finishes at once (the folder is gone): the caller's
    /// safety read still covers it.
    public static func changes(of folder: URL, depth: Depth, label: String) -> AsyncStream<Void>? {
        #if canImport(CoreServices)
        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let watcher = FSEventsFolderWatcher(
            root: canonicalPath(folder),
            depth: depth,
            label: label,
            continuation: continuation
        )
        watcher.begin()
        continuation.onTermination = { @Sendable _ in watcher.stop() }
        return changes
        #else
        _ = (folder, depth, label)
        return nil
        #endif
    }
}

#if canImport(CoreServices)
private final class FSEventsFolderWatcher: @unchecked Sendable {
    private static let logger = TrailLogger(.tools, "folder-watch")

    /// Always ends with `/`.
    private let root: String
    private let depth: FileTreeWatcher.Depth
    private let queue: DispatchQueue
    /// Marks `queue`, so `stop()` can tell it already runs there (a failed start finishes the
    /// stream on the queue, and the termination handler calls `stop()`: `queue.sync` would trap).
    private let queueKey = DispatchSpecificKey<Void>()
    private let continuation: AsyncStream<Void>.Continuation
    /// Touched only on `queue`.
    private var stream: FSEventStreamRef?

    init(root: String, depth: FileTreeWatcher.Depth, label: String, continuation: AsyncStream<Void>.Continuation) {
        self.root = root.hasSuffix("/") ? root : root + "/"
        self.depth = depth
        queue = DispatchQueue(label: "trail.folder-watch.\(label)")
        queue.setSpecific(key: queueKey, value: ())
        self.continuation = continuation
    }

    func begin() {
        queue.async { [self] in
            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(self).toOpaque(),
                retain: nil,
                release: nil,
                copyDescription: nil
            )
            var flags = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer
            if case .files = depth { flags |= kFSEventStreamCreateFlagFileEvents }
            guard let created = FSEventStreamCreate(
                kCFAllocatorDefault,
                { _, info, count, paths, _, _ in
                    guard let info else { return }
                    let watcher = Unmanaged<FSEventsFolderWatcher>.fromOpaque(info).takeUnretainedValue()
                    let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
                    watcher.received(Array(list.prefix(count)))
                },
                &context,
                [root] as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                0.2,
                UInt32(flags)
            ) else {
                Self.logger.debug("Folder watch could not start", ["path": .private(root)])
                continuation.finish()
                return
            }
            FSEventStreamSetDispatchQueue(created, queue)
            guard FSEventStreamStart(created) else {
                Self.logger.debug("Folder watch did not start", ["path": .private(root)])
                FSEventStreamInvalidate(created)
                FSEventStreamRelease(created)
                continuation.finish()
                return
            }
            stream = created
        }
    }

    /// On `queue`.
    private func received(_ paths: [String]) {
        if FileTreeWatcher.isRelevant(paths, root: root, depth: depth) { continuation.yield() }
    }

    func stop() {
        // Synchronous: the callback holds an unretained pointer to `self`, so the stream must be
        // gone before the watcher can be.
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            releaseStream()
        } else {
            queue.sync { [self] in releaseStream() }
        }
    }

    /// On `queue`.
    private func releaseStream() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }
}
#endif
