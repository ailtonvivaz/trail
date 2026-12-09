import Observation
import Testing
@testable import TrailAppUI

@Suite("Device cable events")
struct DeviceCableEventTests {
    @Test("USB joining the routes of a physical device is a cable connected")
    func cableConnected() {
        let event = DeviceCableEvent.between(previous: device(.network), current: device(.network, .usb))
        #expect(event?.kind == .connected)
    }

    @Test("USB leaving says whether Wi-Fi remains")
    func cableDisconnected() {
        let toWifi = DeviceCableEvent.between(previous: device(.usb, .network), current: device(.network))
        #expect(toWifi?.kind == .disconnected(continuesOverWifi: true))
        let gone = DeviceCableEvent.between(previous: device(.usb), current: device())
        #expect(gone?.kind == .disconnected(continuesOverWifi: false))
    }

    @Test("No change in the USB route is no event")
    func unchangedCable() {
        #expect(DeviceCableEvent.between(previous: device(.usb), current: device(.usb, .network)) == nil)
        #expect(DeviceCableEvent.between(previous: device(.network), current: device()) == nil)
    }

    @Test("Simulators and emulators never have cable events")
    func virtualDevices() {
        #expect(DeviceCableEvent.between(previous: device(physical: false), current: device(.usb, physical: false)) == nil)
    }

    @Test("The first snapshot and devices appearing or leaving are not cable events")
    func catalogLevel() {
        #expect(DeviceCableEvent.events(previous: [], current: [device(.usb)]).isEmpty)
        #expect(DeviceCableEvent.events(previous: [device(.usb)], current: []).isEmpty)
        let other = device(.usb, id: "other")
        #expect(DeviceCableEvent.events(previous: [device(.usb)], current: [device(.usb), other]).isEmpty)
    }

    @Test("A catalog change yields one event per device whose cable changed")
    func catalogEvents() {
        let events = DeviceCableEvent.events(
            previous: [device(id: "a"), device(.usb, id: "b"), device(.usb, id: "c")],
            current: [device(.usb, id: "a"), device(id: "b"), device(.usb, id: "c")]
        )
        #expect(events.map(\.deviceID) == ["a", "b"])
    }

    private struct Device: CableTrackedDevice {
        let id: String
        let isPhysicalDevice: Bool
        let hasUSBRoute: Bool
        let hasNetworkRoute: Bool
    }

    private enum Transport { case usb, network }

    private func device(
        _ transports: Transport...,
        physical: Bool = true,
        id: String = "device"
    ) -> Device {
        Device(
            id: id,
            isPhysicalDevice: physical,
            hasUSBRoute: transports.contains(.usb),
            hasNetworkRoute: transports.contains(.network)
        )
    }
}

@Suite("Cable notice")
@MainActor
struct DeviceCableNoticeControllerTests {
    @Test("A cable event shows with the cable icon and dismisses itself", .timeLimit(.minutes(1)))
    func showsThenDismisses() async throws {
        let notices = DeviceCableNoticeController(displayDuration: .milliseconds(30))
        notices.report(DeviceCableEvent(deviceID: "a", kind: .disconnected(continuesOverWifi: true)))
        #expect(notices.current?.kind == .cable(.disconnected(continuesOverWifi: true)))
        #expect(notices.current?.systemImage == "cable.connector.horizontal")
        // Waits for the change itself (the observed `current`), not for a stretch of time.
        for await isGone in Observations({ notices.current == nil }) where isGone { break }
        #expect(notices.current == nil)
    }

    @Test("A refused turn shows with the rotation lock icon")
    func turnRefused() {
        let notices = DeviceCableNoticeController(displayDuration: .seconds(60))
        notices.reportTurnRefused()
        #expect(notices.current?.kind == .turnRefused)
        #expect(notices.current?.systemImage == "lock.rotation")
        notices.dismiss()
    }

    @Test("The latest cable notice replaces the previous one")
    func latestReplaces() {
        let notices = DeviceCableNoticeController(displayDuration: .seconds(60))
        notices.report(DeviceCableEvent(deviceID: "a", kind: .connected))
        let first = notices.current?.id
        notices.report(DeviceCableEvent(deviceID: "a", kind: .disconnected(continuesOverWifi: false)))
        #expect(notices.current?.id != first)
        #expect(notices.current?.kind == .cable(.disconnected(continuesOverWifi: false)))
        notices.dismiss()
        #expect(notices.current == nil)
    }
}
