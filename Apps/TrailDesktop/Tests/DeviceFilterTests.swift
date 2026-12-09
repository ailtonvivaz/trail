import Testing
@testable import TrailDesktop

@Suite("Desktop device selection")
struct DeviceFilterTests {
    @Test("Runtime identifiers expose a readable OS name without losing raw search")
    func runtimeDisplayName() {
        let simulator = device(
            id: "ios-simulator:a",
            name: "iPhone",
            runtime: "com.apple.CoreSimulator.SimRuntime.iOS-26-5"
        )
        let emulator = device(
            id: "android-emulator:a",
            platform: .android,
            name: "Pixel",
            runtime: "Android 16"
        )

        let deviceSpecific = device(
            id: "ios-simulator:b",
            name: "iPhone Duo",
            runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4"
        )

        #expect(simulator.runtimeDisplayName == "iOS 26.5")
        #expect(deviceSpecific.runtimeDisplayName == "iOS 27.2")
        #expect(emulator.runtimeDisplayName == "Android 16")
    }

    @Test("A pending preferred ID suppresses fallback to a different started device")
    func pendingSelectionDoesNotChooseWrongDevice() {
        let available = device(
            id: "ios-simulator:available",
            name: "Available",
            state: .started
        )
        #expect(DeviceSelectionIntentPolicy.reconcile(
            preferredID: "android-emulator:pending",
            currentID: available.id,
            devices: [available]
        ) == nil)
        #expect(DeviceSelectionIntentPolicy.reconcile(
            preferredID: "android-emulator:pending",
            currentID: nil,
            devices: [
                available,
                device(
                    id: "android-emulator:pending",
                    platform: .android,
                    name: "Pending"
                ),
            ]
        ) == "android-emulator:pending")
    }

    private func device(
        id: String,
        reference: String? = nil,
        platform: DesktopDevicePlatform = .iOS,
        name: String,
        runtime: String? = nil,
        state: DesktopDeviceState = .stopped,
        readiness: DesktopSessionReadiness = .notProbed
    ) -> DesktopDevice {
        DesktopDevice(
            id: id,
            reference: reference ?? id,
            platform: platform,
            name: name,
            runtime: runtime,
            state: state,
            readiness: readiness,
            diagnosticCode: nil
        )
    }
}
