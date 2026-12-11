import Foundation
import Synchronization
import TrailHost

/// Which Trail on this Mac drives a device.
///
/// Every daemon on a Mac sees the same Simulators and Emulators, but a device carries one Runner
/// at a time: two daemons on one device stop each other's Runner and both end up reconnecting
/// forever. A daemon therefore owns a device for as long as it has a Session on it, and another
/// daemon never takes it away unless the user asks (`requestRelease`).
public protocol DeviceOwnershipRegistry: Sendable {
    /// Owns `deviceID` for this daemon. Throws `device_in_use`, naming the holder, when another
    /// Trail owns it or the user asked for it to be handed to another Trail.
    func acquire(_ deviceID: DeviceID) throws -> any DeviceOwnership

    /// The devices this daemon owns now, then again after every change. What this daemon watches on
    /// its own (crash capture) follows it: seeing a device started is not owning it.
    func ownedDevices() -> AsyncStream<Set<DeviceID>>

    /// Who owns the device now, when it is another Trail; `nil` when it is free or this daemon's.
    func foreignHolder(of deviceID: DeviceID) -> DeviceHolder?

    /// Yields once now, then whenever who holds a device may have changed, other Trails included
    /// (`foreignHolder(of:)` answers what it is now). A change signal, not the new value: a signal
    /// that changed nothing is allowed, so a reader re-reads and compares. The default follows only
    /// this daemon's own set (`ownedDevices()`), right for a registry with no other Trail to meet.
    func holderChanges() -> AsyncStream<Void>

    /// Asks the Trail that owns `deviceID` to let it go, and returns once it did, keeping the device
    /// for this daemon's next Session. Returns the previous holder, `nil` when the device was free.
    /// Throws `timeout` with a `reason` detail: `holder_unresponsive` when the holder never answered
    /// the request, `holder_still_releasing` when it answered but still holds the device at the deadline.
    func requestRelease(_ deviceID: DeviceID, timeoutNanoseconds: UInt64) async throws -> DeviceHolder?

    /// Starts watching for other Trails asking this daemon to release a device it owns. `release`
    /// runs when a request arrives and again on every watch tick while the request stands and this
    /// daemon still owns the device, so it must be idempotent and must not wait for the Session to
    /// end: it starts letting go and reports progress through `reportReleasePhase`.
    func watchReleaseRequests(_ release: @escaping @Sendable (DeviceID, DeviceHolder) async -> Void)

    /// Tells the Trail waiting on a release request where this daemon is in letting the device go.
    func reportReleasePhase(_ deviceID: DeviceID, _ phase: DeviceReleasePhase)

    /// Stops the watch.
    func stopWatching()
}

extension DeviceOwnershipRegistry {
    public func holderChanges() -> AsyncStream<Void> {
        let owned = ownedDevices()
        return AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                for await _ in owned { continuation.yield() }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Where the holder of a device is in letting it go, as the asking Trail reads it.
public enum DeviceReleasePhase: String, Sendable, Codable, Hashable, CaseIterable {
    /// The holder saw the request.
    case acknowledged
    /// Its Session is starting or ending; the device goes when it ends.
    case retiring
    /// Its Session ended without proving the Runner gone; it is checking before it lets go.
    case recovering
}

/// One device owned by this daemon until `release()`.
public protocol DeviceOwnership: Sendable {
    func release()
}

/// The Trail that owns a device, as the user can recognize it.
public struct DeviceHolder: Sendable, Hashable, Codable {
    public let processID: Int32
    /// The data folder of the holding daemon: what tells one Trail from another.
    public let dataHome: String
    public let executable: String?
    public let buildIdentity: String?
    /// Wall-clock milliseconds since 1970 when it took the device.
    public let sinceMilliseconds: Int64

    public init(
        processID: Int32,
        dataHome: String,
        executable: String?,
        buildIdentity: String?,
        sinceMilliseconds: Int64
    ) {
        self.processID = processID
        self.dataHome = dataHome
        self.executable = executable
        self.buildIdentity = buildIdentity
        self.sinceMilliseconds = sinceMilliseconds
    }

    /// The `device_in_use` error a daemon answers with while this holder owns `deviceID`.
    public func inUseError(deviceID: DeviceID, message: String? = nil) -> TrailError {
        var details: [TrailErrorDetail] = [
            .init(key: "deviceId", value: deviceID.rawValue),
            .init(key: "holderProcessId", value: String(processID)),
            .init(key: "holderDataHome", value: dataHome),
            .init(key: "holderSince", value: String(sinceMilliseconds)),
        ]
        if let executable { details.append(.init(key: "holderExecutable", value: executable)) }
        if let buildIdentity { details.append(.init(key: "holderBuild", value: buildIdentity)) }
        return TrailError(
            code: .deviceInUse,
            message: message ?? "Another Trail on \(TrailHostWording.thisHost) is using this device.",
            retryable: false,
            details: details
        )
    }
}

/// A Runtime with no other Trail to meet: owns every device it opens, never asked to let one go.
public struct UnsharedDeviceOwnershipRegistry: DeviceOwnershipRegistry {
    private let owned = OwnedDeviceSet()

    public init() {}

    public func acquire(_ deviceID: DeviceID) throws -> any DeviceOwnership {
        owned.insert(deviceID)
        return UnsharedDeviceOwnership { [owned] in owned.remove(deviceID) }
    }

    public func ownedDevices() -> AsyncStream<Set<DeviceID>> {
        owned.observe()
    }

    public func foreignHolder(of _: DeviceID) -> DeviceHolder? {
        nil
    }

    public func requestRelease(_: DeviceID, timeoutNanoseconds _: UInt64) async throws -> DeviceHolder? {
        nil
    }

    public func watchReleaseRequests(_: @escaping @Sendable (DeviceID, DeviceHolder) async -> Void) {}

    public func reportReleasePhase(_: DeviceID, _: DeviceReleasePhase) {}

    public func stopWatching() {}
}

private final class UnsharedDeviceOwnership: DeviceOwnership, @unchecked Sendable {
    private let onRelease: Mutex<(@Sendable () -> Void)?>

    init(onRelease: @escaping @Sendable () -> Void) {
        self.onRelease = Mutex(onRelease)
    }

    func release() {
        let action = onRelease.withLock { value -> (@Sendable () -> Void)? in
            defer { value = nil }
            return value
        }
        action?()
    }
}

/// The devices a daemon owns, for registries to publish to their observers.
public final class OwnedDeviceSet: Sendable {
    private struct State {
        var devices: Set<DeviceID> = []
        var observers: [UUID: AsyncStream<Set<DeviceID>>.Continuation] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    public var current: Set<DeviceID> {
        state.withLock { $0.devices }
    }

    public func insert(_ deviceID: DeviceID) {
        update { $0.insert(deviceID).inserted }
    }

    public func remove(_ deviceID: DeviceID) {
        update { $0.remove(deviceID) != nil }
    }

    public func observe() -> AsyncStream<Set<DeviceID>> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: Set<DeviceID>.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        let id = UUID()
        // Registering and yielding under the lock: no change can slip in between and arrive first.
        state.withLock { state in
            state.observers[id] = continuation
            continuation.yield(state.devices)
        }
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.observers.removeValue(forKey: id) }
        }
        return stream
    }

    /// Yields under the lock (a yield never blocks), so observers see the sets in the order they
    /// happened: with `bufferingNewest(1)`, a stale set delivered last would be the one kept.
    private func update(_ change: (inout Set<DeviceID>) -> Bool) {
        state.withLock { state in
            guard change(&state.devices) else { return }
            for observer in state.observers.values { observer.yield(state.devices) }
        }
    }
}
