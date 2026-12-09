import TrailIOSShared
import Synchronization

/// "Trail acted on this device": a launch, an activation, a URL or an input action. A value-less signal fanned out to
/// any number of subscribers (latest-only each). The application context reads the foreground again on it, and the log
/// companion looks at the selected app's process; nothing polls for it.
///
/// One per Session connection; `fire()` is cheap and never blocks, so the actions call it unconditionally after they
/// ran (delivered or not: either may have started a process).
public final class IOSDeviceActivitySignal: Sendable {
    private let broadcast = IOSSignalBroadcast()

    public init() {}

    public func subscribe() -> AsyncStream<Void> { broadcast.subscribe() }

    public func fire() { broadcast.signal() }

    /// Ends every subscriber's stream; later subscribers get an ended one.
    public func finish() { broadcast.finish() }
}

/// An action of Trail that may have started a process: a launch or an activation (with the pid the device
/// answered, when it did) or a URL opened (no pid: the app that handles it is the device's choice).
public struct IOSDeviceProcessStart: Sendable, Hashable {
    public let applicationID: String?
    public let pid: UInt32?
    /// The launched executable's path in its bundle, when the device gave one.
    public let executable: String?

    public init(applicationID: String?, pid: UInt32?, executable: String? = nil) {
        self.applicationID = applicationID
        self.pid = pid
        self.executable = executable.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// The process-start actions of Trail, fanned out with their value (every subscriber gets every start, in order).
/// The crash watch's cue: an input action (a tap, a key) does not start a process by itself, and one that opens
/// an app shows in the foreground reading (`IOSDeviceSharedReads.applicationProcessChanges`), so the watch no
/// longer re-reads the process list per input (poll audit P1).
public final class IOSDeviceProcessStartSignal: Sendable {
    private struct State {
        var subscribers: [UInt64: AsyncStream<IOSDeviceProcessStart>.Continuation] = [:]
        var nextSubscriber: UInt64 = 0
        var finished = false
    }

    private let state = Mutex(State())

    public init() {}

    public func subscribe() -> AsyncStream<IOSDeviceProcessStart> {
        let (stream, continuation) = AsyncStream<IOSDeviceProcessStart>.makeStream(bufferingPolicy: .bufferingNewest(16))
        let id = state.withLock { state -> UInt64? in
            guard !state.finished else { return nil }
            state.nextSubscriber += 1
            state.subscribers[state.nextSubscriber] = continuation
            return state.nextSubscriber
        }
        guard let id else {
            continuation.finish()
            return stream
        }
        continuation.onTermination = { @Sendable [weak self] _ in
            self?.state.withLock { _ = $0.subscribers.removeValue(forKey: id) }
        }
        return stream
    }

    public func fire(_ start: IOSDeviceProcessStart) {
        let subscribers = state.withLock { Array($0.subscribers.values) }
        for subscriber in subscribers { subscriber.yield(start) }
    }

    /// Ends every subscriber's stream; later subscribers get an ended one.
    public func finish() {
        let subscribers = state.withLock { state -> [AsyncStream<IOSDeviceProcessStart>.Continuation] in
            state.finished = true
            defer { state.subscribers = [:] }
            return Array(state.subscribers.values)
        }
        for subscriber in subscribers { subscriber.finish() }
    }
}
