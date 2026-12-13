import Foundation
import Synchronization
import Testing
@testable import TrailIOSDevice
import TrailRuntime
import TrailRuntimeTestSupport

@Suite("Physical iOS device sessions by generation (I1-c)", .timeLimit(.minutes(1)))
struct IOSDeviceSessionTests {
    private static let phone = "00008130-001A2B3C4D5E6F78"

    /// A presence monitor over `server`, with the phone also alive on the network when `network` (the direct
    /// discovery's answer, set by hand: usbmuxd's own Network entries are ignored).
    private static func monitor(server: FakeUSBMuxdServer, network: Bool) -> IOSDevicePresenceMonitor {
        let monitor = IOSDevicePresenceMonitor(client: USBMuxdClient(socketPath: server.path), reconnectDelay: .milliseconds(20))
        if network { monitor.setNetworkPresence(udid: phone, address: "10.0.0.2") }
        return monitor
    }

    private static func adapter(
        server: FakeUSBMuxdServer,
        opener: FakeGenerationOpener,
        network: Bool = false,
        presence: IOSDevicePresenceMonitor? = nil
    ) -> IOSDeviceAdapter {
        IOSDeviceAdapter(
            lockdown: ReadyLockdownReader(),
            generations: opener,
            presence: presence ?? monitor(server: server, network: network),
            clock: FakeRuntimeClock()
        )
    }

    // swiftlint:disable:next force_try
    private static let deviceID = try! DeviceID(namespace: .iOSDevice, nativeIdentifier: phone)

    private static func token(_ ordinal: UInt64) -> GenerationToken {
        GenerationToken(
            daemonBootID: "daemon",
            deviceID: deviceID,
            bootIdentity: "boot",
            ordinal: ordinal,
            sessionID: "session-\(ordinal)"
        )
    }

    private static func open(_ adapter: IOSDeviceAdapter, ordinal: UInt64 = 1) async throws -> IOSDeviceSessionConnection {
        let device = try await adapter.resolveDevice(deviceID)
        let connection = try await adapter.createSession(for: device, token: token(ordinal), policy: RuntimePolicy())
        return try #require(connection as? IOSDeviceSessionConnection)
    }

    @Test("A started physical descriptor carries a boot identity, so the Runtime can open a Session")
    func descriptorHasBootIdentity() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let adapter = Self.adapter(server: server, opener: FakeGenerationOpener())
        let device = try await adapter.resolveDevice(Self.deviceID)
        #expect(device.bootIdentity != nil)
        _ = await adapter.shutdownAdapter()
    }

    @Test("The generation prefers USB when the device is on USB and Wi-Fi")
    func prefersUSB() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let opener = FakeGenerationOpener()
        let adapter = Self.adapter(server: server, opener: opener, network: true)
        let connection = try await Self.open(adapter)
        #expect(connection.transport == .usb)
        #expect(opener.opened == [.usb])
        #expect(await adapter.livePowerState(of: Self.deviceID) == .started)
        _ = await connection.shutdown()
        _ = await adapter.shutdownAdapter()
    }

    @Test("A USB generation that does not come up falls back to Wi-Fi")
    func fallsBackToNetwork() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let opener = FakeGenerationOpener(failures: [.usb: .unavailable("tunnel")])
        let adapter = Self.adapter(server: server, opener: opener, network: true)
        let connection = try await Self.open(adapter)
        #expect(connection.transport == .network)
        #expect(opener.opened == [.usb, .network])
        // The cable that failed at open is not a better route: no retire-and-fail loop.
        #expect(await adapter.livePreferredRouteAvailable(of: Self.deviceID) == false)
        _ = await connection.shutdown()
        _ = await adapter.shutdownAdapter()
    }

    @Test("A trusted device on the cable gets its Wi-Fi switches turned on once per plug; a Wi-Fi-only one is left alone")
    func wirelessTurnedOnThroughTheCable() async throws {
        let server = try FakeUSBMuxdServer(devices: [])
        defer { server.stop() }
        let wireless = RecordingWirelessEnabler()
        let adapter = IOSDeviceAdapter(
            lockdown: ReadyLockdownReader(),
            generations: FakeGenerationOpener(),
            wireless: wireless,
            presence: Self.monitor(server: server, network: true),
            clock: FakeRuntimeClock()
        )
        _ = try await adapter.discoverDevices()
        #expect(wireless.calls.isEmpty, "Wi-Fi only: there is no cable to turn it on through")
        _ = await adapter.shutdownAdapter()

        let usbServer = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { usbServer.stop() }
        let usbWireless = RecordingWirelessEnabler()
        let ownedPolicy = WirelessOnPlugPolicy(isEnabled: true)
        ownedPolicy.setOwned([try DeviceID(namespace: .iOSDevice, nativeIdentifier: Self.phone)])
        let usbAdapter = IOSDeviceAdapter(
            lockdown: ReadyLockdownReader(),
            generations: FakeGenerationOpener(),
            wireless: usbWireless,
            wirelessOnPlug: ownedPolicy,
            presence: IOSDevicePresenceMonitor(client: USBMuxdClient(socketPath: usbServer.path), reconnectDelay: .milliseconds(20)),
            clock: FakeRuntimeClock()
        )
        _ = try await usbAdapter.discoverDevices()
        _ = try await usbAdapter.discoverDevices()
        await Self.waitUntil { usbWireless.calls == [Self.phone] }
        #expect(usbWireless.calls == [Self.phone], "once per plug, not once per catalog read")
        _ = await usbAdapter.shutdownAdapter()
    }

    @Test("With the setting off a plugged device's Wi-Fi is never touched; turning it on applies once")
    func wirelessOnPlugIsOptIn() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let wireless = RecordingWirelessEnabler()
        let policy = WirelessOnPlugPolicy()
        policy.setOwned([try DeviceID(namespace: .iOSDevice, nativeIdentifier: Self.phone)])
        let adapter = IOSDeviceAdapter(
            lockdown: ReadyLockdownReader(),
            generations: FakeGenerationOpener(),
            wireless: wireless,
            wirelessOnPlug: policy,
            presence: IOSDevicePresenceMonitor(client: USBMuxdClient(socketPath: server.path), reconnectDelay: .milliseconds(20)),
            clock: FakeRuntimeClock()
        )
        _ = try await adapter.discoverDevices()
        _ = try await adapter.discoverDevices()
        try await Task.sleep(for: .milliseconds(100))
        #expect(wireless.calls.isEmpty, "off: no enableWireless")

        policy.set(true)
        await Self.waitUntil { wireless.calls == [Self.phone] }
        try await Task.sleep(for: .milliseconds(100))
        #expect(wireless.calls == [Self.phone], "turning it on applies once to the device on the cable")
        _ = await adapter.shutdownAdapter()
    }

    @Test("A device this daemon does not own is never touched; once owned, its plug is applied once")
    func wirelessOnPlugWaitsForOwnership() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let wireless = RecordingWirelessEnabler()
        let policy = WirelessOnPlugPolicy(isEnabled: true)
        let adapter = IOSDeviceAdapter(
            lockdown: ReadyLockdownReader(),
            generations: FakeGenerationOpener(),
            wireless: wireless,
            wirelessOnPlug: policy,
            presence: IOSDevicePresenceMonitor(client: USBMuxdClient(socketPath: server.path), reconnectDelay: .milliseconds(20)),
            clock: FakeRuntimeClock()
        )
        _ = try await adapter.discoverDevices()
        _ = try await adapter.discoverDevices()
        try await Task.sleep(for: .milliseconds(100))
        #expect(wireless.calls.isEmpty, "not owned: no enableWireless")

        policy.setOwned([try DeviceID(namespace: .iOSDevice, nativeIdentifier: Self.phone)])
        await Self.waitUntil { wireless.calls == [Self.phone] }
        try await Task.sleep(for: .milliseconds(100))
        #expect(wireless.calls == [Self.phone], "becoming owned applies once")
        _ = await adapter.shutdownAdapter()
    }

    @Test("Untrusted or locked refuses at once, without trying the other transport")
    func refusalIsNotRetriedOnAnotherTransport() async throws {
        for (failure, reason) in [
            (IOSDeviceGenerationFailure.untrusted("pairing"), PhysicalDeviceDiagnostic.deviceUntrusted),
            (.locked("locked"), .requiresUnlock),
        ] {
            let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
            defer { server.stop() }
            let opener = FakeGenerationOpener(failures: [.usb: failure])
            let adapter = Self.adapter(server: server, opener: opener, network: true)
            do {
                _ = try await Self.open(adapter)
                Issue.record("the session opened")
            } catch let setup as SessionSetupFailure {
                #expect(setup.error.code == .deviceNotReady)
                #expect(setup.error.details.first { $0.key == "reason" }?.value == reason.rawValue)
                #expect(setup.resourceAbsenceProven)
            }
            #expect(opener.opened == [.usb])
            _ = await adapter.shutdownAdapter()
        }
    }

    @Test("Trust cleared after a usable read: the refused open drops the answer and the catalog says untrusted")
    func refusedOpenForgetsTheUsableAnswer() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let lockdown = SwitchableLockdownReader()
        let adapter = IOSDeviceAdapter(
            lockdown: lockdown,
            generations: FakeGenerationOpener(failures: [.usb: .untrusted("no pairing record")]),
            presence: IOSDevicePresenceMonitor(
                client: USBMuxdClient(socketPath: server.path),
                reconnectDelay: .milliseconds(20)
            ),
            clock: FakeRuntimeClock()
        )
        #expect(try await adapter.discoverDevices().first?.observedState == .started)

        // The trust is cleared on the phone: no usbmuxd event, the usable answer would stay cached.
        lockdown.untrusted = true
        #expect(try await adapter.discoverDevices().first?.observedState == .started)
        let changes = adapter.catalogChanges()
        await #expect(throws: SessionSetupFailure.self) { _ = try await Self.open(adapter) }

        var iterator = changes.makeAsyncIterator()
        _ = await iterator.next()
        let device = try await adapter.discoverDevices().first
        #expect(device?.observedState == .unavailable)
        #expect(device?.diagnostic?.code == PhysicalDeviceDiagnostic.deviceUntrusted.rawValue)

        // A failure already cached: a second refused open reads nothing new.
        let reads = lockdown.reads
        await #expect(throws: SessionSetupFailure.self) { _ = try await Self.open(adapter) }
        _ = try await adapter.discoverDevices()
        #expect(lockdown.reads == reads)
        _ = await adapter.shutdownAdapter()
    }

    @Test("Cable plugged under a Wi-Fi generation is the better route; Wi-Fi gone ends it; the next one takes USB")
    func transportLifecycle() async throws {
        let server = try FakeUSBMuxdServer(devices: [])
        defer { server.stop() }
        let opener = FakeGenerationOpener()
        let monitor = Self.monitor(server: server, network: true)
        let adapter = Self.adapter(server: server, opener: opener, presence: monitor)
        let wifi = try await Self.open(adapter)
        #expect(wifi.transport == .network)
        #expect(await adapter.livePreferredRouteAvailable(of: Self.deviceID) == false)

        server.attach(.usb(1, Self.phone))
        await Self.waitUntil {
            (try? await adapter.discoverDevices().first?.physicalConnection?.transports) == [.usb, .network]
        }
        #expect(await adapter.livePowerState(of: Self.deviceID) == .started)
        // The Runtime moves the Session to the cable; until it does, the live generation decides
        // the active transport.
        #expect(await adapter.livePreferredRouteAvailable(of: Self.deviceID))
        #expect(try await adapter.discoverDevices().first?.physicalConnection?.activeTransport == .network)

        monitor.setNetworkPresence(udid: Self.phone, address: nil)
        await Self.waitUntil { await adapter.livePowerState(of: Self.deviceID) == .unavailable }
        #expect(await adapter.livePowerState(of: Self.deviceID) == .unavailable)

        // The Runtime retires the Session; with no live generation, USB presence is enough.
        _ = await wifi.shutdown()
        #expect(opener.generations.first?.closed == true)
        #expect(await adapter.livePowerState(of: Self.deviceID) == .started)
        let usb = try await Self.open(adapter, ordinal: 2)
        #expect(usb.transport == .usb)
        #expect(try await adapter.discoverDevices().first?.physicalConnection?.activeTransport == .usb)
        _ = await usb.shutdown()
        _ = await adapter.shutdownAdapter()
    }

    @Test("A tunnel found gone makes the device unavailable for its Session and signals the catalog")
    func tunnelLoss() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let opener = FakeGenerationOpener()
        let adapter = Self.adapter(server: server, opener: opener)
        let connection = try await Self.open(adapter)
        var changes = adapter.catalogChanges().makeAsyncIterator()

        try #require(opener.generations.first).loseTunnel()
        #expect(await changes.next() != nil)
        #expect(await adapter.livePowerState(of: Self.deviceID) == .unavailable)
        await #expect(throws: TrailError.self) { try await connection.ping() }

        _ = await connection.shutdown()
        #expect(await adapter.livePowerState(of: Self.deviceID) == .started)
        _ = await adapter.shutdownAdapter()
    }

    @Test("Lock changes are pushed to deviceLockChanges and read from the generation; shutdown ends the stream")
    func lockSignal() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let opener = FakeGenerationOpener(lock: .locked)
        let adapter = Self.adapter(server: server, opener: opener)
        let connection = try await Self.open(adapter)
        #expect(await connection.deviceLockState() == .locked)

        var signals = try await connection.deviceLockChanges().makeAsyncIterator()
        try #require(opener.generations.first).setLock(.unlocked)
        #expect(await signals.next() != nil)
        #expect(await connection.deviceLockState() == .unlocked)

        _ = await connection.shutdown()
        #expect(await signals.next() == nil)
        _ = await adapter.shutdownAdapter()
    }

    @Test("An unread lock state never passes for unlocked; two shutdowns close the generation once")
    func unknownLockAndDoubleShutdown() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let opener = FakeGenerationOpener(lock: nil)
        let adapter = Self.adapter(server: server, opener: opener)
        let connection = try await Self.open(adapter)
        #expect(await connection.deviceLockState() == .unlocking)

        async let first = connection.shutdown()
        async let second = connection.shutdown()
        let reports = await [first, second]
        #expect(reports.map(\.resourceAbsenceProven) == [true, true])
        #expect(opener.generations.first?.closeCount == 1)
        await #expect(throws: TrailError.self) { try await connection.ping() }
        _ = await adapter.shutdownAdapter()
    }

    @Test("The connection mirrors the screen on demand and stops the device stream, confirmed, on shutdown")
    func mirrorLifecycleFollowsTheConnection() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let opener = FakeGenerationOpener()
        let adapter = Self.adapter(server: server, opener: opener)
        let connection = try await Self.open(adapter)
        let generation = try #require(opener.generations.first)
        #expect(generation.openedSessions.isEmpty, "nothing is opened until a mirror is visible")

        let subscription = try await connection.openScreenStream()
        #expect(generation.openedSessions.count == 1)
        let stream = try #require(generation.stream)

        let report = await connection.shutdown()
        #expect(report.resourceAbsenceProven)
        #expect(stream.closeCount == 1)
        #expect(generation.closeCount == 1)
        #expect(try await subscription.next() == nil)
        await #expect(throws: TrailError.self) { try await connection.openScreenStream() }
        _ = await adapter.shutdownAdapter()
    }

    @Test("The connection reports the screen geometry from lockdown: pixels, scale, portrait")
    func screenGeometryFromLockdown() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let opener = FakeGenerationOpener()
        let adapter = Self.adapter(server: server, opener: opener)
        let connection = try await Self.open(adapter)

        let geometry = try await connection.screenGeometry()
        #expect(geometry.pixelSize == (try ScreenPixelSize(width: 1206, height: 2622)))
        #expect(geometry.scale == 3)
        #expect(geometry.viewportInScreenPoints.width == 402 && geometry.viewportInScreenPoints.height == 874)
        #expect(geometry.orientation == .portrait)

        // A key the device does not give: unavailable with a reason, not a guess.
        try #require(opener.generations.first).setDisplay(IOSDeviceDisplayInfo(widthPixels: 1206, heightPixels: 2622, scale: nil))
        do {
            _ = try await connection.screenGeometry()
            Issue.record("a geometry without a scale")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(error.details.first { $0.key == "reason" }?.value == "screen_size_unavailable")
        }
        _ = await connection.shutdown()
        _ = await adapter.shutdownAdapter()
    }

    @Test("A screenshot is the device's PNG with the screen geometry; failures keep a reason")
    func screenshotThroughTheCaptureService() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let opener = FakeGenerationOpener()
        let adapter = Self.adapter(server: server, opener: opener)
        let connection = try await Self.open(adapter)
        let generation = try #require(opener.generations.first)

        let shot = try await connection.captureScreenshot()
        #expect(shot.geometry.pixelSize == (try ScreenPixelSize(width: 1206, height: 2622)))
        #expect(shot.png == FakeGeneration.png(width: 1206, height: 2622))
        #expect(shot.sha256.count == 64)
        #expect(generation.openedSessions.isEmpty, "a screenshot does not start the media server")

        generation.failScreenshot(with: .tunnelLost("tunnel"))
        do {
            _ = try await connection.captureScreenshot()
            Issue.record("the screenshot succeeded")
        } catch let error as TrailError {
            #expect(error.details.first { $0.key == "reason" }?.value == PhysicalDeviceDiagnostic.deviceDisconnected.rawValue)
            #expect(!error.isGenerationIntact)
        }
        // A dropped service link with the tunnel alive is a failed capture, not a retirement.
        generation.failScreenshot(with: .unavailable("link"))
        do {
            _ = try await connection.captureScreenshot()
            Issue.record("the screenshot succeeded")
        } catch let error as TrailError {
            #expect(error.details.first { $0.key == "reason" }?.value == "screenshot_failed")
            #expect(error.isGenerationIntact)
        }
        generation.failScreenshot(with: .timeout("slow"))
        do {
            _ = try await connection.captureScreenshot()
            Issue.record("the screenshot succeeded")
        } catch let error as TrailError {
            #expect(error.details.first { $0.key == "reason" }?.value == "screenshot_failed")
        }

        // A PNG that is not the size lockdown reported (Display Zoom, an orientation change between the
        // geometry read and the capture) is not refused: the geometry follows the PNG that was captured.
        generation.failScreenshot(with: nil)
        generation.setScreenshot(FakeGeneration.png(width: 1216, height: 2656))
        let zoomed = try await connection.captureScreenshot()
        #expect(zoomed.png == FakeGeneration.png(width: 1216, height: 2656))
        #expect(zoomed.geometry.pixelSize == (try ScreenPixelSize(width: 1216, height: 2656)))
        _ = await connection.shutdown()
        _ = await adapter.shutdownAdapter()
    }

    @Test("A stop the device did not confirm on shutdown is reported, not hidden")
    func unconfirmedMirrorStopIsReported() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let opener = FakeGenerationOpener()
        let adapter = Self.adapter(server: server, opener: opener)
        let connection = try await Self.open(adapter)
        _ = try await connection.openScreenStream()
        try #require(opener.generations.first?.stream).failClose(with: .timeout("no answer"))

        let report = await connection.shutdown()
        #expect(!report.resourceAbsenceProven)
        _ = await adapter.shutdownAdapter()
    }

    @Test("A device absent from usbmuxd has no live power; the Runtime retires the Session and reopens over what is left")
    func runtimeRetiresAndReopens() async throws {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, Self.phone)])
        defer { server.stop() }
        let opener = FakeGenerationOpener()
        let adapter = Self.adapter(server: server, opener: opener, network: true)
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-ios-device",
            adapters: [adapter],
            policy: RuntimePolicy(devicePowerWatchIntervalNanoseconds: 3_600_000_000_000),
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator()
        )
        runtime.startPowerWatch(changes: adapter.catalogChanges())
        let owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "ios-device-session",
            operation: "ios-device.session",
            correlationID: "session"
        )

        let handle = try await runtime.openSession(deviceID: Self.deviceID, owner: owner)
        let first = handle.access.generation
        try await closingOnExit({ await handle.close() }) {
            #expect(opener.opened == [.usb])
            server.detach(muxID: 1)
            var fenced = false
            for _ in 0 ..< 500 where !fenced {
                do {
                    _ = try await handle.access.ping()
                    try await Task.sleep(for: .milliseconds(10))
                } catch let error as TrailError {
                    fenced = error.code == .sessionStale
                }
            }
            #expect(fenced)
        }

        let next = try await runtime.openSession(deviceID: Self.deviceID, owner: owner)
        try await closingOnExit({ await next.close() }) {
            #expect(next.access.generation == first + 1)
            #expect(opener.opened == [.usb, .network])
        }
        _ = await runtime.shutdown()
    }

    private static func waitUntil(_ condition: () async -> Bool) async {
        for _ in 0 ..< 200 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

private final class RecordingWirelessEnabler: IOSWirelessEnabling, Sendable {
    private let recorded = Mutex<[String]>([])
    var calls: [String] { recorded.withLock { $0 } }

    func enableWireless(udid: String, transport: DeviceTransport) async throws -> IOSWirelessSwitches {
        recorded.withLock { $0.append(udid) }
        return IOSWirelessSwitches(enabled: ["EnableWifiConnections"])
    }
}

private final class SwitchableLockdownReader: IOSLockdownReading {
    private let state = Mutex((untrusted: false, reads: 0))

    var untrusted: Bool {
        get { state.withLock { $0.untrusted } }
        set { state.withLock { $0.untrusted = newValue } }
    }

    var reads: Int { state.withLock { $0.reads } }

    func readValues(udid: String, transport: DeviceTransport) async throws -> IOSLockdownValues {
        let untrusted = state.withLock { state in
            state.reads += 1
            return state.untrusted
        }
        if untrusted { throw IOSLockdownFailure.untrusted("no pairing record") }
        return try await ReadyLockdownReader().readValues(udid: udid, transport: transport)
    }
}

private struct ReadyLockdownReader: IOSLockdownReading {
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

final class FakeGeneration: IOSDeviceGeneration {
    private struct State {
        var alive = true
        var closeCount = 0
        var lock: DeviceLockState?
        var mediaStatus = IOSDeviceMediaStatus(running: false, streams: [])
        var mediaStatusFailure: IOSDeviceMediaFailure?
        var stopFailure: IOSDeviceMediaFailure?
        var openFailure: IOSDeviceMediaFailure?
        var stoppedSessions: [UUID] = []
        var openedSessions: [UUID] = []
        var stream: FakeStream?
        var streamEvents: (@Sendable (IOSDeviceStreamEvent) -> Void)?
        var eventsOnOpen: [IOSDeviceStreamEvent] = []
        var display = IOSDeviceDisplayInfo(widthPixels: 1206, heightPixels: 2622, scale: 3)
        var displayFailure: IOSDeviceGenerationFailure?
        var screenshot: Data = FakeGeneration.png(width: 1206, height: 2622)
        var screenshotFailure: IOSDeviceMediaFailure?
        var screenshotCount = 0
        var touches: [FakeTouch] = []
        var multitouchFrames: [[IOSDeviceTouchContact]] = []
        var digitizers: [FakeDigitizer] = []
        var digitizerFailures: [Int: IOSDeviceInputFailure] = [:]
        var touchFailures: [Int: IOSDeviceInputFailure] = [:]
        var multitouchFailures: [Int: IOSDeviceInputFailure] = [:]
        /// Indigo edges in order: a button (page, usage) or a key usage (page 0x07).
        var edges: [FakeEdge] = []
        var edgeFailures: [Int: IOSDeviceInputFailure] = [:]
        var orientation = IOSDeviceOrientationState(orientation: .portrait, nonFlatOrientation: .portrait, locked: false)
        var turns: [IOSDeviceOrientationRequest] = []
        /// The device tools and the remote accessibility service this generation hands out (`FakeRemoteAXService.swift`).
        var services: FakeIOSDeviceServices?
        var remoteAX: FakeRemoteAXService?
    }

    let info: IOSDeviceGenerationInfo
    private let events: @Sendable (IOSDeviceGenerationEvent) -> Void
    private let state: Mutex<State>

    init(
        transport: DeviceTransport,
        lock: DeviceLockState?,
        events: @escaping @Sendable (IOSDeviceGenerationEvent) -> Void
    ) {
        info = IOSDeviceGenerationInfo(transport: transport, rsdPort: 58783, services: [], lockState: lock)
        self.events = events
        state = Mutex(State(lock: lock))
    }

    var attachedServices: FakeIOSDeviceServices? { state.withLock { $0.services } }
    var attachedRemoteAX: FakeRemoteAXService? { state.withLock { $0.remoteAX } }
    func attach(services: FakeIOSDeviceServices?) { state.withLock { $0.services = services } }
    func attach(remoteAX: FakeRemoteAXService?) { state.withLock { $0.remoteAX = remoteAX } }

    var isAlive: Bool { state.withLock { $0.alive && $0.closeCount == 0 } }
    var closed: Bool { state.withLock { $0.closeCount > 0 } }
    var closeCount: Int { state.withLock { $0.closeCount } }

    func ping() async throws {
        guard isAlive else { throw IOSDeviceGenerationFailure.unavailable("tunnel closed") }
    }

    func lockState() -> DeviceLockState? { state.withLock { $0.lock } }

    func close() async { state.withLock { $0.closeCount += 1 } }

    // MARK: Media (I1-d)

    /// What the fake media server lists; a stream we open is added to it, a stop removes it.
    var listedMedia: IOSDeviceMediaStatus {
        get { state.withLock { $0.mediaStatus } }
        set { state.withLock { $0.mediaStatus = newValue } }
    }

    var stoppedSessions: [UUID] { state.withLock { $0.stoppedSessions } }
    var openedSessions: [UUID] { state.withLock { $0.openedSessions } }
    var stream: FakeStream? { state.withLock { $0.stream } }

    /// Events delivered while `openStream` is still running, before it returns (the device streams at once).
    func emitDuringOpen(_ events: [IOSDeviceStreamEvent]) { state.withLock { $0.eventsOnOpen = events } }

    func setDisplay(_ info: IOSDeviceDisplayInfo) { state.withLock { $0.display = info } }
    func setScreenshot(_ png: Data) { state.withLock { $0.screenshot = png } }
    func failScreenshot(with failure: IOSDeviceMediaFailure?) { state.withLock { $0.screenshotFailure = failure } }

    /// The smallest data `PNGHeader` reads: signature, IHDR length and name, then width and height.
    static func png(width: Int, height: Int) -> Data {
        var bytes: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82]
        for value in [width, height] {
            bytes += [UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
        }
        return Data(bytes + [8, 2, 0, 0, 0])
    }

    func displayInfo() async throws -> IOSDeviceDisplayInfo {
        try state.withLock { state in
            if let failure = state.displayFailure { throw failure }
            return state.display
        }
    }

    func captureScreenshotPNG() async throws -> Data {
        try state.withLock { state in
            state.screenshotCount += 1
            if let failure = state.screenshotFailure { throw failure }
            return state.screenshot
        }
    }

    // MARK: Touch (I1-e)

    struct FakeTouch: Sendable, Hashable {
        let phase: IOSDeviceTouchPhase
        let point: IOSDevicePanelPoint
    }

    var touches: [FakeTouch] { state.withLock { $0.touches } }

    /// Fails the touch call number `index` (0-based, counting every call, failed ones too).
    func failTouch(at index: Int, with failure: IOSDeviceInputFailure) {
        state.withLock { $0.touchFailures[index] = failure }
    }

    func touch(phase: IOSDeviceTouchPhase, point: IOSDevicePanelPoint) async throws {
        try state.withLock { state in
            let index = state.touches.count
            state.touches.append(FakeTouch(phase: phase, point: point))
            if let failure = state.touchFailures[index] { throw failure }
        }
    }

    var multitouchFrames: [[IOSDeviceTouchContact]] { state.withLock { $0.multitouchFrames } }

    func failMultiTouch(at index: Int, with failure: IOSDeviceInputFailure) {
        state.withLock { $0.multitouchFailures[index] = failure }
    }

    func sendTouchContacts(_ contacts: [IOSDeviceTouchContact]) async throws {
        try state.withLock { state in
            let index = state.multitouchFrames.count
            state.multitouchFrames.append(contacts)
            if let failure = state.multitouchFailures[index] { throw failure }
        }
    }

    struct FakeDigitizer: Sendable, Hashable {
        let phase: IOSDeviceDigitizerPhase
        let point: IOSDevicePanelPoint
        let edge: IOSDeviceScreenEdge
    }

    var digitizers: [FakeDigitizer] { state.withLock { $0.digitizers } }

    /// Fails the digitizer call number `index` (0-based, counting every call, failed ones too).
    func failDigitizer(at index: Int, with failure: IOSDeviceInputFailure) {
        state.withLock { $0.digitizerFailures[index] = failure }
    }

    func digitizer(phase: IOSDeviceDigitizerPhase, point: IOSDevicePanelPoint, edge: IOSDeviceScreenEdge) async throws {
        try state.withLock { state in
            let index = state.digitizers.count
            state.digitizers.append(FakeDigitizer(phase: phase, point: point, edge: edge))
            if let failure = state.digitizerFailures[index] { throw failure }
        }
    }

    var edges: [FakeEdge] { state.withLock { $0.edges } }
    var turns: [IOSDeviceOrientationRequest] { state.withLock { $0.turns } }
    var currentOrientation: IOSDeviceOrientationState {
        get { state.withLock { $0.orientation } }
        set { state.withLock { $0.orientation = newValue } }
    }

    func failEdge(at index: Int, with failure: IOSDeviceInputFailure) {
        state.withLock { $0.edgeFailures[index] = failure }
    }

    func button(_ button: IOSDeviceButtonUsage, edge: IOSDeviceInputEdge) async throws {
        try record(FakeEdge(page: button.page, usage: button.usage, edge: edge))
    }

    let receiveKey = Mutex<(@Sendable (UInt16) throws -> Void)?>(nil)

    func key(usage: UInt16, edge: IOSDeviceInputEdge) async throws {
        if edge == .down { try receiveKey.withLock { $0 }?(usage) }
        try record(FakeEdge(page: 0x07, usage: usage, edge: edge))
    }

    private func record(_ edge: FakeEdge) throws {
        try state.withLock { state in
            let index = state.edges.count
            state.edges.append(edge)
            if let failure = state.edgeFailures[index] { throw failure }
        }
    }

    /// A set lands on its target; a turn follows the clockwise cycle portrait → landscapeRight → portraitUpsideDown →
    /// landscapeLeft.
    func orientation(_ request: IOSDeviceOrientationRequest) async throws -> IOSDeviceOrientationState {
        state.withLock { state in
            guard request != .read else { return state.orientation }
            state.turns.append(request)
            // The user's rotation lock: the device answers the request without turning.
            if state.orientation.locked { return state.orientation }
            let next: DevicePhysicalOrientation
            switch request {
            case .setPortrait: next = .portrait
            case .setPortraitUpsideDown: next = .portraitUpsideDown
            case .setLandscapeLeft: next = .landscapeLeft
            case .setLandscapeRight: next = .landscapeRight
            case .turnLeft, .turnRight, .read:
                let cycle: [DevicePhysicalOrientation] = [.portrait, .landscapeRight, .portraitUpsideDown, .landscapeLeft]
                let index = cycle.firstIndex(of: state.orientation.nonFlatOrientation) ?? 0
                next = cycle[(index + (request == .turnRight ? 1 : 3)) % 4]
            }
            state.orientation = IOSDeviceOrientationState(orientation: next, nonFlatOrientation: next, locked: false)
            return state.orientation
        }
    }

    func failMediaStatus(with failure: IOSDeviceMediaFailure?) { state.withLock { $0.mediaStatusFailure = failure } }
    func failStop(with failure: IOSDeviceMediaFailure?) { state.withLock { $0.stopFailure = failure } }
    func failOpen(with failure: IOSDeviceMediaFailure?) { state.withLock { $0.openFailure = failure } }

    /// Pushes an event as the library would, from the generation's thread.
    func emit(_ event: IOSDeviceStreamEvent) {
        let handler = state.withLock { $0.streamEvents }
        handler?(event)
    }

    func mediaStatus() async throws -> IOSDeviceMediaStatus {
        try state.withLock { state in
            if let failure = state.mediaStatusFailure { throw failure }
            return state.mediaStatus
        }
    }

    func openStream(
        clientSessionID: UUID,
        timeout: Duration,
        events: @escaping @Sendable (IOSDeviceStreamEvent) -> Void
    ) async throws -> any IOSDeviceStream {
        let (stream, early) = try state.withLock { state -> (FakeStream, [IOSDeviceStreamEvent]) in
            if let failure = state.openFailure { throw failure }
            state.openedSessions.append(clientSessionID)
            state.streamEvents = events
            let stream = FakeStream(sessionID: clientSessionID) { [weak self] session in
                self?.state.withLock { state in
                    state.mediaStatus = IOSDeviceMediaStatus(
                        running: state.mediaStatus.streams.contains { $0.clientSessionID != session },
                        streams: state.mediaStatus.streams.filter { $0.clientSessionID != session }
                    )
                }
            }
            state.stream = stream
            let listed = state.mediaStatus.streams + [IOSDeviceMediaStream(clientSessionID: clientSessionID.uuidString)]
            state.mediaStatus = IOSDeviceMediaStatus(running: true, streams: listed)
            return (stream, state.eventsOnOpen)
        }
        for event in early { events(event) }
        return stream
    }

    func stopMediaSession(clientSessionID: UUID) async throws {
        try state.withLock { state in
            if let failure = state.stopFailure { throw failure }
            state.stoppedSessions.append(clientSessionID)
            let remaining = state.mediaStatus.streams.filter { $0.clientSessionID != clientSessionID.uuidString.lowercased() }
            state.mediaStatus = IOSDeviceMediaStatus(running: !remaining.isEmpty, streams: remaining)
        }
    }

    func loseTunnel() {
        state.withLock { $0.alive = false }
        events(.tunnelLost)
    }

    func setLock(_ lock: DeviceLockState) {
        state.withLock { $0.lock = lock }
        events(.lockChanged)
    }
}

final class FakeStream: IOSDeviceStream {
    private struct State {
        var closeCount = 0
        var keyframeRequests = 0
        var closeFailure: IOSDeviceMediaFailure?
    }

    let sessionID: UUID
    private let state = Mutex(State())
    private let onClose: @Sendable (String) -> Void

    init(sessionID: UUID, onClose: @escaping @Sendable (String) -> Void) {
        self.sessionID = sessionID
        self.onClose = onClose
    }

    var closeCount: Int { state.withLock { $0.closeCount } }
    var keyframeRequests: Int { state.withLock { $0.keyframeRequests } }

    func failClose(with failure: IOSDeviceMediaFailure?) { state.withLock { $0.closeFailure = failure } }

    func requestKeyframe() { state.withLock { $0.keyframeRequests += 1 } }

    func close() async throws {
        let failure = state.withLock { state -> IOSDeviceMediaFailure? in
            state.closeCount += 1
            return state.closeFailure
        }
        if let failure { throw failure }
        onClose(sessionID.uuidString.lowercased())
    }
}

final class FakeGenerationOpener: IOSDeviceGenerationOpening {
    private struct State {
        var opened: [DeviceTransport] = []
        var generations: [FakeGeneration] = []
    }

    private let failures: [DeviceTransport: IOSDeviceGenerationFailure]
    private let lock: DeviceLockState?
    private let state = Mutex(State())

    init(failures: [DeviceTransport: IOSDeviceGenerationFailure] = [:], lock: DeviceLockState? = .unlocked) {
        self.failures = failures
        self.lock = lock
    }

    var opened: [DeviceTransport] { state.withLock { $0.opened } }
    var generations: [FakeGeneration] { state.withLock { $0.generations } }

    func open(
        udid: String,
        transport: DeviceTransport,
        events: @escaping @Sendable (IOSDeviceGenerationEvent) -> Void
    ) async throws -> any IOSDeviceGeneration {
        state.withLock { $0.opened.append(transport) }
        if let failure = failures[transport] { throw failure }
        let generation = FakeGeneration(transport: transport, lock: lock, events: events)
        state.withLock { $0.generations.append(generation) }
        return generation
    }
}

struct FakeEdge: Sendable, Hashable {
    let page: UInt16
    let usage: UInt16
    let edge: IOSDeviceInputEdge
}
