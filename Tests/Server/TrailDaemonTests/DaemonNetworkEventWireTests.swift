import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
@testable import TrailDaemon

@Suite("Daemon Network event WebSocket wire")
struct DaemonNetworkEventWireTests {
    private struct Envelope: Decodable {
        struct Version: Decodable {
            let major: UInt16
            let minor: UInt16
        }

        struct ErrorPayload: Decodable {
            let code: String
            let message: String
            let retryable: Bool
        }

        let version: Version
        let sequence: Int
        let type: String
        let correlationId: String
        let streamId: String?
        let deviceId: String?
        let sessionId: String?
        let generation: UInt64?
        let trafficId: String?
        let reason: String?
        let event: NetworkEvent?
        let error: ErrorPayload?
    }

    @Test("open, event, and close are ordered and share one owned Runtime Session")
    func lifecycleAndEvent() async throws {
        let fixture = try Self.makeFixture(suffix: "lifecycle")
        try await fixture.broker.activate(
            deviceID: fixture.device.deviceID,
            trafficID: "traffic-lifecycle"
        )
        let wire = try Self.makeWire(application: fixture.application, connectionID: "network-lifecycle")

        let openedResponse = try #require(try await wire.receiveText(Self.openText(
            deviceID: DeviceCatalog.automaticSelector,
            trafficID: "traffic-lifecycle",
            requestID: "request-open"
        )))
        let opened = try Self.envelope(openedResponse)
        #expect(!openedResponse.terminal)
        #expect(opened.type == "network.events.opened")
        #expect(opened.sequence == 1)
        #expect(opened.correlationId == "request-open")
        #expect(opened.deviceId == fixture.device.deviceID.rawValue)
        #expect(opened.trafficId == "traffic-lifecycle")
        #expect(opened.streamId != nil)
        #expect(opened.sessionId != nil)
        #expect(opened.generation != nil)

        let owned = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(owned.refcount == 1)
        #expect(owned.owners.count == 1)

        let event = try Self.event(flowID: "flow-lifecycle")
        try await fixture.broker.publish(
            event,
            deviceID: fixture.device.deviceID,
            trafficID: "traffic-lifecycle"
        )
        let eventResponse = try #require(try await wire.nextEvent())
        let delivered = try Self.envelope(eventResponse)
        #expect(!eventResponse.terminal)
        #expect(delivered.type == "network.events.event")
        #expect(delivered.sequence == 2)
        #expect(delivered.streamId == opened.streamId)
        #expect(delivered.event == event)

        let closeResponse = try #require(try await wire.receiveText(
            Self.closeText(requestID: "request-close")
        ))
        let closed = try Self.envelope(closeResponse)
        #expect(closeResponse.terminal)
        #expect(closed.type == "network.events.closed")
        #expect(closed.sequence == 3)
        #expect(closed.correlationId == "request-close")
        #expect(closed.streamId == opened.streamId)
        #expect(closed.reason == NetworkEventStreamCloseReason.clientRequest.rawValue)

        let released = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(released.refcount == 0)
        #expect(released.owners.isEmpty)
        #expect(try await wire.nextEvent() == nil)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("protocol error after open carries stream identity and releases its lease")
    func postOpenErrorReleasesLease() async throws {
        let fixture = try Self.makeFixture(suffix: "post-open-error")
        try await fixture.broker.activate(
            deviceID: fixture.device.deviceID,
            trafficID: "traffic-error"
        )
        let wire = try Self.makeWire(application: fixture.application, connectionID: "network-error")
        let opened = try Self.envelope(try #require(try await wire.receiveText(Self.openText(
            deviceID: fixture.device.deviceID.rawValue,
            trafficID: "traffic-error",
            requestID: "request-open"
        ))))

        let response = try #require(try await wire.receiveText(
            #"{"type":"network.events.unknown","requestId":"invalid"}"#
        ))
        let failure = try Self.envelope(response)
        #expect(response.terminal)
        #expect(failure.type == "network.events.error")
        #expect(failure.sequence == 2)
        #expect(failure.streamId == opened.streamId)
        #expect(failure.deviceId == fixture.device.deviceID.rawValue)
        #expect(failure.trafficId == "traffic-error")
        #expect(failure.error?.code == TrailErrorCode.invalidArgument.rawValue)

        let released = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(released.refcount == 0)
        #expect(released.owners.isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("error before open does not invent stream identity or acquire a Session")
    func preOpenErrorHasNoIdentity() async throws {
        let fixture = try Self.makeFixture(suffix: "pre-open-error")
        let wire = try Self.makeWire(application: fixture.application, connectionID: "network-pre-error")

        let response = try #require(try await wire.receiveText(
            #"{"type":"network.events.close","requestId":"too-early"}"#
        ))
        let failure = try Self.envelope(response)
        #expect(response.terminal)
        #expect(failure.type == "network.events.error")
        #expect(failure.sequence == 1)
        #expect(failure.streamId == nil)
        #expect(failure.deviceId == nil)
        #expect(failure.trafficId == nil)
        #expect(failure.error?.code == TrailErrorCode.invalidArgument.rawValue)
        #expect(try await fixture.application.sessionSnapshots().isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("transport disconnect closes the subscription and Runtime lease exactly once")
    func disconnectReleasesLease() async throws {
        let fixture = try Self.makeFixture(suffix: "disconnect")
        try await fixture.broker.activate(
            deviceID: fixture.device.deviceID,
            trafficID: "traffic-disconnect"
        )
        let wire = try Self.makeWire(application: fixture.application, connectionID: "network-disconnect")
        _ = try #require(try await wire.receiveText(Self.openText(
            deviceID: fixture.device.deviceID.rawValue,
            trafficID: "traffic-disconnect",
            requestID: "request-open"
        )))

        await wire.disconnect()
        await wire.disconnect()

        let released = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(released.refcount == 0)
        #expect(released.owners.isEmpty)
        #expect(try await wire.nextEvent() == nil)
        _ = await (await fixture.application.beginShutdown()).value
        let events = await fixture.adapter.recordedEvents()
        #expect(events.filter { $0.stage == .shutdown }.count == 1)
    }

    private struct Fixture: Sendable {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let broker: NetworkEventBroker
        let application: DaemonApplication
    }

    private static func makeFixture(suffix: String) throws -> Fixture {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "network-\(suffix)"),
            platform: .iOS,
            environment: .simulator,
            name: "Network iPhone",
            runtime: "iOS Test",
            observedState: .started,
            bootIdentity: "network-boot-\(suffix)",
            observedMonotonicNanoseconds: 1
        )
        let adapter = FakeSessionAdapter(devices: [device])
        let runtimeService = try DaemonRuntimeService(
            daemonBootID: "daemon-network-\(suffix)",
            adapters: [adapter],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator()
        )
        let broker = NetworkEventBroker()
        return Fixture(
            device: device,
            adapter: adapter,
            broker: broker,
            application: DaemonApplication(
                runtimeService: runtimeService,
                networkEventBroker: broker
            )
        )
    }

    private static func makeWire(
        application: DaemonApplication,
        connectionID: String
    ) throws -> DaemonNetworkEventWireSession {
        try DaemonNetworkEventWireSession(
            application: application,
            connectionID: connectionID,
            selectedVersion: .current,
            maximumMessageBytes: 1_024 * 1_024,
            logger: TrailLogger(.daemon, "tests")
        )
    }

    private static func openText(
        deviceID: String,
        trafficID: String,
        requestID: String
    ) -> String {
        #"{"type":"network.events.open","requestId":"\#(requestID)","deviceId":"\#(deviceID)","trafficId":"\#(trafficID)","clientKind":"test","clientInstanceId":"network-wire-tests"}"#
    }

    private static func closeText(requestID: String) -> String {
        #"{"type":"network.events.close","requestId":"\#(requestID)"}"#
    }

    private static func envelope(_ response: DaemonNetworkEventWireResponse) throws -> Envelope {
        try JSONDecoder().decode(Envelope.self, from: Data(response.text.utf8))
    }

    private static func event(flowID: String) throws -> NetworkEvent {
        try .response(
            flowID: flowID,
            observedAt: "2026-08-02T12:00:00Z",
            monotonicNanoseconds: 42,
            status: 200,
            statusText: "OK",
            headers: ["content-type": ["application/json"]]
        )
    }
}
