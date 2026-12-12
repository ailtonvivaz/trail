import Foundation
import TrailRuntime
import TrailTools

/// Who uses each device: the clients (CLI, MCP, Desktop) that hold a lease on its Session, and those
/// that let go less than `grace` ago, so an agent that runs the CLI once per command stays present
/// between commands. The daemon's own owners and tests never count (`SessionClientKind.isPresence`).
///
/// Pure state, kept per lease: the directory seeds it with the Sessions as they are, then feeds it
/// every lease taken and let go (`SessionLeaseChange`) and every deadline it asks for. A lease
/// taken and let go between two reads still shows its client.
struct DeviceDriverPresence: Sendable {
    /// How long a client stays present after its last lease ends.
    static let grace: UInt64 = 15_000_000_000

    struct Driver: Sendable, Hashable {
        let author: ScreenTouchAuthor
        /// Holds a lease now; false during the grace after its last one.
        let active: Bool
        /// When its presence began; stable while it is present.
        let sinceMonotonicNanoseconds: UInt64
    }

    private struct Entry: Sendable, Hashable {
        var author: ScreenTouchAuthor
        var since: UInt64
        /// When its last lease ended; nil while it holds one.
        var releasedAt: UInt64?
    }

    /// The presence-counting leases held now, by device and lease key.
    private var leases: [DeviceID: [String: SessionOwnerSnapshot]] = [:]
    private var devices: [DeviceID: [String: Entry]] = [:]

    /// The clients using `deviceID`, oldest first.
    func drivers(for deviceID: DeviceID) -> [Driver] {
        (devices[deviceID] ?? [:]).values
            .map { Driver(author: $0.author, active: $0.releasedAt == nil, sinceMonotonicNanoseconds: $0.since) }
            .sorted {
                ($0.sinceMonotonicNanoseconds, $0.author.instanceID) < ($1.sinceMonotonicNanoseconds, $1.author.instanceID)
            }
    }

    /// The clients of every device that has any.
    func allDrivers() -> [DeviceID: [Driver]] {
        var result: [DeviceID: [Driver]] = [:]
        for deviceID in devices.keys { result[deviceID] = drivers(for: deviceID) }
        return result
    }

    /// The next moment a client's grace ends, if any client is in its grace.
    func nextDeadline() -> UInt64? {
        devices.values.flatMap(\.values).compactMap { $0.releasedAt.map { $0 &+ Self.grace } }.min()
    }

    /// Takes the owners of every Session as they are now (the whole truth: a lease not in them
    /// has ended); returns the devices whose drivers changed.
    mutating func apply(_ snapshots: [SessionSnapshot], now: UInt64) -> Set<DeviceID> {
        var held: [DeviceID: [String: SessionOwnerSnapshot]] = [:]
        for snapshot in snapshots {
            for owner in snapshot.owners where owner.clientKind.isPresence {
                held[snapshot.deviceID, default: [:]][Self.key(owner)] = owner
            }
        }
        var changed: Set<DeviceID> = []
        for deviceID in Set(leases.keys).union(held.keys).union(devices.keys) {
            leases[deviceID] = held[deviceID]
            if reconcile(deviceID, now: now) { changed.insert(deviceID) }
        }
        return changed
    }

    /// Takes one lease taken or let go; returns the devices whose drivers changed.
    mutating func record(_ change: SessionLeaseChange, now: UInt64) -> Set<DeviceID> {
        guard change.owner.clientKind.isPresence else { return [] }
        let key = change.owner.leaseID ?? change.leaseID
        switch change.kind {
        case .acquired:
            leases[change.deviceID, default: [:]][key] = change.owner
        case .released:
            leases[change.deviceID]?.removeValue(forKey: key)
            if leases[change.deviceID]?.isEmpty == true { leases[change.deviceID] = nil }
        }
        return reconcile(change.deviceID, now: now) ? [change.deviceID] : []
    }

    /// Drops the clients whose grace ended by `now`; returns the devices whose drivers changed.
    mutating func expire(now: UInt64) -> Set<DeviceID> {
        var changed: Set<DeviceID> = []
        for (deviceID, entries) in devices {
            let kept = entries.filter { $0.value.releasedAt.map { now < $0 &+ Self.grace } ?? true }
            guard kept.count != entries.count else { continue }
            changed.insert(deviceID)
            devices[deviceID] = kept.isEmpty ? nil : kept
        }
        return changed
    }

    /// Evicts a client's lingering inactivity grace on `deviceID` (for example after human Take Over).
    /// Active leases remain untouched. Returns true when the visible drivers changed.
    mutating func clearGrace(for deviceID: DeviceID, instanceID: String) -> Bool {
        guard var entries = devices[deviceID],
              let entry = entries[instanceID],
              entry.releasedAt != nil
        else { return false }
        entries[instanceID] = nil
        devices[deviceID] = entries.isEmpty ? nil : entries
        return true
    }

    private static func key(_ owner: SessionOwnerSnapshot) -> String {
        owner.leaseID ?? "owner:\(owner.ownerID)"
    }

    /// Brings `deviceID`'s clients in line with its leases; true when they changed.
    private mutating func reconcile(_ deviceID: DeviceID, now: UInt64) -> Bool {
        var live: [String: (author: ScreenTouchAuthor, since: UInt64, namedAt: UInt64?)] = [:]
        for owner in (leases[deviceID] ?? [:]).values {
            let previous = live[owner.clientInstanceID]
            let acquired = owner.acquiredMonotonicNanoseconds
            let since = min(previous?.since ?? acquired, acquired)
            // A name from any of the client's leases; the most recently acquired named lease wins.
            var name = previous?.author.name
            var namedAt = previous?.namedAt
            if let ownerName = owner.clientName, acquired >= (namedAt ?? 0) {
                name = ownerName
                namedAt = acquired
            }
            live[owner.clientInstanceID] = (
                ScreenTouchAuthor(kind: owner.clientKind, instanceID: owner.clientInstanceID, name: name),
                since,
                namedAt
            )
        }
        let before = devices[deviceID] ?? [:]
        var after = before
        for (instanceID, client) in live {
            if var entry = after[instanceID] {
                // A client keeps the name it gave while only its unnamed leases remain.
                entry.author = ScreenTouchAuthor(
                    kind: client.author.kind,
                    instanceID: instanceID,
                    name: client.author.name ?? entry.author.name
                )
                entry.releasedAt = nil
                after[instanceID] = entry
            } else {
                after[instanceID] = Entry(author: client.author, since: client.since, releasedAt: nil)
            }
        }
        for (instanceID, entry) in after where live[instanceID] == nil && entry.releasedAt == nil {
            after[instanceID]?.releasedAt = now
        }
        after = after.filter { $0.value.releasedAt.map { now < $0 &+ Self.grace } ?? true }
        devices[deviceID] = after.isEmpty ? nil : after
        return after != before
    }
}

/// The daemon's one view of who uses each device, behind the `deviceDrivers` topic and its REST
/// twin. Starts on first use, then follows every lease taken and let go for the daemon's life (no
/// timer but the grace deadline); never reads a device and never opens a Session.
actor DeviceDriverDirectory {
    struct Snapshot: Sendable, Hashable {
        let drivers: [DeviceDriverPresence.Driver]
        let controller: DeviceControlHolder?
    }

    private static let logger = TrailLogger(.daemon, "device-drivers")

    private let leaseChanges: @Sendable () -> AsyncStream<SessionLeaseChange>
    private let sessions: @Sendable () async -> [SessionSnapshot]
    private let controlHolder: @Sendable (DeviceID) async -> DeviceControlHolder?
    private let controlChanges: @Sendable () async -> AsyncStream<Set<DeviceID>>
    private let clock: any RuntimeClock
    private var presence = DeviceDriverPresence()
    private var listeners: [DeviceID: [UUID: AsyncStream<Snapshot>.Continuation]] = [:]
    /// The latest `settle` that read a device's state. Reading who controls it suspends, so two
    /// settles can interleave; only the newest may yield, or an older snapshot lands last.
    private var settleGeneration: [DeviceID: UInt64] = [:]
    private var follow: Task<Void, Never>?
    private var controlFollow: Task<Void, Never>?
    private var startup: Task<Void, Never>?
    private var deadline: (at: UInt64, task: Task<Void, Never>)?
    /// Daemon shutdown: nothing follows again and every new feed ends at once.
    private var stopped = false
    /// Ticks whenever the drivers of any device changed (`allChanges()`).
    private let anyChange = ChangeSignal<Int>()

    init(
        clock: any RuntimeClock,
        leaseChanges: @escaping @Sendable () -> AsyncStream<SessionLeaseChange>,
        sessions: @escaping @Sendable () async -> [SessionSnapshot],
        controlHolder: @escaping @Sendable (DeviceID) async -> DeviceControlHolder? = { _ in nil },
        controlChanges: @escaping @Sendable () async -> AsyncStream<Set<DeviceID>> = { AsyncStream { $0.finish() } }
    ) {
        self.clock = clock
        self.leaseChanges = leaseChanges
        self.sessions = sessions
        self.controlHolder = controlHolder
        self.controlChanges = controlChanges
    }

    /// The clients using `deviceID` now.
    func drivers(for deviceID: DeviceID) async -> [DeviceDriverPresence.Driver] {
        await start()
        return presence.drivers(for: deviceID)
    }

    /// Both drivers and current single-agent exclusive controller for `deviceID`.
    func snapshot(for deviceID: DeviceID) async -> Snapshot {
        await start()
        let drivers = presence.drivers(for: deviceID)
        let controller = await controlHolder(deviceID)
        return Snapshot(drivers: drivers, controller: controller)
    }

    /// Immediately drops a client's lingering grace on `deviceID` and pushes the updated snapshot.
    func clearGrace(for deviceID: DeviceID, instanceID: String) async {
        await start()
        if presence.clearGrace(for: deviceID, instanceID: instanceID) {
            await settle([deviceID])
        }
    }

    /// The clients and controller of `deviceID` now, then every change, until the caller stops iterating.
    func changes(for deviceID: DeviceID) async -> AsyncStream<Snapshot> {
        await start()
        let (stream, continuation) = AsyncStream<Snapshot>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        guard !stopped else {
            continuation.finish()
            return stream
        }
        let id = UUID()
        listeners[deviceID, default: [:]][id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeListener(id, deviceID: deviceID) }
        }
        let current = Snapshot(
            drivers: presence.drivers(for: deviceID),
            controller: await controlHolder(deviceID)
        )
        continuation.yield(current)
        return stream
    }

    /// The clients using every device that has any now.
    func allDrivers() async -> [DeviceID: [DeviceDriverPresence.Driver]] {
        await start()
        return presence.allDrivers()
    }

    /// A signal each time the clients of any device changed; following starts with the first call.
    nonisolated func allChanges() -> AsyncStream<Void> {
        let stream = anyChange.changes()
        Task { [weak self] in await self?.start() }
        return stream
    }

    /// Stops following the Session lifecycle (daemon shutdown).
    func stop() {
        stopped = true
        follow?.cancel()
        follow = nil
        controlFollow?.cancel()
        controlFollow = nil
        deadline?.task.cancel()
        deadline = nil
        for continuation in listeners.values.flatMap(\.values) { continuation.finish() }
        listeners = [:]
    }

    private func removeListener(_ id: UUID, deviceID: DeviceID) {
        listeners[deviceID]?.removeValue(forKey: id)
        if listeners[deviceID]?.isEmpty == true { listeners[deviceID] = nil }
    }

    /// Starts following once: the leases held now, before answering, then every change.
    private func start() async {
        guard !stopped else { return }
        if let startup {
            await startup.value
            return
        }
        let task = Task { await self.begin() }
        startup = task
        await task.value
    }

    private func begin() async {
        // Changes first, then the Sessions as they are: a lease taken while they are read is in
        // both, and recording it twice changes nothing.
        let changes = leaseChanges()
        let controlStream = await controlChanges()
        let snapshots = await sessions()
        // Shut down while the Sessions were read: nothing follows.
        guard !stopped else { return }
        await settle(presence.apply(snapshots, now: clock.now()))
        follow = Task { [weak self] in
            for await change in changes {
                guard let self, !Task.isCancelled else { break }
                await self.received(change)
            }
            await self?.followEnded()
        }
        controlFollow = Task { [weak self] in
            for await changedDevices in controlStream {
                guard let self, !Task.isCancelled else { break }
                await self.settle(changedDevices)
            }
        }
    }

    private func received(_ change: SessionLeaseChange) async {
        guard !stopped else { return }
        await settle(presence.record(change, now: clock.now()))
    }

    /// The Session observation ended by itself: follow again at once, so the listeners never keep
    /// a frozen list; when that fails, end their feeds (they subscribe again and retry).
    private func followEnded() async {
        guard follow != nil, !stopped else { return }
        Self.logger.debug("Device drivers stopped following Sessions; restarting")
        follow = nil
        controlFollow?.cancel()
        controlFollow = nil
        startup = nil
        await start()
        guard follow == nil else { return }
        Self.logger.debug("Device drivers could not follow Sessions again; ending their feeds")
        for continuation in listeners.values.flatMap(\.values) { continuation.finish() }
        listeners = [:]
    }

    private func expire() async {
        deadline = nil
        await settle(presence.expire(now: clock.now()))
    }

    /// Tells the listeners of `changed` and arms the next grace deadline.
    private func settle(_ changed: Set<DeviceID>) async {
        if !changed.isEmpty { anyChange.notifyAll() }
        for deviceID in changed {
            guard let deviceListeners = listeners[deviceID], !deviceListeners.isEmpty else { continue }
            let generation = (settleGeneration[deviceID] ?? 0) &+ 1
            settleGeneration[deviceID] = generation
            let controller = await controlHolder(deviceID)
            // A newer settle started while this one waited: it yields the fresher snapshot.
            guard settleGeneration[deviceID] == generation else { continue }
            let snapshot = Snapshot(drivers: presence.drivers(for: deviceID), controller: controller)
            for continuation in (listeners[deviceID] ?? [:]).values { continuation.yield(snapshot) }
        }
        guard let next = presence.nextDeadline() else {
            deadline?.task.cancel()
            deadline = nil
            return
        }
        guard deadline?.at != next else { return }
        deadline?.task.cancel()
        let clock = clock
        deadline = (next, Task { [weak self] in
            do {
                try await clock.sleep(untilMonotonicNanoseconds: next)
            } catch {
                // Cancelled: a nearer deadline, or none, replaced this one.
                Self.logger.debug("Device drivers grace deadline replaced", ["error.type": .type(of: error)])
                return
            }
            await self?.expire()
        })
    }
}
