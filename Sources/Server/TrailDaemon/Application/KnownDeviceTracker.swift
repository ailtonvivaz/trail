import Foundation
import TrailRuntime

/// Turns what discovery sees now into what the catalog lists: the present devices plus the
/// physical ones Trail remembers (`KnownDeviceMerge`), keeping the stored file in step.
///
/// It holds the one thing the pure merge cannot know: which physical devices the previous merge
/// found connected, so a device that just left gets its `lastSeen` stamped.
actor KnownDeviceTracker {
    private let discover: @Sendable () async -> DeviceDiscoverySnapshot
    private let store: any KnownDeviceStore
    /// Why a remembered physical device is gone, from the adapters' own evidence.
    private let explainDisconnection: @Sendable (DeviceID) -> SafeDiagnostic?
    /// Remembered physical devices passively heard on Wi-Fi while another Trail holds them.
    private let deferredNetworkDevices: @Sendable () -> Set<DeviceID>
    private let now: @Sendable () -> Date
    private let logger: TrailLogger
    private var known: [KnownDevice]?
    private var previouslyPresent: Set<DeviceID> = []
    /// A change the store refused: written again with the next discovery.
    private var unsaved = false
    /// Saves run one at a time, each writing the `known` current when it starts: whichever save
    /// runs last always carries the latest state, so none can regress an earlier one.
    private var saving = false
    private var saveWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        discover: @escaping @Sendable () async -> DeviceDiscoverySnapshot,
        store: any KnownDeviceStore,
        explainDisconnection: @escaping @Sendable (DeviceID) -> SafeDiagnostic? = { _ in nil },
        deferredNetworkDevices: @escaping @Sendable () -> Set<DeviceID> = { [] },
        now: @escaping @Sendable () -> Date = { Date() },
        logger: TrailLogger = TrailLogger(.daemon, "known-devices")
    ) {
        self.discover = discover
        self.store = store
        self.explainDisconnection = explainDisconnection
        self.deferredNetworkDevices = deferredNetworkDevices
        self.now = now
        self.logger = logger
    }

    func snapshot() async -> DeviceDiscoverySnapshot {
        let present = await discover()
        let stored = await loadedKnown()
        // No suspension between reading the state and writing it back: two discoveries that
        // overlap each merge against the other's result, never a stale copy.
        let merged = KnownDeviceMerge.merge(
            present: present,
            known: stored,
            previouslyPresent: previouslyPresent,
            nowMilliseconds: Int64(now().timeIntervalSince1970 * 1000),
            disconnectionExplanations: Dictionary(
                uniqueKeysWithValues: stored.compactMap { record in
                    explainDisconnection(record.deviceID).map { (record.deviceID, $0) }
                }
            ),
            deferredNetworkDevices: deferredNetworkDevices()
        )
        known = merged.known
        previouslyPresent = Set(
            merged.snapshot.devices.filter { $0.presence == .connected }.map(\.deviceID)
        )
        if merged.changed || unsaved {
            await persist()
        }
        return merged.snapshot
    }

    /// Whether Trail remembers `deviceID`.
    func isKnown(_ deviceID: DeviceID) async -> Bool {
        await loadedKnown().contains { $0.deviceID == deviceID }
    }

    /// Drops the record. A device that is still connected is recorded again by the next discovery.
    @discardableResult
    func forget(_ deviceID: DeviceID) async throws -> Bool {
        let loaded = await loadedKnown()
        guard let removed = loaded.first(where: { $0.deviceID == deviceID }) else { return false }
        // Memory first, with no suspension before it: a discovery or save that runs while this
        // one is suspended in the store must already see the device as forgotten.
        known = (known ?? loaded).filter { $0.deviceID != deviceID }
        previouslyPresent.remove(deviceID)
        do {
            try await write()
            unsaved = false
        } catch {
            // The store refused, so the device is still remembered on disk: keep it remembered.
            if known?.contains(where: { $0.deviceID == deviceID }) == false {
                known = (known ?? []) + [removed]
            }
            // A concurrent save may have written the list without the device meanwhile.
            unsaved = true
            throw error
        }
        return true
    }

    private func loadedKnown() async -> [KnownDevice] {
        if let known { return known }
        let loaded = await store.load()
        // A concurrent call may have loaded while this one waited.
        if let known { return known }
        known = loaded
        return loaded
    }

    private func persist() async {
        do {
            try await write()
            unsaved = false
        } catch {
            unsaved = true
            logger.warning(
                "Known devices could not be saved; will retry with the next discovery",
                ["reason": .error(error)]
            )
        }
    }

    /// Saves the current `known`, after every save already in flight or waiting.
    private func write() async throws {
        if saving {
            await withCheckedContinuation { saveWaiters.append($0) }
        } else {
            saving = true
        }
        defer {
            if saveWaiters.isEmpty {
                saving = false
            } else {
                // The next waiter inherits the turn; `saving` stays true.
                saveWaiters.removeFirst().resume()
            }
        }
        try await store.save(known ?? [])
    }
}
