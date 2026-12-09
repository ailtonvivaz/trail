import Synchronization

/// Whether plugging a physical device turns its Wi-Fi on through the cable (`turnOnWirelessWhenPlugged`,
/// a daemon setting, off by default). One instance is shared by the iOS and the Android adapter: the
/// daemon sets it, the adapters read it on each plug and re-apply when it turns on.
///
/// A daemon changes only a device it uses (a daemon never changes a device it does not own): the policy also carries the set
/// of devices with a use request in this daemon (`setOwned`; a short command's ownership does not
/// count), empty until the daemon feeds it, so the default is to change nothing. A plug of a device not owned is not marked handled; the adapters hear
/// `ownershipChanges()` and apply it once when the device becomes owned.
public final class WirelessOnPlugPolicy: Sendable {
    private struct State {
        var isEnabled: Bool
        var owned: Set<DeviceID> = []
        var nextSubscriber = 0
        var subscribers: [Int: AsyncStream<Bool>.Continuation] = [:]
        var nextOwnershipSubscriber = 0
        var ownershipSubscribers: [Int: AsyncStream<Void>.Continuation] = [:]
    }

    private let state: Mutex<State>

    public init(isEnabled: Bool = false) {
        state = Mutex(State(isEnabled: isEnabled))
    }

    public var isEnabled: Bool { state.withLock { $0.isEnabled } }

    /// Whether this daemon owns `deviceID` now, so it may change it.
    public func mayChange(_ deviceID: DeviceID) -> Bool {
        state.withLock { $0.owned.contains(deviceID) }
    }

    /// The devices this daemon owns now (from the ownership registry); subscribers of
    /// `ownershipChanges()` hear it only when the set changed.
    public func setOwned(_ owned: Set<DeviceID>) {
        let notified = state.withLock { state -> [AsyncStream<Void>.Continuation] in
            guard state.owned != owned else { return [] }
            state.owned = owned
            return Array(state.ownershipSubscribers.values)
        }
        for continuation in notified { continuation.yield() }
    }

    /// A signal each time the owned set changed from now on (latest-only; re-read `mayChange`).
    public func ownershipChanges() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = state.withLock { state -> Int in
            state.nextOwnershipSubscriber += 1
            state.ownershipSubscribers[state.nextOwnershipSubscriber] = continuation
            return state.nextOwnershipSubscriber
        }
        continuation.onTermination = { @Sendable [weak self] _ in
            self?.state.withLock { _ = $0.ownershipSubscribers.removeValue(forKey: id) }
        }
        return stream
    }

    /// Changes the setting; subscribers hear it only when the value changed.
    public func set(_ isEnabled: Bool) {
        let notified = state.withLock { state -> [AsyncStream<Bool>.Continuation] in
            guard state.isEnabled != isEnabled else { return [] }
            state.isEnabled = isEnabled
            return Array(state.subscribers.values)
        }
        for continuation in notified { continuation.yield(isEnabled) }
    }

    /// The values the setting changes to from now on (latest-only; not the current one).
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
