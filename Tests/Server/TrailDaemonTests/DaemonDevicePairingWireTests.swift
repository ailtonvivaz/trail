import Foundation
import Synchronization
import Testing
import TrailRuntime
import TrailAPITypes

@testable import TrailDaemon

@Suite("Device pairing wire and topic", .timeLimit(.minutes(1)))
struct DaemonDevicePairingWireTests {
    private static let moto = try! DeviceID(namespace: .androidDevice, nativeIdentifier: "TESTSERIAL01")

    private static func pairing(
        _ state: PhysicalDevicePairingState,
        method: PhysicalDevicePairingMethod = .qr,
        deviceID: DeviceID? = nil,
        diagnostic: SafeDiagnostic? = nil
    ) -> PhysicalDevicePairing {
        PhysicalDevicePairing(
            id: "p1", platform: .android, method: method, state: state, deviceID: deviceID,
            diagnostic: diagnostic,
            startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            expiresAt: Date(timeIntervalSince1970: 1_800_000_120)
        )
    }

    @Test("The pairing request reaches the Runtime with its code behind a redacting wrapper")
    func requestMapping() throws {
        let wire = try JSONDecoder().decode(
            Components.Schemas.PhysicalDevicePairingRequest.self,
            from: Data(#"{"platform":"android","method":"code","code":"347291","address":"10.0.0.2:40000"}"#.utf8)
        )
        let request = DaemonWireMapper.physicalDevicePairingRequest(wire)
        #expect(request.platform == .android)
        #expect(request.method == .code)
        #expect(request.address == "10.0.0.2:40000")
        #expect(request.code?.withValue { $0 } == "347291")
        #expect(!String(describing: request).contains("347291"))
    }

    @Test("An attempt maps to the wire in milliseconds, with the device and diagnostic")
    func attemptMapping() {
        let mapped = DaemonWireMapper.physicalDevicePairing(Self.pairing(
            .pairedNotConnected,
            method: .code,
            deviceID: Self.moto,
            diagnostic: PhysicalDevicePairingDiagnostic.connectionAddressNeeded.diagnostic(message: "give the address")
        ))
        #expect(mapped.id == "p1")
        #expect(mapped.platform == .android)
        #expect(mapped.method == .code)
        #expect(mapped.state == .pairedNotConnected)
        #expect(mapped.deviceId == "android-device:TESTSERIAL01")
        #expect(mapped.diagnostic?.code == "wireless_connection_address_needed")
        #expect(mapped.startedAtMilliseconds == 1_800_000_000_000)
        #expect(mapped.expiresAtMilliseconds == 1_800_000_120_000)
    }

    @Test("A disconnection by device ID targets the device, one by address the address")
    func disconnectByDeviceID() throws {
        let byDevice = try JSONDecoder().decode(
            Components.Schemas.PhysicalDeviceDisconnectionRequest.self,
            from: Data(#"{"platform":"android","deviceId":"android-device:TESTSERIAL01"}"#.utf8)
        )
        #expect(try DaemonOpenAPIHandler.physicalDeviceDisconnectionTarget(byDevice) == .device("android-device:TESTSERIAL01"))
        let byAddress = try JSONDecoder().decode(
            Components.Schemas.PhysicalDeviceDisconnectionRequest.self,
            from: Data(#"{"platform":"android","address":"[fe80::1]:41555"}"#.utf8)
        )
        #expect(try DaemonOpenAPIHandler.physicalDeviceDisconnectionTarget(byAddress) == .address("[fe80::1]:41555"))
    }

    @Test("A disconnection with both address and deviceId is invalid_argument")
    func disconnectRejectsBothFields() throws {
        let both = try JSONDecoder().decode(
            Components.Schemas.PhysicalDeviceDisconnectionRequest.self,
            from: Data(#"{"platform":"android","address":"10.0.0.2:5555","deviceId":"android-device:TESTSERIAL01"}"#.utf8)
        )
        let error = #expect(throws: TrailError.self) { try DaemonOpenAPIHandler.physicalDeviceDisconnectionTarget(both) }
        #expect(error?.code == .invalidArgument)
    }

    @Test("A disconnection with neither address nor deviceId is invalid_argument")
    func disconnectRejectsNeitherField() throws {
        let neither = try JSONDecoder().decode(
            Components.Schemas.PhysicalDeviceDisconnectionRequest.self,
            from: Data(#"{"platform":"android"}"#.utf8)
        )
        let error = #expect(throws: TrailError.self) { try DaemonOpenAPIHandler.physicalDeviceDisconnectionTarget(neither) }
        #expect(error?.code == .invalidArgument)
        #expect(error?.details.first { $0.key == "field" }?.value == "deviceId")
    }

    @Test("Every runtime state has its wire state")
    func stateMapping() {
        for state in PhysicalDevicePairingState.allCases {
            #expect(DaemonWireMapper.physicalDevicePairing(Self.pairing(state)).state.rawValue == state.rawValue)
        }
    }

    @Test("Only the ticket carries the QR payload; the list the topic shows cannot")
    func payloadOnlyInTheTicket() throws {
        let ticket = DaemonWireMapper.physicalDevicePairingTicket(
            PhysicalDevicePairingTicket(
                pairing: Self.pairing(.waitingForScan), qrPayload: "WIFI:T:ADB;S:trail-1;P:abcdef123456;;"
            ),
            correlationID: "c1",
            protocolVersion: .current
        )
        #expect(ticket.qrPayload == "WIFI:T:ADB;S:trail-1;P:abcdef123456;;")

        let list = DaemonWireMapper.physicalDevicePairings(
            [Self.pairing(.waitingForScan), Self.pairing(.failed)],
            correlationID: "observation",
            protocolVersion: .current
        )
        let json = String(decoding: try JSONEncoder().encode(list), as: UTF8.self)
        #expect(json.contains("waitingForScan"))
        for forbidden in ["qrPayload", "abcdef123456", "WIFI:", "\"code\""] {
            #expect(!json.contains(forbidden), "\(forbidden) must not be in the devicePairings value")
        }
    }

    @Test("A failed connection error keeps its diagnostic detail on the wire")
    func diagnosticDetailIsAllowlisted() {
        let error = TrailError(
            code: .deviceNotReady,
            message: "m",
            details: [.init(key: "diagnostic", value: "adb_local_network_denied")]
        )
        #expect(DaemonWireMapper.safeErrorDetails(error).map(\.value) == ["adb_local_network_denied"])
    }

    @Test("The connection reply names the device only when it is known")
    func connectionReply() {
        let known = DaemonWireMapper.physicalDeviceConnection(
            deviceID: Self.moto, correlationID: "c", protocolVersion: .current
        )
        #expect(known.deviceId == "android-device:TESTSERIAL01")
        let unknown = DaemonWireMapper.physicalDeviceConnection(
            deviceID: nil, correlationID: "c", protocolVersion: .current
        )
        #expect(unknown.deviceId == nil)
    }

    // MARK: Topic

    @Test("A global state topic")
    func descriptor() {
        let descriptor = ObservationTopicRegistry.devicePairings(
            changes: { AsyncStream { $0.finish() } },
            read: { throw TrailError(code: .internal, message: "unused") }
        )
        #expect(descriptor.name == "devicePairings")
        #expect(descriptor.topicClass == .state)
        #expect(descriptor.scope == .global)
    }

    @Test("A snapshot on subscribing, then one value per change, and nothing for a change that shows nothing new")
    func topicPushesEveryChange() async throws {
        let current = Mutex([PhysicalDevicePairing]())
        let (signals, signal) = AsyncStream<Void>.makeStream()
        let descriptor = ObservationTopicRegistry.devicePairings(
            changes: { signals },
            read: {
                DaemonWireMapper.physicalDevicePairings(
                    current.withLock { $0 }, correlationID: "observation", protocolVersion: .current
                )
            }
        )
        let feed = try await descriptor.makeFeed(
            ObservationKey(topic: "devicePairings"),
            ObservationClientIdentity(kind: "test", instanceID: "pairings")
        )
        let bodies = Bodies()
        let task = Task { try await feed.run { bodies.append($0) } }
        defer { task.cancel() }

        try await eventually { bodies.count == 1 }
        #expect(try Self.states(bodies.last) == [])

        current.withLock { $0 = [Self.pairing(.waitingForScan)] }
        signal.yield()
        try await eventually { bodies.count == 2 }
        #expect(try Self.states(bodies.last) == ["waitingForScan"])

        current.withLock { $0 = [Self.pairing(.connected, deviceID: Self.moto)] }
        signal.yield()
        try await eventually { bodies.count == 3 }
        #expect(try Self.states(bodies.last) == ["connected"])

        // A signal for a list that did not change emits nothing.
        signal.yield()
        try await Task.sleep(for: .milliseconds(200))
        #expect(bodies.count == 3)

        for body in bodies.all {
            let text = String(decoding: body, as: UTF8.self)
            #expect(!text.contains("qrPayload"))
        }
    }

    private static func states(_ body: Data?) throws -> [String] {
        let body = try #require(body)
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let pairings = try #require(object["pairings"] as? [[String: Any]])
        return pairings.compactMap { $0["state"] as? String }
    }
}

private func eventually(_ condition: @Sendable () -> Bool) async throws {
    while !condition() { try await Task.sleep(for: .milliseconds(5)) }
}

private final class Bodies: Sendable {
    private let state = Mutex([Data]())
    func append(_ body: Data) { state.withLock { $0.append(body) } }
    var count: Int { state.withLock { $0.count } }
    var last: Data? { state.withLock { $0.last } }
    var all: [Data] { state.withLock { $0 } }
}
