import Foundation
import Synchronization
import Testing
import TrailAndroidADB
import TrailRuntime

@testable import TrailAndroidDevice

final class ScriptedTracker: ADBDeviceTracking, Sendable {
    private let streams = Mutex<[AsyncThrowingStream<[ADBDeviceEntry], any Error>.Continuation]>([])

    func trackDevices() -> AsyncThrowingStream<[ADBDeviceEntry], any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: [ADBDeviceEntry].self)
        streams.withLock { $0.append(continuation) }
        return stream
    }

    var subscriptions: Int { streams.withLock { $0.count } }

    func send(_ text: String) {
        streams.withLock { $0.last }?.yield(ADBDeviceListParser.parse(text))
    }
}

struct StaticIdentities: AndroidDeviceIdentityReading {
    let bySerial: [String: AndroidDeviceIdentity]

    func read(adbSerial: String) async throws -> AndroidDeviceIdentity {
        guard let identity = bySerial[adbSerial] else {
            throw ADBServerError.failed(service: "host:transport:\(adbSerial)", reason: "device offline")
        }
        return identity
    }
}

private final class FlakyIdentities: AndroidDeviceIdentityReading, Sendable {
    let calls = Mutex(0)
    let failures: Int
    let identity: AndroidDeviceIdentity

    init(failures: Int, identity: AndroidDeviceIdentity) {
        self.failures = failures
        self.identity = identity
    }

    func read(adbSerial: String) async throws -> AndroidDeviceIdentity {
        let call = calls.withLock { value in
            value += 1
            return value
        }
        if call <= failures {
            throw ADBServerError.failed(service: "host:transport:\(adbSerial)", reason: "busy")
        }
        return identity
    }
}

private let moto = AndroidDeviceIdentity(
    serialNumber: "TESTSERIAL01", manufacturer: "motorola", model: "moto g54 5G",
    releaseVersion: "15", sdkLevel: 35
)

private func observe(
    _ text: String,
    identities: [String: AndroidDeviceIdentity] = [:]
) throws -> AndroidPhysicalDeviceObservation {
    try #require(
        AndroidPhysicalDeviceInventory.observe(
            entries: ADBDeviceListParser.parse(text),
            identities: identities
        ).first
    )
}

@Suite("Android physical device descriptor")
struct AndroidDeviceDescriptorMapperTests {
    @Test("A trusted phone over USB is started, named by the device, with its Android version")
    func trustedUSB() throws {
        let observation = try observe(
            "TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:44",
            identities: ["TESTSERIAL01": moto]
        )
        let device = try AndroidDeviceDescriptorMapper.descriptor(
            observation: observation, observedMonotonicNanoseconds: 1
        )
        #expect(device.deviceID.rawValue == "android-device:TESTSERIAL01")
        #expect(device.environment == .physical)
        #expect(device.observedState == .started)
        #expect(device.diagnostic == nil)
        #expect(device.name == "moto g54 5G")
        #expect(device.runtime == "Android 15")
        #expect(device.physicalConnection?.activeTransport == .usb)
        #expect(device.physicalConnection?.transports == [.usb])
    }

    @Test("The model name is the vendor's market name when it sets one, else the model")
    func modelName() throws {
        let line = "TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:44"
        let plain = try AndroidDeviceDescriptorMapper.descriptor(
            observation: observe(line, identities: ["TESTSERIAL01": moto]), observedMonotonicNanoseconds: 1
        )
        #expect(plain.modelName == "moto g54 5G")

        let marketed = AndroidDeviceIdentity(
            serialNumber: "TESTSERIAL01", manufacturer: "Xiaomi", model: "23129RAA4G",
            marketName: "Redmi Note 13", releaseVersion: "14", sdkLevel: 34
        )
        let device = try AndroidDeviceDescriptorMapper.descriptor(
            observation: observe(line, identities: ["TESTSERIAL01": marketed]), observedMonotonicNanoseconds: 1
        )
        #expect(device.modelName == "Redmi Note 13")
        #expect(device.hardwareModel == "23129RAA4G")
    }

    @Test("The manufacturer is what the device reports, as it spells it; nil before the identity is read or when empty")
    func manufacturer() throws {
        let line = "TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:44"
        let plain = try AndroidDeviceDescriptorMapper.descriptor(
            observation: observe(line, identities: ["TESTSERIAL01": moto]), observedMonotonicNanoseconds: 1
        )
        #expect(plain.manufacturer == "motorola")

        let xiaomi = AndroidDeviceIdentity(
            serialNumber: "TESTSERIAL01", manufacturer: "Xiaomi", model: "23129RAA4G",
            marketName: "Redmi Note 13", releaseVersion: "14", sdkLevel: 34
        )
        let redmi = try AndroidDeviceDescriptorMapper.descriptor(
            observation: observe(line, identities: ["TESTSERIAL01": xiaomi]), observedMonotonicNanoseconds: 1
        )
        #expect(redmi.manufacturer == "Xiaomi")

        #expect(try AndroidDeviceDescriptorMapper.descriptor(
            observation: observe(line), observedMonotonicNanoseconds: 1).manufacturer == nil)
        let blank = AndroidDeviceIdentity(
            serialNumber: "TESTSERIAL01", manufacturer: "", model: "", releaseVersion: "14", sdkLevel: 34
        )
        #expect(try AndroidDeviceDescriptorMapper.descriptor(
            observation: observe(line, identities: ["TESTSERIAL01": blank]), observedMonotonicNanoseconds: 1
        ).manufacturer == nil)
    }

    @Test("Before its identity is read, the phone is named by adb's model attribute")
    func unidentifiedUSB() throws {
        let observation = try observe("TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:44")
        let device = try AndroidDeviceDescriptorMapper.descriptor(
            observation: observation, observedMonotonicNanoseconds: 1
        )
        #expect(device.name == "moto g54 5G")
        #expect(device.runtime == "Android")
        #expect(device.observedState == .started)
    }

    @Test("A phone that has not authorized this computer is unavailable and untrusted")
    func unauthorized() throws {
        let observation = try observe("TESTSERIAL01 unauthorized usb:1 transport_id:44")
        let device = try AndroidDeviceDescriptorMapper.descriptor(
            observation: observation, observedMonotonicNanoseconds: 1
        )
        #expect(device.observedState == .unavailable)
        #expect(device.diagnostic?.code == PhysicalDeviceDiagnostic.deviceUntrusted.rawValue)
        #expect(device.name == "TESTSERIAL01")
        #expect(device.physicalConnection?.activeTransport == .usb)
    }

    @Test("An offline phone is unavailable and disconnected")
    func offline() throws {
        let observation = try observe("TESTSERIAL01 offline usb:1 transport_id:44")
        let device = try AndroidDeviceDescriptorMapper.descriptor(
            observation: observation, observedMonotonicNanoseconds: 1
        )
        #expect(device.observedState == .unavailable)
        #expect(device.diagnostic?.code == PhysicalDeviceDiagnostic.deviceDisconnected.rawValue)
    }

    @Test("Android below the Runner's minimum API level is unsupported")
    func belowMinimumSDK() throws {
        let old = AndroidDeviceIdentity(
            serialNumber: "OLD1", manufacturer: "x", model: "Old", releaseVersion: "7.1", sdkLevel: 25
        )
        let observation = try observe("OLD1 device usb:1 transport_id:9", identities: ["OLD1": old])
        let device = try AndroidDeviceDescriptorMapper.descriptor(
            observation: observation, observedMonotonicNanoseconds: 1
        )
        #expect(device.observedState == .unavailable)
        #expect(device.diagnostic?.code == PhysicalDeviceDiagnostic.osVersionUnsupported.rawValue)
        #expect(device.diagnostic?.fields.contains(.init(key: "sdkLevel", value: "25")) == true)
    }

    @Test("Android below the minimum names the minimum in the message")
    func oldAndroidMessageNamesMinimum() throws {
        let old = AndroidDeviceIdentity(
            serialNumber: "OLD1", manufacturer: "x", model: "Old", releaseVersion: "7.1", sdkLevel: 25
        )
        let observation = try observe("OLD1 device usb:1 transport_id:9", identities: ["OLD1": old])
        let device = try AndroidDeviceDescriptorMapper.descriptor(
            observation: observation, observedMonotonicNanoseconds: 1
        )
        #expect(device.diagnostic?.code == PhysicalDeviceDiagnostic.osVersionUnsupported.rawValue)
        #expect(device.diagnostic?.message == "Trail needs Android 8.0 (API 26) or later on this device.")
    }

    @Test("An empty model on the device falls back to adb's model attribute, never an empty name")
    func emptyModel() throws {
        let blank = AndroidDeviceIdentity(
            serialNumber: "DEV1", manufacturer: "", model: "", releaseVersion: "14", sdkLevel: 34
        )
        let observation = try observe("DEV1 device usb:1 model:Board_X transport_id:3", identities: ["DEV1": blank])
        let device = try AndroidDeviceDescriptorMapper.descriptor(
            observation: observation, observedMonotonicNanoseconds: 1
        )
        #expect(device.name == "Board X")
        let bare = try observe("DEV1 device usb:1 transport_id:3", identities: ["DEV1": blank])
        let unnamed = try AndroidDeviceDescriptorMapper.descriptor(observation: bare, observedMonotonicNanoseconds: 1)
        #expect(unnamed.name == "DEV1")
        #expect(unnamed.physicalConnection?.hardwareModel == "unknown")
    }

    @Test("An emulator reached over TCP is not a physical device")
    func tcpEmulatorExcluded() {
        let emulator = AndroidDeviceIdentity(
            serialNumber: "EMULATOR36X1", manufacturer: "Google", model: "sdk_gphone64_arm64",
            releaseVersion: "16", sdkLevel: 36, isEmulator: true
        )
        let devices = AndroidPhysicalDeviceInventory.observe(
            entries: ADBDeviceListParser.parse("127.0.0.1:5555 device transport_id:7"),
            identities: ["127.0.0.1:5555": emulator]
        )
        #expect(devices.isEmpty)
    }

    @Test("USB and Wi‑Fi together: USB is the active transport")
    func usbPreferred() throws {
        let observation = try observe(
            """
            TESTSERIAL01 device usb:1 transport_id:55
            192.0.2.116:43007 device transport_id:56
            """,
            identities: ["TESTSERIAL01": moto, "192.0.2.116:43007": moto]
        )
        let device = try AndroidDeviceDescriptorMapper.descriptor(
            observation: observation, observedMonotonicNanoseconds: 1
        )
        #expect(device.physicalConnection?.transports == [.usb, .network])
        #expect(device.physicalConnection?.activeTransport == .usb)
    }

    @Test("wirelessSetUp is true with a network route and false with the cable alone, without asking the phone")
    func wirelessSetUpFollowsTheNetworkRoute() throws {
        let cableOnly = try observe(
            "TESTSERIAL01 device usb:1 transport_id:55",
            identities: ["TESTSERIAL01": moto]
        )
        let off = try AndroidDeviceDescriptorMapper.descriptor(observation: cableOnly, observedMonotonicNanoseconds: 1)
        #expect(off.physicalConnection?.wirelessSetUp == false)
        #expect(cableOnly.connection?.wirelessSetUp == false)

        let both = try observe(
            """
            TESTSERIAL01 device usb:1 transport_id:55
            192.0.2.116:43007 device transport_id:56
            """,
            identities: ["TESTSERIAL01": moto, "192.0.2.116:43007": moto]
        )
        let on = try AndroidDeviceDescriptorMapper.descriptor(observation: both, observedMonotonicNanoseconds: 1)
        #expect(on.physicalConnection?.wirelessSetUp == true)
        #expect(both.connection?.wirelessSetUp == true)
    }

    @Test("A Session on Wi‑Fi shows Wi‑Fi in use with the cable plugged in; a gone route falls back to USB")
    func sessionRouteShownInUse() throws {
        let observation = try observe(
            """
            TESTSERIAL01 device usb:1 transport_id:55
            192.0.2.116:43007 device transport_id:56
            """,
            identities: ["TESTSERIAL01": moto, "192.0.2.116:43007": moto]
        )
        let wifi = try #require(observation.routes.first { $0.transport == .network })
        let onWifi = try AndroidDeviceDescriptorMapper.descriptor(
            observation: observation, sessionRoute: wifi, observedMonotonicNanoseconds: 1
        )
        #expect(onWifi.physicalConnection?.transports == [.usb, .network])
        #expect(onWifi.physicalConnection?.activeTransport == .network)

        // The Wi‑Fi route reconnected (new transport id): the Session's route is over.
        let reconnected = try observe(
            """
            TESTSERIAL01 device usb:1 transport_id:55
            192.0.2.116:43007 device transport_id:57
            """,
            identities: ["TESTSERIAL01": moto, "192.0.2.116:43007": moto]
        )
        let stale = try AndroidDeviceDescriptorMapper.descriptor(
            observation: reconnected, sessionRoute: wifi, observedMonotonicNanoseconds: 1
        )
        #expect(stale.physicalConnection?.activeTransport == .usb)
    }
}

@Suite("Android physical device power state")
struct AndroidDevicePowerStateTests {
    private let both = """
    TESTSERIAL01 device usb:1 transport_id:55
    192.0.2.116:43007 device transport_id:56
    """
    private let identities = ["TESTSERIAL01": moto, "192.0.2.116:43007": moto]

    @Test("Without a live generation, any usable route is started; gone is unavailable")
    func noGeneration() throws {
        let observation = try observe(both, identities: identities)
        #expect(AndroidDeviceAdapter.powerState(of: observation, liveRoute: nil) == .started)
        #expect(AndroidDeviceAdapter.powerState(of: nil, liveRoute: nil) == .unavailable)
        let untrusted = try observe("TESTSERIAL01 unauthorized usb:1 transport_id:44")
        #expect(AndroidDeviceAdapter.powerState(of: untrusted, liveRoute: nil) == .unavailable)
        let old = AndroidDeviceIdentity(
            serialNumber: "OLD1", manufacturer: "x", model: "Old", releaseVersion: "7.1", sdkLevel: 25
        )
        let unsupported = try observe("OLD1 device usb:1 transport_id:9", identities: ["OLD1": old])
        #expect(AndroidDeviceAdapter.powerState(of: unsupported, liveRoute: nil) == .unavailable)
    }

    @Test("Always cable priority: a Wi‑Fi generation yields to a same-boot usable USB route only")
    func preferredRoute() throws {
        let booted = AndroidDeviceIdentity(
            serialNumber: "TESTSERIAL01", manufacturer: "motorola", model: "moto g54 5G",
            releaseVersion: "15", sdkLevel: 35, bootID: "boot-1"
        )
        let identities = ["TESTSERIAL01": booted, "192.0.2.116:43007": booted]
        let observation = try observe(both, identities: identities)
        let wifi = try #require(observation.routes.first { $0.transport == .network })
        let usb = try #require(observation.routes.first { $0.transport == .usb })
        let boot = try #require(observation.identity?.bootID)
        #expect(AndroidDeviceAdapter.preferredRouteAvailable(of: observation, liveRoute: wifi, bootIdentity: boot))
        // A generation already on USB never moves to Wi‑Fi.
        #expect(!AndroidDeviceAdapter.preferredRouteAvailable(of: observation, liveRoute: usb, bootIdentity: boot))
        // Another boot, or no live route, or no USB route, or USB not usable.
        #expect(!AndroidDeviceAdapter.preferredRouteAvailable(of: observation, liveRoute: wifi, bootIdentity: "other"))
        #expect(!AndroidDeviceAdapter.preferredRouteAvailable(of: observation, liveRoute: nil, bootIdentity: boot))
        #expect(!AndroidDeviceAdapter.preferredRouteAvailable(of: nil, liveRoute: wifi, bootIdentity: boot))
        let wifiOnly = try observe("192.0.2.116:43007 device transport_id:56", identities: identities)
        #expect(!AndroidDeviceAdapter.preferredRouteAvailable(of: wifiOnly, liveRoute: wifi, bootIdentity: boot))
        let usbUnauthorized = try observe(
            "TESTSERIAL01 unauthorized usb:1 transport_id:55\n192.0.2.116:43007 device transport_id:56",
            identities: identities
        )
        #expect(!AndroidDeviceAdapter.preferredRouteAvailable(of: usbUnauthorized, liveRoute: wifi, bootIdentity: boot))
        // USB present but its identity (boot) not read yet.
        let unread = try observe(both, identities: self.identities)
        #expect(!AndroidDeviceAdapter.preferredRouteAvailable(of: unread, liveRoute: wifi, bootIdentity: boot))
    }

    @Test("A generation on Wi‑Fi ends when its transport goes, even with the cable plugged in")
    func generationFollowsItsTransport() throws {
        let observation = try observe(both, identities: identities)
        let wifi = try #require(observation.routes.first { $0.transport == .network })
        #expect(AndroidDeviceAdapter.powerState(of: observation, liveRoute: wifi) == .started)

        let usbOnly = try observe("TESTSERIAL01 device usb:1 transport_id:55", identities: identities)
        #expect(AndroidDeviceAdapter.powerState(of: usbOnly, liveRoute: wifi) == .unavailable)
    }

    @Test("A replug is a new transport id: the old generation is over")
    func replugEndsGeneration() throws {
        let before = try observe("TESTSERIAL01 device usb:1 transport_id:44", identities: ["TESTSERIAL01": moto])
        let route = try #require(before.activeRoute)
        let after = try observe("TESTSERIAL01 device usb:1 transport_id:54", identities: ["TESTSERIAL01": moto])
        #expect(AndroidDeviceAdapter.powerState(of: after, liveRoute: route) == .unavailable)
        // A replug or a missing device reads as disconnected (no other diagnostic).
        #expect(AndroidDeviceAdapter.unavailability(of: after, liveRoute: route) == nil)
        #expect(AndroidDeviceAdapter.unavailability(of: nil, liveRoute: route) == nil)
    }

    @Test("A generation whose transport loses its authorization is untrusted, not disconnected")
    func revokedAuthorizationIsUntrusted() throws {
        let before = try observe("TESTSERIAL01 device usb:1 transport_id:44", identities: ["TESTSERIAL01": moto])
        let route = try #require(before.activeRoute)
        let revoked = try observe("TESTSERIAL01 unauthorized usb:1 transport_id:44", identities: ["TESTSERIAL01": moto])
        #expect(AndroidDeviceAdapter.powerState(of: revoked, liveRoute: route) == .unavailable)
        let diagnostic = AndroidDeviceAdapter.unavailability(of: revoked, liveRoute: route)
        #expect(diagnostic?.code == PhysicalDeviceDiagnostic.deviceUntrusted.rawValue)
        let error = TrailError.physicalDeviceUnavailable(deviceID: before.deviceID, diagnostic: diagnostic)
        #expect(!error.isDeviceDisconnection)
        #expect(error.details.contains(.init(key: "reason", value: "device_untrusted")))
    }
}

@Suite("Android physical device adapter", .timeLimit(.minutes(1)))
struct AndroidDeviceAdapterTests {
    @Test("Discovery waits for adb's first answer and the identity read, then lists the phone")
    func discoversIdentifiedPhone() async throws {
        let tracker = ScriptedTracker()
        let presence = AndroidPhysicalDevicePresence(
            tracker: tracker, identityReader: StaticIdentities(bySerial: ["TESTSERIAL01": moto])
        )
        let adapter = AndroidDeviceAdapter(presence: presence)
        defer { Task { _ = await adapter.shutdownAdapter() } }

        async let discovered = adapter.discoverDevices()
        while tracker.subscriptions == 0 { await Task.yield() }
        tracker.send("TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:44")
        let devices = try await discovered

        #expect(devices.map(\.deviceID.rawValue) == ["android-device:TESTSERIAL01"])
        #expect(devices.first?.runtime == "Android 15")
        let deviceID = try DeviceID(namespace: .androidDevice, nativeIdentifier: "TESTSERIAL01")
        #expect(await adapter.livePowerState(of: deviceID) == .started)
        let emulatorID = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel")
        #expect(await adapter.livePowerState(of: emulatorID) == nil)
    }

    @Test("A live generation's route decides the power state")
    func boundGeneration() async throws {
        let tracker = ScriptedTracker()
        let presence = AndroidPhysicalDevicePresence(
            tracker: tracker, identityReader: StaticIdentities(bySerial: ["TESTSERIAL01": moto])
        )
        let adapter = AndroidDeviceAdapter(presence: presence)
        defer { Task { _ = await adapter.shutdownAdapter() } }
        async let discovered = adapter.discoverDevices()
        while tracker.subscriptions == 0 { await Task.yield() }
        tracker.send("TESTSERIAL01 device usb:1 transport_id:44")
        _ = try await discovered

        let deviceID = try DeviceID(namespace: .androidDevice, nativeIdentifier: "TESTSERIAL01")
        let route = try #require(await presence.current().devices.first?.activeRoute)
        adapter.bindGeneration(deviceID, route: route)
        #expect(await adapter.livePowerState(of: deviceID) == .started)

        var changes = adapter.catalogChanges().makeAsyncIterator()
        _ = await changes.next()
        tracker.send("TESTSERIAL01 device usb:1 transport_id:54")
        while await presence.current().devices.first?.routes.first?.transportID != "54" {
            _ = await changes.next()
        }
        #expect(await adapter.livePowerState(of: deviceID) == .unavailable)
        adapter.unbindGeneration(deviceID)
        #expect(await adapter.livePowerState(of: deviceID) == .started)
    }

    @Test("Discovery with no adb answer returns empty once the settle bound passes")
    func silentServer() async throws {
        let presence = AndroidPhysicalDevicePresence(
            tracker: ScriptedTracker(), identityReader: StaticIdentities(bySerial: [:])
        )
        defer { Task { await presence.stop() } }
        await presence.start()
        let snapshot = await presence.settled(timeoutNanoseconds: 20_000_000)
        #expect(snapshot.devices.isEmpty)
        #expect(!snapshot.observed)
    }

    @Test("A failed identity read settles discovery and is retried while the transport stays usable")
    func identityRetried() async throws {
        let tracker = ScriptedTracker()
        let reader = FlakyIdentities(failures: 1, identity: moto)
        let presence = AndroidPhysicalDevicePresence(tracker: tracker, identityReader: reader)
        await presence.start()
        defer { Task { await presence.stop() } }
        while tracker.subscriptions == 0 { await Task.yield() }
        tracker.send("TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:44")

        let settled = await presence.settled(timeoutNanoseconds: 2_000_000_000)
        #expect(settled.isSettled)
        #expect(settled.devices.first?.identity == nil)
        for await update in await presence.updates() where update.devices.first?.identity != nil { break }
        #expect(reader.calls.withLock { $0 } == 2)
    }

    @Test("A stopped presence never tracks again")
    func noRestartAfterStop() async {
        let tracker = ScriptedTracker()
        let presence = AndroidPhysicalDevicePresence(tracker: tracker, identityReader: StaticIdentities(bySerial: [:]))
        await presence.stop()
        await presence.start()
        try? await Task.sleep(nanoseconds: 20_000_000)
        #expect(tracker.subscriptions == 0)
    }

    @Test("Sessions are not available yet, and say so without leaving anything behind")
    func noSessionsYet() async throws {
        let adapter = AndroidDeviceAdapter(
            presence: AndroidPhysicalDevicePresence(
                tracker: ScriptedTracker(), identityReader: StaticIdentities(bySerial: [:])
            )
        )
        let device = try AndroidDeviceDescriptorMapper.descriptor(
            observation: observe("TESTSERIAL01 device usb:1 transport_id:44", identities: ["TESTSERIAL01": moto]),
            observedMonotonicNanoseconds: 1
        )
        do {
            _ = try await adapter.createSession(
                for: device,
                token: GenerationToken(
                    daemonBootID: "boot", deviceID: device.deviceID, bootIdentity: "b",
                    ordinal: 1, sessionID: "s"
                ),
                policy: .default
            )
            Issue.record("createSession should fail")
        } catch let failure as SessionSetupFailure {
            #expect(failure.error.code == .capabilityUnavailable)
            #expect(failure.resourceAbsenceProven)
        }
        await #expect(throws: TrailError.self) { try await adapter.stopDevice(device.deviceID) }
    }
}
