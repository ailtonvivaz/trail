import TrailRuntime

/// Process-resident discovery catalog. Known selectors stay on the hot path; an explicit
/// device listing, a miss, or invalidation is the reconciliation boundary.
actor DeviceCatalog {
    static let automaticSelector = "@started"

    private let discover: @Sendable () async -> DeviceDiscoverySnapshot
    private let references: DeviceReferenceCatalog
    /// A command override never writes the client's default. Discovery invalidation
    /// drops only the inventory, so a missing device cannot transfer a binding.
    private var bindings: [String: DeviceID] = [:]
    private var entry: DeviceDiscoverySnapshot?
    /// The discovery in flight and the catalog generation it reads for.
    private var refresh: (generation: UInt64, task: Task<DeviceDiscoverySnapshot, Never>)?
    private var generation: UInt64 = 0
    private var physicalDiscoveryCount: UInt64 = 0

    init(
        discover: @escaping @Sendable () async -> DeviceDiscoverySnapshot,
        references: DeviceReferenceCatalog = DeviceReferenceCatalog()
    ) {
        self.discover = discover
        self.references = references
    }

    func snapshot(forceRefresh: Bool = false) async -> DeviceDiscoverySnapshot {
        if !forceRefresh, let entry {
            return entry
        }
        if let refresh, refresh.generation == generation {
            return await refresh.task.value
        }

        let discover = self.discover
        let refreshGeneration = generation
        let task = Task { await discover() }
        refresh = (refreshGeneration, task)
        physicalDiscoveryCount &+= 1

        let snapshot = await task.value
        if generation == refreshGeneration {
            entry = snapshot
        }
        if refresh?.generation == refreshGeneration {
            refresh = nil
        }
        return snapshot
    }

    func resolve(
        _ selector: String,
        scope: DeviceSelectionScope = .started
    ) async throws -> DeviceDescriptor {
        if let entry {
            do {
                return try resolve(selector, scope: scope, in: entry)
            } catch let error as TrailError
                where error.code == .deviceNotFound || error.code == .deviceAmbiguous
            {
                // Reconcile only on a miss. Known devices never pay for discovery.
                return try resolve(
                    selector,
                    scope: scope,
                    in: await snapshot(forceRefresh: true)
                )
            }
        }
        return try resolve(selector, scope: scope, in: await snapshot())
    }

    static func sessionDefault(in selector: String) throws -> String? {
        guard selector.hasPrefix("@session:") else { return nil }
        let parts = selector.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[1].isEmpty, !parts[2].isEmpty, !parts[2].hasPrefix("@session:") else {
            throw TrailError(code: .invalidArgument, message: "Invalid session device selector.")
        }
        return String(parts[2])
    }

    private func resolve(
        _ selector: String,
        scope: DeviceSelectionScope,
        in snapshot: DeviceDiscoverySnapshot
    ) throws -> DeviceDescriptor {
        if let sessionDefault = try Self.sessionDefault(in: selector) {
            if let bound = bindings[selector] {
                guard let device = snapshot.devices.first(where: { $0.deviceID == bound }) else {
                    throw TrailError(
                        code: .deviceNotFound,
                        message: "The device for this session is unavailable. Reconnect it or specify another device.",
                        details: [.init(key: "deviceId", value: bound.rawValue)]
                    )
                }
                return try references.resolve(bound.rawValue, from: [device], scope: scope)
            }
            let device = try resolve(sessionDefault, scope: scope, in: snapshot)
            bindings[selector] = device.deviceID
            return device
        }
        if selector == Self.automaticSelector {
            let started = snapshot.devices.filter { $0.observedState == .started }
            guard let only = started.first else {
                throw TrailError(
                    code: .deviceNotFound,
                    message: "No started device is available.",
                    details: [.init(key: "selectionSource", value: "sole_started")]
                )
            }
            guard started.count == 1 else {
                throw TrailError(
                    code: .deviceAmbiguous,
                    message: "More than one started device is available.",
                    details: [
                        .init(key: "selectionSource", value: "sole_started"),
                        .init(key: "candidateCount", value: String(started.count)),
                    ]
                )
            }
            return only
        }
        return try references.resolve(selector, from: snapshot.devices, scope: scope)
    }

    /// Later reads discover again. A discovery already in flight is left to finish: cancelling
    /// it handed its waiters an empty catalog (two concurrent starts of one device failed with
    /// "omitted from refreshed discovery"), so they keep its whole answer instead.
    func invalidate() {
        generation &+= 1
        refresh = nil
        entry = nil
    }

    func discoveryCount() -> UInt64 {
        physicalDiscoveryCount
    }
}
