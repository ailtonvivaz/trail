import Foundation
import Synchronization
import Testing
@testable import TrailIOSDevice
import TrailRuntime
import TrailRuntimeTestSupport

@Suite("Physical iOS device adapter (I1-b)", .timeLimit(.minutes(1)))
struct IOSDeviceAdapterTests {
    private static let phone = "00008130-001A2B3C4D5E6F78"

    private static func adapter(
        server: FakeUSBMuxdServer,
        lockdown: FakeLockdownReader,
        clock: FakeRuntimeClock = FakeRuntimeClock()
    ) -> IOSDeviceAdapter {
        IOSDeviceAdapter(
            lockdown: lockdown,
            generations: FakeGenerationOpener(),
            presence: IOSDevicePresenceMonitor(
                client: USBMuxdClient(socketPath: server.path),
                reconnectDelay: .milliseconds(20)
            ),
            clock: clock
        )
    }

    @Test("A present, paired phone is discovered once and its lockdown values are cached per attach")
    func discoversAndCaches() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let lockdown = FakeLockdownReader(.success(FakeLockdownReader.ready))
        let adapter = Self.adapter(server: server, lockdown: lockdown)

        let first = try await adapter.discoverDevices()
        let second = try await adapter.discoverDevices()
        #expect(first.map(\.deviceID.rawValue) == ["ios-device:\(Self.phone)"])
        #expect(first == second)
        #expect(first[0].observedState == .started)
        #expect(lockdown.reads == 1)

        // Replug: a new attach generation reads lockdown again.
        server.detach(muxID: 1)
        await Self.waitUntil { (try? await adapter.discoverDevices().isEmpty) == true }
        server.attach(.usb(2, Self.phone))
        await Self.waitUntil { (try? await adapter.discoverDevices().count) == 1 }
        #expect(lockdown.reads == 2)
        _ = await adapter.shutdownAdapter()
    }

    @Test("Trust tapped: usbmuxd says Paired, the catalog changes and the phone reads started with no replug")
    func pairedEventReadsAgain() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let lockdown = FakeLockdownReader(.failure(.untrusted("no pairing record")))
        let adapter = Self.adapter(server: server, lockdown: lockdown)
        #expect(try await adapter.discoverDevices().first?.observedState == .unavailable)

        lockdown.result = .success(FakeLockdownReader.ready)
        // The clock does not move: only the event makes the adapter ask lockdown again.
        #expect(try await adapter.discoverDevices().first?.observedState == .unavailable)
        let reads = lockdown.reads
        await Self.waitUntil { server.listenerCount > 0 }
        server.pair(muxID: 1)

        await Self.waitUntil { (try? await adapter.discoverDevices().first?.observedState) == .started }
        #expect(try await adapter.discoverDevices().first?.observedState == .started)
        #expect(lockdown.reads == reads + 1)
        _ = await adapter.shutdownAdapter()
    }

    @Test("An untrusted phone is unavailable; the failure is retried after a while, not on every read")
    func untrustedRetries() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let lockdown = FakeLockdownReader(.failure(.untrusted("no pairing record")))
        let clock = FakeRuntimeClock()
        let adapter = Self.adapter(server: server, lockdown: lockdown, clock: clock)

        let untrusted = try await adapter.discoverDevices()
        #expect(untrusted[0].observedState == .unavailable)
        #expect(untrusted[0].diagnostic?.code == PhysicalDeviceDiagnostic.deviceUntrusted.rawValue)
        _ = try await adapter.discoverDevices()
        #expect(lockdown.reads == 1)

        // The user taps Trust: no usbmuxd event, but the next read after the retry window sees it.
        lockdown.result = .success(FakeLockdownReader.ready)
        clock.advance(by: IOSDeviceAdapter.failureRetryNanoseconds + 1)
        let trusted = try await adapter.discoverDevices()
        #expect(trusted[0].observedState == .started)
        #expect(lockdown.reads == 2)
        _ = await adapter.shutdownAdapter()
    }

    @Test("Developer Mode off is read again after the retry window: turning it on raises no usbmuxd event")
    func developerModeOffRetries() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let off = IOSLockdownValues(
            deviceName: "Test iPhone",
            productType: "iPhone18,1",
            productVersion: "27.0",
            passwordProtected: true,
            developerModeEnabled: false
        )
        let lockdown = FakeLockdownReader(.success(off))
        let clock = FakeRuntimeClock()
        let adapter = Self.adapter(server: server, lockdown: lockdown, clock: clock)

        let disabled = try await adapter.discoverDevices()
        #expect(disabled[0].observedState == .unavailable)
        #expect(disabled[0].diagnostic?.code == PhysicalDeviceDiagnostic.developerModeDisabled.rawValue)
        _ = try await adapter.discoverDevices()
        #expect(lockdown.reads == 1)

        lockdown.result = .success(FakeLockdownReader.ready)
        clock.advance(by: IOSDeviceAdapter.failureRetryNanoseconds + 1)
        let enabled = try await adapter.discoverDevices()
        #expect(enabled[0].observedState == .started)
        #expect(lockdown.reads == 2)
        _ = await adapter.shutdownAdapter()
    }

    @Test("The adapter never starts or stops a physical device")
    func noPowerNoSession() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let adapter = Self.adapter(server: server, lockdown: FakeLockdownReader(.failure(.untrusted("x"))))
        let id = try DeviceID(namespace: .iOSDevice, nativeIdentifier: Self.phone)
        await #expect(throws: TrailError.self) { _ = try await adapter.startDevice(id) }
        await #expect(throws: TrailError.self) { _ = try await adapter.stopDevice(id) }
        _ = await adapter.shutdownAdapter()
    }

    @Test("A device that is not there is device_not_found")
    func resolveMissing() async throws {
        let server = try FakeUSBMuxdServer()
        defer { server.stop() }
        let adapter = Self.adapter(server: server, lockdown: FakeLockdownReader(.success(FakeLockdownReader.ready)))
        let id = try DeviceID(namespace: .iOSDevice, nativeIdentifier: Self.phone)
        await #expect(throws: TrailError.self) { _ = try await adapter.resolveDevice(id) }
        _ = await adapter.shutdownAdapter()
    }

    @Test("catalogChanges signals on attach without any lockdown read")
    func catalogSignal() async throws {
        let server = try FakeUSBMuxdServer()
        defer { server.stop() }
        let lockdown = FakeLockdownReader(.success(FakeLockdownReader.ready))
        let adapter = Self.adapter(server: server, lockdown: lockdown)
        _ = try await adapter.discoverDevices()
        var changes = adapter.catalogChanges().makeAsyncIterator()
        server.attach(.usb(1, Self.phone))
        #expect(await changes.next() != nil)
        #expect(lockdown.reads == 0)
        _ = await adapter.shutdownAdapter()
    }

    private static func waitUntil(_ condition: () async -> Bool) async {
        for _ in 0 ..< 200 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

private final class FakeLockdownReader: IOSLockdownReading {
    static let ready = IOSLockdownValues(
        deviceName: "Test iPhone",
        productType: "iPhone18,1",
        productVersion: "27.0",
        passwordProtected: true,
        developerModeEnabled: true
    )

    private let state: Mutex<(result: Result<IOSLockdownValues, IOSLockdownFailure>, reads: Int)>

    init(_ result: Result<IOSLockdownValues, IOSLockdownFailure>) {
        state = Mutex((result, 0))
    }

    var reads: Int { state.withLock { $0.reads } }

    var result: Result<IOSLockdownValues, IOSLockdownFailure> {
        get { state.withLock { $0.result } }
        set { state.withLock { $0.result = newValue } }
    }

    func readValues(udid: String, transport: DeviceTransport) async throws -> IOSLockdownValues {
        try state.withLock { state in
            state.reads += 1
            return try state.result.get()
        }
    }
}
