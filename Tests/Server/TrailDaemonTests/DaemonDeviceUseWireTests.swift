import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailDaemon

@Suite("Device use on the wire (protocol 1.93)", .timeLimit(.minutes(1)))
struct DaemonDeviceUseWireTests {
    private static let current = ProtocolVersion.current

    private static func physicalPhone() throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008150-0001"),
            platform: .iOS,
            environment: .physical,
            name: "Test iPhone",
            runtime: "iOS 27.1",
            observedState: .started,
            physicalConnection: PhysicalDeviceConnection(
                transports: [.usb],
                activeTransport: .usb,
                hardwareModel: "iPhone17,1"
            ),
            observedMonotonicNanoseconds: 1
        )
    }

    private static func simulator() throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "use-sim"),
            platform: .iOS,
            environment: .simulator,
            name: "Use Sim",
            runtime: "iOS 27.0",
            observedState: .started,
            observedMonotonicNanoseconds: 1
        )
    }

    @Test("The catalog carries usage with state, requested, operations, failure code and clients")
    func catalogCarriesUsage() throws {
        let phone = try Self.physicalPhone()
        let projection = DeviceUsageProjection(
            usage: DeviceUsage(state: .failed, requested: true, activeOperations: 1, failureCode: .deviceNotReady),
            clients: [Self.driver(ScreenTouchAuthor(kind: .cli, instanceID: "cli-1", name: "trail"), active: false)]
        )

        let list = try DaemonWireMapper.deviceList(
            DeviceDiscoverySnapshot(devices: [phone], diagnostics: []),
            correlationID: "c",
            protocolVersion: Self.current,
            usage: [phone.deviceID: projection]
        )

        let wire = try #require(list.devices.first)
        #expect(wire.displayState == .failed)
        let usage = try #require(wire.usage)
        #expect(usage.state == .failed)
        #expect(usage.requested)
        #expect(usage.activeOperations == 1)
        #expect(usage.failureCode == .deviceNotReady)
        #expect(usage.clients.map(\.instanceId) == ["cli-1"])
        #expect(usage.clients.first?.name == "trail")
        #expect(usage.clients.first?.active != nil)
    }

    @Test("Each client says whether it holds a lease now or is only in its grace")
    func clientsCarryActivity() throws {
        let phone = try Self.physicalPhone()
        let projection = DeviceUsageProjection(
            usage: DeviceUsage(state: .inUse, requested: true),
            clients: [
                Self.driver(ScreenTouchAuthor(kind: .cli, instanceID: "finished", name: nil), active: false),
                Self.driver(ScreenTouchAuthor(kind: .cli, instanceID: "running", name: nil), active: true),
            ]
        )
        let list = try DaemonWireMapper.deviceList(
            DeviceDiscoverySnapshot(devices: [phone], diagnostics: []),
            correlationID: "c",
            protocolVersion: ProtocolVersion(major: 0, minor: 1),
            usage: [phone.deviceID: projection]
        )
        let clients = try #require(list.devices.first?.usage?.clients)
        #expect(clients.map(\.instanceId) == ["finished", "running"])
        #expect(clients.map(\.active) == [false, true])
    }

    private static func driver(_ author: ScreenTouchAuthor, active: Bool) -> DeviceDriverPresence.Driver {
        DeviceDriverPresence.Driver(author: author, active: active, sinceMonotonicNanoseconds: 1)
    }

    @Test("A device with no use projection lists as free")
    func missingProjectionIsFree() throws {
        let simulator = try Self.simulator()
        let list = try DaemonWireMapper.deviceList(
            DeviceDiscoverySnapshot(devices: [simulator], diagnostics: []),
            correlationID: "c",
            protocolVersion: Self.current
        )
        let usage = try #require(list.devices.first?.usage)
        #expect(usage.state == .free)
        #expect(!usage.requested)
        #expect(usage.clients.isEmpty)
    }

    @Test("A disconnected physical device last on Wi-Fi being reconnected is reconnecting")
    func reconnecting() throws {
        let phone = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008150-0002"),
            platform: .iOS,
            environment: .physical,
            name: "Unplugged iPhone",
            runtime: "iOS 27.1",
            observedState: .unavailable,
            diagnostic: PhysicalDeviceDiagnostic.deviceDisconnected.diagnostic(),
            presence: .disconnected,
            isKnown: true,
            lastSeenMilliseconds: 1_795_400_000_000,
            lastTransport: .network,
            observedMonotonicNanoseconds: 1
        )
        let reconnecting = DeviceUsageProjection(usage: DeviceUsage(state: .reconnecting, requested: true), clients: [])
        let snapshot = DeviceDiscoverySnapshot(devices: [phone], diagnostics: [])

        let current = try DaemonWireMapper.deviceList(
            snapshot, correlationID: "c", protocolVersion: Self.current, usage: [phone.deviceID: reconnecting]
        )
        #expect(current.devices.first?.displayState == .reconnecting)
    }

    @Test("Preferences read and change round-trip through the handler")
    func preferencesThroughHandler() async throws {
        let handler = try Self.makeHandler()

        let initial = try await handler.getPhysicalDevicePreferences(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText)
        ))
        guard case let .ok(initialResponse) = initial else {
            Issue.record("Expected reading the preferences to succeed.")
            return
        }
        #expect(try initialResponse.body.json.turnOnWirelessWhenPlugged == false)

        let changed = try await handler.setPhysicalDevicePreferences(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(turnOnWirelessWhenPlugged: true))
        ))
        guard case let .ok(changedResponse) = changed else {
            Issue.record("Expected changing the preferences to succeed.")
            return
        }
        #expect(try changedResponse.body.json.turnOnWirelessWhenPlugged)
    }

    @Test("The use and release responses carry the device, usage and released flag")
    func useAndReleaseResponses() throws {
        let phone = try Self.physicalPhone()
        let projection = DeviceUsageProjection(usage: DeviceUsage(state: .inUse, requested: true), clients: [])

        let use = DaemonWireMapper.deviceUse(
            deviceID: phone.deviceID,
            projection: projection,
            correlationID: "c",
            protocolVersion: Self.current
        )
        #expect(use.deviceId == phone.deviceID.rawValue)
        #expect(use.usage.state == .inUse)
        #expect(use.usage.requested)

        let release = DaemonWireMapper.deviceUseRelease(
            deviceID: phone.deviceID,
            released: false,
            correlationID: "c",
            protocolVersion: Self.current
        )
        #expect(release.deviceId == phone.deviceID.rawValue)
        #expect(!release.released)
    }

    private static func makeHandler() throws -> DaemonOpenAPIHandler {
        let device = try simulator()
        let runtimeService = try DaemonRuntimeService(
            daemonBootID: "daemon-device-use-boot",
            adapters: [FakeSessionAdapter(devices: [device])],
            toolProviders: [],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator()
        )
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-device-use-wire-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let application = DaemonApplication(runtimeService: runtimeService, productDataDirectory: folder)
        return DaemonOpenAPIHandler(
            application: application,
            correlationGenerator: FixedUseCorrelationIDGenerator()
        )
    }
}

private struct FixedUseCorrelationIDGenerator: DaemonCorrelationIDGenerating {
    func makeCorrelationID() -> String { "corr-device-use" }
}
