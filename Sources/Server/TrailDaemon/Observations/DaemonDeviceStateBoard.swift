import Synchronization
import TrailRuntime

/// The latest state each device's owner published, and its changes, for state topics whose source
/// is the daemon itself (the Camera controller, Location trip): the owner publishes every
/// change it makes, so a subscriber never reads the device again on a timer.
///
/// A publish equal to the device's latest state is dropped. Each subscriber gets the latest state
/// first (when there is one), then every published change, latest-only.
final class DaemonDeviceStateBoard<Value: Sendable & Equatable>: Sendable {
    private struct State {
        var latest: [DeviceID: Value] = [:]
        var nextID: UInt64 = 0
        var subscribers: [UInt64: Subscriber] = [:]
    }

    private struct Subscriber {
        let deviceID: DeviceID
        let continuation: AsyncStream<Value>.Continuation
    }

    private let state = Mutex(State())

    init() {}

    /// The last state published for `deviceID`; nil when its owner never published one.
    func latest(for deviceID: DeviceID) -> Value? {
        state.withLock { $0.latest[deviceID] }
    }

    /// Records `value` as the device's state and tells its subscribers, unless it did not change.
    /// Delivered under the lock, so two publishes of one device reach every subscriber in order.
    func publish(_ value: Value, for deviceID: DeviceID) {
        state.withLock { state in
            guard state.latest[deviceID] != value else { return }
            state.latest[deviceID] = value
            for subscriber in state.subscribers.values where subscriber.deviceID == deviceID {
                subscriber.continuation.yield(value)
            }
        }
    }

    /// The device's latest state (when there is one), then each change, keeping only the newest
    /// one a slow reader has not taken yet. Dropping the stream unsubscribes.
    func changes(for deviceID: DeviceID) -> AsyncStream<Value> {
        let (stream, continuation) = AsyncStream<Value>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = state.withLock { state -> UInt64 in
            state.nextID &+= 1
            state.subscribers[state.nextID] = Subscriber(deviceID: deviceID, continuation: continuation)
            if let latest = state.latest[deviceID] { continuation.yield(latest) }
            return state.nextID
        }
        continuation.onTermination = { @Sendable [weak self] _ in
            self?.remove(id)
        }
        return stream
    }

    /// The number of subscribers now (tests check that a dropped stream leaves none).
    var subscriberCount: Int {
        state.withLock { $0.subscribers.count }
    }

    private func remove(_ id: UInt64) {
        state.withLock { _ = $0.subscribers.removeValue(forKey: id) }
    }
}
