import Foundation
import TrailClient

public protocol DevicePresenceServicing: Sendable {
    func observeMirrorReader(deviceID: String) async -> AsyncThrowingStream<AppObserved<Bool?>, any Error>
    /// Who uses the device (`deviceDrivers` topic): every CLI, MCP server and Trail
    /// Desktop holding it, this app included, each until 15 s after it lets go. The current list,
    /// then every change; the client below reconnects and resubscribes on its own.
    func observeDeviceDrivers(
        deviceID: String
    ) async -> AsyncThrowingStream<AppObserved<DeviceDrivers>, any Error>
    /// This app's own instance id, to leave itself out of the list.
    var presenceInstanceID: String { get }
    /// Immediately clears any active agent's exclusive control reservation on `deviceID` (human Take Over).
    func releaseDeviceControl(deviceID: String) async throws -> DeviceControlReleaseReceipt
    /// The device's latest Scenario Run (`scenarioRun` topic), then every change of it.
    func observeScenarioRun(
        deviceID: String
    ) async -> AsyncThrowingStream<AppObserved<TrailScenarioRunResult>, any Error>
    /// Ends the Scenario Run on the device, whoever started it.
    func cancelScenarioRun(deviceID: String) async throws
}

extension DevicePresenceServicing {
    public func observeMirrorReader(deviceID: String) async -> AsyncThrowingStream<AppObserved<Bool?>, any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    /// Services without the observation channel (previews, tests) show nobody.
    public func observeDeviceDrivers(
        deviceID _: String
    ) async -> AsyncThrowingStream<AppObserved<DeviceDrivers>, any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    public var presenceInstanceID: String { "" }

    public func observeScenarioRun(
        deviceID _: String
    ) async -> AsyncThrowingStream<AppObserved<TrailScenarioRunResult>, any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    public func cancelScenarioRun(deviceID _: String) async throws {}

    public func releaseDeviceControl(deviceID: String) async throws -> DeviceControlReleaseReceipt {
        DeviceControlReleaseReceipt(
            deviceID: deviceID,
            released: false,
            previousController: nil,
            metadata: ResponseMetadata(
                protocolVersion: .current,
                correlationID: "local-noop"
            )
        )
    }
}
