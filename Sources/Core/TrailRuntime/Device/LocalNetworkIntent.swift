import Synchronization

/// Whether the user asked for something that needs the system's Local Network permission. The single gate
/// every code path that touches it asks first: the iOS Bonjour browse, the Android Bonjour browse and the
/// adb server's mDNS (a system permission is never asked by Trail on its own).
///
/// Only an explicit user gesture grants it (`grant()`): "Use over Wi-Fi", pairing, connecting by address,
/// turning on Wi-Fi when plugged. The daemon persists it and feeds it back at startup (`restore`), so a user
/// who already opted in is not asked again to switch it on. Remote access is not covered here: it only
/// listens while the user turned it on.
///
/// Sticky on purpose: macOS keeps the permission per app, so there is nothing to give back.
public final class LocalNetworkIntent: Sendable {
    private struct State {
        var isGranted: Bool
        var nextSubscriber = 0
        var subscribers: [Int: AsyncStream<Bool>.Continuation] = [:]
    }

    private let state: Mutex<State>

    public init(isGranted: Bool = false) {
        state = Mutex(State(isGranted: isGranted))
    }

    public var isGranted: Bool { state.withLock { $0.isGranted } }

    /// The user's gesture that needs Local Network. Idempotent; subscribers hear only the first.
    public func grant() {
        set(true)
    }

    /// The persisted value at startup. Not a gesture: it only restores what a past gesture granted.
    public func restore(_ isGranted: Bool) {
        if isGranted { set(true) }
    }

    private func set(_ value: Bool) {
        let notified = state.withLock { state -> [AsyncStream<Bool>.Continuation] in
            guard state.isGranted != value else { return [] }
            state.isGranted = value
            return Array(state.subscribers.values)
        }
        for continuation in notified { continuation.yield(value) }
    }

    /// Returns at once when granted, else when `grant()` runs; nil when the task is cancelled first.
    public func waitUntilGranted() async -> Void? {
        let (stream, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = state.withLock { state -> Int in
            state.nextSubscriber += 1
            state.subscribers[state.nextSubscriber] = continuation
            if state.isGranted { continuation.yield(true) }
            return state.nextSubscriber
        }
        defer { state.withLock { _ = $0.subscribers.removeValue(forKey: id) } }
        for await granted in stream where granted { return () }
        return nil
    }

    /// The values from now on (latest-only; not the current one), for persisting.
    public func changes() -> AsyncStream<Bool> {
        let (stream, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = state.withLock { state -> Int in
            state.nextSubscriber += 1
            state.subscribers[state.nextSubscriber] = continuation
            return state.nextSubscriber
        }
        continuation.onTermination = { @Sendable [weak self] _ in
            self?.state.withLock { _ = $0.subscribers.removeValue(forKey: id) }
        }
        return stream
    }
}
