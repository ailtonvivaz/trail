import Foundation
import TrailAndroidADB
import TrailAndroidShared
import TrailRuntime

/// Source of the adb server's device list updates (`host:track-devices-l`).
public protocol ADBDeviceTracking: Sendable {
    func trackDevices() -> AsyncThrowingStream<[ADBDeviceEntry], any Error>
}

extension ADBServerClient: ADBDeviceTracking {}

public protocol AndroidDeviceIdentityReading: Sendable {
    func read(adbSerial: String) async throws -> AndroidDeviceIdentity
}

extension AndroidDeviceIdentityReader: AndroidDeviceIdentityReading {}

/// What the presence knows right now. `generation` grows on every change, so comparing it is the
/// cheap fingerprint discovery needs; nothing is polled.
public struct AndroidPhysicalPresenceSnapshot: Sendable, Hashable {
    public let generation: UInt64
    /// False while the adb server cannot be reached; `devices` is then empty.
    public let serverReachable: Bool
    public let devices: [AndroidPhysicalDeviceObservation]
    /// Usable transports whose identity is still being read. A network transport is not in
    /// `devices` until read, so "no devices" is only final when this is zero.
    public let pendingIdentification: Int
    /// True once the adb server answered a device list, or the attempt to reach it failed: before
    /// that, an empty inventory means "not asked yet", not "no devices".
    public let observed: Bool

    /// The inventory is final for now: adb answered (or is known down) and every usable transport
    /// has been identified.
    public var isSettled: Bool { observed && pendingIdentification == 0 }
}

/// Live inventory of physical Android devices, pushed by the adb server.
///
/// Subscribes to `track-devices-l`, reads the identity of each usable transport once (keyed by
/// adb serial and transport id, which changes on every reconnect), and republishes the inventory
/// on every change. When the server goes away it reconnects with backoff; it never starts the
/// server itself.
public actor AndroidPhysicalDevicePresence {
    public struct Backoff: Sendable {
        public let initialNanoseconds: UInt64
        public let maximumNanoseconds: UInt64

        public init(initialNanoseconds: UInt64, maximumNanoseconds: UInt64) {
            self.initialNanoseconds = initialNanoseconds
            self.maximumNanoseconds = maximumNanoseconds
        }

        public static let standard = Backoff(
            initialNanoseconds: 250_000_000,
            maximumNanoseconds: 5_000_000_000
        )

        /// Identity reads of a usable transport whose read failed: one `getprop` per step at most
        /// every 15 s, for as long as the transport stays usable.
        public static let identityRead = Backoff(
            initialNanoseconds: 500_000_000,
            maximumNanoseconds: 15_000_000_000
        )
    }

    private struct TransportKey: Hashable {
        let adbSerial: String
        let transportID: String?
    }

    private let tracker: any ADBDeviceTracking
    private let identityReader: any AndroidDeviceIdentityReading
    private let backoff: Backoff
    private let identityBackoff: Backoff

    private var entries: [ADBDeviceEntry] = []
    private var identities: [TransportKey: AndroidDeviceIdentity] = [:]
    private var pendingReads: Set<TransportKey> = []
    /// Transports whose first identity read failed while they stayed usable: read again with
    /// backoff, out of `pendingReads` so discovery does not wait on them.
    private var retryingReads: Set<TransportKey> = []
    /// Set by `stop()`: a presence that stopped never tracks again (the adapter shut down).
    private var stopped = false
    private var snapshot = AndroidPhysicalPresenceSnapshot(
        generation: 0, serverReachable: false, devices: [], pendingIdentification: 0, observed: false
    )
    private var subscribers: [UUID: AsyncStream<AndroidPhysicalPresenceSnapshot>.Continuation] = [:]
    private var loop: Task<Void, Never>?

    public init(
        tracker: any ADBDeviceTracking = ADBServerClient(),
        identityReader: any AndroidDeviceIdentityReading = AndroidDeviceIdentityReader(),
        backoff: Backoff = .standard,
        identityBackoff: Backoff = .identityRead
    ) {
        self.tracker = tracker
        self.identityReader = identityReader
        self.backoff = backoff
        self.identityBackoff = identityBackoff
    }

    /// Identity reads: one `getprop` round trip, bounded. A failed read is retried with doubling
    /// delays, capped, for as long as its transport stays usable: `track-devices` pushes only
    /// changes, so a read that gave up would leave the device `device_not_ready` until the cable
    /// is replugged (seen with the USB debugging prompt still on screen).
    static let identityReadTimeoutNanoseconds: UInt64 = 3_000_000_000

    /// Starts tracking; does nothing once `stop()` ran.
    public func start() {
        guard loop == nil, !stopped else { return }
        loop = Task { [weak self] in await self?.run() }
    }

    public func stop() {
        stopped = true
        loop?.cancel()
        loop = nil
        for continuation in subscribers.values { continuation.finish() }
        subscribers.removeAll()
    }

    public func current() -> AndroidPhysicalPresenceSnapshot { snapshot }

    /// The first settled snapshot (see `isSettled`), or the current one once `timeoutNanoseconds`
    /// pass: discovery right after start must not report "no devices" only because adb has not
    /// answered yet, and must not hang on a server that never answers.
    public func settled(timeoutNanoseconds: UInt64) async -> AndroidPhysicalPresenceSnapshot {
        if snapshot.isSettled { return snapshot }
        let updates = updates()
        return await withTaskGroup(of: AndroidPhysicalPresenceSnapshot?.self) { group in
            group.addTask {
                for await update in updates where update.isSettled { return update }
                return nil
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? self.snapshot
        }
    }

    /// The current snapshot, then one per change.
    public func updates() -> AsyncStream<AndroidPhysicalPresenceSnapshot> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(
            of: AndroidPhysicalPresenceSnapshot.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        continuation.yield(snapshot)
        subscribers[id] = continuation
        continuation.onTermination = { _ in Task { await self.unsubscribe(id) } }
        return stream
    }

    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }

    private func run() async {
        var delay = backoff.initialNanoseconds
        while !Task.isCancelled {
            do {
                for try await update in tracker.trackDevices() {
                    delay = backoff.initialNanoseconds
                    apply(update, reachable: true)
                }
                Self.debugLog("adb_track_devices_ended")
            } catch is CancellationError {
                return
            } catch {
                Self.debugLog("adb_track_devices_failed error=\(error)")
            }
            guard !Task.isCancelled else { return }
            apply([], reachable: false)
            do {
                try await Task.sleep(nanoseconds: delay)
            } catch {
                return
            }
            delay = min(delay * 2, backoff.maximumNanoseconds)
        }
    }

    private func apply(_ update: [ADBDeviceEntry], reachable: Bool) {
        entries = update
        let present = Set(update.map { TransportKey(adbSerial: $0.serial, transportID: $0.transportID) })
        identities = identities.filter { present.contains($0.key) }
        for entry in update where entry.state == .device && entry.transportKind != .emulator {
            let key = TransportKey(adbSerial: entry.serial, transportID: entry.transportID)
            guard identities[key] == nil, !pendingReads.contains(key), !retryingReads.contains(key)
            else { continue }
            pendingReads.insert(key)
            Task { await self.readIdentity(key) }
        }
        publish(reachable: reachable)
    }

    private func readIdentity(_ key: TransportKey) async {
        var delay = identityBackoff.initialNanoseconds
        var attempt = 0
        while true {
            do {
                let identity = try await boundedIdentityRead(key.adbSerial)
                if isUsable(key) { identities[key] = identity }
                break
            } catch {
                Self.debugLog(
                    "android_identity_read_failed serial=\(key.adbSerial) attempt=\(attempt) error=\(error)"
                )
            }
            // The first failure settles discovery; later reads run in the background.
            if pendingReads.remove(key) != nil {
                retryingReads.insert(key)
                publish(reachable: snapshot.serverReachable)
            }
            attempt += 1
            guard !stopped, isUsable(key) else { break }
            do { try await Task.sleep(nanoseconds: delay) } catch { break }
            delay = min(delay * 2, identityBackoff.maximumNanoseconds)
            guard !stopped, isUsable(key) else { break }
        }
        pendingReads.remove(key)
        retryingReads.remove(key)
        publish(reachable: snapshot.serverReachable)
    }

    /// The transport is still listed and usable: an identity read for it is worth keeping.
    private func isUsable(_ key: TransportKey) -> Bool {
        entries.contains {
            $0.serial == key.adbSerial && $0.transportID == key.transportID && $0.state == .device
        }
    }

    private func boundedIdentityRead(_ adbSerial: String) async throws -> AndroidDeviceIdentity {
        let reader = identityReader
        return try await withThrowingTaskGroup(of: AndroidDeviceIdentity?.self) { group in
            group.addTask { try await reader.read(adbSerial: adbSerial) }
            group.addTask {
                try await Task.sleep(nanoseconds: Self.identityReadTimeoutNanoseconds)
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let identity = first else {
                throw ADBServerError.protocolViolation(detail: "identity read timed out")
            }
            return identity
        }
    }

    private func publish(reachable: Bool) {
        var bySerial: [String: AndroidDeviceIdentity] = [:]
        for (key, identity) in identities { bySerial[key.adbSerial] = identity }
        let devices = AndroidPhysicalDeviceInventory.observe(entries: entries, identities: bySerial)
        let pending = pendingReads.count
        guard devices != snapshot.devices
            || reachable != snapshot.serverReachable
            || pending != snapshot.pendingIdentification
            || !snapshot.observed
        else { return }
        snapshot = AndroidPhysicalPresenceSnapshot(
            generation: snapshot.generation + 1,
            serverReachable: reachable,
            devices: devices,
            pendingIdentification: pending,
            observed: true
        )
        for continuation in subscribers.values { continuation.yield(snapshot) }
    }

    private static func debugLog(_ message: String) {
        AndroidLog.device.debug("\(message, privacy: .private)")
    }
}
