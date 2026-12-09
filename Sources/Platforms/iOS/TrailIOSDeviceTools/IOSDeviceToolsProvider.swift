import Foundation
import TrailIOSSimulator
import TrailLogging
import TrailRuntime
import TrailTools

/// The Tool provider of a physical iPhone. Each domain is a `…ToolProvider` conformance in its own
/// folder; the capabilities listed here are only those with code in this build.
///
/// It reaches the device through the Session's connection (`IOSDeviceLogsConnection`), never through a second
/// transport, and never unlocks the device. Policy (confirmation, target gating) lives in the providers
/// of the domains that need it; logs read only.
public struct IOSDeviceToolsProvider: ToolProvider, Sendable {
    public let providerID = "ios-device-tools"
    public let namespace = DeviceNamespace.iOSDevice

    let policy: IOSDeviceToolsPolicy
    let archiveReader: any IOSDeviceLogArchiveReading
    let now: @Sendable () -> Date
    let crashes: IOSDeviceCrashConfiguration

    public init(
        policy: IOSDeviceToolsPolicy = .init(),
        archiveReader: any IOSDeviceLogArchiveReading = HostLogArchiveReader(),
        crashes: IOSDeviceCrashConfiguration = .init(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.policy = policy
        self.archiveReader = archiveReader
        self.crashes = crashes
        self.now = now
    }

    public func capabilities(
        for context: ToolSessionContext
    ) async throws -> [ToolCapabilityAvailability] {
        try requireIOSDevice(context)
        // Device-state tools (location, clipboard, accessibility settings, performance, and the capabilities a physical iPhone has
        // no channel for): `State/IOSDeviceStateCapabilities.swift`.
        let state = try await stateCapabilities(for: context)
        return [
            ToolCapabilityAvailability(
                id: .logs,
                status: .ready,
                operations: [
                    ToolOperationAvailability(id: "backfill", status: .ready),
                    ToolOperationAvailability(id: "follow", status: .ready),
                    ToolOperationAvailability(id: "export", status: .ready),
                ]
            ),
        ] + state
    }

    func requireIOSDevice(_ context: ToolSessionContext) throws {
        guard context.deviceID.namespace == namespace else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The physical iOS device Tools provider cannot serve this device namespace.",
                details: [
                    .init(key: "providerId", value: providerID),
                    .init(key: "expectedNamespace", value: namespace.rawValue),
                    .init(key: "actualNamespace", value: context.deviceID.namespace.rawValue),
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                    .init(key: "sessionId", value: context.sessionID),
                ]
            )
        }
    }
}

enum IOSDeviceToolsLog {
    static let logs = TrailLogger(.ios, "device-logs")
    static let crashes = TrailLogger(.ios, "device-crashes")
    static let reactNative = TrailLogger(.ios, "device-react-native")
}
