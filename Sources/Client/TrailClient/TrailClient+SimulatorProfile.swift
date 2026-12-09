import Foundation

/// How Trail runs iOS Simulators, as every surface reads and changes it.
///
/// The same four calls back the CLI, the MCP and the Desktop, so the three cannot drift
///. Nothing here turns a service on without a person asking: `enableFeature` is what
/// their answer to an offer looks like.
public extension TrailClient {
    /// The catalog of features Trail can turn off, with the labels behind each one.
    func simulatorProfileCatalog() async throws -> TrailSimulatorProfileCatalog {
        try await withEnsuredHostWire { wire in
            try await wire.simulatorProfileCatalog()
        }
    }

    /// The global profile, plus one device's settings, live state and pending offers. With a
    /// `bundleID`, also what that installed app declares about the features it uses.
    func simulatorProfile(
        deviceID: String? = nil,
        bundleID: String? = nil
    ) async throws -> TrailSimulatorProfile {
        if let deviceID { try validateOperationIdentity(deviceID: deviceID) }
        return try await withEnsuredHostWire { wire in
            try await wire.simulatorProfile(
                deviceID: deviceID,
                bundleID: bundleID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    @discardableResult
    func changeSimulatorProfile(
        _ change: TrailSimulatorProfileChange,
        deviceID: String? = nil
    ) async throws -> TrailSimulatorProfile {
        if let deviceID { try validateOperationIdentity(deviceID: deviceID) }
        return try await withEnsuredHostWire { wire in
            try await wire.changeSimulatorProfile(
                change,
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    /// What one booted Simulator costs the host, and the host's own load and swap.
    func measureSimulatorProfile(
        deviceID: String,
        topCount: Int = 0
    ) async throws -> TrailSimulatorMeasurement {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.measureSimulatorProfile(
                deviceID: deviceID,
                topCount: topCount,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }
}
