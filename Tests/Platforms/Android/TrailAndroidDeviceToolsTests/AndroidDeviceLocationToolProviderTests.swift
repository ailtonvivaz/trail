import Foundation
import Synchronization
import Testing
@testable import TrailAndroidDevice
@testable import TrailAndroidDeviceTools
import TrailAndroidShared
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools

@Suite("Physical Android location Tool: confirmation, restore ledger, feeder")
struct AndroidDeviceLocationToolProviderTests {
    private static let coordinates = try! LocationCoordinates(latitude: -23.55, longitude: -46.63)
    private static let moved = try! LocationCoordinates(latitude: -22.9, longitude: -43.2)

    @Test("without confirmation nothing runs and the error is confirmation_required")
    func setWithoutConfirmationRunsNothing() async throws {
        try await withLocationFixture { fixture in
            do {
                try await fixture.provider.setLocation(Self.coordinates, for: fixture.context)
                Issue.record("expected confirmation_required")
            } catch let error as TrailError {
                #expect(error.code == .confirmationRequired)
                #expect(error.details.contains { $0.key == "effect" && $0.value == "location.simulate" })
            }
            #expect(fixture.connection.events.isEmpty)
            #expect(try fixture.ledger.entries(for: fixture.context.deviceID).isEmpty)
        }
    }

    @Test("the original is in the ledger before the device is touched")
    func setRecordsRestoreBeforeEnabling() async throws {
        try await withLocationFixture { fixture in
            try await SessionCallConfirmation.$isConfirmed.withValue(true) {
                try await fixture.provider.setLocation(Self.coordinates, for: fixture.context)
            }
            #expect(fixture.connection.events == ["read", "simulate(ledger=1)"])
            let entry = try #require(try fixture.ledger.entries(for: fixture.context.deviceID).first)
            #expect(entry.key == .locationSimulation)
            let original = try JSONDecoder().decode(AndroidMockLocationRestore.self, from: entry.original)
            #expect(original == FakeMockLocationConnection.original)
        }
    }

    @Test("a second set in the Session moves the feeder and needs no new confirmation")
    func secondSetMovesFeederWithoutConfirmation() async throws {
        try await withLocationFixture { fixture in
            try await SessionCallConfirmation.$isConfirmed.withValue(true) {
                try await fixture.provider.setLocation(Self.coordinates, for: fixture.context)
            }
            // Confirmed once per Session: no flag on this call.
            try await fixture.provider.setLocation(Self.moved, for: fixture.context)
            #expect(fixture.connection.simulated == [Self.coordinates.latitude, Self.moved.latitude])
        }
    }

    @Test("clear stops the simulation and forgets the restore entry")
    func clearForgetsRestore() async throws {
        try await withLocationFixture { fixture in
            try await SessionCallConfirmation.$isConfirmed.withValue(true) {
                try await fixture.provider.setLocation(Self.coordinates, for: fixture.context)
            }
            try await fixture.provider.clearLocation(for: fixture.context)
            #expect(fixture.connection.events.last == "clear")
            #expect(try fixture.ledger.entries(for: fixture.context.deviceID).isEmpty)
        }
    }

    @Test("clear with no simulation in the Session keeps a pending ledger entry")
    func clearWithoutActiveSimulationKeepsPendingEntry() async throws {
        try await withLocationFixture { fixture in
            try fixture.ledger.record(
                DeviceRestoreEntry(
                    key: .locationSimulation,
                    original: try JSONEncoder().encode(FakeMockLocationConnection.original),
                    lifetime: .session,
                    owner: DeviceRestoreProcess.owner,
                    sessionID: "earlier-session",
                    recordedAt: Date()
                ),
                for: fixture.context.deviceID
            )
            try await fixture.provider.clearLocation(for: fixture.context)
            #expect(try fixture.ledger.entries(for: fixture.context.deviceID).count == 1)
        }
    }

    @Test("the capability is ready with adb, all three operations")
    func capabilityReadyWithADB() async throws {
        try await withLocationFixture { fixture in
            let location = fixture.provider.locationCapability
            #expect(location.status == .ready)
            #expect(location.operations.map(\.id) == ["clear", "current", "set"])
            #expect(location.operations.allSatisfy { $0.status == .ready })
            let catalog = try await fixture.provider.capabilities(for: fixture.context)
            #expect(catalog.contains { $0.id == .location && $0.status == .ready })
        }
    }

    @Test("without adb the capability is unavailable with the host diagnostic")
    func capabilityUnavailableWithoutADB() async throws {
        try await withLocationFixture(adbPath: nil) { fixture in
            let location = fixture.provider.locationCapability
            #expect(location.status == .unavailable)
            #expect(location.operations.allSatisfy { $0.status == .unavailable })
            #expect(location.diagnostic?.code == "android_adb_unavailable")
        }
    }
}

// MARK: Fixture

private func withLocationFixture(
    adbPath: String? = "/test/adb",
    _ body: (LocationFixture) async throws -> Void
) async throws {
    let fixture = try await LocationFixture.make(adbPath: adbPath)
    try await closingOnExit(fixture.close) { try await body(fixture) }
}

private struct LocationFixture {
    let runtime: RuntimeCoordinator
    let handle: SessionHandle
    let provider: AndroidDeviceToolsProvider
    let connection: FakeMockLocationConnection
    let ledger: InMemoryDeviceRestoreLedger

    var context: ToolSessionContext { ToolSessionContext(access: handle.access) }

    static func make(adbPath: String?) async throws -> Self {
        let deviceID = try DeviceID(namespace: .androidDevice, nativeIdentifier: "ZY22K3LMNP")
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .android,
            environment: .physical,
            name: "moto g54",
            runtime: "Android 15",
            observedState: .started,
            bootIdentity: AndroidDeviceToolsFixture.bootIdentity,
            sessionReadiness: .ready,
            physicalConnection: PhysicalDeviceConnection(
                transports: [.usb],
                activeTransport: .usb,
                hardwareModel: "moto g54 5G"
            ),
            observedMonotonicNanoseconds: 1
        )
        let ledger = InMemoryDeviceRestoreLedger()
        let connection = FakeMockLocationConnection(
            instance: AndroidRunningInstance(
                deviceID: deviceID,
                serial: "ZY22K3LMNP",
                bootIdentity: AndroidDeviceToolsFixture.bootIdentity
            ),
            ledger: ledger
        )
        let runtime = try RuntimeCoordinator(
            daemonBootID: "android-device-location-tests",
            adapters: [FakeMockLocationAdapter(device: device, connection: connection)],
            restoreLedger: ledger
        )
        let owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "android-device-location-tests",
            operation: "tools.device",
            correlationID: "android-device-location-tests"
        )
        let handle = try await runtime.openSession(deviceID: deviceID, owner: owner)
        let provider = AndroidDeviceToolsProvider(
            adbExecutablePath: adbPath,
            dataDirectory: FileManager.default.temporaryDirectory
                .appendingPathComponent("android-device-location-\(UUID().uuidString)", isDirectory: true),
            commandExecutor: AndroidDeviceToolsNoCommands(),
            crashInstances: { _ in throw TrailError(code: .deviceNotFound, message: "none") }
        )
        return Self(runtime: runtime, handle: handle, provider: provider, connection: connection, ledger: ledger)
    }

    func close() async {
        await handle.close()
        _ = await runtime.shutdown()
    }
}

private final class FakeMockLocationConnection:
    AndroidToolsTargetConnection, AndroidMockLocationConnection, DeviceRestoring, @unchecked Sendable
{
    static let original = AndroidMockLocationRestore(appOpMode: "default", providers: ["gps", "network", "fused"])

    private let instance: AndroidRunningInstance
    private let ledger: InMemoryDeviceRestoreLedger
    private let state = Mutex<(events: [String], simulated: [Double])>(([], []))

    init(instance: AndroidRunningInstance, ledger: InMemoryDeviceRestoreLedger) {
        self.instance = instance
        self.ledger = ledger
    }

    var events: [String] { state.withLock { $0.events } }
    var simulated: [Double] { state.withLock { $0.simulated } }

    func ping() async throws {}
    func shutdown() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }
    func androidToolsTarget() async throws -> AndroidRunningInstance { instance }
    func confirmAndroidToolsTarget(_ expected: AndroidRunningInstance) async throws {
        guard expected == instance else { throw TrailError(code: .deviceChanged, message: "changed") }
    }

    func mockLocationOriginal() async throws -> AndroidMockLocationRestore {
        state.withLock { $0.events.append("read") }
        return Self.original
    }

    func simulateLocation(latitude: Double, longitude _: Double) async throws {
        let count = (try? ledger.entries(for: instance.deviceID).count) ?? -1
        state.withLock {
            $0.events.append("simulate(ledger=\(count))")
            $0.simulated.append(latitude)
        }
    }

    func clearSimulatedLocation() async throws -> Bool {
        state.withLock { $0.events.append("clear") }
        return state.withLock { $0.simulated.isEmpty == false }
    }

    func restore(_: DeviceRestoreEntry) async throws {}
}

private struct FakeMockLocationAdapter: SessionAdapter {
    let adapterID = "android-device-location-probe"
    let namespace = DeviceNamespace.androidDevice
    let device: DeviceDescriptor
    let connection: FakeMockLocationConnection

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }
    func resolveDevice(_: DeviceID) async throws -> DeviceDescriptor { device }
    func createSession(
        for _: DeviceDescriptor,
        token _: GenerationToken,
        policy _: RuntimePolicy
    ) async throws -> any DeviceSessionConnection { connection }
    func recoverSessionAbsence(for _: DeviceID) async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }
    func shutdownAdapter() async -> [CleanupFailure] { [] }
}
