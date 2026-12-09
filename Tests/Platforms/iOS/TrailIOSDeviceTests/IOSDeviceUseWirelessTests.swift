import Foundation
import Synchronization
import Testing
@testable import TrailIOSDevice
import TrailRuntime
import TrailRuntimeTestSupport

@Suite("Use an iPhone over Wi-Fi from its cable", .timeLimit(.minutes(1)))
struct IOSDeviceUseWirelessTests {
    private static let phone = "00008130-001A2B3C4D5E6F78"
    // swiftlint:disable:next force_try
    private static let deviceID = try! DeviceID(namespace: .iOSDevice, nativeIdentifier: phone)

    /// The phone is also alive on the network when `network` (set by hand: usbmuxd's Network entries are ignored).
    private static func monitor(server: FakeUSBMuxdServer, network: Bool) -> IOSDevicePresenceMonitor {
        let monitor = IOSDevicePresenceMonitor(client: USBMuxdClient(socketPath: server.path), reconnectDelay: .milliseconds(20))
        if network { monitor.setNetworkPresence(udid: phone, address: "10.0.0.2") }
        return monitor
    }

    private static func adapter(
        server: FakeUSBMuxdServer,
        wireless: (any IOSWirelessEnabling)?,
        policy: WirelessOnPlugPolicy = WirelessOnPlugPolicy(),
        network: Bool = false
    ) -> IOSDeviceAdapter {
        IOSDeviceAdapter(
            lockdown: ReadyReader(),
            generations: FakeGenerationOpener(),
            wireless: wireless,
            wirelessOnPlug: policy,
            presence: Self.monitor(server: server, network: network),
            clock: FakeRuntimeClock()
        )
    }

    @Test("On the cable it turns the switches on whatever the global setting says, and the plug counts as handled")
    func turnsSwitchesOnAndMarksPlugHandled() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let wireless = Switches()
        // Setting on and device owned: discovery would turn the switches on by itself, once.
        let policy = WirelessOnPlugPolicy(isEnabled: true)
        policy.setOwned([Self.deviceID])
        let adapter = Self.adapter(server: server, wireless: wireless, policy: policy)

        try await adapter.useWirelessConnection(for: Self.deviceID)
        #expect(wireless.calls == [Self.phone])

        _ = try await adapter.discoverDevices()
        try await Task.sleep(for: .milliseconds(100))
        #expect(wireless.calls == [Self.phone], "the explicit request marked the plug handled: no second toggle")
        _ = await adapter.shutdownAdapter()
    }

    @Test("With the setting off the request still works: the person asked")
    func worksWithTheSettingOff() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let wireless = Switches()
        let adapter = Self.adapter(server: server, wireless: wireless)
        try await adapter.useWirelessConnection(for: Self.deviceID)
        #expect(wireless.calls == [Self.phone])
        _ = await adapter.shutdownAdapter()
    }

    @Test("A device already reachable over Wi-Fi is left alone")
    func alreadyOnWifi() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let wireless = Switches()
        let adapter = Self.adapter(server: server, wireless: wireless, network: true)
        try await adapter.useWirelessConnection(for: Self.deviceID)
        #expect(wireless.calls.isEmpty)
        _ = await adapter.shutdownAdapter()
    }

    @Test("A device usbmuxd does not list is not found")
    func absentDevice() async throws {
        let server = try FakeUSBMuxdServer(devices: [])
        defer { server.stop() }
        let adapter = Self.adapter(server: server, wireless: Switches())
        let error = await #expect(throws: TrailError.self) {
            try await adapter.useWirelessConnection(for: Self.deviceID)
        }
        #expect(error?.code == .deviceNotFound)
        _ = await adapter.shutdownAdapter()
    }

    @Test("The device refusing maps to its public diagnostic, and a later request tries again")
    func refusalIsMappedAndRetried() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        for (failure, diagnostic) in [
            (IOSLockdownFailure.locked("locked"), "requires_unlock"),
            (.untrusted("pairing"), "device_untrusted"),
            (.notFound("gone"), "wireless_needs_cable"),
        ] {
            let wireless = Switches(failure: failure)
            let adapter = Self.adapter(server: server, wireless: wireless)
            let error = await #expect(throws: TrailError.self) {
                try await adapter.useWirelessConnection(for: Self.deviceID)
            }
            #expect(error?.code == .deviceNotReady)
            #expect(error?.details.first { $0.key == "diagnostic" }?.value == diagnostic)
            // Not handled: the same adapter turns it on once the device answers.
            wireless.failure = nil
            try await adapter.useWirelessConnection(for: Self.deviceID)
            #expect(wireless.calls == [Self.phone, Self.phone])
            _ = await adapter.shutdownAdapter()
        }
    }

    @Test("Without the device library it is capability_unavailable; another namespace or an unknown device is not found")
    func unavailableAndNotFound() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let bare = Self.adapter(server: server, wireless: nil)
        let unavailable = await #expect(throws: TrailError.self) {
            try await bare.useWirelessConnection(for: Self.deviceID)
        }
        #expect(unavailable?.code == .capabilityUnavailable)
        _ = await bare.shutdownAdapter()

        let adapter = Self.adapter(server: server, wireless: Switches())
        let foreign = try DeviceID(namespace: .androidDevice, nativeIdentifier: "TESTSERIAL01")
        let wrongNamespace = await #expect(throws: TrailError.self) {
            try await adapter.useWirelessConnection(for: foreign)
        }
        #expect(wrongNamespace?.code == .deviceNotFound)
        let other = try DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008130-FFFFFFFFFFFFFFFF")
        let unknown = await #expect(throws: TrailError.self) {
            try await adapter.useWirelessConnection(for: other)
        }
        #expect(unknown?.code == .deviceNotFound)
        _ = await adapter.shutdownAdapter()
    }
}

final class Switches: IOSWirelessEnabling, Sendable {
    private let state = Mutex<(calls: [String], failure: IOSLockdownFailure?)>(([], nil))

    init(failure: IOSLockdownFailure? = nil) {
        state.withLock { $0.failure = failure }
    }

    var calls: [String] { state.withLock { $0.calls } }
    var failure: IOSLockdownFailure? {
        get { state.withLock { $0.failure } }
        set { state.withLock { $0.failure = newValue } }
    }

    func enableWireless(udid: String, transport: DeviceTransport) async throws -> IOSWirelessSwitches {
        let failure = state.withLock { state -> IOSLockdownFailure? in
            state.calls.append(udid)
            return state.failure
        }
        if let failure { throw failure }
        return IOSWirelessSwitches(enabled: ["EnableWifiConnections"])
    }
}

private struct ReadyReader: IOSLockdownReading {
    func readValues(udid: String, transport: DeviceTransport) async throws -> IOSLockdownValues {
        IOSLockdownValues(
            deviceName: "Test iPhone",
            productType: "iPhone18,1",
            productVersion: "27.0",
            passwordProtected: true,
            developerModeEnabled: true
        )
    }
}

@Suite("wirelessSetUp of a physical iPhone", .timeLimit(.minutes(1)))
struct IOSDeviceWirelessSetUpTests {
    private static let phone = "00008130-001A2B3C4D5E6F78"
    // swiftlint:disable:next force_try
    private static let deviceID = try! DeviceID(namespace: .iOSDevice, nativeIdentifier: phone)

    private static func monitor(server: FakeUSBMuxdServer, network: Bool) -> IOSDevicePresenceMonitor {
        let monitor = IOSDevicePresenceMonitor(client: USBMuxdClient(socketPath: server.path), reconnectDelay: .milliseconds(20))
        if network { monitor.setNetworkPresence(udid: phone, address: "10.0.0.2") }
        return monitor
    }

    private static func adapter(
        server: FakeUSBMuxdServer,
        connections: Bool?,
        debugging: Bool?,
        fails: Bool = false,
        wireless: Switches = Switches(),
        network: Bool = false
    ) -> IOSDeviceAdapter {
        IOSDeviceAdapter(
            lockdown: FlagsReader(connections: connections, debugging: debugging, fails: fails),
            generations: FakeGenerationOpener(),
            wireless: wireless,
            presence: Self.monitor(server: server, network: network),
            clock: FakeRuntimeClock()
        )
    }

    private static func setUp(_ adapter: IOSDeviceAdapter) async throws -> Bool? {
        let device = try #require(try await adapter.discoverDevices().first)
        return try #require(device.physicalConnection).wirelessSetUp
    }

    @Test("Both switches already on: true, and nothing is written")
    func alreadyOn() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let wireless = Switches()
        let adapter = Self.adapter(server: server, connections: true, debugging: true, wireless: wireless)
        #expect(try await Self.setUp(adapter) == true)
        #expect(wireless.calls.isEmpty)
        _ = await adapter.shutdownAdapter()
    }

    @Test("A switch off: false")
    func off() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        for (connections, debugging) in [(false, true), (true, false), (false, false)] {
            let adapter = Self.adapter(server: server, connections: connections, debugging: debugging)
            #expect(try await Self.setUp(adapter) == false)
            _ = await adapter.shutdownAdapter()
        }
    }

    @Test("After Trail turns the switches on it is true, and the catalog is signalled")
    func trueAfterEnable() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let adapter = Self.adapter(server: server, connections: false, debugging: false)
        #expect(try await Self.setUp(adapter) == false)
        var changes = adapter.catalogChanges().makeAsyncIterator()
        try await adapter.useWirelessConnection(for: Self.deviceID)
        _ = await changes.next()
        #expect(try await Self.setUp(adapter) == true)
        _ = await adapter.shutdownAdapter()
    }

    @Test("A lockdown read that fails leaves it unknown")
    func unknownWhenTheReadFails() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let adapter = Self.adapter(server: server, connections: nil, debugging: nil, fails: true)
        #expect(try await Self.setUp(adapter) == nil)
        _ = await adapter.shutdownAdapter()
        let unreported = Self.adapter(server: server, connections: nil, debugging: nil)
        #expect(try await Self.setUp(unreported) == nil)
        _ = await unreported.shutdownAdapter()
    }

    @Test("Reachable over the network already: true")
    func networkOnly() async throws {
        let server = try FakeUSBMuxdServer(devices: [])
        defer { server.stop() }
        let adapter = Self.adapter(server: server, connections: nil, debugging: nil, fails: true, network: true)
        #expect(try await Self.setUp(adapter) == true)
        _ = await adapter.shutdownAdapter()
    }
}

private struct FlagsReader: IOSLockdownReading {
    let connections: Bool?
    let debugging: Bool?
    let fails: Bool

    func readValues(udid: String, transport: DeviceTransport) async throws -> IOSLockdownValues {
        if fails { throw IOSLockdownFailure.other("unreadable") }
        return IOSLockdownValues(
            deviceName: "Test iPhone",
            productType: "iPhone18,1",
            productVersion: "27.0",
            passwordProtected: true,
            developerModeEnabled: true,
            wifiConnectionsEnabled: connections,
            wifiDebuggingEnabled: debugging
        )
    }
}
