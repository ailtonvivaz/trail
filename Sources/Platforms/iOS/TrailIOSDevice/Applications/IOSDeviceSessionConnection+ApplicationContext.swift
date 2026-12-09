import Foundation
import TrailRuntime

/// The foreground application of a physical iPhone (`IOSDeviceApplicationContextProvider`): a poll of the device's
/// process list, since the device pushes no foreground event.
extension IOSDeviceSessionConnection: ApplicationContextConnection {
    public func observeApplicationContext() async throws -> ApplicationContextObservationStream {
        try await applicationContextProvider().observe()
    }

    public func reconcileApplicationContext() async throws -> ApplicationContextObservation {
        try await applicationContextProvider().reconcile()
    }

    /// The foreground is read on a cadence (`IOSDeviceApplicationContextProvider`): no heartbeat pull on top.
    public var applicationContextObservationReads: Bool { true }

    public func useApplicationContextDemand(_ demand: ApplicationContextDemand) async {
        await applicationContext?.use(demand)
    }

    private func applicationContextProvider() throws -> IOSDeviceApplicationContextProvider {
        try Task.checkCancellation()
        guard teardown.withLock({ $0 == nil }) else {
            throw notReady("The physical device session is closed.", reason: "session_closed")
        }
        guard let applicationContext else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This physical device session has no device tools.",
                details: [.init(key: "reason", value: "device_tools_unavailable")]
            )
        }
        return applicationContext
    }
}
