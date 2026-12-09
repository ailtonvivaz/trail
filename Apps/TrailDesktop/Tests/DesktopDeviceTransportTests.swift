import Testing
@testable import TrailDesktop

@Suite("Desktop device transports")
struct DesktopDeviceTransportTests {
    @Test("Only a physical device on USB whose Wi-Fi connection is known not to be set up can switch to Wi-Fi")
    func canUseOverWifiOnlyWhenNotSetUp() {
        #expect(device(transports: [.usb], wirelessSetUp: false).canUseOverWifi)
        #expect(device(platform: .iOS, transports: [.usb], wirelessSetUp: false).canUseOverWifi)
        #expect(!device(transports: [.usb], wirelessSetUp: true).canUseOverWifi)
        #expect(!device(transports: [.usb], wirelessSetUp: nil).canUseOverWifi)
        #expect(!device(transports: [.network], wirelessSetUp: false).canUseOverWifi)
        #expect(!device(transports: [], wirelessSetUp: false).canUseOverWifi)
        #expect(!device(isPhysical: false, transports: [.usb], wirelessSetUp: false).canUseOverWifi)
    }

    @Test("Wi-Fi availability follows the routes even while the active route remains USB")
    func isOnWifiIncludesAnInactiveNetworkRoute() {
        #expect(device(transports: [.usb, .network], activeTransport: .usb).isOnWifi)
        #expect(device(transports: [.network], activeTransport: .network).isOnWifi)
        #expect(!device(transports: [.usb], activeTransport: .usb).isOnWifi)
        #expect(!device(transports: []).isOnWifi)
    }

    private func device(
        platform: DesktopDevicePlatform = .android,
        isPhysical: Bool = true,
        transports: [DesktopDeviceTransport],
        activeTransport: DesktopDeviceTransport? = nil,
        wirelessSetUp: Bool? = nil
    ) -> DesktopDevice {
        DesktopDevice(
            id: "device",
            reference: "device",
            platform: platform,
            name: "Test phone",
            runtime: nil,
            state: .started,
            readiness: .ready,
            diagnosticCode: nil,
            isPhysical: isPhysical,
            transports: transports,
            activeTransport: activeTransport,
            wirelessSetUp: wirelessSetUp
        )
    }
}
