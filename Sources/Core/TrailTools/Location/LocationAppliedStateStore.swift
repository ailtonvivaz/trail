import Foundation
import Synchronization
import TrailLogging
import TrailRuntime

private let persistedStateLogger = TrailLogger(.tools, "location")

package final class LocationAppliedStateStore: Sendable, RuntimeLifecycleEventSink {
    struct SessionKey: Hashable, Sendable {
        let deviceID: DeviceID
        let sessionID: String
        let generation: UInt64

        init(context: ToolSessionContext) {
            deviceID = context.deviceID
            sessionID = context.sessionID
            generation = context.generation
        }

        init(deviceID: DeviceID, sessionID: String, generation: UInt64) {
            self.deviceID = deviceID
            self.sessionID = sessionID
            self.generation = generation
        }

        init?(event: RuntimeLifecycleEvent) {
            guard let sessionID = event.sessionID, let generation = event.generation else {
                return nil
            }
            deviceID = event.deviceID
            self.sessionID = sessionID
            self.generation = generation
        }
    }

    package enum TrackedState: Hashable, Sendable {
        case unknown
        case applied(LocationAppliedState)
    }

    private struct Storage: Sendable {
        var states: [SessionKey: TrackedState] = [:]
    }

    private let storage = Mutex(Storage())
    private let persistence: LocationPersistedStateStore?

    package init(persistence: LocationPersistedStateStore? = nil) {
        self.persistence = persistence
    }

    package func state(for context: ToolSessionContext) -> TrackedState {
        state(for: SessionKey(context: context))
    }

    private func state(for key: SessionKey) -> TrackedState {
        storage.withLock { storage in
            activate(key, in: &storage)
            return storage.states[key] ?? .unknown
        }
    }

    /// The state for devices that cannot be read back: when this Session knows nothing, the last
    /// location persisted for the device (a daemon restart lost the in-memory one) is adopted as
    /// applied, `direct`, but only when it was applied on the boot the device is on now (a device
    /// that restarted or was erased while the daemon was down shows its own location again).
    package func stateAdoptingPersisted(for context: ToolSessionContext) -> TrackedState {
        stateAdoptingPersisted(
            key: SessionKey(context: context),
            bootIdentity: context.access.bootIdentity
        )
    }

    func stateAdoptingPersisted(
        key: SessionKey,
        bootIdentity: String
    ) -> TrackedState {
        let current = state(for: key)
        guard case .unknown = current,
              let entry = persistence?.entry(for: key.deviceID)
        else { return current }
        guard entry.bootIdentity == bootIdentity else {
            persistedStateLogger.debug(
                "Persisted location belongs to another boot of the device; dropping it",
                ["device": .private(key.deviceID.rawValue)]
            )
            persistence?.remove(deviceID: key.deviceID)
            return current
        }
        return .applied(update(key: key) { revision in
            .set(coordinates: entry.coordinates, provenance: .direct, revision: revision, place: entry.place)
        })
    }

    /// A trip steps once a second, so its steps stay in memory; `persistCurrent` writes the
    /// position it stops on (pause, stop, completion, failure). Every other provenance persists
    /// at once.
    @discardableResult
    package func recordSet(
        _ coordinates: LocationCoordinates,
        place: LocationPlace? = nil,
        provenance: LocationAppliedProvenance,
        context: ToolSessionContext
    ) -> LocationAppliedState {
        recordSet(
            coordinates,
            place: place,
            provenance: provenance,
            key: SessionKey(context: context),
            bootIdentity: context.access.bootIdentity
        )
    }

    @discardableResult
    func recordSet(
        _ coordinates: LocationCoordinates,
        place: LocationPlace?,
        provenance: LocationAppliedProvenance,
        key: SessionKey,
        bootIdentity: String
    ) -> LocationAppliedState {
        let applied = update(key: key) { revision in
            .set(
                coordinates: coordinates,
                provenance: provenance,
                revision: revision,
                place: place
            )
        }
        if provenance != .trip {
            persistence?.save(
                .init(coordinates: coordinates, place: place, appliedAt: Date(), bootIdentity: bootIdentity),
                for: key.deviceID
            )
        }
        return applied
    }

    /// Writes the Session's in-memory applied position (a trip's last step) to disk.
    package func persistCurrent(for context: ToolSessionContext) {
        persistCurrent(key: SessionKey(context: context), bootIdentity: context.access.bootIdentity)
    }

    func persistCurrent(key: SessionKey, bootIdentity: String) {
        guard case let .applied(.set(coordinates, _, _, place)) = state(for: key) else { return }
        persistence?.save(
            .init(coordinates: coordinates, place: place, appliedAt: Date(), bootIdentity: bootIdentity),
            for: key.deviceID
        )
    }

    @discardableResult
    package func recordClear(
        provenance: LocationAppliedProvenance,
        context: ToolSessionContext
    ) -> LocationAppliedState {
        let applied = update(key: SessionKey(context: context)) { revision in
            .cleared(provenance: provenance, revision: revision)
        }
        persistence?.remove(deviceID: context.deviceID)
        return applied
    }

    package func record(_ event: RuntimeLifecycleEvent) {
        guard case let .session(_, destination) = event.transition else { return }
        if Self.endsPersistedLocation(event, destination: destination) {
            persistence?.remove(deviceID: event.deviceID)
        }
        storage.withLock { storage in
            switch destination {
            case .creating:
                storage.states = storage.states.filter { $0.key.deviceID != event.deviceID }
            case .retiring, .quarantined, .vacant, .closed:
                if let key = SessionKey(event: event) {
                    storage.states.removeValue(forKey: key)
                } else {
                    storage.states = storage.states.filter { $0.key.deviceID != event.deviceID }
                }
            case .ready:
                break
            }
        }
    }

    /// A persisted point must not outlive what put it there: the device restarting or being erased
    /// (the Session ends as a device transition or change) and, on an iPhone, the Session itself
    /// (Trail puts the real location back when it ends). A daemon restart alone (`creating`) keeps it.
    private static func endsPersistedLocation(
        _ event: RuntimeLifecycleEvent,
        destination: RuntimeSessionLifecyclePhase
    ) -> Bool {
        switch destination {
        case .creating, .ready:
            return false
        case .retiring, .quarantined, .vacant, .closed:
            if event.deviceID.namespace == .iOSDevice { return true }
            switch event.terminal?.reason {
            case .deviceTransition, .deviceChanged: return true
            default: return false
            }
        }
    }

    package var entryCount: Int {
        storage.withLock { $0.states.count }
    }

    private func update(
        key: SessionKey,
        makeState: (UInt64) -> LocationAppliedState
    ) -> LocationAppliedState {
        return storage.withLock { storage in
            activate(key, in: &storage)
            let revision: UInt64
            switch storage.states[key] ?? .unknown {
            case .unknown:
                revision = 1
            case let .applied(state):
                revision = state.revision == .max ? .max : state.revision + 1
            }
            let applied = makeState(revision)
            storage.states[key] = .applied(applied)
            return applied
        }
    }

    private func activate(
        _ key: SessionKey,
        in storage: inout Storage
    ) {
        storage.states = storage.states.filter {
            $0.key.deviceID != key.deviceID || $0.key == key
        }
        if storage.states[key] == nil {
            storage.states[key] = .unknown
        }
    }
}

package struct LocationStateTrackingLifecycleSink: RuntimeLifecycleEventSink {
    private let stateStore: LocationAppliedStateStore
    private let downstream: any RuntimeLifecycleEventSink

    package init(
        stateStore: LocationAppliedStateStore,
        downstream: any RuntimeLifecycleEventSink
    ) {
        self.stateStore = stateStore
        self.downstream = downstream
    }

    package func record(_ event: RuntimeLifecycleEvent) {
        stateStore.record(event)
        downstream.record(event)
    }
}
