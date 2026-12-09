import Testing
import TrailRuntime
import TrailTools
import TrailAPITypes
@testable import TrailDaemon

@Suite("Daemon biometric sensor wire")
struct DaemonBiometricSensorWireTests {
    @Test("The enrollment carries the device's sensor")
    func carriesSensor() throws {
        let result = try BiometricEnrollmentResult(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "3A18E1AA-E329-473A-84FE-742289A28408"),
            sessionID: "session-1",
            generation: 1,
            enrolled: true,
            sensor: .fingerprint
        )
        let current = try DaemonWireMapper.biometricEnrollment(
            result,
            correlationID: "c",
            protocolVersion: ProtocolVersion(major: 0, minor: 1)
        )
        #expect(current.sensor == Components.Schemas.BiometricModality.fingerprint)
    }
}
