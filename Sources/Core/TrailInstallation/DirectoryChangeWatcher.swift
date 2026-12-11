import Dispatch
import Foundation
import Synchronization

/// Watches one folder for changes to its entries and for the folder itself going away: kqueue
/// vnode events on Apple platforms (`+Kqueue`), inotify on Linux (`+Inotify`). One watcher for every
/// host so a caller never carries its own `#if`.
///
/// Events arrive on `queue` once `start()` is called, so the caller can store the watcher first.
/// The watcher holds its descriptor until `cancel()` (or deinit). After
/// `.removed` or `.renamed` it watches a dead folder: callers that need the new one cancel and
/// create another watcher on the path.
public final class DirectoryChangeWatcher: @unchecked Sendable {
    public struct Events: OptionSet, Sendable, Hashable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        /// An entry was created, removed, renamed in or out, or written in place.
        public static let entries = Events(rawValue: 1 << 0)
        /// The folder itself was removed.
        public static let removed = Events(rawValue: 1 << 1)
        /// The folder itself was renamed or moved.
        public static let renamed = Events(rawValue: 1 << 2)
        /// The folder's attributes or link count changed (a subfolder created or removed).
        public static let attributes = Events(rawValue: 1 << 3)

        public static let all: Events = [.entries, .removed, .renamed, .attributes]
    }

    /// Why a folder could not be watched.
    public struct Failure: Error, Sendable, CustomStringConvertible {
        public let path: String
        /// `errno` of the call that failed; nil when the host has no folder watching.
        public let errno: Int32?

        public var description: String {
            if let errno { "cannot watch \(path) (errno \(errno))" } else { "folder watching is unsupported on this host" }
        }
    }

    public let path: String
    private enum Lifecycle { case created, started, cancelled }
    private let lifecycle = Mutex(Lifecycle.created)
    private let source: any DispatchSourceProtocol

    /// Opens a watch on `path` (which must exist) for `events`; after `start()`, `handler` gets the
    /// events that happened, never empty.
    public init(
        path: String,
        events: Events = .all,
        queue: DispatchQueue,
        handler: @escaping @Sendable (Events) -> Void
    ) throws(Failure) {
        self.path = path
        source = try Self.makeSource(path: path, events: events, queue: queue, handler: handler)
    }

    /// Starts delivering events. Later calls do nothing.
    public func start() {
        let resume = lifecycle.withLock { state -> Bool in
            guard state == .created else { return false }
            state = .started
            return true
        }
        if resume { source.resume() }
    }

    /// Stops watching and closes the descriptor. Idempotent.
    public func cancel() {
        let previous = lifecycle.withLock { state -> Lifecycle in
            defer { state = .cancelled }
            return state
        }
        switch previous {
        case .cancelled: return
        case .started: source.cancel()
        case .created:
            // A dispatch source must be resumed to run its cancel handler (and to be released).
            source.cancel()
            source.resume()
        }
    }

    deinit { cancel() }
}
