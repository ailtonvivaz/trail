import Foundation
import Testing
@testable import TrailDaemon
import TrailRuntime
import TrailTools

@Suite("React Native displaced on the wire")
struct DaemonReactNativeDisplacedWireTests {
    private let deviceID = try! DeviceID(namespace: .iOSSimulator, nativeIdentifier: "4C6A71AA-C208-467E-88F1-306E0BF46F65")

    private func mapped() -> String {
        DaemonWireMapper.reactNativeStatus(
            ReactNativeStatus(state: .displaced, metro: MetroEndpoint(port: 8082)),
            deviceID: deviceID,
            applicationID: "com.example.SampleApp.xc27",
            correlationID: "corr-displaced",
            protocolVersion: .current
        ).state.rawValue
    }

    @Test("A displaced target says displaced")
    func displaced() {
        #expect(mapped() == "displaced")
    }
}
