import Foundation
import TrailAppUI
import TrailClient

/// Scenario files: the daemon reads, checks and runs them, the same as for the CLI and the MCP server.
/// Following and stopping a Run are `DevicePresenceServicing`'s, with who else uses the device.
protocol DesktopScenarioServicing: Sendable {
    func validateScenario(source: String, fileName: String) async throws -> TrailScenarioValidation
    /// Starts a Run and returns at once; `scenarioRun` tells the rest.
    func startScenarioRun(
        deviceID: String,
        source: String,
        fileName: String,
        environment: [String: String]
    ) async throws -> TrailScenarioRunStart
}

extension DesktopScenarioServicing {
    /// Services without Scenarios (previews, tests) refuse them.
    func validateScenario(source _: String, fileName _: String) async throws -> TrailScenarioValidation {
        throw TrailClientError(code: .capabilityUnavailable, message: "No Scenario service.")
    }

    func startScenarioRun(
        deviceID _: String,
        source _: String,
        fileName _: String,
        environment _: [String: String]
    ) async throws -> TrailScenarioRunStart {
        throw TrailClientError(code: .capabilityUnavailable, message: "No Scenario service.")
    }
}

extension TrailDesktopService: DesktopScenarioServicing {
    func validateScenario(source: String, fileName: String) async throws -> TrailScenarioValidation {
        try await client.validateScenario(source: source, fileName: fileName)
    }

    func startScenarioRun(
        deviceID: String,
        source: String,
        fileName: String,
        environment: [String: String]
    ) async throws -> TrailScenarioRunStart {
        try await client.startScenarioRun(
            deviceID: deviceID,
            source: source,
            fileName: fileName,
            environment: environment
        )
    }

    func observeScenarioRun(
        deviceID: String
    ) async -> AsyncThrowingStream<AppObserved<TrailScenarioRunResult>, any Error> {
        AppObservation.scenarioRun(client, deviceID: deviceID)
    }

    func cancelScenarioRun(deviceID: String) async throws {
        _ = try await client.cancelScenarioRun(.device(deviceID))
    }
}
