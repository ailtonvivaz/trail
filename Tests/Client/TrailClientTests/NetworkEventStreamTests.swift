import Foundation
import Testing
@testable import TrailClient

@Suite("TrailClient Network live events")
struct NetworkEventStreamTests {
    @Test("A device selector resolves once and active events bind to the canonical identity")
    func selectorResolvesToCanonicalDevice() async throws {
        let socket = FakeNetworkEventSocket(inbound: [
            .text(openedMessage()),
            .text(requestMessage()),
            .text(closedMessage()),
        ])
        let stream = try await openNetworkEvents(socket: socket, deviceSelector: "@started")

        #expect(stream.opened.deviceID == networkEventDeviceID)
        var iterator = stream.events.makeAsyncIterator()
        guard case .event = try #require(try await iterator.next()) else {
            Issue.record("Expected a Network event")
            return
        }
        guard case .closed = try #require(try await iterator.next()) else {
            Issue.record("Expected a terminal close")
            return
        }
        let sent = await socket.sentTexts()
        let open = try JSONDecoder().decode(OpenEnvelope.self, from: Data(sent[0].utf8))
        #expect(open.deviceID == "@started")
    }

    @Test("open preserves identity and decodes bounded traffic through terminal close")
    func openAndReceive() async throws {
        let socket = FakeNetworkEventSocket(inbound: [
            .text(openedMessage()),
            .text(requestMessage()),
            .text(closedMessage()),
        ])
        let stream = try await openNetworkEvents(socket: socket)

        #expect(stream.opened.deviceID == networkEventDeviceID)
        #expect(stream.opened.trafficID == networkEventTrafficID)
        var iterator = stream.events.makeAsyncIterator()
        guard case let .event(sequence, event) = try #require(try await iterator.next()) else {
            Issue.record("Expected a Network event")
            return
        }
        #expect(sequence == 2)
        #expect(event.kind == .request)
        #expect(event.flowID == "flow-01")
        #expect(event.method == "GET")
        guard case let .closed(closedSequence, reason) = try #require(
            try await iterator.next()
        ) else {
            Issue.record("Expected a terminal close")
            return
        }
        #expect(closedSequence == 3)
        #expect(reason == .trafficStopped)
        #expect(try await iterator.next() == nil)

        let sent = await socket.sentTexts()
        let open = try JSONDecoder().decode(OpenEnvelope.self, from: Data(sent[0].utf8))
        #expect(open.type == "network.events.open")
        #expect(open.deviceID == networkEventDeviceID)
        #expect(open.trafficID == networkEventTrafficID)
        #expect(open.clientKind == "test")
        #expect(open.clientInstanceID == "network-events-client")
    }

    @Test("explicit close sends one close request and remains idempotent")
    func closeIsIdempotent() async throws {
        let socket = FakeNetworkEventSocket(inbound: [.text(openedMessage())])
        let stream = try await openNetworkEvents(socket: socket)

        try await stream.close()
        try await stream.close()

        let sent = await socket.sentTexts()
        #expect(sent.count == 2)
        let close = try JSONDecoder().decode(CloseEnvelope.self, from: Data(sent[1].utf8))
        #expect(close.type == "network.events.close")
        #expect(!close.requestID.isEmpty)
        #expect(await socket.closeCount() == 1)
    }

    @Test("an event for another traffic fails closed")
    func trafficIdentityMismatch() async throws {
        let socket = FakeNetworkEventSocket(inbound: [
            .text(openedMessage()),
            .text(requestMessage(trafficID: "traffic-other")),
        ])
        let stream = try await openNetworkEvents(socket: socket)
        var iterator = stream.events.makeAsyncIterator()

        do {
            _ = try await iterator.next()
            Issue.record("Expected a protocol mismatch")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
            #expect(error.details.contains { $0.key == "field" && $0.value == "streamIdentity" })
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(await socket.closeCount() == 1)
    }
}

private let networkEventDeviceID = "ios-simulator:network-events"
private let networkEventTrafficID = "traffic-01"
private let networkEventRequestID = "request-network-events"

private func openNetworkEvents(
    socket: FakeNetworkEventSocket,
    deviceSelector: String = networkEventDeviceID
) async throws -> NetworkEventStream {
    try await NetworkEventStreamProtocol.open(
        endpoint: DaemonEndpoint(
            baseURL: URL(string: "http://127.0.0.1:19420")!,
            canonicalHost: "127.0.0.1",
            bearerToken: "token",
            daemonBootID: "boot-network-events",
            processID: 42,
            protocolVersion: .init(major: 0, minor: 1)
        ),
        deviceID: deviceSelector,
        trafficID: networkEventTrafficID,
        clientKind: .test,
        clientInstanceID: "network-events-client",
        factory: FakeNetworkEventSocketFactory(socket: socket),
        requestID: networkEventRequestID
    )
}

private actor FakeNetworkEventSocket: NetworkEventSocket {
    private var inbound: [NetworkEventSocketMessage]
    private var sent: [String] = []
    private var closed = false
    private var closes = 0
    private var receiver: CheckedContinuation<NetworkEventSocketMessage, any Error>?

    init(inbound: [NetworkEventSocketMessage]) {
        self.inbound = inbound
    }

    func send(text: String) async throws {
        guard !closed else { throw CancellationError() }
        sent.append(text)
    }

    func receive() async throws -> NetworkEventSocketMessage {
        guard !closed else { throw CancellationError() }
        if !inbound.isEmpty { return inbound.removeFirst() }
        return try await withCheckedThrowingContinuation { continuation in
            receiver = continuation
        }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        closes += 1
        if let receiver {
            self.receiver = nil
            receiver.resume(throwing: CancellationError())
        }
    }

    func sentTexts() -> [String] { sent }
    func closeCount() -> Int { closes }
}

private struct FakeNetworkEventSocketFactory: NetworkEventSocketFactory {
    let socket: FakeNetworkEventSocket

    func connect(to _: DaemonEndpoint) async throws -> any NetworkEventSocket { socket }
}

private struct OpenEnvelope: Decodable {
    let type: String
    let deviceID: String
    let trafficID: String
    let clientKind: String
    let clientInstanceID: String

    private enum CodingKeys: String, CodingKey {
        case type
        case deviceID = "deviceId"
        case trafficID = "trafficId"
        case clientKind
        case clientInstanceID = "clientInstanceId"
    }
}

private struct CloseEnvelope: Decodable {
    let type: String
    let requestID: String

    private enum CodingKeys: String, CodingKey {
        case type
        case requestID = "requestId"
    }
}

private func openedMessage() -> String {
    """
    {"type":"network.events.opened","version":{"major":0,"minor":1},"sequence":1,\
    "correlationId":"\(networkEventRequestID)","streamId":"network-stream-01",\
    "deviceId":"\(networkEventDeviceID)","sessionId":"network-session-01",\
    "generation":1,"trafficId":"\(networkEventTrafficID)"}
    """
}

private func requestMessage(trafficID: String = networkEventTrafficID) -> String {
    """
    {"type":"network.events.event","version":{"major":0,"minor":1},"sequence":2,\
    "correlationId":"event-01","streamId":"network-stream-01",\
    "deviceId":"\(networkEventDeviceID)","trafficId":"\(trafficID)",\
    "event":{"kind":"request","flowId":"flow-01","observedAt":"2026-08-02T12:00:00Z",\
    "method":"GET","url":"https://example.test/api","headers":{}}}
    """
}

private func closedMessage() -> String {
    """
    {"type":"network.events.closed","version":{"major":0,"minor":1},"sequence":3,\
    "correlationId":"terminal-01","streamId":"network-stream-01",\
    "deviceId":"\(networkEventDeviceID)","trafficId":"\(networkEventTrafficID)",\
    "reason":"trafficStopped"}
    """
}
