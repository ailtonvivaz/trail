import Foundation
import TrailAndroidDevice
import TrailRuntime
import TrailTools

/// Location simulation on a physical Android phone, through the shell's mock-location app op and
/// test providers. Apps can see the fix is a mock. The simulation lives while the Session's
/// feeder runs, so:
/// - simulating needs a confirmation (once per Session);
/// - what the device had (`AndroidMockLocationRestore`) is written to the restore ledger BEFORE
///   the first change, and put back at the end of the Session, at the next acquisition after a lost
///   connection, and when the daemon stops. A clear by the person forgets the entry only once the device is confirmed restored.
extension AndroidDeviceToolsProvider: LocationToolProvider {
    package func setLocation(
        _ coordinates: LocationCoordinates,
        for context: ToolSessionContext
    ) async throws {
        try validate(context)
        let instance = try await requireInstance(for: context)
        try await context.access.requireConfirmation(
            ConfirmationRequest(
                effect: .locationSimulate,
                summary: "Simulates this Android device's location at \(coordinates.latitude), "
                    + "\(coordinates.longitude) for every app until the Session ends (apps can see it is a "
                    + "mock location); Trail then puts the real location back."
            ),
            confirmed: SessionCallConfirmation.isConfirmed
        )
        let original = try await context.access.withPlatformConnection(
            as: (any AndroidMockLocationConnection).self
        ) { connection in
            try await connection.mockLocationOriginal()
        }
        // Before the change: a daemon that dies after this line still undoes it at the next acquisition.
        // The ledger keeps the first original, so a second call never overwrites it.
        try await context.access.recordRestore(.locationSimulation, original: original, lifetime: .session)
        try await context.access.withPlatformConnection(
            as: (any AndroidMockLocationConnection).self
        ) { connection in
            try await connection.simulateLocation(
                latitude: coordinates.latitude,
                longitude: coordinates.longitude
            )
        }
        try await confirmInstance(instance, for: context)
    }

    package func clearLocation(for context: ToolSessionContext) async throws {
        try validate(context)
        let instance = try await requireInstance(for: context)
        let restored = try await context.access.withPlatformConnection(
            as: (any AndroidMockLocationConnection).self
        ) { connection in
            try await connection.clearSimulatedLocation()
        }
        // Only a confirmed restore settles the entry. With no simulation to undo in this Session, an
        // entry in the ledger is an earlier change still pending: the Runtime's restore moments own it.
        if restored {
            try await context.access.forgetRestore(.locationSimulation)
        }
        try await confirmInstance(instance, for: context)
    }

    /// `nil`: what Trail applied in this Session answers.
    package func readDeviceLocation(for context: ToolSessionContext) async throws -> LocationCoordinates? {
        try validate(context)
        return nil
    }

    package var locationCapability: ToolCapabilityAvailability {
        let ready = adbExecutablePath != nil
        let diagnostic = ready ? nil : hostToolDiagnostic
        return ToolCapabilityAvailability(
            id: .location,
            status: ready ? .ready : .unavailable,
            operations: ["clear", "current", "set"].map {
                ToolOperationAvailability(id: $0, status: ready ? .ready : .unavailable, diagnostic: diagnostic)
            },
            diagnostic: diagnostic
        )
    }
}
