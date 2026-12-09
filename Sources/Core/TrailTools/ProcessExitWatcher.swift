import Foundation
import Synchronization
import TrailLogging

/// Tells when any of a set of host processes exits: one kernel process source per pid, no
/// polling and no read in between. A signal
/// means "read again"; the observation drops an unchanged reading.
///
/// The watched set is replaced as a whole: a reader that has just looked at the world hands over
/// the pids it found (`watch(_:)`), pids no longer in it are dropped, new ones are armed. A pid
/// that is already gone when it is handed over signals at once, because the reading that found it
/// is stale. Where the host has no process sources (Linux) nothing is ever watched and `changes()`
/// never yields: the topic keeps its safety read.
///
/// Watch only processes this process does not reap through Foundation's `Process`: when this
/// watcher handles an exit and cancels its source before `Process`'s own monitor of the same pid
/// sees it, `Process.waitUntilExit()` never returns (reproduced in a minimal project). The
/// daemon watches external pids (Metro, simulator services), which is fine.
public final class ProcessExitWatcher: Sendable {
    private static let logger = TrailLogger(.tools, "process-exit")

    private let signal = ChangeSignal<Int>()
    private let label: String
    #if canImport(Darwin)
    private let sources = Mutex<[Int32: any DispatchSourceProcess]>([:])
    private let queue: DispatchQueue
    #endif

    public init(label: String) {
        self.label = label
        #if canImport(Darwin)
        queue = DispatchQueue(label: "trail.process-exit.\(label)")
        #endif
    }

    deinit {
        #if canImport(Darwin)
        sources.withLock { sources in
            for source in sources.values { source.cancel() }
            sources.removeAll()
        }
        #endif
    }

    /// False where the host has no process sources (Linux).
    public static var isAvailable: Bool {
        #if canImport(Darwin)
        true
        #else
        false
        #endif
    }

    /// Yields after each exit of a watched process. Many consumers may listen at once.
    public func changes() -> AsyncStream<Void> {
        signal.changes()
    }

    /// The pids being watched now (tests).
    public var watchedProcessIDs: Set<Int32> {
        #if canImport(Darwin)
        sources.withLock { Set($0.keys) }
        #else
        []
        #endif
    }

    /// Makes `pids` the watched set. Safe to call from any thread, as often as a reader reads.
    public func watch(_ pids: Set<Int32>) {
        #if canImport(Darwin)
        var gone = false
        sources.withLock { sources in
            for pid in sources.keys where !pids.contains(pid) {
                sources.removeValue(forKey: pid)?.cancel()
            }
            for pid in pids where sources[pid] == nil && pid > 0 {
                guard Self.isAlive(pid) else {
                    gone = true
                    continue
                }
                let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
                source.setEventHandler { [weak self, weak source] in
                    guard let self else { return }
                    // The process is gone: drop its source (a handled exit never fires again).
                    self.drop(pid, source)
                    Self.logger.debug("Watched process exited", ["watcher": .private(label), "pid": .public(pid)])
                    signal.notifyAll()
                }
                sources[pid] = source
                source.resume()
            }
        }
        if gone {
            Self.logger.debug("Watched process already gone", ["watcher": .private(label)])
            signal.notifyAll()
        }
        #else
        _ = pids
        #endif
    }

    #if canImport(Darwin)
    private func drop(_ pid: Int32, _ source: (any DispatchSourceProcess)?) {
        guard let source else { return }
        sources.withLock { sources in
            // A newer source for a reused pid stays.
            if let current = sources[pid], (current as AnyObject) === (source as AnyObject) {
                sources.removeValue(forKey: pid)
            }
        }
        source.cancel()
    }

    /// `kill(pid, 0)`: ESRCH is gone; EPERM is alive but not ours (still gone-detectable).
    private static func isAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno != ESRCH
    }
    #endif
}
