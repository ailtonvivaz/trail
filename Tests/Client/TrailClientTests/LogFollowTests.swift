import Foundation
import Testing
@testable import TrailClient

@Suite("TrailClient log follow")
struct LogFollowTests {
    @Test("A device selector resolves once to the canonical log Session identity")
    func selectorResolvesToCanonicalSession() async throws {
        let socket = SelectorLogFollowSocket()
        let follow = try await LogFollowProtocol.open(
            endpoint: DaemonEndpoint(
                baseURL: URL(string: "http://127.0.0.1:19421")!,
                canonicalHost: "127.0.0.1",
                bearerToken: "token",
                daemonBootID: "boot-log-follow",
                processID: 43,
                protocolVersion: .current
            ),
            deviceID: "@started",
            scope: .device,
            applicationID: nil,
            clientKind: .test,
            clientInstanceID: "log-follow-selector",
            factory: SelectorLogFollowSocketFactory(socket: socket)
        )

        #expect(follow.opened.session.deviceID == "ios-simulator:canonical")
        var iterator = follow.events.makeAsyncIterator()
        guard case .closed = try #require(try await iterator.next()) else {
            Issue.record("Expected a terminal log event")
            return
        }
        let request = try #require(await socket.openRequest())
        #expect(request.deviceID == "@started")
    }
}

private actor SelectorLogFollowSocket: LogFollowSocket {
    private var inbound: [LogFollowSocketMessage] = []
    private var sent: [String] = []
    private var closed = false

    func send(text: String) async throws {
        sent.append(text)
        guard sent.count == 1 else { return }
        let request = try JSONDecoder().decode(LogFollowOpenEnvelope.self, from: Data(text.utf8))
        let version = "\(TrailProtocolVersion.current.major),\"minor\":\(TrailProtocolVersion.current.minor)"
        inbound = [
            .text("""
            {"version":{"major":\(version)},"sequence":1,"type":"logs.opened",\
            "correlationId":"\(request.requestID)","session":{\
            "deviceId":"ios-simulator:canonical","sessionId":"session-log-follow",\
            "daemonBootId":"boot-log-follow","generation":1,"bootIdentity":"boot-device",\
            "state":"ready","readiness":"ready","owners":[],"claims":[],"refcount":1,\
            "health":"healthy","createdMonotonicNanoseconds":10,"staleReleaseCount":0},\
            "scope":"device"}
            """),
            .text("""
            {"version":{"major":\(version)},"sequence":2,"type":"logs.closed",\
            "correlationId":"\(request.requestID)","reason":"sourceEnded"}
            """),
        ]
    }

    func receive() async throws -> LogFollowSocketMessage {
        guard !closed, !inbound.isEmpty else { throw CancellationError() }
        return inbound.removeFirst()
    }

    func close() { closed = true }

    func openRequest() -> LogFollowOpenEnvelope? {
        guard let first = sent.first else { return nil }
        return try? JSONDecoder().decode(LogFollowOpenEnvelope.self, from: Data(first.utf8))
    }
}

private struct SelectorLogFollowSocketFactory: LogFollowSocketFactory {
    let socket: SelectorLogFollowSocket
    func connect(to _: DaemonEndpoint) async throws -> any LogFollowSocket { socket }
}

private struct LogFollowOpenEnvelope: Decodable, Sendable {
    let requestID: String
    let deviceID: String

    private enum CodingKeys: String, CodingKey {
        case requestID = "requestId"
        case deviceID = "deviceId"
    }
}
