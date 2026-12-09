import Foundation
import Testing
import TrailAppUI
import TrailClient
import TrailMirror
@testable import TrailDesktop

@Suite("Wi-Fi connection button on a device's canvas")
@MainActor
struct DeviceWifiConnectionTests {
    private static func device(
        platform: DesktopDevicePlatform = .android,
        isPhysical: Bool = true,
        transports: [DesktopDeviceTransport] = [.usb],
        wirelessSetUp: Bool? = false,
        usage: DesktopDeviceUsageState = .free,
        holder: TrailDeviceHolder? = nil
    ) -> DesktopDevice {
        var device = DesktopDevice(
            id: "android-device:moto",
            reference: "moto",
            platform: platform,
            name: "moto g54",
            runtime: nil,
            state: .started,
            readiness: .ready,
            diagnosticCode: nil,
            isPhysical: isPhysical,
            transports: transports,
            activeTransport: transports.first,
            wirelessSetUp: wirelessSetUp
        )
        device.usage = DesktopDeviceUsage(state: usage, requested: usage != .free, activeOperations: 0)
        device.holder = holder
        return device
    }

    private static func shown(
        _ device: DesktopDevice = device(),
        route: DeviceSurfaceRoute = .usb,
        setting: Bool? = false
    ) -> Bool {
        WifiConnectionButtonPolicy.isShown(device: device, route: route, turnsOnWirelessWhenPlugged: setting)
    }

    @Test("A free physical device on its cable, whose Wi-Fi connection is not set up, with the setting off, shows it, on either platform")
    func shownWhenAllHold() {
        #expect(Self.shown())
        #expect(Self.shown(Self.device(platform: .iOS)))
    }

    @Test("Not a physical device: hidden")
    func notPhysical() {
        #expect(!Self.shown(Self.device(isPhysical: false)))
    }

    @Test("Not on the cable: hidden")
    func routes() {
        #expect(!Self.shown(route: .network))
        #expect(!Self.shown(Self.device(transports: [.network])))
    }

    @Test("Only a daemon that says the Wi-Fi connection is not set up shows it: set up or unknown hides it")
    func wirelessSetUp() {
        #expect(!Self.shown(Self.device(wirelessSetUp: true)))
        #expect(!Self.shown(Self.device(wirelessSetUp: nil)))
        #expect(!Self.shown(Self.device(transports: [.usb, .network], wirelessSetUp: true)))
    }

    @Test("In use, opening or held by another Trail: hidden")
    func notFree() {
        #expect(!Self.shown(Self.device(usage: .inUse)))
        #expect(!Self.shown(Self.device(usage: .opening)))
        let holder = TrailDeviceHolder(processID: 1, dataHome: "/tmp", executable: nil, buildIdentity: nil, sinceMilliseconds: 0)
        #expect(!Self.shown(Self.device(holder: holder)))
    }

    @Test("The global setting on (Trail already does it) or not known yet: hidden")
    func setting() {
        #expect(!Self.shown(setting: true))
        #expect(!Self.shown(setting: nil))
    }

    @Test("The card's line: on when the daemon says so, the offer when it is off, nothing when unknown or on Wi-Fi")
    func line() {
        func line(_ device: DesktopDevice, route: DeviceSurfaceRoute = .usb, setting: Bool? = false)
            -> WifiConnectionButtonPolicy.Line? {
            WifiConnectionButtonPolicy.line(device: device, route: route, turnsOnWirelessWhenPlugged: setting)
        }
        #expect(line(Self.device(wirelessSetUp: true)) == .on)
        // On is a fact of the device: said whatever the setting is.
        #expect(line(Self.device(wirelessSetUp: true), setting: true) == .on)
        #expect(line(Self.device(wirelessSetUp: false)) == .offer)
        #expect(line(Self.device(wirelessSetUp: false), setting: true) == nil)
        #expect(line(Self.device(wirelessSetUp: nil)) == nil)
        #expect(line(Self.device(transports: [.usb, .network], wirelessSetUp: true), route: .network) == nil)
        #expect(line(Self.device(isPhysical: false, wirelessSetUp: true)) == nil)
    }

    @Test("The click calls the service for the device and goes back to idle; the setting is not touched")
    func clickCallsTheService() async {
        let spy = WifiSpy()
        let controller = DeviceWifiConnectionController(deviceID: "android-device:moto", service: spy)
        controller.turnsOnWirelessWhenPlugged = { false }
        controller.turnOn()
        #expect(controller.isWorking)
        #expect(await eventually { controller.phase == .idle })
        #expect(await spy.calls == ["android-device:moto"])
    }

    @Test("A failure shows the localized reason and the button is back; a retry works")
    func failureKeepsTheButton() async {
        let spy = WifiSpy(failure: TrailClientError(
            code: .deviceNotReady,
            message: "no cable",
            details: [TrailErrorDetail(key: "diagnostic", value: "wireless_needs_cable")]
        ))
        let controller = DeviceWifiConnectionController(deviceID: "android-device:moto", service: spy)
        controller.turnOn()
        #expect(await eventually { controller.phase == .failed(WirelessGuidance(code: "wireless_needs_cable")) })
        #expect(!controller.isWorking)

        await spy.succeed()
        controller.turnOn()
        #expect(await eventually { controller.phase == .idle })
        #expect(await spy.calls.count == 2)
    }

    @Test("While it runs a second tap does nothing")
    func oneRequestAtATime() async {
        let spy = WifiSpy(holds: true)
        let controller = DeviceWifiConnectionController(deviceID: "android-device:moto", service: spy)
        controller.turnOn()
        controller.turnOn()
        #expect(controller.isWorking)
        await spy.release()
        #expect(await eventually { controller.phase == .idle })
        #expect(await spy.calls.count == 1)
    }
}

private actor WifiSpy: DesktopDevicePairingServicing {
    private(set) var calls: [String] = []
    private var failure: TrailClientError?
    private var holds: Bool
    private var gate: CheckedContinuation<Void, Never>?

    init(failure: TrailClientError? = nil, holds: Bool = false) {
        self.failure = failure
        self.holds = holds
    }

    func succeed() { failure = nil }

    func release() {
        holds = false
        gate?.resume()
        gate = nil
    }

    func useDeviceOverWifi(deviceID: String) async throws {
        calls.append(deviceID)
        if holds { await withCheckedContinuation { gate = $0 } }
        if let failure { throw failure }
    }
}

@MainActor
private func eventually(attempts: Int = 5_000, _ condition: @MainActor () async -> Bool) async -> Bool {
    for _ in 0..<attempts {
        if await condition() { return true }
        await Task.yield()
    }
    return false
}
