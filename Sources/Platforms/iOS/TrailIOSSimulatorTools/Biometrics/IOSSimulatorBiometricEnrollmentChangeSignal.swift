import Foundation
import TrailIOSSimulator
import TrailRuntime
import TrailTools

extension IOSSimulatorToolsProvider: BiometricEnrollmentChangeObserving {
    /// The Darwin notification the Simulator posts when its enrollment changes (Features ›
    /// Face ID/Touch ID › Enrolled, `simctl`, Trail itself), heard by a resident `notifyutil -w`.
    public func biometricEnrollmentChanges(deviceID: DeviceID) async throws -> AsyncStream<Void> {
        guard deviceID.namespace == namespace else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator Tools provider cannot serve this device namespace."
            )
        }
        return IOSSimulatorDarwinNotificationWatcher.changes(
            udid: deviceID.nativeIdentifier,
            names: [Self.enrollmentKey]
        )
    }
}
