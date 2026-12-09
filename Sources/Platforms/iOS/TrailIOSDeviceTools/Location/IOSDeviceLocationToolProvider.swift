import Foundation
import TrailIOSDevice
import TrailRuntime
import TrailTools

/// Location simulation on a physical iPhone, over the instruments hub (a developer disk image must be
/// mounted). The simulation lives only while the generation keeps its connection, so:
/// - simulating needs a confirmation (once per Session);
/// - "the device was not being simulated" is written to the restore ledger BEFORE the first change, and
///   put back (a clear) at the end of the Session, after a lost connection at the next acquisition, and when the
///   daemon stops. A clear by the person (`clearLocation`) also forgets the entry.
/// Trail never moves the real GPS: the iPhone reports the simulated position to every app until it is cleared.
extension IOSDeviceToolsProvider: LocationToolProvider {
    public func setLocation(
        _ coordinates: LocationCoordinates,
        for context: ToolSessionContext
    ) async throws {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        let changeGuard = IOSDeviceSessionChangeGuard(access: context.access)
        try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceStateToolsConnection).self,
            capability: .location,
            operation: "set",
            missing: .developerDiskImage,
            kind: .change
        ) { connection in
            try await Self.simulateLocation(coordinates, connection: connection, changeGuard: changeGuard)
        }
    }

    public func clearLocation(for context: ToolSessionContext) async throws {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        let changeGuard = IOSDeviceSessionChangeGuard(access: context.access)
        try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceStateToolsConnection).self,
            capability: .location,
            operation: "clear",
            missing: .developerDiskImage,
            kind: .change
        ) { connection in
            try await Self.clearLocation(connection: connection, changeGuard: changeGuard)
        }
    }

    // MARK: Steps (take the connection and the guard, not the Session: tested with fakes)

    static func simulateLocation(
        _ coordinates: LocationCoordinates,
        connection: any IOSDeviceStateToolsConnection,
        changeGuard: any IOSDeviceChangeGuarding
    ) async throws {
        let services = try connection.locationServices()
        try await changeGuard.confirm(ConfirmationRequest(
            effect: .locationSimulate,
            summary: "Simulates this iPhone's location at \(coordinates.latitude), \(coordinates.longitude) for every app "
                + "until the Session ends; Trail then puts the real location back."
        ))
        // Before the change: a daemon that dies after this line still clears the simulation at the next acquisition.
        try await changeGuard.recordRestore(.locationSimulation, original: IOSDeviceLocationRestore(simulated: false))
        try await services.simulateLocation(latitude: coordinates.latitude, longitude: coordinates.longitude)
    }

    static func clearLocation(
        connection: any IOSDeviceStateToolsConnection,
        changeGuard: any IOSDeviceChangeGuarding
    ) async throws {
        let services = try connection.locationServices()
        try await services.clearSimulatedLocation()
        // The device is back to its real location: nothing left to restore.
        try await changeGuard.forgetRestore(.locationSimulation)
    }
}
