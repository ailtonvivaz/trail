#if os(macOS)
import Dispatch
import Synchronization

/// What CoreMediaIO's queue-altered callback reaches through its refcon.
///
/// The callback runs on a CoreMediaIO-owned thread with a small stack, so `signal()` does the
/// least possible: one lock round-trip and one `DispatchSourceUserDataAdd.add`, which coalesces
/// bursts and allocates nothing. There is deliberately no stored closure here: a closure kept in a
/// generic `Mutex` is re-wrapped in a reabstraction thunk on every read and write, which made both
/// the call and the release of the handler recurse (the `traild` stack-guard crash).
///
/// The target outlives every callback: the stream keeps the refcon retained until its own `deinit`
/// and only `disarm()`s it on close, so a callback racing a close lands on a live, inert object.
final class IOSDeviceCMIOCallbackTarget: @unchecked Sendable {
    private let source = Mutex<(any DispatchSourceUserDataAdd)?>(nil)

    /// Starts forwarding signals: `handler` runs on `queue`, serially, once per burst of signals.
    /// Signals that arrived before are not lost: one drain is requested right away.
    func arm(queue: DispatchQueue, handler: @escaping @Sendable () -> Void) {
        let newSource = DispatchSource.makeUserDataAddSource(queue: queue)
        newSource.setEventHandler(handler: handler)
        let previous = source.withLock { current -> (any DispatchSourceUserDataAdd)? in
            let old = current
            current = newSource
            return old
        }
        previous?.cancel()
        newSource.activate()
        newSource.add(data: 1)
    }

    /// Called from the CoreMediaIO callback thread. After `disarm()` it is a no-op.
    func signal() {
        let current = source.withLock { $0 }
        current?.add(data: 1)
    }

    /// Stops forwarding for good. A drain already queued may still run once, and it must check its owner's
    /// own closed state.
    func disarm() {
        let previous = source.withLock { current -> (any DispatchSourceUserDataAdd)? in
            let old = current
            current = nil
            return old
        }
        previous?.cancel()
    }
}
#endif
