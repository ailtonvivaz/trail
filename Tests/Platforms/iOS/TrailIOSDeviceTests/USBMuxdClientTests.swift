import Foundation
import Testing
@testable import TrailIOSDevice
import TrailRuntime

@Suite("usbmuxd client and registry", .timeLimit(.minutes(1)))
struct USBMuxdClientTests {
    private static let phone = "00008130-001A2B3C4D5E6F78"
    private static let other = "00008140-00FFEEDDCCBBAA99"

    @Test("The wire header is 16 little-endian bytes and the body a plist")
    func wireRoundTrip() throws {
        let data = try USBMuxdWire.encode(["MessageType": "ListDevices"], tag: 7)
        let header = try USBMuxdWire.decodeHeader(data.prefix(USBMuxdWire.headerLength))
        #expect(header.length == UInt32(data.count))
        #expect(header.version == 1)
        #expect(header.message == 8)
        #expect(header.tag == 7)
        let body = try USBMuxdWire.decodeBody(data.dropFirst(USBMuxdWire.headerLength))
        #expect(body["MessageType"] as? String == "ListDevices")
    }

    @Test("A corrupt length is refused instead of allocated")
    func absurdLength() {
        var bytes = Data()
        for field in [UInt32.max, 1, 8, 1] { withUnsafeBytes(of: field.littleEndian) { bytes.append(contentsOf: $0) } }
        #expect(throws: TrailError.self) { try USBMuxdWire.decodeHeader(bytes) }
    }

    @Test("ListDevices returns every entry, USB and Network")
    func listDevices() async throws {
        let server = try FakeUSBMuxdServer(devices: [
            .usb(1, Self.phone), .network(2, Self.phone), .network(3, Self.other),
        ])
        defer { server.stop() }
        let devices = try await USBMuxdClient(socketPath: server.path).listDevices()
        #expect(devices.count == 3)
        #expect(devices.contains(USBMuxdDevice(muxID: 1, udid: Self.phone, transport: .usb)))
        #expect(devices.contains(USBMuxdDevice(muxID: 3, udid: Self.other, transport: .network)))
    }

    @Test("A serial number that is not a real UDID is ignored, never trusted as a path component")
    func malformedSerialsAreSkipped() async throws {
        let bad = ["../x", "a/b", "..", "00008130-001A2B3C4D5E6F78/../../x", "short", "00008130_001A2B3C4D5E6F78"]
        let server = try FakeUSBMuxdServer(devices: bad.enumerated().map { .usb($0.offset + 10, $0.element) }
            + [.usb(1, Self.phone)])
        defer { server.stop() }
        let devices = try await USBMuxdClient(socketPath: server.path).listDevices()
        #expect(devices == [USBMuxdDevice(muxID: 1, udid: Self.phone, transport: .usb)])
    }

    @Test("UDID formats: 40 hex or 8hex-16hex are well formed; traversal, separators and empty are not")
    func udidFormats() {
        let forty = String(repeating: "aB3", count: 13) + "f"
        #expect(forty.count == 40)
        #expect(IOSDeviceUDID.isWellFormed(forty))
        #expect(IOSDeviceUDID.isWellFormed(Self.phone))
        for value in ["", "../x", "/", "..", "00008130-001A2B3C4D5E6F7/", "0000813g-001A2B3C4D5E6F78",
                      "00008130001A2B3C4D5E6F78", String(repeating: "a", count: 39)] {
            #expect(!IOSDeviceUDID.isWellFormed(value), "\(value)")
        }
        #expect(IOSDeviceUDID.isPathSafe("00008130-001C"))
        for value in ["", "../x", "/", "a/b", "..", ".", String(repeating: "a", count: 65), "a b"] {
            #expect(!IOSDeviceUDID.isPathSafe(value), "\(value)")
        }
    }

    @Test("An unreachable usbmuxd is a host transport error")
    func unreachable() async {
        await #expect(throws: TrailError.self) {
            _ = try await USBMuxdClient(socketPath: "/tmp/trail-no-such-usbmuxd").listDevices()
        }
    }

    @Test("Listen replays what is attached, then streams attach and detach")
    func listen() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        var events = USBMuxdClient(socketPath: server.path).listen().makeAsyncIterator()

        #expect(try await events.next() == .attached(USBMuxdDevice(muxID: 1, udid: Self.phone, transport: .usb)))
        server.attach(.network(2, Self.other))
        #expect(try await events.next() == .attached(USBMuxdDevice(muxID: 2, udid: Self.other, transport: .network)))
        server.detach(muxID: 1)
        #expect(try await events.next() == .detached(muxID: 1))
    }

    @Test("Listen ends with an error when usbmuxd drops the connection")
    func listenEndsOnDrop() async throws {
        let server = try FakeUSBMuxdServer(devices: [])
        defer { server.stop() }
        var events = USBMuxdClient(socketPath: server.path).listen().makeAsyncIterator()
        server.attach(.usb(1, Self.phone))
        _ = try await events.next()
        server.dropClients()
        await #expect(throws: TrailError.self) { _ = try await events.next() }
    }

    @Test("usbmuxd's Network entries are ignored: Wi-Fi comes only from the direct discovery")
    func registryIgnoresUSBMuxdNetworkEntries() {
        var registry = IOSDeviceRegistry()
        registry.apply(.attached(USBMuxdDevice(muxID: 2, udid: Self.phone, transport: .network, networkAddress: "10.0.0.2")))
        #expect(registry.devices().isEmpty)
        registry.replaceAll(with: [USBMuxdDevice(muxID: 3, udid: Self.other, transport: .network)])
        #expect(registry.devices().isEmpty)
        registry.replaceAll(with: [
            USBMuxdDevice(muxID: 1, udid: Self.phone, transport: .usb),
            USBMuxdDevice(muxID: 2, udid: Self.phone, transport: .network, networkAddress: "10.0.0.2"),
        ])
        #expect(registry.devices().count == 1)
        #expect(registry.devices()[0].transports == [.usb])
        #expect(registry.devices()[0].networkAddress == nil)
    }

    @Test("USB and direct Wi-Fi of one phone merge into one device; usb wins as active; the cable keeps its generation")
    func registryMergesTransports() {
        var registry = IOSDeviceRegistry()
        registry.setNetwork(udid: Self.phone, address: "10.0.0.2")
        let first = registry.devices()
        #expect(first.count == 1)
        #expect(first[0].transports == [.network])
        #expect(first[0].activeTransport == .network)
        #expect(first[0].networkAddress == "10.0.0.2")

        registry.apply(.attached(USBMuxdDevice(muxID: 1, udid: Self.phone, transport: .usb)))
        let both = registry.devices()
        #expect(both.count == 1)
        #expect(both[0].transports == [.usb, .network])
        #expect(both[0].activeTransport == .usb)
        #expect(both[0].attachGeneration == first[0].attachGeneration)

        registry.apply(.detached(muxID: 1))
        #expect(registry.devices()[0].transports == [.network])
        #expect(registry.devices()[0].attachGeneration == first[0].attachGeneration)

        registry.setNetwork(udid: Self.phone, address: nil)
        #expect(registry.devices().isEmpty)
    }

    @Test("A phone lost on Wi-Fi leaves; coming back is a new attach (new generation); a flapping Wi-Fi under the cable is not")
    func registryNetworkReconnectIsNewAttach() {
        var registry = IOSDeviceRegistry()
        registry.setNetwork(udid: Self.phone, address: "10.0.0.2")
        let first = registry.devices()[0].attachGeneration
        registry.setNetwork(udid: Self.phone, address: "10.0.0.2")
        #expect(registry.devices()[0].attachGeneration == first)
        registry.setNetwork(udid: Self.phone, address: nil)
        #expect(registry.devices().isEmpty)
        registry.setNetwork(udid: Self.phone, address: "10.0.0.9")
        #expect(registry.devices()[0].attachGeneration != first)
        #expect(registry.devices()[0].networkAddress == "10.0.0.9")

        // With the cable attached the generation is the cable's: Wi-Fi coming and going does not touch it.
        registry.apply(.attached(USBMuxdDevice(muxID: 1, udid: Self.phone, transport: .usb)))
        let withCable = registry.devices()[0].attachGeneration
        registry.setNetwork(udid: Self.phone, address: nil)
        registry.setNetwork(udid: Self.phone, address: "10.0.0.2")
        #expect(registry.devices()[0].attachGeneration == withCable)
    }

    @Test("usbmuxd going away drops the cable entries and keeps the Wi-Fi ones")
    func registryClearKeepsNetwork() {
        var registry = IOSDeviceRegistry()
        registry.apply(.attached(USBMuxdDevice(muxID: 1, udid: Self.phone, transport: .usb)))
        registry.setNetwork(udid: Self.phone, address: "10.0.0.2")
        registry.setNetwork(udid: Self.other, address: "10.0.0.3")
        let otherGeneration = registry.devices().first { $0.udid == Self.other }?.attachGeneration
        registry.clear()
        #expect(registry.devices().map(\.transports) == [[.network], [.network]])
        #expect(registry.devices().first { $0.udid == Self.other }?.attachGeneration == otherGeneration)
    }

    @Test("A replug gets a new attach generation; a duplicate detach is ignored")
    func registryGenerations() {
        var registry = IOSDeviceRegistry()
        registry.apply(.attached(USBMuxdDevice(muxID: 1, udid: Self.phone, transport: .usb)))
        let before = registry.devices()[0].attachGeneration
        registry.apply(.detached(muxID: 1))
        registry.apply(.detached(muxID: 1))
        registry.apply(.attached(USBMuxdDevice(muxID: 5, udid: Self.phone, transport: .usb)))
        #expect(registry.devices()[0].attachGeneration != before)
    }

    @Test("The monitor reads a snapshot, follows Listen, signals only real changes and reconnects")
    func monitor() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let monitor = IOSDevicePresenceMonitor(
            client: USBMuxdClient(socketPath: server.path),
            reconnectDelay: .milliseconds(20)
        )
        defer { monitor.stop() }

        #expect(try await monitor.currentDevices().map(\.udid) == [Self.phone])
        var signals = monitor.changes().makeAsyncIterator()

        // A Network entry of usbmuxd changes nothing: the next signal is the cable one.
        server.attach(.network(2, Self.phone))
        server.attach(.usb(3, Self.other))
        _ = await signals.next()
        #expect(try await monitor.currentDevices().first { $0.udid == Self.phone }?.transports == [.usb])
        #expect(try await monitor.currentDevices().count == 2)

        server.detach(muxID: 3)
        _ = await signals.next()
        #expect(try await monitor.currentDevices().map(\.udid) == [Self.phone])

        // usbmuxd restarts: the monitor clears, reconnects and re-reads the snapshot.
        server.dropClients()
        _ = await signals.next()
        server.attach(.usb(9, Self.other))
        var found = false
        for _ in 0 ..< 100 where !found {
            found = try await monitor.currentDevices().contains { $0.udid == Self.other }
            if !found { try await Task.sleep(for: .milliseconds(20)) }
        }
        #expect(found)
    }

    @Test("Expected USB re-enumeration absorbs a brief detach+reattach without flashing disconnected, and expires on a real unplug")
    func expectedUSBReenumerationAbsorbsBriefDetach() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let monitor = IOSDevicePresenceMonitor(
            client: USBMuxdClient(socketPath: server.path),
            reconnectDelay: .milliseconds(20),
            usbReenumerationGrace: .milliseconds(150)
        )
        defer { monitor.stop() }

        let initial = try await monitor.currentDevices()
        #expect(initial.map(\.udid) == [Self.phone])
        let initialGeneration = initial.first?.attachGeneration

        // Mark expected USB mode switch (Config 4 <-> 5): detach + re-attach within grace stays connected.
        monitor.expectUSBReenumeration(udid: Self.phone, for: .seconds(5))
        #expect(monitor.isExpectingUSBReenumeration(of: Self.phone))
        server.detach(muxID: 1)
        try await Task.sleep(for: .milliseconds(40))
        let duringSwitch = try await monitor.currentDevices()
        #expect(duringSwitch.map(\.udid) == [Self.phone])
        #expect(duringSwitch.first?.transports == [.usb])
        #expect(duringSwitch.first?.attachGeneration == initialGeneration)

        server.attach(.usb(2, Self.phone))
        try await Task.sleep(for: .milliseconds(200))
        let afterReattach = try await monitor.currentDevices()
        #expect(afterReattach.map(\.udid) == [Self.phone])
        #expect(afterReattach.first?.attachGeneration == initialGeneration)

        // A real cable unplug without re-attach expires after the grace and removes the device.
        server.detach(muxID: 2)
        var gone = false
        for _ in 0 ..< 100 where !gone {
            gone = try await monitor.currentDevices().isEmpty
            if !gone { try await Task.sleep(for: .milliseconds(20)) }
        }
        #expect(gone)
    }
}
