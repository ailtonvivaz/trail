import Foundation
import Testing
@testable import TrailClient

@Suite("Connection-scoped Session hold")
struct SessionHoldTests {
    @Test("acquire and terminal release events preserve sequence and identity")
    func acquireAndReleaseLifecycle() async throws {
        let socket = FakeHoldSocket(inbound: [
            .text(acquiredEvent()),
            .text(releasedEvent(sequence: 2)),
        ])
        let hold = try await openHold(socket: socket)

        var events: [SessionHoldEvent] = []
        for try await event in hold.events {
            events.append(event)
        }

        #expect(events.count == 2)
        guard case let .acquired(sequence, _, session) = events[0] else {
            Issue.record("Expected session.acquired as the first event")
            return
        }
        #expect(sequence == 1)
        #expect(session.deviceID == holdDeviceID)
        guard case let .released(releaseSequence, _, deviceID, sessionID, reason) = events[1]
        else {
            Issue.record("Expected session.released as the terminal event")
            return
        }
        #expect(releaseSequence == 2)
        #expect(deviceID == holdDeviceID)
        #expect(sessionID == holdSessionID)
        #expect(reason == .clientRequest)
        #expect(await socket.isClosed())

        let messages = await socket.sentTexts()
        let acquire = try JSONDecoder().decode(AcquireMessage.self, from: Data(messages[0].utf8))
        #expect(acquire.type == "session.acquire")
        #expect(acquire.deviceID == holdDeviceID)
        #expect(acquire.clientKind == "cli")
        #expect(acquire.clientInstanceID == "cli-hold-test")

        // The terminal result is cached, so explicit cleanup remains idempotent.
        try await hold.release()
    }

    @Test("A human device selector resolves to the canonical acquired Session identity")
    func selectorResolvesToCanonicalSession() async throws {
        let socket = FakeHoldSocket(
            inbound: [.text(acquiredEvent())],
            releaseResponse: .text(releasedEvent(
                sequence: 2,
                correlationID: "__RELEASE_REQUEST_ID__"
            ))
        )
        let hold = try await openHold(socket: socket, deviceSelector: "7219")

        #expect(hold.acquiredSession.deviceID == holdDeviceID)
        let acquire = try JSONDecoder().decode(
            AcquireMessage.self,
            from: Data(try #require(await socket.sentTexts().first).utf8)
        )
        #expect(acquire.deviceID == "7219")
        try await hold.release()
    }

    @Test("explicit release sends session.release and waits for its terminal event")
    func explicitReleaseRoundTrip() async throws {
        let socket = FakeHoldSocket(
            inbound: [.text(acquiredEvent())],
            releaseResponse: .text(releasedEvent(
                sequence: 2,
                correlationID: "__RELEASE_REQUEST_ID__"
            ))
        )
        let hold = try await openHold(socket: socket)

        try await hold.release()

        let messages = await socket.sentTexts()
        #expect(messages.count == 2)
        let release = try JSONDecoder().decode(ReleaseMessage.self, from: Data(messages[1].utf8))
        #expect(release.type == "session.release")
        #expect(!release.requestID.isEmpty)
        #expect(await socket.isClosed())
    }

    @Test("out-of-order terminal event fails closed")
    func sequenceMismatchClosesConnection() async throws {
        let socket = FakeHoldSocket(inbound: [
            .text(acquiredEvent()),
            .text(releasedEvent(sequence: 3)),
        ])
        let hold = try await openHold(socket: socket)
        var iterator = hold.events.makeAsyncIterator()

        _ = try await iterator.next()
        do {
            _ = try await iterator.next()
            Issue.record("Expected a protocol mismatch")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
            #expect(error.details.contains { $0.key == "field" && $0.value == "sequence" })
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
        #expect(await socket.isClosed())
    }

    @Test("a terminal event for another Session fails closed")
    func releasedIdentityMustMatchAcquiredSession() async throws {
        let socket = FakeHoldSocket(inbound: [
            .text(acquiredEvent()),
            .text(releasedEvent(sequence: 2, sessionID: "session-other")),
        ])
        let hold = try await openHold(socket: socket)
        var iterator = hold.events.makeAsyncIterator()

        _ = try await iterator.next()
        do {
            _ = try await iterator.next()
            Issue.record("Expected a protocol mismatch")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
            #expect(error.details.contains {
                $0.key == "field" && $0.value == "released_session_id"
            })
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
        #expect(await socket.isClosed())
    }

    @Test("release response must correlate to the release request")
    func releasedCorrelationMustMatchRequest() async throws {
        let socket = FakeHoldSocket(
            inbound: [.text(acquiredEvent())],
            releaseResponse: .text(releasedEvent(
                sequence: 2,
                correlationID: "stale-release-request"
            ))
        )
        let hold = try await openHold(socket: socket)

        do {
            try await hold.release()
            Issue.record("Expected a protocol mismatch")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
            #expect(error.details.contains {
                $0.key == "field" && $0.value == "released_correlation_id"
            })
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
        #expect(await socket.isClosed())
    }

    @Test("cancelling release closes the connection and finishes the waiter")
    func cancelledReleaseFailsClosed() async throws {
        let socket = FakeHoldSocket(inbound: [.text(acquiredEvent())])
        let hold = try await openHold(socket: socket)
        let release = Task { try await hold.release() }

        await socket.waitUntilSent(count: 2)
        release.cancel()

        do {
            try await release.value
            Issue.record("Expected release cancellation")
        } catch let error as TrailClientError {
            #expect(error.code == .cancelled)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
        #expect(await socket.isClosed())
    }

    @Test("first error frame is versioned, sequenced and surfaced")
    func firstErrorIsMapped() async {
        let socket = FakeHoldSocket(inbound: [
            .text(errorEvent(sequence: 1, code: "unauthenticated")),
        ])

        do {
            _ = try await openHold(socket: socket)
            Issue.record("Expected an unauthenticated error")
        } catch let error as TrailClientError {
            #expect(error.code == .unauthenticated)
            #expect(error.correlationID == "corr-error")
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
        #expect(await socket.isClosed())
    }

    @Test("binary frames are rejected")
    func binaryFirstFrameIsRejected() async {
        let socket = FakeHoldSocket(inbound: [.binary(Data([0x01]))])

        do {
            _ = try await openHold(socket: socket)
            Issue.record("Expected a protocol mismatch")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
        #expect(await socket.isClosed())
    }
}

private let holdDeviceID = "ios-simulator:11111111-2222-3333-4444-555555555555"
private let holdSessionID = "session-hold-test"
private let holdAcquireRequestID = "request-hold-test"

private struct AcquireMessage: Decodable {
    let type: String
    let deviceID: String
    let clientKind: String
    let clientInstanceID: String

    private enum CodingKeys: String, CodingKey {
        case type
        case deviceID = "deviceId"
        case clientKind
        case clientInstanceID = "clientInstanceId"
    }
}

private struct ReleaseMessage: Decodable {
    let type: String
    let requestID: String

    private enum CodingKeys: String, CodingKey {
        case type
        case requestID = "requestId"
    }
}

private struct MessageDiscriminator: Decodable {
    let type: String
}

private actor FakeHoldSocket: SessionHoldSocket {
    private var inbound: [SessionHoldSocketMessage]
    private let releaseResponse: SessionHoldSocketMessage?
    private var receiver: CheckedContinuation<SessionHoldSocketMessage, any Error>?
    private var sendWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var sent: [String] = []
    private var closed = false

    init(
        inbound: [SessionHoldSocketMessage],
        releaseResponse: SessionHoldSocketMessage? = nil
    ) {
        self.inbound = inbound
        self.releaseResponse = releaseResponse
    }

    func send(text: String) async throws {
        guard !closed else { throw CancellationError() }
        sent.append(text)
        resumeSatisfiedSendWaiters()
        let discriminator = try JSONDecoder().decode(
            MessageDiscriminator.self,
            from: Data(text.utf8)
        )
        if discriminator.type == "session.release", let releaseResponse {
            let release = try JSONDecoder().decode(ReleaseMessage.self, from: Data(text.utf8))
            switch releaseResponse {
            case let .text(response):
                deliver(.text(response.replacingOccurrences(
                    of: "__RELEASE_REQUEST_ID__",
                    with: release.requestID
                )))
            case .binary:
                deliver(releaseResponse)
            }
        }
    }

    func receive() async throws -> SessionHoldSocketMessage {
        guard !closed else { throw CancellationError() }
        if !inbound.isEmpty { return inbound.removeFirst() }
        return try await withCheckedThrowingContinuation { continuation in
            receiver = continuation
        }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        if let receiver {
            self.receiver = nil
            receiver.resume(throwing: CancellationError())
        }
    }

    func sentTexts() -> [String] { sent }
    func isClosed() -> Bool { closed }

    func waitUntilSent(count: Int) async {
        guard sent.count < count else { return }
        await withCheckedContinuation { continuation in
            sendWaiters.append((count: count, continuation: continuation))
        }
    }

    private func deliver(_ message: SessionHoldSocketMessage) {
        if let receiver {
            self.receiver = nil
            receiver.resume(returning: message)
        } else {
            inbound.append(message)
        }
    }

    private func resumeSatisfiedSendWaiters() {
        var remaining: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in sendWaiters {
            if sent.count >= waiter.count {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        sendWaiters = remaining
    }
}

private struct FakeHoldSocketFactory: SessionHoldSocketFactory {
    let socket: FakeHoldSocket

    func connect(to endpoint: DaemonEndpoint) async throws -> any SessionHoldSocket {
        socket
    }
}

private func openHold(
    socket: FakeHoldSocket,
    deviceSelector: String = holdDeviceID
) async throws -> SessionHold {
    try await SessionHoldProtocol.open(
        endpoint: DaemonEndpoint(
            baseURL: URL(string: "http://127.0.0.1:43123")!,
            canonicalHost: "127.0.0.1:43123",
            bearerToken: "hold-token",
            daemonBootID: "daemon-hold-test",
            processID: 50,
            protocolVersion: .current
        ),
        deviceID: deviceSelector,
        clientKind: .cli,
        clientInstanceID: "cli-hold-test",
        factory: FakeHoldSocketFactory(socket: socket),
        requestID: holdAcquireRequestID
    )
}

private func acquiredEvent(deviceID: String = holdDeviceID) -> String {
    """
    {
      "version":{"major":\(TrailProtocolVersion.current.major),"minor":\(TrailProtocolVersion.current.minor)},
      "sequence":1,
      "type":"session.acquired",
      "correlationId":"\(holdAcquireRequestID)",
      "session":{
        "deviceId":"\(deviceID)",
        "sessionId":"\(holdSessionID)",
        "daemonBootId":"daemon-hold-test",
        "generation":1,
        "bootIdentity":"boot-hold-test",
        "state":"ready",
        "readiness":"ready",
        "owners":[],
        "claims":[],
        "refcount":1,
        "health":"healthy",
        "createdMonotonicNanoseconds":10,
        "staleReleaseCount":0
      }
    }
    """
}

private func releasedEvent(
    sequence: Int,
    deviceID: String = holdDeviceID,
    sessionID: String = holdSessionID,
    correlationID: String = "corr-released"
) -> String {
    """
    {
      "version":{"major":\(TrailProtocolVersion.current.major),"minor":\(TrailProtocolVersion.current.minor)},
      "sequence":\(sequence),
      "type":"session.released",
      "correlationId":"\(correlationID)",
      "deviceId":"\(deviceID)",
      "sessionId":"\(sessionID)",
      "reason":"clientRequest"
    }
    """
}

private func errorEvent(sequence: Int, code: String) -> String {
    """
    {
      "version":{"major":\(TrailProtocolVersion.current.major),"minor":\(TrailProtocolVersion.current.minor)},
      "sequence":\(sequence),
      "type":"error",
      "correlationId":"corr-error",
      "error":{
        "code":"\(code)",
        "message":"The hold failed.",
        "retryable":false,
        "correlationId":"corr-error",
        "details":[],
        "causes":[]
      }
    }
    """
}
