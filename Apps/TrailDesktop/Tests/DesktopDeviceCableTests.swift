import Testing
import TrailAppUI
@testable import TrailDesktop

@Suite("Desktop device as a cable-tracked device")
struct DesktopDeviceCableTests {
    @Test("The Desktop's device model feeds the shared cable events")
    func transportsBecomeRoutes() {
        let event = DeviceCableEvent.between(previous: device(.network), current: device(.network, .usb))
        #expect(event?.kind == .connected)
        let gone = DeviceCableEvent.between(previous: device(.usb, .network), current: device(.network))
        #expect(gone?.kind == .disconnected(continuesOverWifi: true))
    }

    @Test("A simulator never has a cable event")
    func virtualDevice() {
        #expect(DeviceCableEvent.between(previous: device(physical: false), current: device(.usb, physical: false)) == nil)
    }

    private func device(_ transports: DesktopDeviceTransport..., physical: Bool = true) -> DesktopDevice {
        DesktopDevice(
            id: "device",
            reference: "device",
            platform: .iOS,
            name: "Test phone",
            runtime: nil,
            state: .started,
            readiness: .ready,
            diagnosticCode: nil,
            isPhysical: physical,
            transports: transports
        )
    }
}
