import Foundation
import TrailRuntime

/// What the accessibility tool borrows from the Session's connection to restart the phone's accessibility daemon;
/// a seam so the provider is tested with a fake connection.
public protocol IOSDeviceAccessibilityServiceRestarting: Sendable {
    func restartAccessibilityService() async throws -> IOSDeviceAccessibilityRestartResult
}

extension IOSDeviceSessionConnection: IOSDeviceAccessibilityServiceRestarting {}

extension IOSDeviceSessionConnection {
    /// Restarts the iPhone's accessibility daemon. Refuses with `confirmation_required` unless the
    /// Session's confirmation for `.accessibilityServiceRestart` is granted; nothing is killed then. Needs the
    /// device tools and the remote accessibility service (`capability_unavailable` otherwise).
    public func restartAccessibilityService() async throws -> IOSDeviceAccessibilityRestartResult {
        guard let remoteAX, let services = generation as? any IOSDeviceServices else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This device connection offers no accessibility service.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)])
        }
        let policy = sessionBinding.policy(expectedExits: expectedExits)
        let generation = generation
        return try await IOSDeviceAccessibilityServiceRestart(
            services: services,
            remoteAX: remoteAX,
            clock: clock,
            deviceID: deviceID,
            confirm: policy.confirm,
            generationAlive: { generation.isAlive }
        ).restart()
    }
}
