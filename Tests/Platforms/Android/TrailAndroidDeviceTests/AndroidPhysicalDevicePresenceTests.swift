import Foundation
import Synchronization
import Testing
import TrailAndroidADB
import TrailRuntime

@testable import TrailAndroidDevice

/// Hands out one controllable stream per subscription, like reconnecting to the adb server.
private final class FakeTracker: ADBDeviceTracking, Sendable {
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

    func dropServer() {
        streams.withLock { $0.last }?.finish(throwing: ADBServerError.closed(service: "host:track-devices-l"))
    }
}

private final class FakeIdentities: AndroidDeviceIdentityReading, Sendable {
    let reads = Mutex<[String]>([])
    let bySerial: [String: AndroidDeviceIdentity]

    init(_ bySerial: [String: AndroidDeviceIdentity]) { self.bySerial = bySerial }

    func read(adbSerial: String) async throws -> AndroidDeviceIdentity {
        reads.withLock { $0.append(adbSerial) }
        guard let identity = bySerial[adbSerial] else {
            throw ADBServerError.failed(service: "host:transport:\(adbSerial)", reason: "device offline")
        }
        return identity
    }
}

/// Fails the first `failures` reads, then answers.
private final class FlakyIdentities: AndroidDeviceIdentityReading, Sendable {
    private let count = Mutex(0)
    let failures: Int
    let identity: AndroidDeviceIdentity

    init(failures: Int, identity: AndroidDeviceIdentity) {
        self.failures = failures
        self.identity = identity
    }

    var attempts: Int { count.withLock { $0 } }

    func read(adbSerial: String) async throws -> AndroidDeviceIdentity {
        let attempt = count.withLock { value -> Int in
            value += 1
            return value
        }
        guard attempt > failures else {
            throw ADBServerError.failed(service: "host:transport:\(adbSerial)", reason: "device still authorizing")
        }
        return identity
    }
}

private let moto = AndroidDeviceIdentity(
    serialNumber: "TESTSERIAL01", manufacturer: "motorola", model: "moto g54 5G",
    releaseVersion: "15", sdkLevel: 35
)

private func waitFor(
    _ presence: AndroidPhysicalDevicePresence,
    _ condition: @Sendable (AndroidPhysicalPresenceSnapshot) -> Bool
) async throws -> AndroidPhysicalPresenceSnapshot {
    for await snapshot in await presence.updates() where condition(snapshot) { return snapshot }
    throw CancellationError()
}

private let fastBackoff = AndroidPhysicalDevicePresence.Backoff(
    initialNanoseconds: 10_000_000, maximumNanoseconds: 40_000_000
)

@Suite("Android physical device presence", .timeLimit(.minutes(1)))
struct AndroidPhysicalDevicePresenceTests {
    @Test("A trusted phone appears identified; unplug and replug keep its identity")
    func followsPlugCycle() async throws {
        let tracker = FakeTracker()
        let identities = FakeIdentities(["TESTSERIAL01": moto])
        let presence = AndroidPhysicalDevicePresence(tracker: tracker, identityReader: identities, backoff: fastBackoff)
        await presence.start()
        defer { Task { await presence.stop() } }
        while tracker.subscriptions == 0 { await Task.yield() }

        tracker.send("TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:44")
        let ready = try await waitFor(presence) { $0.devices.first?.identity != nil }
        #expect(ready.serverReachable)
        #expect(ready.devices.first?.deviceID.rawValue == "android-device:TESTSERIAL01")

        tracker.send("")
        let gone = try await waitFor(presence) { $0.devices.isEmpty }
        #expect(gone.generation > ready.generation)

        tracker.send("TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:54")
        let back = try await waitFor(presence) { $0.devices.first?.identity != nil }
        #expect(back.devices.first?.routes.first?.transportID == "54")
        // A new transport id is a new transport: its identity is read again.
        #expect(identities.reads.withLock { $0 } == ["TESTSERIAL01", "TESTSERIAL01"])
    }

    @Test("A phone whose identity reads keep failing is read again until it answers, never given up")
    func retriesIdentityUntilItAnswers() async throws {
        let tracker = FakeTracker()
        let identities = FlakyIdentities(failures: 8, identity: moto)
        let presence = AndroidPhysicalDevicePresence(
            tracker: tracker,
            identityReader: identities,
            backoff: fastBackoff,
            identityBackoff: fastBackoff
        )
        await presence.start()
        defer { Task { await presence.stop() } }
        while tracker.subscriptions == 0 { await Task.yield() }

        // With the USB debugging prompt still on screen the transport lists as `device`, but
        // reads fail; the user accepting the prompt changes nothing `track-devices` pushes.
        tracker.send("TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:44")
        let ready = try await waitFor(presence) { $0.devices.first?.identity != nil }
        #expect(ready.devices.first?.deviceID.rawValue == "android-device:TESTSERIAL01")
        #expect(identities.attempts > 8)
    }

    @Test("An unauthorized phone is present and untrusted, without trying to read it")
    func showsUntrusted() async throws {
        let tracker = FakeTracker()
        let identities = FakeIdentities([:])
        let presence = AndroidPhysicalDevicePresence(tracker: tracker, identityReader: identities, backoff: fastBackoff)
        await presence.start()
        defer { Task { await presence.stop() } }
        while tracker.subscriptions == 0 { await Task.yield() }

        tracker.send("TESTSERIAL01 unauthorized usb:1 transport_id:44")
        let snapshot = try await waitFor(presence) { !$0.devices.isEmpty }
        #expect(snapshot.devices.first?.diagnostic?.code == PhysicalDeviceDiagnostic.deviceUntrusted.rawValue)
        #expect(identities.reads.withLock { $0 }.isEmpty)
    }

    @Test("Losing the adb server empties the inventory and resubscribes")
    func reconnectsToServer() async throws {
        let tracker = FakeTracker()
        let presence = AndroidPhysicalDevicePresence(
            tracker: tracker, identityReader: FakeIdentities(["TESTSERIAL01": moto]), backoff: fastBackoff
        )
        await presence.start()
        defer { Task { await presence.stop() } }
        while tracker.subscriptions == 0 { await Task.yield() }
        tracker.send("TESTSERIAL01 device usb:1 transport_id:44")
        _ = try await waitFor(presence) { $0.devices.first?.identity != nil }

        tracker.dropServer()
        let down = try await waitFor(presence) { !$0.serverReachable }
        #expect(down.devices.isEmpty)
        while tracker.subscriptions < 2 { try await Task.sleep(nanoseconds: 5_000_000) }
        tracker.send("TESTSERIAL01 device usb:1 transport_id:44")
        let up = try await waitFor(presence) { $0.serverReachable && !$0.devices.isEmpty }
        #expect(up.devices.first?.serialNumber == "TESTSERIAL01")
    }

    @Test("USB and Wi‑Fi of one phone are one device; unplugging USB leaves it on Wi‑Fi")
    func keepsDeviceAcrossTransports() async throws {
        let tracker = FakeTracker()
        let presence = AndroidPhysicalDevicePresence(
            tracker: tracker,
            identityReader: FakeIdentities(["TESTSERIAL01": moto, "192.0.2.116:43007": moto]),
            backoff: fastBackoff
        )
        await presence.start()
        defer { Task { await presence.stop() } }
        while tracker.subscriptions == 0 { await Task.yield() }

        tracker.send("""
        TESTSERIAL01 device usb:1 transport_id:55
        192.0.2.116:43007 device transport_id:56
        """)
        let both = try await waitFor(presence) { $0.devices.first?.routes.count == 2 && $0.devices.count == 1 }
        #expect(both.devices.first?.activeRoute?.transport == .usb)

        tracker.send("192.0.2.116:43007 device transport_id:56")
        let wifi = try await waitFor(presence) { $0.devices.first?.routes.count == 1 }
        #expect(wifi.devices.first?.deviceID.rawValue == "android-device:TESTSERIAL01")
        #expect(wifi.devices.first?.activeRoute?.transport == .network)
    }
}

/// Against the real adb server. Opt-in; passes with no physical device, prints what it found.
@Suite(
    "Android physical device presence (live)",
    .enabled(if: ProcessInfo.processInfo.environment["TRAIL_RUN_ADB_SERVER_LIVE"] == "1"),
    .timeLimit(.minutes(1))
)
struct AndroidPhysicalDevicePresenceLiveTests {
    @Test("The real server's physical devices come out identified")
    func observesRealServer() async throws {
        let started = ContinuousClock.now
        let presence = AndroidPhysicalDevicePresence()
        await presence.start()
        defer { Task { await presence.stop() } }
        let snapshot = try await waitFor(presence) { snapshot in
            snapshot.serverReachable && snapshot.pendingIdentification == 0
        }
        let elapsed = ContinuousClock.now - started
        for device in snapshot.devices {
            print("[live] \(device.deviceID.rawValue) model=\(device.model ?? "?") "
                + "routes=\(device.routes.map { "\($0.transport.rawValue):\($0.adbSerial)" }) "
                + "active=\(device.activeRoute?.transport.rawValue ?? "none") "
                + "diagnostic=\(device.diagnostic?.code ?? "none") after \(elapsed)")
        }
        #expect(snapshot.devices.allSatisfy { $0.deviceID.namespace == .androidDevice })
    }
}
