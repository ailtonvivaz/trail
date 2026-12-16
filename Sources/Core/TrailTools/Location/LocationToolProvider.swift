import TrailLogging
import TrailRuntime

private let locationReadbackLogger = TrailLogger(.tools, "location")

public protocol LocationToolProvider: ToolProvider {
    func setLocation(
        _ coordinates: LocationCoordinates,
        for context: ToolSessionContext
    ) async throws

    func clearLocation(for context: ToolSessionContext) async throws

    /// The location the device reports now, when the provider can read it back. `nil` keeps the
    /// state Trail applied in this Session as the answer.
    func readDeviceLocation(for context: ToolSessionContext) async throws -> LocationCoordinates?
}

public extension LocationToolProvider {
    func readDeviceLocation(for context: ToolSessionContext) async throws -> LocationCoordinates? { nil }
}

public extension TrailToolbox {
    func currentLocation(
        using access: DeviceSessionAccess
    ) async throws -> LocationReadbackResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try locationProvider(for: context)
        _ = provider
        _ = try await access.performOrderedMutation(label: "tools.location.current", changesDevice: false) {}
        try Task.checkCancellation()
        let applied = locationStateStore.state(for: context)
        let deviceRead: LocationCoordinates?
        do {
            deviceRead = try await provider.readDeviceLocation(for: context)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The applied state still answers; the read is best-effort.
            locationReadbackLogger.debug(
                "Device location read failed; answering with the applied state cause=\(error: error)",
                ["device": .private(context.deviceID.rawValue)]
            )
            deviceRead = nil
        }
        if let device = deviceRead {
            // The device is the truth; what Trail applied only names how it got there.
            let state: LocationAppliedState = if case let .applied(.set(coordinates, provenance, revision, place)) = applied,
                                                 coordinates.isSamePlace(as: device)
            {
                .set(coordinates: coordinates, provenance: provenance, revision: revision, place: place)
            } else {
                .set(coordinates: device, provenance: .direct, revision: 0)
            }
            return LocationReadbackResult(
                deviceID: context.deviceID,
                sessionID: context.sessionID,
                generation: context.generation,
                state: state
            )
        }
        let state: LocationAppliedState
        // Nothing known in memory (daemon restarted): adopt what was persisted for this device.
        let known: LocationAppliedStateStore.TrackedState = if case .unknown = applied {
            locationStateStore.stateAdoptingPersisted(for: context)
        } else {
            applied
        }
        switch known {
        case .unknown:
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Trail has not applied a location state in this Session.",
                details: [
                    .init(key: "providerId", value: provider.providerID),
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                    .init(key: "sessionId", value: context.sessionID),
                    .init(key: "generation", value: String(context.generation)),
                    .init(key: "capability", value: ToolCapabilityID.location.rawValue),
                    .init(key: "operation", value: "current"),
                    .init(key: "state", value: "unknown"),
                ]
            )
        case let .applied(applied):
            state = applied
        }
        return LocationReadbackResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            state: state
        )
    }

    func setLocation(
        _ coordinates: LocationCoordinates,
        place: LocationPlace? = nil,
        using access: DeviceSessionAccess
    ) async throws -> LocationMutationResult {
        try await setLocation(
            coordinates,
            place: place,
            provenance: .direct,
            using: access
        )
    }

    package func setLocation(
        _ coordinates: LocationCoordinates,
        place: LocationPlace? = nil,
        provenance: LocationAppliedProvenance,
        using access: DeviceSessionAccess
    ) async throws -> LocationMutationResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try locationProvider(for: context)
        _ = try await access.performOrderedMutation(label: "tools.location.set") {
            try await provider.setLocation(coordinates, for: context)
            locationStateStore.recordSet(
                coordinates,
                place: place,
                provenance: provenance,
                context: context
            )
        }
        return LocationMutationResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            mutation: .set,
            coordinates: coordinates
        )
    }

    /// Writes the position Trail last applied in this Session to disk. A trip applies its steps
    /// in memory only; the controller calls this where the trip pauses or ends.
    package func persistAppliedLocation(using access: DeviceSessionAccess) {
        locationStateStore.persistCurrent(for: ToolSessionContext(access: access))
    }

    func clearLocation(
        using access: DeviceSessionAccess
    ) async throws -> LocationMutationResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try locationProvider(for: context)
        _ = try await access.performOrderedMutation(label: "tools.location.clear") {
            try await provider.clearLocation(for: context)
            locationStateStore.recordClear(
                provenance: .direct,
                context: context
            )
        }
        return LocationMutationResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            mutation: .clear,
            coordinates: nil
        )
    }

    private func locationProvider(
        for context: ToolSessionContext
    ) throws -> any LocationToolProvider {
        let provider = try provider(for: context)
        guard let locationProvider = provider as? any LocationToolProvider else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Tool provider does not implement location simulation.",
                details: [
                    .init(key: "providerId", value: provider.providerID),
                    .init(key: "namespace", value: context.deviceID.namespace.rawValue),
                    .init(key: "capability", value: ToolCapabilityID.location.rawValue),
                ]
            )
        }
        return locationProvider
    }
}
