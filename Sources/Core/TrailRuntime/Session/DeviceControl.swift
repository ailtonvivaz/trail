import Foundation
import Synchronization

/// The single agent (CLI or MCP client) currently holding exclusive control of a device.
///
/// Desktop and Trail Mobile represent the same human and never hold an agent control reservation.
/// While an agent holds control, competing agents receive `device_control_conflict` until the
/// reservation expires after inactivity or the human releases control (Take Over).
public struct DeviceControlHolder: Codable, Sendable, Hashable {
    public let clientKind: SessionClientKind
    public let clientInstanceID: String
    public let clientName: String?
    /// True while the agent holds at least one active Session lease; false during the inactivity
    /// grace after its last lease ended.
    public let active: Bool
    /// Daemon monotonic timestamp when this reservation began; stable while the agent keeps control.
    public let sinceMonotonicNanoseconds: UInt64

    public init(
        clientKind: SessionClientKind,
        clientInstanceID: String,
        clientName: String?,
        active: Bool,
        sinceMonotonicNanoseconds: UInt64
    ) {
        self.clientKind = clientKind
        self.clientInstanceID = clientInstanceID
        self.clientName = clientName
        self.active = active
        self.sinceMonotonicNanoseconds = sinceMonotonicNanoseconds
    }

    /// Human-readable label used in conflict errors (client name when provided, else client kind).
    public var displayLabel: String {
        if let clientName, !clientName.isEmpty {
            return clientName
        }
        switch clientKind {
        case .mcp: return "MCP client"
        case .cli: return "CLI client"
        default: return clientKind.rawValue
        }
    }
}

/// Pure, clock-driven state machine for single-agent exclusive device control.
public struct DeviceControlState: Sendable, Hashable {
    /// How long an agent retains control after its last Session lease ends so consecutive commands
    /// (for example `snapshot` -> think -> `tap`) do not flicker or yield mid-turn.
    public static let defaultGraceNanoseconds: UInt64 = 15_000_000_000

    private struct Entry: Sendable, Hashable {
        var clientKind: SessionClientKind
        var clientInstanceID: String
        var clientName: String?
        var since: UInt64
        /// Tokens for `openSession` calls still waiting for a Session lease.
        var pendingTokens: Set<String>
        /// Active Session lease ids currently held by this agent.
        var activeLeaseIDs: Set<String>
        /// Leases that ended before their bind arrived (a retire can release a lease between the
        /// slot's grant and `bindLease`), with the time each ended; the bind then adds nothing to
        /// hold and counts that end as the lease's release. Only kept while an open is pending, so
        /// it never outlives the opens it could belong to.
        var earlyReleasedLeases: [String: UInt64] = [:]
        /// Monotonic time the agent's latest granted lease ended; nil until one has. Only a granted
        /// lease's end sets it: an open that fails or is cancelled never moves it.
        var lastReleasedAt: UInt64?

        var isActive: Bool {
            !pendingTokens.isEmpty || !activeLeaseIDs.isEmpty
        }

        /// Start of the inactivity grace: the latest lease release, once nothing is active.
        var graceStartedAt: UInt64? {
            isActive ? nil : lastReleasedAt
        }

        /// An agent that holds nothing and never had a lease end keeps no reservation: its opens
        /// all failed, so the device is free.
        var holdsReservation: Bool {
            isActive || lastReleasedAt != nil
        }

        mutating func recordRelease(at time: UInt64) {
            lastReleasedAt = max(lastReleasedAt ?? time, time)
        }

        func holder() -> DeviceControlHolder {
            DeviceControlHolder(
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
                clientName: clientName,
                active: isActive,
                sinceMonotonicNanoseconds: since
            )
        }
    }

    private struct DeviceRecord: Sendable, Hashable {
        var holder: Entry?
        /// Pending tokens that existed when Take Over cleared control; binding or cancelling them
        /// must not re-establish the cleared reservation.
        var revokedPendingTokens: Set<String> = []
        /// Lease ids that were active when Take Over cleared control; releasing them must not
        /// start a grace period.
        var revokedLeaseIDs: Set<String> = []

        var isEmpty: Bool {
            holder == nil && revokedPendingTokens.isEmpty && revokedLeaseIDs.isEmpty
        }
    }

    public let graceNanoseconds: UInt64
    private var devices: [DeviceID: DeviceRecord] = [:]

    public init(graceNanoseconds: UInt64 = Self.defaultGraceNanoseconds) {
        self.graceNanoseconds = graceNanoseconds
    }

    /// Current controlling agent for `deviceID` at `now`, or `nil` when free.
    public func holder(for deviceID: DeviceID, now: UInt64) -> DeviceControlHolder? {
        guard let entry = devices[deviceID]?.holder else { return nil }
        if let graceStartedAt = entry.graceStartedAt, now >= graceStartedAt &+ graceNanoseconds {
            return nil
        }
        return entry.holder()
    }

    /// All devices currently controlled by an agent at `now`.
    public func allHolders(now: UInt64) -> [DeviceID: DeviceControlHolder] {
        var result: [DeviceID: DeviceControlHolder] = [:]
        for deviceID in devices.keys {
            if let current = holder(for: deviceID, now: now) {
                result[deviceID] = current
            }
        }
        return result
    }

    /// Next monotonic timestamp when a grace period expires, if any device is in grace.
    public func nextDeadline() -> UInt64? {
        devices.values.compactMap { $0.holder?.graceStartedAt.map { $0 &+ graceNanoseconds } }.min()
    }

    /// Reserves control for `owner` before a Session opens, or throws `deviceControlConflict` when
    /// another agent holds control. Returns `changed == true` when the visible holder changed, and
    /// `createdNewReservation == true` when the device was free prior to this call.
    public mutating func beginOpening(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        token: String,
        now: UInt64
    ) throws -> (changed: Bool, createdNewReservation: Bool) {
        guard owner.clientKind.isAgentControlClient else {
            return (false, false)
        }
        _ = expireDevice(deviceID, now: now)
        var record = devices[deviceID] ?? DeviceRecord()
        let previous = record.holder?.holder()

        if var existing = record.holder {
            guard existing.clientInstanceID == owner.clientInstanceID else {
                throw Self.conflictError(deviceID: deviceID, holder: existing.holder())
            }
            existing.pendingTokens.insert(token)
            if let name = owner.clientName {
                existing.clientName = name
            }
            record.holder = existing
            devices[deviceID] = record
            return (previous != existing.holder(), false)
        }

        let created = Entry(
            clientKind: owner.clientKind,
            clientInstanceID: owner.clientInstanceID,
            clientName: owner.clientName,
            since: now,
            pendingTokens: [token],
            activeLeaseIDs: []
        )
        record.holder = created
        devices[deviceID] = record
        return (previous != created.holder(), true)
    }

    /// Transfers a pending open token to its granted Session `leaseID`. A lease that already ended
    /// (`leaseReleased` came first) holds nothing: its end counts as the owner's latest release.
    public mutating func bindLease(
        deviceID: DeviceID,
        token: String,
        leaseID: String
    ) -> Bool {
        guard var record = devices[deviceID] else { return false }
        if record.revokedPendingTokens.remove(token) != nil {
            record.revokedLeaseIDs.insert(leaseID)
            devices[deviceID] = record.isEmpty ? nil : record
            return false
        }
        guard var entry = record.holder, entry.pendingTokens.contains(token) else {
            return false
        }
        let previous = entry.holder()
        entry.pendingTokens.remove(token)
        if let releasedAt = entry.earlyReleasedLeases.removeValue(forKey: leaseID) {
            entry.recordRelease(at: releasedAt)
        } else {
            entry.activeLeaseIDs.insert(leaseID)
        }
        if entry.pendingTokens.isEmpty { entry.earlyReleasedLeases.removeAll() }
        record.holder = entry
        devices[deviceID] = record
        return previous != entry.holder()
    }

    /// Cleans up a pending open that failed or was cancelled before a Session lease was granted.
    /// A failed open never starts, renews, or shortens the grace: once nothing is active, the
    /// grace runs from the agent's latest lease release, or the device is free at once when no
    /// lease of the agent ever ended, whichever open created the reservation and in whatever order
    /// the opens fail.
    public mutating func cancelOpening(
        deviceID: DeviceID,
        token: String
    ) -> Bool {
        guard var record = devices[deviceID] else { return false }
        if record.revokedPendingTokens.remove(token) != nil {
            devices[deviceID] = record.isEmpty ? nil : record
            return false
        }
        guard var entry = record.holder, entry.pendingTokens.contains(token) else {
            return false
        }
        let previous = entry.holder()
        entry.pendingTokens.remove(token)
        if entry.pendingTokens.isEmpty { entry.earlyReleasedLeases.removeAll() }
        record.holder = entry.holdsReservation ? entry : nil
        devices[deviceID] = record.isEmpty ? nil : record
        return previous != record.holder?.holder()
    }

    /// Records that a Session lease ended; when the controlling agent holds no more active leases,
    /// starts its inactivity grace period.
    public mutating func leaseReleased(
        deviceID: DeviceID,
        leaseID: String,
        now: UInt64
    ) -> Bool {
        guard var record = devices[deviceID] else { return false }
        if record.revokedLeaseIDs.remove(leaseID) != nil {
            devices[deviceID] = record.isEmpty ? nil : record
            return false
        }
        guard var entry = record.holder else { return false }
        guard entry.activeLeaseIDs.contains(leaseID) else {
            // A release that beat the bind of its own lease: remember it, or the bind would leave a
            // lease nobody releases and the device locked. Without a pending open it is a stale call.
            if !entry.pendingTokens.isEmpty {
                entry.earlyReleasedLeases[leaseID] = now
                record.holder = entry
                devices[deviceID] = record
            }
            return false
        }
        let previous = entry.holder()
        entry.activeLeaseIDs.remove(leaseID)
        entry.recordRelease(at: now)
        record.holder = entry
        devices[deviceID] = record
        return previous != entry.holder()
    }

    /// Drops a lease that was granted and bound but never handed to its caller (the open was
    /// cancelled right after the grant). Like a failed open, it neither starts nor renews the grace.
    public mutating func abandonLease(
        deviceID: DeviceID,
        leaseID: String
    ) -> Bool {
        guard var record = devices[deviceID] else { return false }
        if record.revokedLeaseIDs.remove(leaseID) != nil {
            devices[deviceID] = record.isEmpty ? nil : record
            return false
        }
        guard var entry = record.holder, entry.activeLeaseIDs.contains(leaseID) else {
            return false
        }
        let previous = entry.holder()
        entry.activeLeaseIDs.remove(leaseID)
        record.holder = entry.holdsReservation ? entry : nil
        devices[deviceID] = record.isEmpty ? nil : record
        return previous != record.holder?.holder()
    }

    /// Immediately clears any active agent control reservation on `deviceID` (human Take Over or
    /// explicit control release). Does not lock the device for humans.
    public mutating func releaseControl(
        deviceID: DeviceID,
        now: UInt64
    ) -> (previous: DeviceControlHolder?, changed: Bool) {
        _ = expireDevice(deviceID, now: now)
        guard var record = devices[deviceID], let entry = record.holder else {
            return (nil, false)
        }
        let previous = entry.holder()
        record.revokedPendingTokens.formUnion(entry.pendingTokens)
        record.revokedLeaseIDs.formUnion(entry.activeLeaseIDs)
        record.holder = nil
        devices[deviceID] = record.isEmpty ? nil : record
        return (previous, true)
    }

    /// Drops control state for a device that stopped, restarted, or was deleted.
    public mutating func deviceStopped(deviceID: DeviceID) -> Bool {
        guard let record = devices.removeValue(forKey: deviceID) else { return false }
        return record.holder != nil
    }

    /// Expires all reservations whose inactivity grace elapsed by `now`; returns affected devices.
    public mutating func expire(now: UInt64) -> Set<DeviceID> {
        var changed: Set<DeviceID> = []
        for deviceID in Array(devices.keys) {
            if expireDevice(deviceID, now: now) {
                changed.insert(deviceID)
            }
        }
        return changed
    }

    private mutating func expireDevice(_ deviceID: DeviceID, now: UInt64) -> Bool {
        guard var record = devices[deviceID],
              let entry = record.holder,
              let graceStartedAt = entry.graceStartedAt,
              now >= graceStartedAt &+ graceNanoseconds
        else { return false }
        record.holder = nil
        devices[deviceID] = record.isEmpty ? nil : record
        return true
    }

    public static func conflictError(deviceID: DeviceID, holder: DeviceControlHolder) -> TrailError {
        let label = holder.displayLabel
        var details: [TrailErrorDetail] = [
            .init(key: "deviceId", value: deviceID.rawValue),
            .init(key: "holderInstanceId", value: holder.clientInstanceID),
            .init(key: "holderKind", value: holder.clientKind.rawValue),
            .init(key: "holderActive", value: holder.active ? "true" : "false"),
        ]
        if let name = holder.clientName, !name.isEmpty {
            details.append(.init(key: "holderName", value: name))
        }
        details.append(.init(
            key: "remediation",
            value: "Wait for \(label) to finish, or release control with `trail devices control release --device \(deviceID.rawValue) --confirm` (MCP: `release_device_control`)."
        ))
        return TrailError(
            code: .deviceControlConflict,
            message: "\(label) is currently using this device. Wait for it to finish, or release control.",
            retryable: true,
            details: details
        )
    }
}

/// Actor coordinating single-agent exclusive device control across a `RuntimeCoordinator`, with
/// clock-driven inactivity expiry and live change notifications for `/v0/observations`.
actor DeviceControlCoordinator {
    struct PendingReservation: Sendable {
        let token: String
    }

    private let clock: any RuntimeClock
    private let idGenerator: any RuntimeIDGenerator
    private var state: DeviceControlState
    /// A subscriber's stream owns its mailbox; the coordinator only points at it, so a stream
    /// dropped without being cancelled leaves nothing behind (pruned on the next change).
    private struct Listener {
        weak var mailbox: DeviceControlChangeMailbox?
    }

    private var listeners: [UUID: Listener] = [:]
    private var deadline: (at: UInt64, task: Task<Void, Never>)?
    private var stopped = false

    init(
        clock: any RuntimeClock,
        idGenerator: any RuntimeIDGenerator,
        graceNanoseconds: UInt64 = DeviceControlState.defaultGraceNanoseconds
    ) {
        self.clock = clock
        self.idGenerator = idGenerator
        self.state = DeviceControlState(graceNanoseconds: graceNanoseconds)
    }

    func holder(for deviceID: DeviceID) -> DeviceControlHolder? {
        let now = clock.now()
        let expired = state.expire(now: now)
        if !expired.isEmpty {
            notify(expired)
        }
        return state.holder(for: deviceID, now: now)
    }

    func allHolders() -> [DeviceID: DeviceControlHolder] {
        let now = clock.now()
        let expired = state.expire(now: now)
        if !expired.isEmpty {
            notify(expired)
        }
        return state.allHolders(now: now)
    }

    func beginOpening(deviceID: DeviceID, owner: SessionOwnerRequest) throws -> PendingReservation? {
        guard owner.clientKind.isAgentControlClient else { return nil }
        let token = idGenerator.makeID(prefix: "control")
        let outcome = try state.beginOpening(deviceID: deviceID, owner: owner, token: token, now: clock.now())
        if outcome.changed {
            notify([deviceID])
        } else {
            scheduleDeadline()
        }
        return PendingReservation(token: token)
    }

    func bindLease(deviceID: DeviceID, reservation: PendingReservation, leaseID: String) {
        let changed = state.bindLease(deviceID: deviceID, token: reservation.token, leaseID: leaseID)
        if changed {
            notify([deviceID])
        } else {
            scheduleDeadline()
        }
    }

    func cancelOpening(deviceID: DeviceID, reservation: PendingReservation) {
        let changed = state.cancelOpening(deviceID: deviceID, token: reservation.token)
        if changed {
            notify([deviceID])
        } else {
            scheduleDeadline()
        }
    }

    func abandonLease(deviceID: DeviceID, leaseID: String) {
        if state.abandonLease(deviceID: deviceID, leaseID: leaseID) {
            notify([deviceID])
        } else {
            scheduleDeadline()
        }
    }

    func leaseReleased(deviceID: DeviceID, leaseID: String) {
        let changed = state.leaseReleased(deviceID: deviceID, leaseID: leaseID, now: clock.now())
        if changed {
            notify([deviceID])
        } else {
            scheduleDeadline()
        }
    }

    func releaseControl(for deviceID: DeviceID) -> DeviceControlHolder? {
        let outcome = state.releaseControl(deviceID: deviceID, now: clock.now())
        if outcome.changed {
            notify([deviceID])
        } else {
            scheduleDeadline()
        }
        return outcome.previous
    }

    func deviceStopped(deviceID: DeviceID) {
        if state.deviceStopped(deviceID: deviceID) {
            notify([deviceID])
        } else {
            scheduleDeadline()
        }
    }

    /// The devices whose control changed, then every later change, until `stop`. Each element is
    /// every device that changed since the subscriber's previous read, so a subscriber that reads
    /// slowly gets fewer, larger sets and never loses a device.
    func changes() -> AsyncStream<Set<DeviceID>> {
        let mailbox = DeviceControlChangeMailbox()
        guard !stopped else {
            mailbox.finish()
            return AsyncStream(unfolding: { await mailbox.next() })
        }
        let id = UUID()
        listeners[id] = Listener(mailbox: mailbox)
        return AsyncStream(
            unfolding: { await mailbox.next() },
            onCancel: { [weak self] in
                Task { await self?.removeListener(id) }
            }
        )
    }

    func stop() {
        stopped = true
        deadline?.task.cancel()
        deadline = nil
        for listener in listeners.values {
            listener.mailbox?.finish()
        }
        listeners = [:]
    }

    /// Subscribers still known to the coordinator (tests check that a dropped feed leaves none).
    var listenerCount: Int {
        listeners.count
    }

    private func removeListener(_ id: UUID) {
        listeners[id] = nil
    }

    private func expire() {
        deadline = nil
        let changed = state.expire(now: clock.now())
        notify(changed)
    }

    private func notify(_ changed: Set<DeviceID>) {
        if !changed.isEmpty {
            for (id, listener) in listeners {
                if let mailbox = listener.mailbox {
                    mailbox.post(changed)
                } else {
                    listeners[id] = nil
                }
            }
        }
        scheduleDeadline()
    }

    private func scheduleDeadline() {
        guard !stopped else { return }
        guard let next = state.nextDeadline() else {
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
                // Replaced by a nearer deadline, cleared by Take Over, or stopped.
                return
            }
            await self?.expire()
        })
    }
}

/// One subscriber's undelivered control changes: the union of every device changed since its
/// last read, handed over whole on the next read. Posting never blocks and never drops a device,
/// and the pending set is bounded by the number of devices.
final class DeviceControlChangeMailbox: Sendable {
    private struct State {
        var pending: Set<DeviceID> = []
        var reader: CheckedContinuation<Set<DeviceID>?, Never>?
        var finished = false
    }

    private let state = Mutex(State())

    /// Adds `changed` to the pending devices, waking the reader if it waits.
    func post(_ changed: Set<DeviceID>) {
        guard !changed.isEmpty else { return }
        let wake = state.withLock { state -> (CheckedContinuation<Set<DeviceID>?, Never>, Set<DeviceID>)? in
            guard !state.finished else { return nil }
            state.pending.formUnion(changed)
            guard let reader = state.reader else { return nil }
            state.reader = nil
            let delivered = state.pending
            state.pending = []
            return (reader, delivered)
        }
        if let (reader, delivered) = wake {
            reader.resume(returning: delivered)
        }
    }

    /// Ends the feed: devices already pending are still read, then `next` returns nil.
    func finish() {
        let reader = state.withLock { state in
            state.finished = true
            defer { state.reader = nil }
            return state.reader
        }
        reader?.resume(returning: nil)
    }

    /// Every device changed since the previous read, waiting for one when none is pending; nil once
    /// the feed ended or the reading task was cancelled.
    func next() async -> Set<DeviceID>? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Set<DeviceID>?, Never>) in
                let ready = state.withLock { state -> Set<DeviceID>?? in
                    if !state.pending.isEmpty {
                        defer { state.pending = [] }
                        return .some(state.pending)
                    }
                    if state.finished { return .some(nil) }
                    state.reader = continuation
                    return .none
                }
                if let ready {
                    continuation.resume(returning: ready)
                }
            }
        } onCancel: {
            finish()
        }
    }
}

/// Forwards every Session lease release (including forced session retirement/teardown) to
/// `DeviceControlCoordinator` while passing all lease changes through to the downstream sink.
final class DeviceControlLeaseReleaseSink: SessionLeaseChangeSink {
    private let downstream: any SessionLeaseChangeSink
    private let deviceControl: DeviceControlCoordinator

    init(
        downstream: any SessionLeaseChangeSink,
        deviceControl: DeviceControlCoordinator
    ) {
        self.downstream = downstream
        self.deviceControl = deviceControl
    }

    func record(_ change: SessionLeaseChange) {
        downstream.record(change)
        if change.kind == .released, change.owner.clientKind.isAgentControlClient {
            let deviceControl = self.deviceControl
            Task {
                await deviceControl.leaseReleased(deviceID: change.deviceID, leaseID: change.leaseID)
            }
        }
    }
}
