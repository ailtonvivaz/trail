import Foundation
import Testing
import TrailAPITypes

@testable import TrailClient

@Suite("Client device pairing mapping")
struct TrailClientDevicePairingMappingTests {
    private static let metadata = Components.Schemas.ResponseMetadata(
        protocolVersion: .init(major: 0, minor: 1), correlationId: "c1"
    )

    private static func wirePairing(
        state: Components.Schemas.PhysicalDevicePairingState = .waitingForScan,
        deviceId: String? = nil,
        diagnostic: Components.Schemas.SafeDiagnostic? = nil
    ) -> Components.Schemas.PhysicalDevicePairing {
        .init(
            id: "p1", platform: .android, method: .qr, state: state, deviceId: deviceId, diagnostic: diagnostic,
            startedAtMilliseconds: 1_800_000_000_000, expiresAtMilliseconds: 1_800_000_120_000
        )
    }

    @Test("An attempt maps with its dates, device and diagnostic")
    func mapsAttempt() throws {
        let pairing = try GeneratedModelMapper.physicalDevicePairing(Self.wirePairing(
            state: .failed,
            deviceId: "android-device:TESTSERIAL01",
            diagnostic: .init(code: "pairing_rejected", message: "refused", fields: nil)
        ))
        #expect(pairing.state == .failed)
        #expect(pairing.state.isTerminal)
        #expect(pairing.platform == .android)
        #expect(pairing.method == .qr)
        #expect(pairing.deviceID == "android-device:TESTSERIAL01")
        #expect(pairing.diagnostic?.code == "pairing_rejected")
        #expect(pairing.startedAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(pairing.expiresAt.timeIntervalSince(pairing.startedAt) == 120)
    }

    @Test("An empty id or device id is invalid output")
    func rejectsInvalid() {
        #expect(throws: TrailClientError.self) {
            _ = try GeneratedModelMapper.physicalDevicePairing(.init(
                id: "", platform: .android, method: .qr, state: .failed,
                startedAtMilliseconds: 0, expiresAtMilliseconds: 0
            ))
        }
        #expect(throws: TrailClientError.self) {
            _ = try GeneratedModelMapper.physicalDevicePairing(Self.wirePairing(deviceId: ""))
        }
    }

    @Test("A ticket keeps the QR payload, prints without it and is not Codable")
    func ticketHidesThePayload() throws {
        let ticket = try GeneratedModelMapper.physicalDevicePairingTicket(.init(
            pairing: Self.wirePairing(), qrPayload: "WIFI:T:ADB;S:trail-1;P:abcdef123456;;", metadata: Self.metadata
        ))
        #expect(ticket.qrPayload == "WIFI:T:ADB;S:trail-1;P:abcdef123456;;")
        #expect(!String(describing: ticket).contains("abcdef123456"))
        #expect(!String(reflecting: ticket).contains("abcdef123456"))
        #expect(!((ticket as Any) is any Encodable))
        #expect(throws: TrailClientError.self) {
            _ = try GeneratedModelMapper.physicalDevicePairingTicket(.init(
                pairing: Self.wirePairing(), qrPayload: "", metadata: Self.metadata
            ))
        }
    }

    @Test("The topic value decodes the list the daemon pushes")
    func decodesTopicValue() throws {
        let json = """
        {"pairings":[{"id":"p1","platform":"android","method":"code","state":"pairedNotConnected",\
        "deviceId":"android-device:TESTSERIAL01","startedAtMilliseconds":1800000000000,\
        "expiresAtMilliseconds":1800000120000}],\
        "metadata":{"protocolVersion":{"major":0,"minor":1},"correlationId":"observation"}}
        """
        let topic = TrailObservationTopic<PhysicalDevicePairingList>.devicePairings
        #expect(topic.name == "devicePairings")
        #expect(topic.deviceID == nil)
        let list = try topic.decode(Data(#"{"value":\#(json)}"#.utf8), .value)
        #expect(list.pairings.map(\.state) == [.pairedNotConnected])
        #expect(list.pairings.first?.deviceID == "android-device:TESTSERIAL01")
    }

    @Test("A connection result names the device only when the daemon did")
    func mapsConnection() throws {
        #expect(try GeneratedModelMapper.physicalDeviceConnection(.init(metadata: Self.metadata)).deviceID == nil)
        #expect(
            try GeneratedModelMapper.physicalDeviceConnection(
                .init(deviceId: "android-device:TESTSERIAL01", metadata: Self.metadata)
            ).deviceID == "android-device:TESTSERIAL01"
        )
        #expect(throws: TrailClientError.self) {
            _ = try GeneratedModelMapper.physicalDeviceConnection(.init(deviceId: "", metadata: Self.metadata))
        }
    }
}

@Suite("Client Wi-Fi disconnection wire")
struct TrailClientDeviceDisconnectionWireTests {
    @Test("Disconnecting a device's Wi-Fi sends its device ID and no address")
    func disconnectDeviceWifiSendsDeviceID() async throws {
        let api = DisconnectionAPIStub()
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let result = try await wire.disconnectDeviceWifi(deviceID: "android-device:TESTSERIAL01")

        let input = try #require(await api.recordedInput())
        let body: Components.Schemas.PhysicalDeviceDisconnectionRequest = switch input.body {
        case let .json(body): body
        }
        #expect(body.platform == .android)
        #expect(body.deviceId == "android-device:TESTSERIAL01")
        #expect(body.address == nil)
        #expect(result.deviceID == "android-device:TESTSERIAL01")
    }
}

private actor DisconnectionAPIStub: APIProtocol {
    private var input: Operations.DisconnectPhysicalDevice.Input?

    func disconnectPhysicalDevice(
        _ input: Operations.DisconnectPhysicalDevice.Input
    ) async throws -> Operations.DisconnectPhysicalDevice.Output {
        self.input = input
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(.init(
                deviceId: "android-device:TESTSERIAL01",
                metadata: .init(
                    protocolVersion: .init(
                        major: Int(TrailProtocolVersion.current.major),
                        minor: Int(TrailProtocolVersion.current.minor)
                    ),
                    correlationId: "corr-disconnect"
                )
            ))
        ))
    }

    func recordedInput() -> Operations.DisconnectPhysicalDevice.Input? { input }

    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        _ = input
        throw UnexpectedDisconnectionAPICall()
    }

    func listDevices(_ input: Operations.ListDevices.Input) async throws -> Operations.ListDevices.Output {
        _ = input
        throw UnexpectedDisconnectionAPICall()
    }

    func listSessions(_ input: Operations.ListSessions.Input) async throws -> Operations.ListSessions.Output {
        _ = input
        throw UnexpectedDisconnectionAPICall()
    }

    func probeSession(_ input: Operations.ProbeSession.Input) async throws -> Operations.ProbeSession.Output {
        _ = input
        throw UnexpectedDisconnectionAPICall()
    }

    func getScreenInfo(_ input: Operations.GetScreenInfo.Input) async throws -> Operations.GetScreenInfo.Output {
        _ = input
        throw UnexpectedDisconnectionAPICall()
    }

    func captureScreenImage(
        _ input: Operations.CaptureScreenImage.Input
    ) async throws -> Operations.CaptureScreenImage.Output {
        _ = input
        throw UnexpectedDisconnectionAPICall()
    }

    func capturePerceptionSnapshot(
        _ input: Operations.CapturePerceptionSnapshot.Input
    ) async throws -> Operations.CapturePerceptionSnapshot.Output {
        _ = input
        throw UnexpectedDisconnectionAPICall()
    }

    func performInputAction(
        _ input: Operations.PerformInputAction.Input
    ) async throws -> Operations.PerformInputAction.Output {
        _ = input
        throw UnexpectedDisconnectionAPICall()
    }

    func waitForSynchronization(
        _ input: Operations.WaitForSynchronization.Input
    ) async throws -> Operations.WaitForSynchronization.Output {
        _ = input
        throw UnexpectedDisconnectionAPICall()
    }

    func shutdownDaemon(
        _ input: Operations.ShutdownDaemon.Input
    ) async throws -> Operations.ShutdownDaemon.Output {
        _ = input
        throw UnexpectedDisconnectionAPICall()
    }
}

private struct UnexpectedDisconnectionAPICall: Error {}
