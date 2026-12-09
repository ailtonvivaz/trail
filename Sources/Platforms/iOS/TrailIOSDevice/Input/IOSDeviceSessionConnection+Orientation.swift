import Foundation
import TrailLogging
import TrailRuntime

/// Turning a physical iPhone (I1-g): `com.apple.coredevice.devicecontrol` takes `changeOrientation` with the
/// target (what `devicectl device orientation set` sends), answered with the orientation the device reached: one
/// request, however far the turn is. (The older 90-degree `rotate` loop is gone: measured on iOS 27.x the set
/// request works on every device that takes command rotation, and iOS 26 has neither.)
extension IOSDeviceSessionConnection: DeviceOrientationConnection {
    public func setDeviceOrientation(_ orientation: DevicePhysicalOrientation) async throws {
        try Task.checkCancellation()
        guard supportsCommandRotation else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Rotating the device by command is not supported on iOS 26. Turn the device physically instead.",
                retryable: false,
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "reason", value: PhysicalDeviceDiagnostic.osVersionUnsupported.rawValue),
                ]
            )
        }
        let target = try orientation.validatedHeld()
        guard let request = IOSDeviceOrientationRequest(setting: target) else {
            throw TrailError(
                code: .invalidArgument,
                message: "A physical iPhone is set to portrait, portraitUpsideDown, landscapeLeft or landscapeRight.",
                retryable: false,
                details: [.init(key: "requested", value: target.rawValue)]
            )
        }
        // The device keeps a set it answered without applying (the user's Portrait Orientation Lock) and applies
        // it when the lock goes off (measured, iOS 27.3), so one ask, never a second one to "make sure".
        let state = try await orientationRequest(request)
        orientationWatch.record(state.nonFlatOrientation)
        guard state.nonFlatOrientation == target else {
            // With the user's Portrait Orientation Lock on, the device answers every turn without turning,
            // and its `locked` flag still reads false (seen live, iOS 27.3): the lock cannot be told from
            // another refusal, so the message names it as the likely cause.
            throw TrailError(
                code: .actionOutcomeUnknown,
                message: "The physical iPhone did not reach the requested orientation. Its Portrait Orientation Lock "
                    + "may be on: ask the user to turn it off in Control Center. Read the screen before turning it again.",
                retryable: false,
                details: [
                    .init(key: "requested", value: target.rawValue),
                    .init(key: "reached", value: state.nonFlatOrientation.rawValue),
                ]
            )
        }
    }

    private func orientationRequest(_ request: IOSDeviceOrientationRequest) async throws -> IOSDeviceOrientationState {
        do {
            let state = try await generation.orientation(request)
            Self.logger.debug(
                "physical device orientation",
                [
                    "device": .id(udid),
                    "request": .public(Int(request.rawValue)),
                    "orientation": .public(state.orientation),
                    "nonFlat": .public(state.nonFlatOrientation),
                    "locked": .public(state.locked),
                ]
            )
            return state
        } catch {
            throw touchError(
                error,
                delivered: request == .read ? 0 : 1,
                context: [.init(key: "capability", value: "orientation")]
            )
        }
    }
}
