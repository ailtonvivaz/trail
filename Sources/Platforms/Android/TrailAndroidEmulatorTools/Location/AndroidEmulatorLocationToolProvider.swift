import TrailAndroidToolsShared
import TrailTools

extension AndroidEmulatorToolsProvider: LocationToolProvider {
    package func setLocation(
        _ coordinates: LocationCoordinates,
        for context: ToolSessionContext,
    ) async throws {
        try validate(context)
        let instance = try await requireInstance(for: context)
        try await emulatorLocator.control(for: context)
            .setGpsFix(latitude: coordinates.latitude, longitude: coordinates.longitude)
        try await verifyEnvironmentBootFence(
            instance,
            operation: "location.set",
            context: context,
        )
    }

    package func clearLocation(for context: ToolSessionContext) async throws {
        try validate(context)
        throw environmentUnsupportedError(
            capability: .location,
            operation: "clear",
            context: context,
            message: "Android Emulator does not expose a supported primitive for clearing a simulated location.",
        )
    }

    /// The fix the Emulator reports over its own gRPC endpoint (a Trail boot). An Emulator Trail
    /// did not start answers nil, and the location Trail applied stands in.
    package func readDeviceLocation(for context: ToolSessionContext) async throws -> LocationCoordinates? {
        try validate(context)
        guard case let .live(control, _) = try emulatorLocator.target(for: context)
        else { return nil }
        let fix = try await control.gpsFix()
        return try LocationCoordinates(latitude: fix.latitude, longitude: fix.longitude)
    }
}
