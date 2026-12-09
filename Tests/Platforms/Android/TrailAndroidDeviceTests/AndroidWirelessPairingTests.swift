import Foundation
import Synchronization
import Testing
import TrailAndroidADB
import TrailRuntime

@testable import TrailAndroidDevice

// MARK: - Fakes

/// The adb server's pairing, connection and mDNS services, scripted.
private final class FakeADB: ADBPairingControlling, Sendable {
    struct State {
        var mdnsRunning = true
        var mdnsError: ADBServerError?
        var services: [ADBMDNSService] = []
        var pairResult: Result<ADBPairOutcome, ADBServerError> = .success(
            .paired(guid: "adb-TESTSERIAL01-aBcDeF", serialNumber: "TESTSERIAL01")
        )
        var connectResult: Result<ADBConnectOutcome, ADBServerError> = .success(.connected(alreadyConnected: false))
        var disconnectResult: Result<ADBDisconnectOutcome, ADBServerError> = .success(.disconnected)
        var pairs: [(address: ADBHostAddress, secret: String)] = []
        var connects: [ADBHostAddress] = []
        var disconnects: [ADBHostAddress] = []
        var disconnectTargets: [String] = []
        var onDisconnectTarget: (@Sendable (String) -> Void)?
        var onPair: (@Sendable () -> Void)?
        var onConnect: (@Sendable (ADBHostAddress) -> Void)?
    }

    let state = Mutex(State())

    func pair(address: ADBHostAddress, secret: ADBPairingSecret) async throws -> ADBPairOutcome {
        let (result, hook) = state.withLock { state -> (Result<ADBPairOutcome, ADBServerError>, (@Sendable () -> Void)?) in
            state.pairs.append((address, secret.withValue { $0 }))
            return (state.pairResult, state.onPair)
        }
        hook?()
        return try result.get()
    }

    func connect(address: ADBHostAddress) async throws -> ADBConnectOutcome {
        let (result, hook) = state.withLock { state -> (Result<ADBConnectOutcome, ADBServerError>, (@Sendable (ADBHostAddress) -> Void)?) in
            state.connects.append(address)
            return (state.connectResult, state.onConnect)
        }
        hook?(address)
        return try result.get()
    }

    func disconnect(address: ADBHostAddress) async throws -> ADBDisconnectOutcome {
        try state.withLock { state -> Result<ADBDisconnectOutcome, ADBServerError> in
            state.disconnects.append(address)
            return state.disconnectResult
        }.get()
    }

    func disconnect(target: String) async throws -> ADBDisconnectOutcome {
        let (result, hook) = state.withLock {
            state -> (Result<ADBDisconnectOutcome, ADBServerError>, (@Sendable (String) -> Void)?) in
            state.disconnectTargets.append(target)
            return (state.disconnectResult, state.onDisconnectTarget)
        }
        hook?(target)
        return try result.get()
    }

    func isMDNSRunning() async throws -> Bool {
        let (running, error) = state.withLock { ($0.mdnsRunning, $0.mdnsError) }
        if let error { throw error }
        return running
    }

    func mdnsServices() async throws -> [ADBMDNSService] {
        let (services, error) = state.withLock { ($0.services, $0.mdnsError) }
        if let error { throw error }
        return services
    }

    func setServices(_ services: [ADBMDNSService]) { state.withLock { $0.services = services } }
    func update(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }
    var pairs: [(address: ADBHostAddress, secret: String)] { state.withLock { $0.pairs } }
    var connects: [ADBHostAddress] { state.withLock { $0.connects } }
    var disconnects: [ADBHostAddress] { state.withLock { $0.disconnects } }
    var disconnectTargets: [String] { state.withLock { $0.disconnectTargets } }
}

/// `settings get/put global <key>` on a phone reached over its cable.
private final class FakeShell: AndroidDeviceShellRunning, Sendable {
    struct State {
        var settings: [String: String] = [:]
        var commands: [String] = []
        var takesPut = true
        var onPut: (@Sendable (String, String) -> Void)?
    }

    let state = Mutex(State())

    func run(adbSerial _: String, command: String, timeoutNanoseconds _: UInt64) async throws -> String {
        let parts = command.split(separator: " ").map(String.init)
        let (hook, output) = state.withLock { state -> ((@Sendable (String, String) -> Void)?, String) in
            state.commands.append(command)
            if parts.count == 4, parts[1] == "get" { return (nil, state.settings[parts[3]] ?? "null") }
            if parts.count == 5, parts[1] == "put", state.takesPut {
                state.settings[parts[3]] = parts[4]
                return (state.onPut, "")
            }
            return (nil, "")
        }
        hook?(parts.count == 5 ? parts[3] : "", parts.count == 5 ? parts[4] : "")
        return output
    }

    var commands: [String] { state.withLock { $0.commands } }
}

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
}

private final class FakeIdentities: AndroidDeviceIdentityReading, Sendable {
    func read(adbSerial: String) async throws -> AndroidDeviceIdentity {
        AndroidDeviceIdentity(
            serialNumber: "TESTSERIAL01", manufacturer: "motorola", model: "moto g54 5G",
            releaseVersion: "15", sdkLevel: 35
        )
    }
}

/// The daemon's own `_adb-tls-connect` browse, scripted. `announce` yields the full set of names.
private final class FakeServiceBrowser: AndroidWirelessServiceBrowsing, Sendable {
    private let continuations = Mutex<[AsyncStream<Set<String>>.Continuation]>([])

    func announcements() -> AsyncStream<Set<String>> {
        let (stream, continuation) = AsyncStream<Set<String>>.makeStream()
        continuations.withLock { $0.append(continuation) }
        return stream
    }

    var subscriptions: Int { continuations.withLock { $0.count } }
    func announce(_ names: Set<String>) { continuations.withLock { $0.forEach { $0.yield(names) } } }
}

private final class Counter: Sendable {
    private let value = Mutex(0)
    func next() -> Int { value.withLock { current -> Int in current += 1; return current } }
    var current: Int { value.withLock { $0 } }
}

private final class RecordingSink: TrailLogSink, Sendable {
    private let lines = Mutex<[String]>([])
    func write(_ entry: TrailLogEntry) { lines.withLock { $0.append("\(entry.category) \(entry.message)") } }
    var text: String { lines.withLock { $0.joined(separator: "\n") } }
}

// MARK: - Fixtures

private let usbLine = "TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:44"
private let wifiLine = "192.0.2.117:38899 device model:moto_g54_5G transport_id:46"
private let wifiAddress = "192.0.2.117:38899"
private let pairingAddress = ADBHostAddress("192.0.2.117:41789")!
private let qrName = "trail-test0001"
private let qrPassword = "abcdef123456"
private let motoID = try! DeviceID(namespace: .androidDevice, nativeIdentifier: "TESTSERIAL01")

private func makeTiming(scan: UInt64 = 5_000_000_000, route: UInt64 = 2_000_000_000) -> AndroidWirelessPairing.Timing {
    AndroidWirelessPairing.Timing(
        scanNanoseconds: scan,
        pairNanoseconds: 2_000_000_000,
        routeNanoseconds: route,
        wirelessRouteNanoseconds: route,
        toggleNanoseconds: 5_000_000,
        terminalRetentionNanoseconds: 200_000_000,
        mdnsPollNanoseconds: 5_000_000,
        autoWirelessSettleNanoseconds: 30_000_000
    )
}

private func pairingService(_ instance: String = qrName, at address: ADBHostAddress = pairingAddress) -> ADBMDNSService {
    ADBMDNSService(instance: instance, type: "_adb-tls-pairing._tcp.", address: address)
}

private func connectService(at address: String = wifiAddress) -> ADBMDNSService {
    ADBMDNSService(
        instance: "adb-TESTSERIAL01-aBcDeF", type: "_adb-tls-connect._tcp", address: ADBHostAddress(address)!
    )
}

private struct Rig {
    let adb = FakeADB()
    let shell = FakeShell()
    let tracker = FakeTracker()
    let presence: AndroidPhysicalDevicePresence
    let wireless: AndroidWirelessPairing
    let browser = FakeServiceBrowser()
    let policy: WirelessOnPlugPolicy
    let intent: LocalNetworkIntent
    private let ids = Counter()

    init(
        timing: AndroidWirelessPairing.Timing = makeTiming(),
        automatic: Bool = false,
        owned: Bool = true,
        localNetworkGranted: Bool = true
    ) {
        intent = LocalNetworkIntent(isGranted: localNetworkGranted)
        policy = WirelessOnPlugPolicy(isEnabled: automatic)
        if owned { policy.setOwned([motoID]) }
        presence = AndroidPhysicalDevicePresence(
            tracker: tracker,
            identityReader: FakeIdentities(),
            backoff: .init(initialNanoseconds: 10_000_000, maximumNanoseconds: 40_000_000)
        )
        wireless = AndroidWirelessPairing(
            adb: adb,
            presence: presence,
            shell: shell,
            timing: timing,
            now: { Date(timeIntervalSince1970: 1_800_000_000) },
            newID: { [ids] in "attempt-\(ids.next())" },
            newQRCredentials: { (name: qrName, password: qrPassword) },
            serviceBrowser: browser,
            wirelessOnPlug: policy,
            localNetwork: intent
        )
    }

    /// Starts the presence and waits until it tracks, so `send` reaches it.
    func startPresence() async {
        await presence.start()
        while tracker.subscriptions == 0 { await Task.yield() }
    }

    func stop() async {
        await wireless.shutdown()
        await presence.stop()
    }

    func waitFor(
        _ condition: @Sendable (PhysicalDevicePairing) -> Bool
    ) async throws -> PhysicalDevicePairing {
        for await _ in await wireless.changes() {
            if let pairing = await wireless.pairings().first(where: { $0.id == "attempt-1" }), condition(pairing) {
                return pairing
            }
        }
        throw CancellationError()
    }
}

private func eventually(_ condition: @Sendable () -> Bool) async throws {
    while !condition() { try await Task.sleep(for: .milliseconds(5)) }
}

private func diagnosticCode(_ error: TrailError) -> String? {
    error.details.first { $0.key == "diagnostic" }?.value
}

// MARK: - Pairing attempts

@Suite("Android wireless pairing", .serialized, .timeLimit(.minutes(1)))
struct AndroidWirelessPairingTests {
    @Test("QR: waits for the scan, pairs, and ends connected once the Wi-Fi route shows up")
    func qrPairsAndConnects() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        rig.adb.update { $0.onPair = { rig.tracker.send(usbLine + "\n" + wifiLine) } }

        let ticket = try await rig.wireless.start(
            PhysicalDevicePairingRequest(platform: .android, method: .qr)
        )
        #expect(ticket.pairing.state == .waitingForScan)
        #expect(ticket.qrPayload == "WIFI:T:ADB;S:trail-test0001;P:abcdef123456;;")
        #expect(ticket.pairing.expiresAt > ticket.pairing.startedAt)
        // The attempt is readable with its payload while it waits, and listed without one.
        #expect(await rig.wireless.ticket(id: "attempt-1")?.qrPayload == ticket.qrPayload)

        // The phone read the QR: it now offers its pairing service under the QR's name.
        rig.adb.setServices([pairingService()])
        let connected = try await rig.waitFor { $0.state == .connected }
        #expect(connected.deviceID == motoID)
        #expect(connected.diagnostic == nil)
        #expect(rig.adb.pairs.map(\.address) == [pairingAddress])
        #expect(rig.adb.pairs.map(\.secret) == [qrPassword])
        #expect(await rig.wireless.ticket(id: "attempt-1")?.qrPayload == nil)
    }

    @Test("QR: a pairing service of another name is not this attempt's")
    func qrIgnoresOtherServices() async throws {
        let rig = Rig(timing: makeTiming(scan: 150_000_000))
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        rig.adb.setServices([pairingService("trail-someone-else")])
        _ = try await rig.wireless.start(PhysicalDevicePairingRequest(platform: .android, method: .qr))

        let ended = try await rig.waitFor { $0.state.isTerminal }
        #expect(ended.state == .expired)
        #expect(ended.diagnostic?.code == "pairing_expired")
        #expect(rig.adb.pairs.isEmpty)
        #expect(await rig.wireless.ticket(id: "attempt-1")?.qrPayload == nil)
    }

    @Test("Code with an address: pairs there; no route in time is pairedNotConnected with the device named")
    func codeWithAddressPairedNotConnected() async throws {
        let rig = Rig(timing: makeTiming(route: 150_000_000))
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        let ticket = try await rig.wireless.start(PhysicalDevicePairingRequest(
            platform: .android,
            method: .code,
            code: PhysicalDevicePairingSecret("347291"),
            address: "192.0.2.117:41789"
        ))
        #expect(ticket.pairing.state == .pairing)
        #expect(ticket.qrPayload == nil)

        let ended = try await rig.waitFor { $0.state.isTerminal }
        #expect(ended.state == .pairedNotConnected)
        #expect(ended.deviceID == motoID)
        #expect(ended.diagnostic?.code == "wireless_connection_address_needed")
        #expect(rig.adb.pairs.map(\.address) == [pairingAddress])
        #expect(rig.adb.pairs.map(\.secret) == ["347291"])
    }

    @Test("Code with an address: the phone announcing _adb-tls-connect is connected to straight away")
    func codeConnectsAnnouncedService() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        rig.adb.update { $0.onConnect = { _ in rig.tracker.send(wifiLine) } }
        rig.adb.setServices([connectService()])

        _ = try await rig.wireless.start(PhysicalDevicePairingRequest(
            platform: .android, method: .code, code: PhysicalDevicePairingSecret("347291"),
            address: "192.0.2.117:41789"
        ))
        let ended = try await rig.waitFor { $0.state.isTerminal }
        #expect(ended.state == .connected)
        #expect(rig.adb.connects.map(\.description) == [wifiAddress])
    }

    @Test("Code without an address: the one pairing service on the network is used")
    func codeDiscoversTheOnlyService() async throws {
        let rig = Rig(timing: makeTiming(route: 150_000_000))
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        let ticket = try await rig.wireless.start(PhysicalDevicePairingRequest(
            platform: .android, method: .code, code: PhysicalDevicePairingSecret("347291")
        ))
        #expect(ticket.pairing.state == .discovering)
        rig.adb.setServices([pairingService("adb-TESTSERIAL01-xyz")])

        let ended = try await rig.waitFor { $0.state.isTerminal }
        #expect(ended.state == .pairedNotConnected)
        #expect(rig.adb.pairs.map(\.address) == [pairingAddress])
    }

    @Test("Code without an address: two pairing services are ambiguous, nothing is paired")
    func codeAmbiguous() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        rig.adb.setServices([
            pairingService("adb-A-1"),
            pairingService("adb-B-2", at: ADBHostAddress("192.0.2.120:40000")!),
        ])
        _ = try await rig.wireless.start(PhysicalDevicePairingRequest(
            platform: .android, method: .code, code: PhysicalDevicePairingSecret("347291")
        ))
        let ended = try await rig.waitFor { $0.state.isTerminal }
        #expect(ended.state == .failed)
        #expect(ended.diagnostic?.code == "pairing_service_ambiguous")
        #expect(rig.adb.pairs.isEmpty)
    }

    @Test("Code without an address and no service in time fails pairing_service_not_found")
    func codeWithoutService() async throws {
        let rig = Rig(timing: makeTiming(scan: 100_000_000))
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        _ = try await rig.wireless.start(PhysicalDevicePairingRequest(
            platform: .android, method: .code, code: PhysicalDevicePairingSecret("347291")
        ))
        let ended = try await rig.waitFor { $0.state.isTerminal }
        #expect(ended.state == .failed)
        #expect(ended.diagnostic?.code == "pairing_service_not_found")
    }

    @Test("The phone refusing the code is pairing_rejected")
    func rejectedCode() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        rig.adb.update { $0.pairResult = .success(.rejected(reason: "Wrong password or invalid/expired pairing code")) }
        _ = try await rig.wireless.start(PhysicalDevicePairingRequest(
            platform: .android, method: .code, code: PhysicalDevicePairingSecret("000000"),
            address: "192.0.2.117:41789"
        ))
        let ended = try await rig.waitFor { $0.state.isTerminal }
        #expect(ended.state == .failed)
        #expect(ended.diagnostic?.code == "pairing_rejected")
        #expect(ended.deviceID == nil)
    }

    @Test("No route to host while pairing names the Local Network permission")
    func pairingLocalNetworkDenied() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        rig.adb.update { $0.pairResult = .success(.rejected(reason: "No route to host")) }
        _ = try await rig.wireless.start(PhysicalDevicePairingRequest(
            platform: .android, method: .code, code: PhysicalDevicePairingSecret("347291"),
            address: "192.0.2.117:41789"
        ))
        let ended = try await rig.waitFor { $0.state.isTerminal }
        #expect(ended.diagnostic?.code == "adb_local_network_denied")
    }

    @Test("An adb server that is gone fails the attempt with adb_server_unavailable")
    func serverGone() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        rig.adb.update { $0.mdnsError = .serverUnavailable(port: 5037) }
        _ = try await rig.wireless.start(PhysicalDevicePairingRequest(platform: .android, method: .qr))
        let ended = try await rig.waitFor { $0.state.isTerminal }
        #expect(ended.state == .failed)
        #expect(ended.diagnostic?.code == "adb_server_unavailable")
    }

    @Test("A server without mDNS cannot show a QR pairing: adb_mdns_unavailable")
    func noMDNS() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        rig.adb.update { $0.mdnsRunning = false }
        _ = try await rig.wireless.start(PhysicalDevicePairingRequest(platform: .android, method: .qr))
        let ended = try await rig.waitFor { $0.state.isTerminal }
        #expect(ended.diagnostic?.code == "adb_mdns_unavailable")
    }

    @Test("Cancelling ends the wait; the attempt stays listed for the retention, then leaves")
    func cancels() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        _ = try await rig.wireless.start(PhysicalDevicePairingRequest(platform: .android, method: .qr))

        let cancelled = try await rig.wireless.cancel(id: "attempt-1")
        #expect(cancelled.state == .cancelled)
        #expect(cancelled.diagnostic?.code == "pairing_cancelled")
        #expect(await rig.wireless.ticket(id: "attempt-1")?.qrPayload == nil)
        // A second cancel returns the finished attempt as it is.
        #expect(try await rig.wireless.cancel(id: "attempt-1").state == .cancelled)
        // The service showing up now pairs nothing.
        rig.adb.setServices([pairingService()])
        try await Task.sleep(for: .milliseconds(60))
        #expect(rig.adb.pairs.isEmpty)

        for await _ in await rig.wireless.changes() {
            if await rig.wireless.pairings().isEmpty { break }
        }
        #expect(await rig.wireless.ticket(id: "attempt-1") == nil)
        await #expect(throws: TrailError.self) { _ = try await rig.wireless.cancel(id: "attempt-1") }
    }

    @Test("Requests that cannot be honoured are refused before any attempt starts")
    func refusesBadRequests() async throws {
        let rig = Rig()
        defer { Task { await rig.stop() } }
        func refusal(_ request: PhysicalDevicePairingRequest) async -> TrailError? {
            do {
                _ = try await rig.wireless.start(request)
                return nil
            } catch let error as TrailError {
                return error
            } catch {
                return nil
            }
        }
        let ios = await refusal(PhysicalDevicePairingRequest(platform: .iOS, method: .qr))
        #expect(ios?.code == .invalidArgument)
        let noCode = await refusal(PhysicalDevicePairingRequest(platform: .android, method: .code))
        #expect(noCode?.code == .invalidArgument)
        let badCode = await refusal(PhysicalDevicePairingRequest(
            platform: .android, method: .code, code: PhysicalDevicePairingSecret("12 34")
        ))
        #expect(badCode?.code == .invalidArgument)
        #expect(badCode.map { !$0.message.contains("12 34") && !$0.details.contains { $0.value.contains("12 34") } } == true)
        let badAddress = await refusal(PhysicalDevicePairingRequest(
            platform: .android, method: .code, code: PhysicalDevicePairingSecret("347291"), address: "phone.local:1"
        ))
        #expect(badAddress.flatMap(diagnosticCode) == "wireless_invalid_address")
        #expect(await rig.wireless.pairings().isEmpty)
    }

    @Test("Too many waiting attempts are refused")
    func capsActiveAttempts() async throws {
        let counter = Counter()
        let adb = FakeADB()
        let presence = AndroidPhysicalDevicePresence(tracker: FakeTracker(), identityReader: FakeIdentities())
        let wireless = AndroidWirelessPairing(
            adb: adb, presence: presence, shell: FakeShell(), timing: makeTiming(),
            newID: { "a\(counter.next())" },
            newQRCredentials: { (name: "trail-\(counter.current)", password: qrPassword) }
        )
        defer { Task { await wireless.shutdown() } }
        for _ in 0 ..< AndroidWirelessPairing.maximumActiveAttempts {
            _ = try await wireless.start(PhysicalDevicePairingRequest(platform: .android, method: .qr))
        }
        await #expect(throws: TrailError.self) {
            _ = try await wireless.start(PhysicalDevicePairingRequest(platform: .android, method: .qr))
        }
    }

    @Test("The adb error text and the pairing list never carry the code or the QR password")
    func secretsStayOutOfEverythingTheAttemptShows() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        let sink = RecordingSink()
        TrailLog.add(TrailLogDestination(sink, from: .debug))
        rig.adb.update { $0.pairResult = .success(.rejected(reason: "Wrong password")) }

        let ticket = try await rig.wireless.start(PhysicalDevicePairingRequest(
            platform: .android, method: .code, code: PhysicalDevicePairingSecret("918273"),
            address: "192.0.2.117:41789"
        ))
        _ = try await rig.waitFor { $0.state.isTerminal }
        let qr = try await rig.wireless.start(PhysicalDevicePairingRequest(platform: .android, method: .qr))
        #expect(qr.qrPayload?.contains(qrPassword) == true)
        _ = try await rig.wireless.cancel(id: "attempt-2")

        let listed = try JSONEncoder().encode(await rig.wireless.pairings())
        let shown = String(decoding: listed, as: UTF8.self) + String(describing: ticket) + String(reflecting: qr)
        for secret in ["918273", qrPassword, "WIFI:T:ADB"] {
            #expect(!shown.contains(secret), "\(secret) leaked into what an attempt shows")
            #expect(!sink.text.contains(secret), "\(secret) leaked into a log line")
        }
        #expect(!sink.text.isEmpty)
    }
}

// MARK: - Connect, disconnect, Use over Wi-Fi, reconnect

@Suite("Android wireless connection", .serialized, .timeLimit(.minutes(1)))
struct AndroidWirelessConnectionTests {
    @Test("connect answers with the device once its Wi-Fi route is up")
    func connects() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        rig.adb.update { $0.onConnect = { _ in rig.tracker.send(wifiLine) } }

        #expect(try await rig.wireless.connect(address: wifiAddress) == motoID)
        #expect(rig.adb.connects.map(\.description) == [wifiAddress])
    }

    @Test("connect that took but never identified the device answers nil")
    func connectsWithoutIdentity() async throws {
        let rig = Rig(timing: makeTiming(route: 150_000_000))
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        #expect(try await rig.wireless.connect(address: wifiAddress) == nil)
    }

    @Test("No route to host is the Local Network diagnostic, not a generic failure")
    func localNetworkDenied() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        rig.adb.update {
            $0.connectResult = .success(.failed(reason: "failed to connect to '192.0.2.117:38899': No route to host"))
        }
        do {
            _ = try await rig.wireless.connect(address: wifiAddress)
            Issue.record("connect should fail")
        } catch let error as TrailError {
            #expect(error.code == .deviceNotReady)
            #expect(diagnosticCode(error) == "adb_local_network_denied")
            #expect(error.message.contains("Local Network"))
        }
    }

    @Test("A Local Network denial is evidence until a network route shows up; the route clears it")
    func denialEvidenceClearsWhenRouteAppears() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        #expect(await rig.wireless.localNetworkEvidence() == .none)
        rig.adb.update {
            $0.connectResult = .success(.failed(reason: "failed to connect to '192.0.2.117:38899': No route to host"))
        }
        _ = try? await rig.wireless.connect(address: wifiAddress)
        #expect(await rig.wireless.localNetworkEvidence() == .denied(Date(timeIntervalSince1970: 1_800_000_000)))

        await rig.wireless.startReconnectWatch()
        rig.tracker.send(usbLine + "\n" + wifiLine)
        try await rig.awaitNetwork()
        #expect(await rig.wireless.localNetworkEvidence() == .reachable)
        // The route goes away again: the old denial was cleared when the route was seen alive.
        // The watch's reconnect fails for another reason, so it adds no new evidence (a
        // reconnect refused with No route to host would count again).
        rig.adb.update { $0.connectResult = .success(.failed(reason: "Connection refused")) }
        rig.tracker.send(usbLine)
        var evidence = await rig.wireless.localNetworkEvidence()
        while evidence != .none {
            try await Task.sleep(for: .milliseconds(5))
            evidence = await rig.wireless.localNetworkEvidence()
        }
    }

    @Test("Other refusals are connect_failed; a missing server is adb_server_unavailable; a bad address is refused early")
    func otherConnectFailures() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        rig.adb.update { $0.connectResult = .success(.failed(reason: "Connection refused")) }
        do {
            _ = try await rig.wireless.connect(address: wifiAddress)
            Issue.record("connect should fail")
        } catch let error as TrailError {
            #expect(diagnosticCode(error) == "connect_failed")
        }
        rig.adb.update { $0.connectResult = .failure(.serverUnavailable(port: 5037)) }
        do {
            _ = try await rig.wireless.connect(address: wifiAddress)
            Issue.record("connect should fail")
        } catch let error as TrailError {
            #expect(error.code == .hostTransportUnavailable)
            #expect(diagnosticCode(error) == "adb_server_unavailable")
        }
        do {
            _ = try await rig.wireless.connect(address: "192.0.2.117")
            Issue.record("connect should fail")
        } catch let error as TrailError {
            #expect(error.code == .invalidArgument)
            #expect(diagnosticCode(error) == "wireless_invalid_address")
        }
    }

    @Test("disconnect is idempotent and validates the address")
    func disconnects() async throws {
        let rig = Rig()
        defer { Task { await rig.stop() } }
        try await rig.wireless.disconnect(address: wifiAddress)
        rig.adb.update { $0.disconnectResult = .success(.notConnected(reason: "error: no such device")) }
        try await rig.wireless.disconnect(address: wifiAddress)
        #expect(rig.adb.disconnects.count == 2)
        await #expect(throws: TrailError.self) { try await rig.wireless.disconnect(address: "nope") }
    }

    // MARK: Disconnect by device

    @Test("Disconnecting a device drops its IP route at that address")
    func disconnectWirelessDropsIPRoute() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        rig.tracker.send(usbLine + "\n" + wifiLine)
        try await rig.awaitNetwork()
        rig.adb.update { $0.onDisconnectTarget = { _ in rig.tracker.send(usbLine) } }

        try await rig.wireless.disconnectWireless(for: motoID)
        #expect(rig.adb.disconnectTargets == [wifiAddress])
    }

    @Test("An mDNS route is dropped by its service name: adb answers `no such device` to its ip:port")
    func disconnectWirelessDropsMDNSRouteByName() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        let mdnsLine = "adb-TESTSERIAL01-aBcDeF._adb-tls-connect._tcp device model:moto_g54_5G transport_id:47"
        rig.tracker.send(usbLine + "\n" + mdnsLine)
        try await rig.awaitNetwork()
        rig.adb.setServices([connectService()])
        rig.adb.update { $0.onDisconnectTarget = { _ in rig.tracker.send(usbLine) } }

        try await rig.wireless.disconnectWireless(for: motoID)
        #expect(rig.adb.disconnectTargets == ["adb-TESTSERIAL01-aBcDeF._adb-tls-connect._tcp"])
    }

    @Test("An unknown device is device_not_found")
    func disconnectWirelessUnknownDeviceIsNotFound() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        await #expect(throws: TrailError.self) { try await rig.wireless.disconnectWireless(for: motoID) }
        #expect(rig.adb.disconnectTargets.isEmpty)
    }

    @Test("Disconnecting a device by hand is not undone by the reconnect watch")
    func disconnectWirelessStopsReconnectWatch() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        await rig.wireless.startReconnectWatch()
        rig.tracker.send(usbLine + "\n" + wifiLine)
        try await rig.awaitNetwork()
        try await Task.sleep(for: .milliseconds(50))
        rig.adb.update { $0.onDisconnectTarget = { _ in rig.tracker.send(usbLine) } }

        try await rig.wireless.disconnectWireless(for: motoID)
        try await Task.sleep(for: .milliseconds(150))
        #expect(rig.adb.connects.isEmpty)
    }

    @Test("A device without a wireless route is not an error and asks nothing of adb")
    func disconnectWirelessWithoutRouteIsNoop() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        rig.tracker.send(usbLine)
        try await rig.awaitUSB()

        try await rig.wireless.disconnectWireless(for: motoID)
        #expect(rig.adb.disconnectTargets.isEmpty)
    }

    // MARK: Use over Wi-Fi

    @Test("Use over Wi-Fi turns wireless debugging on through the cable and waits for the route")
    func usesOverWifi() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        rig.tracker.send(usbLine)
        try await rig.awaitUSB()
        rig.shell.state.withLock { $0.onPut = { _, _ in rig.tracker.send(usbLine + "\n" + wifiLine) } }

        try await rig.wireless.useWireless(for: motoID)
        #expect(rig.shell.commands == [
            "settings get global adb_wifi_enabled",
            "settings put global adb_wifi_enabled 1",
            "settings get global adb_wifi_enabled",
        ])
        #expect(rig.adb.connects.isEmpty)
    }

    @Test("A phone plugged in by USB gets its Wi-Fi turned on by itself, once per plug")
    func turnsWirelessOnAutomaticallyOncePerPlug() async throws {
        let rig = Rig(automatic: true)
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        await rig.wireless.startReconnectWatch()
        rig.shell.state.withLock { $0.onPut = { _, _ in rig.tracker.send(usbLine + "\n" + wifiLine) } }
        rig.tracker.send(usbLine)
        try await rig.awaitNetwork()
        #expect(rig.shell.commands.filter { $0 == "settings put global adb_wifi_enabled 1" }.count == 1)

        // The same plug seen again (route up, then the Wi-Fi route gone) is not switched twice.
        rig.tracker.send(usbLine)
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.shell.commands.filter { $0 == "settings put global adb_wifi_enabled 1" }.count == 1)
    }

    @Test("A phone this daemon does not own is never touched; once owned, its plug is applied once")
    func leavesUnownedPhoneAloneUntilOwned() async throws {
        let rig = Rig(automatic: true, owned: false)
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        await rig.wireless.startReconnectWatch()
        rig.shell.state.withLock { $0.onPut = { _, _ in rig.tracker.send(usbLine + "\n" + wifiLine) } }
        rig.tracker.send(usbLine)
        try await rig.awaitUSB()
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.shell.commands.isEmpty, "not owned: nothing is written to the phone")

        rig.policy.setOwned([motoID])
        try await rig.awaitNetwork()
        #expect(rig.shell.commands.filter { $0 == "settings put global adb_wifi_enabled 1" }.count == 1)
    }

    @Test("Turning the setting on applies once to a phone already on the cable; off never touches it")
    func settingTurnedOnAppliesToPluggedPhone() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        await rig.wireless.startReconnectWatch()
        rig.shell.state.withLock { $0.onPut = { _, _ in rig.tracker.send(usbLine + "\n" + wifiLine) } }
        rig.tracker.send(usbLine)
        try await rig.awaitUSB()
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.shell.commands.isEmpty, "off by default: plugging does not turn Wi-Fi on")

        rig.policy.set(true)
        try await rig.awaitNetwork()
        #expect(rig.shell.commands.filter { $0 == "settings put global adb_wifi_enabled 1" }.count == 1)
    }

    @Test("A phone already on Wi-Fi at the plug (even if it leaves Wi-Fi later), or without the daemon's switch on, is left alone")
    func leavesWirelessAloneWhenNotAsked() async throws {
        let automatic = Rig(automatic: true)
        await automatic.startPresence()
        await automatic.wireless.startReconnectWatch()
        automatic.tracker.send(usbLine + "\n" + wifiLine)
        try await automatic.awaitNetwork()
        try await Task.sleep(for: .milliseconds(100))
        #expect(automatic.shell.commands.isEmpty)
        // Wireless debugging turned off by hand with the same cable in: left off until the next plug.
        automatic.tracker.send(usbLine)
        try await Task.sleep(for: .milliseconds(100))
        #expect(automatic.shell.commands.isEmpty)
        await automatic.stop()

        let manual = Rig()
        await manual.startPresence()
        await manual.wireless.startReconnectWatch()
        manual.tracker.send(usbLine)
        try await manual.awaitUSB()
        try await Task.sleep(for: .milliseconds(100))
        #expect(manual.shell.commands.isEmpty)
        await manual.stop()
    }

    @Test("Wireless debugging already on without a route is turned off and on again")
    func togglesWhenAlreadyOn() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        rig.tracker.send(usbLine)
        try await rig.awaitUSB()
        rig.shell.state.withLock {
            $0.settings["adb_wifi_enabled"] = "1"
            $0.onPut = { _, value in if value == "1" { rig.tracker.send(usbLine + "\n" + wifiLine) } }
        }

        try await rig.wireless.useWireless(for: motoID)
        #expect(rig.shell.commands == [
            "settings get global adb_wifi_enabled",
            "settings put global adb_wifi_enabled 0",
            "settings put global adb_wifi_enabled 1",
            "settings get global adb_wifi_enabled",
        ])
    }

    @Test("A device that already has a Wi-Fi route needs nothing")
    func alreadyOnWifi() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        rig.tracker.send(usbLine + "\n" + wifiLine)
        try await rig.awaitNetwork()
        try await rig.wireless.useWireless(for: motoID)
        #expect(rig.shell.commands.isEmpty)
    }

    @Test("Without a cable there is nothing to turn it on through")
    func needsCable() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        rig.tracker.send("TESTSERIAL01 unauthorized usb:1 transport_id:44")
        try await rig.awaitAnyDevice()
        do {
            try await rig.wireless.useWireless(for: motoID)
            Issue.record("it should fail")
        } catch let error as TrailError {
            #expect(diagnosticCode(error) == "wireless_needs_cable")
        }
        #expect(rig.shell.commands.isEmpty)
    }

    @Test("An unknown device is device_not_found")
    func unknownDevice() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        do {
            try await rig.wireless.useWireless(for: motoID)
            Issue.record("it should fail")
        } catch let error as TrailError {
            #expect(error.code == .deviceNotFound)
        }
    }

    @Test("A phone that does not take the setting is wireless_enable_failed")
    func settingNotTaken() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        rig.tracker.send(usbLine)
        try await rig.awaitUSB()
        rig.shell.state.withLock { $0.takesPut = false }
        do {
            try await rig.wireless.useWireless(for: motoID)
            Issue.record("it should fail")
        } catch let error as TrailError {
            #expect(diagnosticCode(error) == "wireless_enable_failed")
        }
    }

    @Test("No route and no announcement: wireless_route_timeout")
    func routeTimeout() async throws {
        let rig = Rig(timing: makeTiming(route: 150_000_000))
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        rig.tracker.send(usbLine)
        try await rig.awaitUSB()
        do {
            try await rig.wireless.useWireless(for: motoID)
            Issue.record("it should fail")
        } catch let error as TrailError {
            #expect(error.code == .deviceNotReady)
            #expect(diagnosticCode(error) == "wireless_route_timeout")
        }
    }

    @Test("The phone announces itself but macOS refuses the connection: adb_local_network_denied")
    func routeBlockedByLocalNetwork() async throws {
        let rig = Rig(timing: makeTiming(route: 150_000_000))
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        rig.tracker.send(usbLine)
        try await rig.awaitUSB()
        rig.adb.setServices([connectService()])
        rig.adb.update { $0.connectResult = .success(.failed(reason: "failed to connect: No route to host")) }
        do {
            try await rig.wireless.useWireless(for: motoID)
            Issue.record("it should fail")
        } catch let error as TrailError {
            #expect(diagnosticCode(error) == "adb_local_network_denied")
        }
        #expect(rig.adb.connects.map(\.description) == [wifiAddress])
    }

    // MARK: Reconnect

    @Test("A route at an IP:port that disappears gets one host:connect to that address")
    func reconnectsToTheLastAddress() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        await rig.wireless.startReconnectWatch()
        rig.tracker.send(usbLine + "\n" + wifiLine)
        try await rig.awaitNetwork()
        // Let the watch see the route before it goes.
        try await Task.sleep(for: .milliseconds(50))
        rig.tracker.send(usbLine)

        try await eventually { rig.adb.connects.count == 1 }
        #expect(rig.adb.connects.map(\.description) == [wifiAddress])
    }

    @Test("A disconnect the user asked for is not undone")
    func disconnectIsNotUndone() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        await rig.wireless.startReconnectWatch()
        rig.tracker.send(usbLine + "\n" + wifiLine)
        try await rig.awaitNetwork()
        try await Task.sleep(for: .milliseconds(50))

        try await rig.wireless.disconnect(address: wifiAddress)
        rig.tracker.send(usbLine)
        try await Task.sleep(for: .milliseconds(150))
        #expect(rig.adb.connects.isEmpty)
    }

    @Test("A route found through mDNS is left to adb's own auto-connect")
    func mdnsRouteIsNotReconnected() async throws {
        let rig = Rig()
        await rig.startPresence()
        defer { Task { await rig.stop() } }
        await rig.wireless.startReconnectWatch()
        let mdnsLine = "adb-TESTSERIAL01-aBcDeF._adb-tls-connect._tcp device model:moto_g54_5G transport_id:47"
        rig.tracker.send(usbLine + "\n" + mdnsLine)
        try await rig.awaitNetwork()
        try await Task.sleep(for: .milliseconds(50))
        rig.tracker.send(usbLine)
        try await Task.sleep(for: .milliseconds(150))
        #expect(rig.adb.connects.isEmpty)
    }
}

private extension Rig {
    /// Waits until the presence shows a device `matches` picks.
    func awaitDevice(_ matches: @Sendable (AndroidPhysicalDeviceObservation) -> Bool) async throws {
        for await snapshot in await presence.updates() where snapshot.devices.contains(where: matches) { return }
        throw CancellationError()
    }

    func awaitUSB() async throws {
        try await awaitDevice { device in device.routes.contains { $0.transport == .usb && $0.state == .device } }
    }

    func awaitNetwork() async throws {
        try await awaitDevice { device in device.routes.contains { $0.transport == .network && $0.state == .device } }
    }

    func awaitAnyDevice() async throws {
        try await awaitDevice { _ in true }
    }
}


// MARK: - mDNS mismatch (adb server without Local Network)

@Suite("Android wireless mDNS mismatch", .serialized, .timeLimit(.minutes(1)))
struct AndroidWirelessMismatchTests {
    private static let announced = "adb-TESTSERIAL01-aBcDeF"

    private func rig(grace: UInt64 = 40_000_000, route: UInt64 = 2_000_000_000) async throws -> Rig {
        let base = makeTiming(route: route)
        let rig = Rig(timing: AndroidWirelessPairing.Timing(
            scanNanoseconds: base.scanNanoseconds,
            pairNanoseconds: base.pairNanoseconds,
            routeNanoseconds: base.routeNanoseconds,
            wirelessRouteNanoseconds: base.wirelessRouteNanoseconds,
            toggleNanoseconds: base.toggleNanoseconds,
            terminalRetentionNanoseconds: base.terminalRetentionNanoseconds,
            mdnsPollNanoseconds: base.mdnsPollNanoseconds,
            mismatchGraceNanoseconds: grace
        ))
        await rig.startPresence()
        await rig.wireless.startReconnectWatch()
        while rig.browser.subscriptions == 0 { try await Task.sleep(for: .milliseconds(2)) }
        return rig
    }

    private func evidence(_ rig: Rig, becomes expected: AndroidLocalNetworkEvidence) async throws {
        var current = await rig.wireless.localNetworkEvidence()
        while current != expected {
            try await Task.sleep(for: .milliseconds(5))
            current = await rig.wireless.localNetworkEvidence()
        }
    }

    @Test("Announced past the grace, no network route, absent from adb's mDNS: denied")
    func mismatchIsDenied() async throws {
        let rig = try await rig()
        defer { Task { await rig.stop() } }
        rig.browser.announce([Self.announced])
        try await evidence(rig, becomes: .denied(Date(timeIntervalSince1970: 1_800_000_000)))
    }

    @Test("Turning Wi-Fi on announces the phone before adb connects: no denial while Trail is at it")
    func noDenialWhileSwitching() async throws {
        let rig = try await rig()
        defer { Task { await rig.stop() } }
        rig.tracker.send(usbLine)
        try await rig.awaitUSB()
        rig.shell.state.withLock {
            $0.onPut = { _, value in if value == "1" { rig.browser.announce([Self.announced]) } }
        }
        let switching = Task { try await rig.wireless.useWireless(for: motoID) }
        // Well past the grace, still no route: the switch is still waiting for adb.
        try await Task.sleep(for: .milliseconds(200))
        #expect(await rig.wireless.localNetworkEvidence() == .none)
        rig.tracker.send(usbLine + "\n" + wifiLine)
        try await switching.value
        try await evidence(rig, becomes: .reachable)
    }

    @Test("Turning Wi-Fi on, the phone announces itself but adb never sees it: adb_local_network_denied")
    func switchTimesOutAnnouncedButInvisible() async throws {
        let rig = try await rig(route: 150_000_000)
        defer { Task { await rig.stop() } }
        rig.tracker.send(usbLine)
        try await rig.awaitUSB()
        rig.shell.state.withLock {
            $0.onPut = { _, value in if value == "1" { rig.browser.announce([Self.announced]) } }
        }
        do {
            try await rig.wireless.useWireless(for: motoID)
            Issue.record("it should fail")
        } catch let error as TrailError {
            #expect(error.code == .deviceNotReady)
            #expect(diagnosticCode(error) == "adb_local_network_denied")
        }
        if case .denied = await rig.wireless.localNetworkEvidence() {} else {
            Issue.record("the Doctor should see the denial too")
        }
    }

    @Test("No Bonjour browse until the user's Wi-Fi gesture; the gesture starts it")
    func browseWaitsForTheLocalNetworkIntent() async throws {
        let rig = Rig(localNetworkGranted: false)
        defer { Task { await rig.stop() } }
        await rig.startPresence()
        await rig.wireless.startReconnectWatch()
        try await Task.sleep(for: .milliseconds(150))
        #expect(rig.browser.subscriptions == 0, "no browse, so no Local Network prompt")

        rig.intent.grant()
        while rig.browser.subscriptions == 0 { try await Task.sleep(for: .milliseconds(2)) }
        #expect(rig.browser.subscriptions == 1)
    }

    @Test("Announced and present in adb's mDNS: no evidence")
    func visibleToADB() async throws {
        let rig = try await rig()
        defer { Task { await rig.stop() } }
        rig.adb.setServices([ADBMDNSService(
            instance: Self.announced, type: "_adb-tls-connect._tcp.", address: ADBHostAddress(wifiAddress)!
        )])
        rig.browser.announce([Self.announced])
        try await Task.sleep(for: .milliseconds(200))
        #expect(await rig.wireless.localNetworkEvidence() == .none)
    }

    @Test("Announced with a network route in the presence: reachable, no denial")
    func routePresent() async throws {
        let rig = try await rig()
        defer { Task { await rig.stop() } }
        rig.tracker.send(usbLine + "\n" + wifiLine)
        try await evidence(rig, becomes: .reachable)
        rig.browser.announce([Self.announced])
        try await Task.sleep(for: .milliseconds(200))
        rig.tracker.send(usbLine)
        // The route is gone and the denial never recorded: nothing stale remains once it is gone.
        try await Task.sleep(for: .milliseconds(20))
        #expect(await rig.wireless.localNetworkEvidence() != .reachable)
    }

    @Test("The announcement going away clears the evidence")
    func announcementGone() async throws {
        let rig = try await rig()
        defer { Task { await rig.stop() } }
        rig.browser.announce([Self.announced])
        try await evidence(rig, becomes: .denied(Date(timeIntervalSince1970: 1_800_000_000)))
        rig.browser.announce([])
        try await evidence(rig, becomes: .none)
    }

    @Test("A reset after restarting adb clears the denial, and checks again while the phone stays announced")
    func resetChecksAgain() async throws {
        let rig = try await rig()
        defer { Task { await rig.stop() } }
        rig.browser.announce([Self.announced])
        try await evidence(rig, becomes: .denied(Date(timeIntervalSince1970: 1_800_000_000)))
        // The restarted adb sees the phone: the evidence is gone and stays gone.
        rig.adb.setServices([ADBMDNSService(
            instance: Self.announced, type: "_adb-tls-connect._tcp.", address: ADBHostAddress(wifiAddress)!
        )])
        await rig.wireless.resetLocalNetworkEvidence()
        #expect(await rig.wireless.localNetworkEvidence() == .none)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await rig.wireless.localNetworkEvidence() == .none)
        // The restarted adb still cannot see it: the check runs again and denies again.
        rig.adb.setServices([])
        await rig.wireless.resetLocalNetworkEvidence()
        try await evidence(rig, becomes: .denied(Date(timeIntervalSince1970: 1_800_000_000)))
    }

    @Test("Within the grace period nothing is recorded")
    func withinGrace() async throws {
        let rig = try await rig(grace: 30_000_000_000)
        defer { Task { await rig.stop() } }
        rig.browser.announce([Self.announced])
        try await Task.sleep(for: .milliseconds(200))
        #expect(await rig.wireless.localNetworkEvidence() == .none)
    }
}
