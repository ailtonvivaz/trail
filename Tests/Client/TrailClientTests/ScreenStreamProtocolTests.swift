import Foundation
import Testing
import TrailCoreAPI
@testable import TrailClient

@Suite("TrailClient screen stream connection")
struct ScreenStreamProtocolTests {
    @Test("HEVC chunks in AVCC framing pass media validation")
    func hevcMediaEvents() async throws {
        let socket = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [
                .message(.binary(try streamFrame(kind: .configuration, sequence: 1, codec: .hevc))),
                .message(.binary(try streamFrame(kind: .keyframe, sequence: 2, codec: .hevc))),
                .message(.binary(try streamFrame(kind: .delta, sequence: 3, codec: .hevc))),
            ]
        )
        let factory = FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        let stream = try await openStream(factory: factory)
        var iterator = stream.events.makeAsyncIterator()
        guard case .opened = try #require(try await iterator.next()) else {
            Issue.record("Expected opened")
            return
        }
        for expected in [ScreenStreamChunkKind.configuration, .keyframe] {
            guard case let .chunk(chunk) = try #require(try await iterator.next()) else {
                Issue.record("Expected an HEVC chunk")
                return
            }
            #expect(chunk.codec == .hevc)
            #expect(chunk.kind == expected)
        }
    }

    @Test("open sends stable identity and publishes media readiness without another payload queue")
    func openAndMediaEvents() async throws {
        let configuration = try streamFrame(kind: .configuration, sequence: 1)
        let keyframe = try streamFrame(kind: .keyframe, sequence: 2)
        let statistics = try textEvent(
            sequence: 2,
            type: "stream.statistics",
            correlationID: "stats",
            statistics: sampleStatistics()
        )
        let closed = try textEvent(
            sequence: 3,
            type: "stream.closed",
            correlationID: "terminal",
            reason: "invalidated"
        )
        let socket = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [
                .message(.binary(configuration)),
                .message(.binary(keyframe)),
                .message(.text(statistics)),
                .message(.text(closed)),
            ]
        )
        let factory = FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        let stream = try await openStream(factory: factory)
        #expect(await socket.receiveCount() == 1)
        var iterator = stream.events.makeAsyncIterator()

        guard case let .opened(opened) = try #require(try await iterator.next()) else {
            Issue.record("Expected opened")
            return
        }
        #expect(await socket.receiveCount() == 1)
        guard case let .chunk(config) = try #require(try await iterator.next()) else {
            Issue.record("Expected configuration")
            return
        }
        guard case let .chunk(key) = try #require(try await iterator.next()) else {
            Issue.record("Expected keyframe")
            return
        }
        guard case let .ready(ready) = try #require(try await iterator.next()) else {
            Issue.record("Expected ready")
            return
        }
        guard case let .statistics(observedStatistics) = try #require(
            try await iterator.next()
        ) else {
            Issue.record("Expected statistics")
            return
        }
        guard case let .closed(observedClosed) = try #require(try await iterator.next()) else {
            Issue.record("Expected closed")
            return
        }

        #expect(opened == stream.opened)
        #expect(!opened.reconnected)
        #expect(config.kind == .configuration)
        #expect(key.kind == .keyframe)
        #expect(ready.epoch == key.epoch)
        #expect(ready.sequence == key.sequence)
        let expectedStatistics = try sampleStatistics()
        #expect(observedStatistics == expectedStatistics)
        #expect(observedClosed.reason == .invalidated)
        #expect(try await iterator.next() == nil)

        let open = try #require(await socket.sentEnvelopes().first)
        #expect(open.type == "stream.open")
        #expect(open.deviceID == streamDeviceID)
        #expect(open.clientKind == "test")
        #expect(open.clientInstanceID == "stream-client-test")
    }

    @Test("A human device selector resolves once and reconnects with the canonical identity")
    func selectorResolvesBeforeReconnect() async throws {
        let first = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [.failure(retryableDisconnect())]
        )
        let second = FakeScreenStreamSocket(identity: .second)
        let factory = FakeScreenStreamSocketFactory(actions: [.socket(first), .socket(second)])
        let stream = try await openStream(factory: factory, deviceSelector: "7219")
        var iterator = stream.events.makeAsyncIterator()

        _ = try await iterator.next()
        _ = try await iterator.next()
        guard case let .opened(reopened) = try #require(try await iterator.next()) else {
            Issue.record("Expected a canonical reconnect")
            return
        }

        #expect(stream.opened.deviceID == streamDeviceID)
        #expect(reopened.deviceID == streamDeviceID)
        #expect(try #require(await first.sentEnvelopes().first).deviceID == "7219")
        #expect(try #require(await second.sentEnvelopes().first).deviceID == streamDeviceID)
        try await stream.close()
    }

    @Test("retryable disconnect reconnects with the same public sequence")
    func reconnects() async throws {
        let first = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [.failure(retryableDisconnect())]
        )
        let second = FakeScreenStreamSocket(identity: .second)
        let factory = FakeScreenStreamSocketFactory(actions: [.socket(first), .socket(second)])
        let clock = FakeScreenStreamReconnectClock()
        let stream = try await openStream(factory: factory, clock: clock)
        var iterator = stream.events.makeAsyncIterator()

        guard case .opened = try #require(try await iterator.next()) else {
            Issue.record("Expected initial opened")
            return
        }
        guard case let .reconnecting(reconnect) = try #require(try await iterator.next()) else {
            Issue.record("Expected reconnecting")
            return
        }
        guard case let .opened(reopened) = try #require(try await iterator.next()) else {
            Issue.record("Expected reopened")
            return
        }

        #expect(reconnect.attempt == 1)
        #expect(reconnect.delayMilliseconds == 0)
        #expect(reconnect.cause == .daemonUnavailable)
        #expect(reopened.reconnected)
        #expect(reopened.streamID == StreamIdentity.second.streamID)
        #expect(await factory.connectCount() == 2)
        #expect(await clock.recordedSleeps() == [0])
        #expect(await first.closeCount() == 1)

        try await stream.close()
        #expect(await second.closeCount() == 1)
    }

    @Test("reconnect uses only 0/100/300/800ms and then terminates")
    func boundedReconnectSchedule() async throws {
        let initial = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [.failure(retryableDisconnect())]
        )
        let factory = FakeScreenStreamSocketFactory(actions: [
            .socket(initial),
            .failure(retryableDisconnect()),
            .failure(retryableDisconnect()),
            .failure(retryableDisconnect()),
            .failure(retryableDisconnect()),
        ])
        let clock = FakeScreenStreamReconnectClock()
        let stream = try await openStream(factory: factory, clock: clock)
        var iterator = stream.events.makeAsyncIterator()

        guard case .opened = try #require(try await iterator.next()) else {
            Issue.record("Expected opened")
            return
        }
        for expectedAttempt in 1 ... 4 {
            guard case let .reconnecting(event) = try #require(try await iterator.next()) else {
                Issue.record("Expected reconnect attempt \(expectedAttempt)")
                return
            }
            #expect(event.attempt == expectedAttempt)
        }

        do {
            _ = try await iterator.next()
            Issue.record("Expected reconnect exhaustion")
        } catch let error as TrailClientError {
            #expect(error.code == .daemonUnavailable)
            #expect(error.retryable)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(await clock.recordedSleeps() == [0, 100_000_000, 300_000_000, 800_000_000])
        #expect(await factory.connectCount() == 5)
    }

    @Test("reconnect never starts another socket after its three-second budget expires")
    func reconnectDeadline() async throws {
        let initial = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [.failure(retryableDisconnect())]
        )
        let factory = FakeScreenStreamSocketFactory(actions: [
            .socket(initial),
            .failure(retryableDisconnect()),
        ])
        let clock = FakeScreenStreamReconnectClock()
        let stream = try await openStream(factory: factory, clock: clock)
        var iterator = stream.events.makeAsyncIterator()
        _ = try await iterator.next()
        guard case .reconnecting = try #require(try await iterator.next()) else {
            Issue.record("Expected reconnecting")
            return
        }

        await clock.advance(nanoseconds: ScreenStreamProtocol.reconnectWindowNanoseconds + 1)
        do {
            _ = try await iterator.next()
            Issue.record("Expected the reconnect deadline to expire")
        } catch let error as TrailClientError {
            #expect(error.code == .timeout)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(await factory.connectCount() == 1)
        #expect(await initial.closeCount() == 1)
    }

    @Test("non-retryable failures are terminal and never reconnect")
    func nonRetryableFailure() async throws {
        let socket = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [.failure(TrailClientError(
                code: .protocolMismatch,
                message: "bad frame"
            ))]
        )
        let factory = FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        let stream = try await openStream(factory: factory)
        var iterator = stream.events.makeAsyncIterator()
        _ = try await iterator.next()

        do {
            _ = try await iterator.next()
            Issue.record("Expected a terminal protocol mismatch")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(await factory.connectCount() == 1)
        #expect(await socket.closeCount() == 1)
    }

    @Test("screen stream rejects events of another protocol version")
    func rejectsOtherEventVersion() async throws {
        let downgradedEvent = try textEvent(
            sequence: 2,
            type: "stream.statistics",
            correlationID: "stats",
            statistics: try sampleStatistics(),
            protocolVersion: TrailProtocolVersion(major: 0, minor: 4)
        )
        let socket = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [.message(.text(downgradedEvent))]
        )
        let stream = try await openStream(
            factory: FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        )
        var iterator = stream.events.makeAsyncIterator()
        _ = try await iterator.next()
        do {
            _ = try await iterator.next()
            Issue.record("Expected an event-version downgrade to be rejected")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
        }
    }

    @Test("media sequence regression fails closed")
    func mediaSequenceRegression() async throws {
        let socket = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [
                .message(.binary(try streamFrame(kind: .configuration, sequence: 8))),
                .message(.binary(try streamFrame(kind: .configuration, sequence: 8))),
            ]
        )
        let stream = try await openStream(
            factory: FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        )
        var iterator = stream.events.makeAsyncIterator()
        _ = try await iterator.next()
        _ = try await iterator.next()

        do {
            _ = try await iterator.next()
            Issue.record("Expected a media sequence failure")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
            #expect(error.details.contains { $0.key == "field" && $0.value == "media_sequence" })
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(await socket.closeCount() == 1)
        await expectTerminalCloseError(stream, code: .protocolMismatch)
        await expectTerminalCloseError(stream, code: .protocolMismatch)
        #expect(await socket.closeCount() == 1)
    }

    @Test("deinit performs bounded best-effort cleanup without retaining the connection")
    func deinitCleanup() async throws {
        let socket = FakeScreenStreamSocket(identity: .first)
        var stream: ScreenStream? = try await openStream(
            factory: FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        )
        weak let weakStream = stream

        stream = nil
        await socket.waitUntilClosed()

        #expect(weakStream == nil)
        #expect(await socket.closeCount() == 1)
    }

    @Test("stale media epoch and stale Session generation fail closed")
    func staleEpochAndGeneration() async throws {
        let staleEpochSocket = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [
                .message(.binary(try streamFrame(
                    kind: .configuration,
                    sequence: 1,
                    epoch: 2
                ))),
                .message(.binary(try streamFrame(
                    kind: .configuration,
                    sequence: 2,
                    epoch: 1
                ))),
            ]
        )
        let staleEpochStream = try await openStream(
            factory: FakeScreenStreamSocketFactory(actions: [.socket(staleEpochSocket)])
        )
        var epochIterator = staleEpochStream.events.makeAsyncIterator()
        _ = try await epochIterator.next()
        _ = try await epochIterator.next()
        do {
            _ = try await epochIterator.next()
            Issue.record("Expected stale epoch rejection")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
            #expect(error.details.contains { $0.value == "media_epoch" })
        }

        let staleIdentity = StreamIdentity(
            streamID: StreamIdentity.first.streamID,
            sessionID: StreamIdentity.first.sessionID,
            generation: StreamIdentity.first.generation + 1
        )
        let staleGenerationSocket = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [.message(.text(try textEvent(
                identity: staleIdentity,
                sequence: 2,
                type: "stream.statistics",
                correlationID: "stale-generation",
                statistics: try sampleStatistics()
            )))]
        )
        let staleGenerationStream = try await openStream(
            factory: FakeScreenStreamSocketFactory(actions: [.socket(staleGenerationSocket)])
        )
        var generationIterator = staleGenerationStream.events.makeAsyncIterator()
        _ = try await generationIterator.next()
        do {
            _ = try await generationIterator.next()
            Issue.record("Expected stale generation rejection")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
            #expect(error.details.contains { $0.value == "screenStream.identity" })
        }
    }

    @Test("typed daemon terminal error preserves code, retryability, correlation, and details")
    func typedTerminalError() async throws {
        let errorText = try textEvent(
            sequence: 2,
            type: "stream.error",
            correlationID: "stream-error-correlation",
            reason: "invalidated",
            errorCode: "device_changed",
            errorMessage: "The device restarted.",
            retryable: true,
            activeError: true,
            additionalFields: ["errorDetails": [["key": "reason", "value": "emulator_restarted"]]]
        )
        let socket = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [.message(.text(errorText))]
        )
        let stream = try await openStream(
            factory: FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        )
        var iterator = stream.events.makeAsyncIterator()
        _ = try await iterator.next()

        do {
            _ = try await iterator.next()
            Issue.record("Expected typed daemon error")
        } catch let error as TrailClientError {
            #expect(error.code == .deviceChanged)
            #expect(error.correlationID == "stream-error-correlation")
            #expect(error.retryable)
            #expect(error.details.map { "\($0.key)=\($0.value)" } == ["reason=emulator_restarted"])
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(await socket.closeCount() == 1)
        await expectTerminalCloseError(stream, code: .deviceChanged)
        await expectTerminalCloseError(stream, code: .deviceChanged)
        #expect(await socket.closeCount() == 1)
    }

    @Test("close is idempotent, waits for terminal acknowledgement, and closes once")
    func closeIsIdempotent() async throws {
        let socket = FakeScreenStreamSocket(identity: .first)
        let stream = try await openStream(
            factory: FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        )
        var iterator = stream.events.makeAsyncIterator()
        _ = try await iterator.next()

        try await stream.close()
        try await stream.close()

        guard case let .closed(closed) = try #require(try await iterator.next()) else {
            Issue.record("Expected the close acknowledgement")
            return
        }
        #expect(closed.reason == .clientRequest)
        #expect(try await iterator.next() == nil)
        #expect(await socket.closeCount() == 1)
        #expect(await socket.sentEnvelopes().filter { $0.type == "stream.close" }.count == 1)
    }

    @Test("media still in flight when the client closes is dropped, not a protocol error")
    func mediaInFlightDuringCloseIsDropped() async throws {
        let socket = FakeScreenStreamSocket(
            identity: .first,
            mediaBeforeCloseAcknowledgement: [
                .message(.binary(try streamFrame(kind: .configuration, sequence: 1))),
                .message(.binary(try streamFrame(kind: .keyframe, sequence: 2))),
                .message(.binary(try streamFrame(kind: .delta, sequence: 3))),
            ]
        )
        let stream = try await openStream(
            factory: FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        )
        var iterator = stream.events.makeAsyncIterator()
        guard case .opened = try #require(try await iterator.next()) else {
            Issue.record("Expected opened")
            return
        }

        try await stream.close()

        guard case let .closed(closed) = try #require(try await iterator.next()) else {
            Issue.record("Expected the close acknowledgement, not in-flight media")
            return
        }
        #expect(closed.reason == .clientRequest)
        #expect(try await iterator.next() == nil)
    }

    @Test("keyframe request is correlated on the same persistent connection")
    func requestKeyframe() async throws {
        let socket = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [
                .message(.binary(try streamFrame(kind: .configuration, sequence: 1))),
                .message(.binary(try streamFrame(kind: .keyframe, sequence: 2))),
            ]
        )
        let stream = try await openStream(
            factory: FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        )
        try await stream.requestKeyframe()
        var iterator = stream.events.makeAsyncIterator()
        _ = try await iterator.next()
        _ = try await iterator.next()
        _ = try await iterator.next()
        guard case .ready = try #require(try await iterator.next()) else {
            Issue.record("Expected readiness before consuming the control acknowledgement")
            return
        }

        try await stream.close()

        let controls = await socket.sentEnvelopes()
        #expect(controls.filter { $0.type == "stream.requestKeyframe" }.count == 1)
        #expect(controls.filter { $0.type == "stream.close" }.count == 1)
        #expect(await socket.closeCount() == 1)
    }

    @Test("A rate is sent without waiting for an answer")
    func setRate() async throws {
        let socket = FakeScreenStreamSocket(identity: .first)
        let stream = try await openStream(
            factory: FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        )
        try await stream.setRate(maximumFramesPerSecond: 1)
        try await stream.setRate(maximumFramesPerSecond: nil)
        try await stream.close()

        let controls = await socket.sentEnvelopes()
        #expect(controls.filter { $0.type == "stream.setRate" }.count == 2)
    }

    @Test("ping and pong are correlated on the same persistent connection")
    func pingPong() async throws {
        let socket = FakeScreenStreamSocket(identity: .first)
        let stream = try await openStream(
            factory: FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        )
        try await stream.ping()
        try await stream.close()

        var iterator = stream.events.makeAsyncIterator()
        guard case .opened = try #require(try await iterator.next()) else {
            Issue.record("Expected opened")
            return
        }
        guard case let .closed(closed) = try #require(try await iterator.next()) else {
            Issue.record("Expected close after the correlated pong")
            return
        }

        #expect(closed.reason == .clientRequest)
        #expect(try await iterator.next() == nil)
        let controls = await socket.sentEnvelopes()
        #expect(controls.filter { $0.type == "ping" }.count == 1)
        #expect(controls.filter { $0.type == "stream.close" }.count == 1)
        #expect(await socket.closeCount() == 1)
    }

    @Test("Cancelling a pending watch opens the next device without waiting for the first reply",
          .timeLimit(.minutes(1)))
    func switchFromPendingWatch() async throws {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/93
        let held = FakeScreenStreamSocket(identity: .first, openResponse: .pending)
        let available = FakeScreenStreamSocket(identity: .second)
        let factory = FakeScreenStreamSocketFactory(actions: [.socket(held), .socket(available)])
        let opening = Task {
            try await openStream(factory: factory, deviceSelector: "ios-device:held", watch: true)
        }
        await held.waitUntilReceiveCount(1)
        opening.cancel()
        await held.waitUntilClosed()
        try Task.checkCancellation()
        let error = await #expect(throws: TrailClientError.self) { try await opening.value }
        #expect(error?.code == .cancelled)

        let next = try await openStream(factory: factory)
        #expect(next.opened.deviceID == streamDeviceID)
        #expect(next.opened.streamID == StreamIdentity.second.streamID)
        try await next.close()
    }

    @Test("A late opening reply cannot admit a cancelled watch", .timeLimit(.minutes(1)))
    func lateWatchReply() async throws {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/93
        let held = FakeScreenStreamSocket(identity: .first, openResponse: .pending, resumesReceiverOnClose: false)
        let factory = FakeScreenStreamSocketFactory(actions: [.socket(held)])
        let opening = Task { try await openStream(factory: factory, watch: true) }
        await held.waitUntilReceiveCount(1)
        let request = try #require(await held.sentEnvelopes().first)
        opening.cancel()
        await held.waitUntilClosed()
        await held.enqueue(.message(.text(try textEvent(
            sequence: 1,
            type: "stream.opened",
            correlationID: request.requestID
        ))))
        let error = await #expect(throws: TrailClientError.self) { try await opening.value }
        #expect(error?.code == .cancelled)
        #expect(await held.closeCount() == 1)
    }

    @Test("cancelling a suspended consumer closes its socket exactly once")
    func consumerCancellation() async throws {
        let socket = FakeScreenStreamSocket(identity: .first)
        let stream = try await openStream(
            factory: FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        )
        var iterator = stream.events.makeAsyncIterator()
        _ = try await iterator.next()

        let receive = Task { try await iterator.next() }
        await socket.waitUntilReceiveCount(2)
        receive.cancel()

        do {
            _ = try await receive.value
            Issue.record("Expected consumer cancellation")
        } catch let error as TrailClientError {
            #expect(error.code == .cancelled)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(await socket.closeCount() == 1)
        await expectTerminalCloseError(stream, code: .cancelled)
        await expectTerminalCloseError(stream, code: .cancelled)
        #expect(await socket.closeCount() == 1)
    }

    @Test("a second iterator is rejected without disrupting the owner")
    func singleConsumer() async throws {
        let socket = FakeScreenStreamSocket(identity: .first)
        let stream = try await openStream(
            factory: FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        )
        var owner = stream.events.makeAsyncIterator()
        var second = stream.events.makeAsyncIterator()
        _ = try await owner.next()

        do {
            _ = try await second.next()
            Issue.record("Expected a single-consumer error")
        } catch let error as TrailClientError {
            #expect(error.code == .invalidArgument)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        try await stream.close()
        #expect(await socket.closeCount() == 1)
    }

    @Test("pre-open and admitted active errors use their exact AOT shapes")
    func exactOpeningErrorShapes() async throws {
        let preOpen = FakeScreenStreamSocket(
            identity: .first,
            openResponse: .preOpenError(unknownField: false)
        )
        do {
            _ = try await openStream(
                factory: FakeScreenStreamSocketFactory(actions: [.socket(preOpen)])
            )
            Issue.record("Expected the pre-open error")
        } catch let error as TrailClientError {
            #expect(error.code == .deviceNotReady)
            #expect(error.retryable)
        }
        #expect(await preOpen.closeCount() == 1)

        let admitted = FakeScreenStreamSocket(
            identity: .first,
            openResponse: .activeError(
                reason: "invalidated",
                errorCode: "device_changed",
                retryable: true,
                unknownField: false
            )
        )
        do {
            _ = try await openStream(
                factory: FakeScreenStreamSocketFactory(actions: [.socket(admitted)])
            )
            Issue.record("Expected the admitted active error")
        } catch let error as TrailClientError {
            #expect(error.code == .deviceChanged)
            #expect(error.retryable)
        }
        #expect(await admitted.closeCount() == 1)
    }

    @Test("AOT event decoding rejects unknown fields in opened, pre-open, and active shapes")
    func rejectsUnknownEventFields() async throws {
        for socket in [
            FakeScreenStreamSocket(identity: .first, openResponse: .openedWithUnknownField),
            FakeScreenStreamSocket(
                identity: .first,
                openResponse: .preOpenError(unknownField: true)
            ),
            FakeScreenStreamSocket(
                identity: .first,
                openResponse: .activeError(
                    reason: "invalidated",
                    errorCode: "device_changed",
                    retryable: true,
                    unknownField: true
                )
            ),
        ] {
            do {
                _ = try await openStream(
                    factory: FakeScreenStreamSocketFactory(actions: [.socket(socket)])
                )
                Issue.record("Expected the unknown field to fail closed")
            } catch let error as TrailClientError {
                #expect(error.code == .protocolMismatch)
            }
            #expect(await socket.closeCount() == 1)
        }
    }

    @Test("active phase rejects pre-open errors and incoherent active identity or reason")
    func activeErrorValidation() async throws {
        let preOpenAfterOpened = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [.message(.text(try textEvent(
                sequence: 2,
                type: "stream.error",
                correlationID: "late-pre-open",
                errorCode: "device_not_ready",
                errorMessage: "not ready",
                retryable: true
            )))]
        )
        try await expectActiveProtocolMismatch(preOpenAfterOpened)

        let wrongIdentity = StreamIdentity(
            streamID: StreamIdentity.first.streamID,
            sessionID: "another-session",
            generation: StreamIdentity.first.generation
        )
        let identityDrift = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [.message(.text(try textEvent(
                identity: wrongIdentity,
                sequence: 2,
                type: "stream.error",
                correlationID: "identity-drift",
                reason: "invalidated",
                errorCode: "device_changed",
                errorMessage: "changed",
                retryable: true,
                activeError: true
            )))]
        )
        try await expectActiveProtocolMismatch(identityDrift)

        let incoherentReason = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [.message(.text(try textEvent(
                sequence: 2,
                type: "stream.error",
                correlationID: "bad-reason",
                reason: "cancelled",
                errorCode: "device_changed",
                errorMessage: "changed",
                retryable: true,
                activeError: true
            )))]
        )
        try await expectActiveProtocolMismatch(incoherentReason)
    }

    @Test("R5 rejects unsupported media profiles")
    func unsupportedProfiles() async throws {
        // HEVC with avcc framing is a supported profile (a physical iPhone, I1-d); Annex B is not.
        for profile in [
            FakeScreenStreamSocket.OpenResponse.openedProfile(codec: "h264", format: "annexb"),
            FakeScreenStreamSocket.OpenResponse.openedProfile(codec: "hevc", format: "annexb"),
        ] {
            let socket = FakeScreenStreamSocket(identity: .first, openResponse: profile)
            do {
                _ = try await openStream(
                    factory: FakeScreenStreamSocketFactory(actions: [.socket(socket)])
                )
                Issue.record("Expected the unsupported profile to be rejected")
            } catch let error as TrailClientError {
                #expect(error.code == .protocolMismatch)
            }
        }
    }

    @Test("the stream confirms ordered pointer phases and all atomic commands")
    func interactiveInputControls() async throws {
        let socket = FakeScreenStreamSocket(
            identity: .first,
            eventProtocolVersion: TrailProtocolVersion.current
        )
        let factory = FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        let stream: ScreenStream
        do {
            stream = try await ScreenStreamProtocol.open(
                endpoint: streamEndpoint(advertising: TrailProtocolVersion.current),
                deviceID: streamDeviceID,
                clientKind: .test,
                clientInstanceID: "stream-client-test",
                socketFactory: factory,
                clock: FakeScreenStreamReconnectClock()
            )
        } catch let error as TrailClientError {
            Issue.record("Open failed details=\(error.details)")
            return
        }
        let consumer = Task {
            for try await _ in stream.events {}
        }
        let point = try NormalizedPoint(x: 0.25, y: 0.75)

        try await stream.sendPointer(ScreenPointerEvent(
            gestureID: "gesture-1",
            sequence: 1,
            phase: .began,
            point: point
        ))
        try await stream.sendPointer(ScreenPointerEvent(
            gestureID: "gesture-1",
            sequence: 2,
            phase: .ended,
            point: point
        ))
        try await stream.sendCommand(.home)
        try await stream.sendCommand(.appSwitcher)
        try await stream.sendCommand(.shake)
        try await stream.close()
        try await consumer.value

        let envelopes = await socket.sentEnvelopes()
        let controls = Array(envelopes.dropFirst())
        #expect(controls.map(\.type) == [
            "stream.pointer", "stream.pointer", "stream.command", "stream.command",
            "stream.command", "stream.close",
        ])
        #expect(controls[0].gestureSequence == 1)
        #expect(controls[0].phase == "began")
        #expect(controls[1].gestureSequence == 2)
        #expect(controls[1].phase == "ended")
        #expect(controls[2].command == "home")
        #expect(controls[3].command == "appSwitcher")
        #expect(controls[4].command == "shake")
        #expect(await factory.requestedProtocolVersions() == [TrailProtocolVersion.current])
    }

    @Test("a pointer frame travels as one contact per finger, each with its id and phase")
    func pointerContactEncoding() throws {
        let first = try NormalizedPoint(x: 0.4, y: 0.5)
        let second = try NormalizedPoint(x: 0.6, y: 0.5)
        let pair = try ScreenPointerEvent(gestureID: "g", sequence: 1, phase: .began, points: [first, second])
        let wire = try GeneratedModelMapper.wireScreenStreamPointer(requestID: "r1", event: pair)
        #expect(wire.contacts.map(\.id) == [0, 1])
        #expect(wire.contacts.map(\.point.x) == [0.4, 0.6])
        #expect(wire.contacts.allSatisfy { $0.phase == .began })

        // A finger enters in the middle of the gesture and another lifts while the first goes on.
        let mixed = try ScreenPointerEvent(gestureID: "g", sequence: 2, contacts: [
            ScreenPointerContact(id: 0, phase: .moved, point: first),
            ScreenPointerContact(id: 1, phase: .ended, point: second),
            ScreenPointerContact(id: 2, phase: .began, point: second),
        ])
        let mixedWire = try GeneratedModelMapper.wireScreenStreamPointer(requestID: "r2", event: mixed)
        #expect(mixedWire.contacts.map(\.id) == [0, 1, 2])
        #expect(mixedWire.contacts.map { $0.phase.rawValue } == ["moved", "ended", "began"])
        #expect(mixed.phase == .moved)
        #expect(!mixed.isFinal)

        let single = try ScreenPointerEvent(gestureID: "g", sequence: 1, phase: .began, point: first)
        #expect(try GeneratedModelMapper.wireScreenStreamPointer(requestID: "r3", event: single).contacts.count == 1)
        #expect(single.points == [first])
        #expect(throws: TrailClientError.self) {
            try ScreenPointerEvent(gestureID: "g", sequence: 1, phase: .began, points: [])
        }
        #expect(throws: TrailClientError.self) {
            try ScreenPointerEvent(
                gestureID: "g", sequence: 1, phase: .began,
                points: Array(repeating: first, count: 6)
            )
        }
        // A frame never repeats a finger id.
        #expect(throws: TrailClientError.self) {
            try ScreenPointerEvent(gestureID: "g", sequence: 1, contacts: [
                ScreenPointerContact(id: 3, phase: .began, point: first),
                ScreenPointerContact(id: 3, phase: .began, point: second),
            ])
        }
    }

    @Test("A pointer rejection preserves the reason used by the mirror")
    func pointerRejectionDetails() throws {
        let reason = "ios_simulator_voiceover_touch_unsupported"
        let source = try textEvent(
            sequence: 2,
            type: "stream.pointerRejected",
            correlationID: "pointer",
            errorCode: "input_unsupported",
            errorMessage: "Touch gestures with VoiceOver require iOS 27.",
            retryable: false,
            additionalFields: [
                "gestureId": "gesture",
                "gestureSequence": 1,
                "phase": "began",
                "errorDetails": [["key": "reason", "value": reason]],
            ]
        )
        let rejection = try JSONDecoder().decode(
            Components.Schemas.ScreenStreamPointerRejectedEvent.self, from: Data(source.utf8)
        )
        let identity = StreamIdentity.first
        let mapped = try GeneratedModelMapper.screenStreamPointerRejected(
            rejection,
            expected: ScreenPointerEvent(
                gestureID: "gesture", sequence: 1, phase: .began, points: [NormalizedPoint(x: 0.5, y: 0.5)]
            ),
            expectedVersion: streamEndpoint.protocolVersion,
            expectedStreamID: identity.streamID,
            expectedDeviceID: streamDeviceID,
            expectedSessionID: identity.sessionID,
            expectedGeneration: identity.generation
        )

        #expect(mapped.code == .inputUnsupported)
        #expect(mapped.details == [.init(key: "reason", value: reason)])
        #expect(mapped.guidance(for: .cli)?.hasSuffix("retry this command.") == true)
        #expect(mapped.guidance(for: .mcp)?.hasSuffix("retry this tool.") == true)
    }

    @Test("the stream drives a foldable's hinge and orientation")
    func foldDriveCommands() async throws {
        let socket = FakeScreenStreamSocket(
            identity: .first,
            eventProtocolVersion: TrailProtocolVersion.current
        )
        let factory = FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        let stream = try await ScreenStreamProtocol.open(
            endpoint: streamInteractiveEndpoint,
            deviceID: streamDeviceID,
            clientKind: .test,
            clientInstanceID: "stream-client-fold-test",
            socketFactory: factory,
            clock: FakeScreenStreamReconnectClock()
        )
        let consumer = Task {
            for try await _ in stream.events {}
        }
        try await stream.sendCommand(.hinge(degrees: 128.5))
        try await stream.sendCommand(.orientation(.landscapeLeft))
        do {
            try await stream.sendCommand(.hinge(degrees: 181))
            Issue.record("A hinge angle above 180° must be rejected.")
        } catch let error as TrailClientError {
            #expect(error.code == .invalidArgument)
        }
        try await stream.close()
        try await consumer.value

        let commands = await socket.sentEnvelopes().filter { $0.type == "stream.command" }
        #expect(commands.map(\.command) == ["hinge", "orientation"])
        #expect(commands[0].degrees == 128.5 && commands[0].orientation == nil)
        #expect(commands[1].orientation == "landscapeLeft" && commands[1].degrees == nil)
        #expect(await factory.requestedProtocolVersions() == [TrailProtocolVersion.current])
    }

    @Test("the stream surfaces another sender's touches; a pointer without contacts fails closed")
    func touchEvents() async throws {
        let swipe = try textEvent(
            sequence: 2,
            type: "stream.touch",
            correlationID: "open",
            protocolVersion: TrailProtocolVersion.current,
            additionalFields: [
                "touchId": "00000000-0000-0000-0000-000000000001",
                "kind": "swipe",
                "driver": "agent",
                "points": [["x": 0.5, "y": 0.9, "ms": 0], ["x": 0.5, "y": 0.1, "ms": 300]],
                "durationMs": 300,
                "author": ["kind": "cli", "instanceId": "cli-claude-s1", "name": "Claude Code"],
            ]
        )
        let pointer = try textEvent(
            sequence: 3,
            type: "stream.touch",
            correlationID: "open",
            protocolVersion: TrailProtocolVersion.current,
            additionalFields: [
                "touchId": "g1",
                "kind": "pointer",
                "driver": "human",
                "points": [],
                "contacts": [
                    ["id": 0, "phase": "ended", "point": ["x": 0.25, "y": 0.5]],
                    ["id": 1, "phase": "moved", "point": ["x": 0.75, "y": 0.5]],
                ],
            ]
        )
        let socket = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [.message(.text(swipe)), .message(.text(pointer))],
            eventProtocolVersion: TrailProtocolVersion.current
        )
        // A daemon advertising the current protocol must get a stream in the touch profile, or it
        // never sends `stream.touch` (a client that stopped at 1.54 hit this).
        let factory = FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        let stream = try await ScreenStreamProtocol.open(
            endpoint: streamInteractiveEndpoint,
            deviceID: streamDeviceID,
            clientKind: .test,
            clientInstanceID: "stream-client-touch-test",
            socketFactory: factory,
            clock: FakeScreenStreamReconnectClock()
        )
        #expect(await factory.requestedProtocolVersions() == [TrailProtocolVersion.current])
        var iterator = stream.events.makeAsyncIterator()
        guard case .opened = try #require(try await iterator.next()),
              case let .touch(first) = try #require(try await iterator.next()),
              case let .touch(second) = try #require(try await iterator.next())
        else {
            Issue.record("Expected opened, then both touches")
            return
        }
        #expect(first == ScreenTouch(
            touchID: "00000000-0000-0000-0000-000000000001",
            kind: .swipe,
            driver: .agent,
            points: [.init(x: 0.5, y: 0.9, milliseconds: 0), .init(x: 0.5, y: 0.1, milliseconds: 300)],
            durationMilliseconds: 300,
            author: TrailClientAuthor(kind: .cli, instanceID: "cli-claude-s1", name: "Claude Code")
        ))
        #expect(second == ScreenTouch(
            touchID: "g1",
            kind: .pointer,
            driver: .human,
            points: [],
            durationMilliseconds: nil,
            // Two fingers: the first lifts in this frame while the second keeps moving.
            contacts: [
                try ScreenPointerContact(id: 0, phase: .ended, point: NormalizedPoint(x: 0.25, y: 0.5)),
                try ScreenPointerContact(id: 1, phase: .moved, point: NormalizedPoint(x: 0.75, y: 0.5)),
            ]
        ))
        try await stream.close()

        let phaseless = try textEvent(
            sequence: 2,
            type: "stream.touch",
            correlationID: "open",
            additionalFields: [
                "touchId": "g2",
                "kind": "pointer",
                "driver": "human",
                "points": [],
            ]
        )
        let invalidSocket = FakeScreenStreamSocket(identity: .first, afterOpen: [.message(.text(phaseless))])
        let invalid = try await openStream(factory: FakeScreenStreamSocketFactory(actions: [.socket(invalidSocket)]))
        var invalidIterator = invalid.events.makeAsyncIterator()
        _ = try await invalidIterator.next()
        await #expect(throws: TrailClientError.self) { _ = try await invalidIterator.next() }
        try? await invalid.close()
    }

    @Test("the stream surfaces the companion panel's chunks as their own events")
    func companionChunks() async throws {
        var companion = try streamFrame(kind: .configuration, sequence: 1)
        companion[7] = 0x01
        let socket = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [
                .message(.binary(companion)),
                .message(.binary(try streamFrame(kind: .configuration, sequence: 1))),
                .message(.binary(try streamFrame(kind: .keyframe, sequence: 2))),
            ],
            eventProtocolVersion: TrailProtocolVersion.current
        )
        let factory = FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        let stream = try await ScreenStreamProtocol.open(
            endpoint: streamInteractiveEndpoint,
            deviceID: streamDeviceID,
            clientKind: .test,
            clientInstanceID: "stream-client-companion-test",
            socketFactory: factory,
            clock: FakeScreenStreamReconnectClock()
        )
        var iterator = stream.events.makeAsyncIterator()
        guard case .opened = try #require(try await iterator.next()),
              case let .companion(chunk) = try #require(try await iterator.next()),
              case let .chunk(configuration) = try #require(try await iterator.next())
        else {
            Issue.record("Expected opened, the companion chunk, then the lit panel's sequence")
            return
        }
        #expect(chunk.kind == .configuration)
        #expect(configuration.kind == .configuration)
        guard case .chunk = try #require(try await iterator.next()),
              case .ready = try #require(try await iterator.next())
        else {
            Issue.record("Expected the lit panel's keyframe and readiness")
            return
        }
        #expect(await factory.requestedProtocolVersions() == [TrailProtocolVersion.current])
        try await stream.close()
    }



    @Test("configuration and its associated IDR may share their source-frame timestamp")
    func configurationAndAssociatedIDRShareTimestamp() async throws {
        let configuration = try streamFrame(kind: .configuration, sequence: 1)
        var keyframe = try streamFrame(kind: .keyframe, sequence: 2)
        replaceStreamBigEndian(UInt64(1_000), in: &keyframe, at: 24)
        let socket = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [.message(.binary(configuration)), .message(.binary(keyframe))]
        )
        let stream = try await openStream(
            factory: FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        )
        var iterator = stream.events.makeAsyncIterator()
        _ = try await iterator.next()
        guard case let .chunk(observedConfiguration) = try #require(
            try await iterator.next()
        ) else {
            Issue.record("Expected configuration")
            return
        }
        guard case let .chunk(observedKeyframe) = try #require(try await iterator.next()) else {
            Issue.record("Expected keyframe")
            return
        }
        guard case let .ready(ready) = try #require(try await iterator.next()) else {
            Issue.record("Expected readiness")
            return
        }

        #expect(observedConfiguration.kind == .configuration)
        #expect(observedKeyframe.kind == .keyframe)
        #expect(
            observedConfiguration.capturedAtMonotonicNanoseconds
                == observedKeyframe.capturedAtMonotonicNanoseconds
        )
        #expect(ready.sequence == observedKeyframe.sequence)
        try await stream.close()
    }

    @Test("media-frame captured timestamps are strictly monotonic within an epoch")
    func mediaTimestampRegression() async throws {
        let configuration = try streamFrame(kind: .configuration, sequence: 1)
        let keyframe = try streamFrame(kind: .keyframe, sequence: 2)
        var repeatedTimestamp = try streamFrame(kind: .delta, sequence: 3)
        replaceStreamBigEndian(UInt64(2_000), in: &repeatedTimestamp, at: 24)
        let socket = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [
                .message(.binary(configuration)),
                .message(.binary(keyframe)),
                .message(.binary(repeatedTimestamp)),
            ]
        )
        let stream = try await openStream(
            factory: FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        )
        var iterator = stream.events.makeAsyncIterator()
        _ = try await iterator.next()
        _ = try await iterator.next()
        _ = try await iterator.next()
        _ = try await iterator.next()
        do {
            _ = try await iterator.next()
            Issue.record("Expected the repeated timestamp to fail")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
            #expect(error.details.contains { $0.value == "media_timestamp" })
        }
        #expect(await socket.closeCount() == 1)
    }

    @Test("reconnect preserves device, Session, and generation while allowing a new stream ID")
    func reconnectIdentityFence() async throws {
        let initial = FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [.failure(retryableDisconnect())]
        )
        let drift = FakeScreenStreamSocket(
            identity: StreamIdentity(
                streamID: "stream-new",
                sessionID: "session-drift",
                generation: StreamIdentity.first.generation
            )
        )
        let stream = try await openStream(
            factory: FakeScreenStreamSocketFactory(actions: [.socket(initial), .socket(drift)])
        )
        var iterator = stream.events.makeAsyncIterator()
        _ = try await iterator.next()
        _ = try await iterator.next()
        do {
            _ = try await iterator.next()
            Issue.record("Expected reconnect identity drift to be terminal")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
            #expect(error.details.contains { $0.value == "reconnect_identity" })
        }
        #expect(await initial.closeCount() == 1)
        #expect(await drift.closeCount() == 1)
    }

    @Test("a late receive from the replaced socket cannot cross the connection fence")
    func lateReceiveIsFenced() async throws {
        let old = FakeScreenStreamSocket(
            identity: .first,
            controlSendFailure: retryableDisconnect(),
            resumesReceiverOnClose: false
        )
        let replacement = FakeScreenStreamSocket(identity: .second)
        let stream = try await openStream(
            factory: FakeScreenStreamSocketFactory(actions: [.socket(old), .socket(replacement)])
        )
        var iterator = stream.events.makeAsyncIterator()
        _ = try await iterator.next()
        let pendingIterator = iterator
        let pending = Task {
            var localIterator = pendingIterator
            return try await localIterator.next()
        }
        await old.waitUntilReceiveCount(2)

        do {
            try await stream.requestKeyframe()
            Issue.record("Expected the control send to trigger reconnect")
        } catch let error as TrailClientError {
            #expect(error.code == .daemonUnavailable)
        }
        await old.enqueue(.message(.text(try textEvent(
            sequence: 2,
            type: "stream.statistics",
            correlationID: "late-old-socket",
            statistics: sampleStatistics()
        ))))

        guard case .reconnecting = try #require(try await pending.value) else {
            Issue.record("Expected reconnecting rather than the stale statistics event")
            return
        }
        guard case let .opened(opened) = try #require(try await iterator.next()) else {
            Issue.record("Expected the replacement socket")
            return
        }
        #expect(opened.streamID == StreamIdentity.second.streamID)
        #expect(opened.sessionID == StreamIdentity.first.sessionID)
        #expect(opened.generation == StreamIdentity.first.generation)
        try await stream.close()
        #expect(await old.closeCount() == 1)
        #expect(await replacement.closeCount() == 1)
    }

    @Test("pending controls are bounded at two and close still cleans up once")
    func pendingControlBound() async throws {
        let socket = FakeScreenStreamSocket(
            identity: .first,
            acknowledgeControls: false
        )
        let stream = try await openStream(
            factory: FakeScreenStreamSocketFactory(actions: [.socket(socket)])
        )
        try await stream.requestKeyframe()
        try await stream.ping()
        do {
            try await stream.requestKeyframe()
            Issue.record("Expected the pending-control bound")
        } catch let error as TrailClientError {
            #expect(error.code == .invalidArgument)
        }
        try await stream.close()
        try await stream.close()
        #expect(await socket.closeCount() == 1)
        #expect(await socket.sentEnvelopes().filter { $0.type == "stream.close" }.count == 1)
    }

    @Test("statistics histograms require exactly fifteen cumulative buckets")
    func statisticsHistogramBound() async throws {
        var statistics = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(sampleStatistics()))
                as? [String: Any]
        )
        var producer = try #require(statistics["producer"] as? [String: Any])
        var histogram = try #require(
            producer["captureToEncodeStartNanoseconds"] as? [String: Any]
        )
        histogram["cumulativeBucketCounts"] = Array(repeating: 1, count: 14)
        producer["captureToEncodeStartNanoseconds"] = histogram
        statistics["producer"] = producer

        try await expectActiveProtocolMismatch(FakeScreenStreamSocket(
            identity: .first,
            afterOpen: [.message(.text(try textEvent(
                sequence: 2,
                type: "stream.statistics",
                correlationID: "stats-invalid-histogram",
                additionalFields: ["statistics": statistics]
            )))]
        ))
    }
}

private let streamDeviceID = "ios-simulator:11111111-2222-3333-4444-555555555555"

private func expectTerminalCloseError(
    _ stream: ScreenStream,
    code: TrailClientErrorCode
) async {
    do {
        try await stream.close()
        Issue.record("Expected close to preserve terminal error \(code)")
    } catch let error as TrailClientError {
        #expect(error.code == code)
    } catch {
        Issue.record("Unexpected close error: \(error)")
    }
}

private func expectActiveProtocolMismatch(_ socket: FakeScreenStreamSocket) async throws {
    let stream = try await openStream(
        factory: FakeScreenStreamSocketFactory(actions: [.socket(socket)])
    )
    var iterator = stream.events.makeAsyncIterator()
    _ = try await iterator.next()
    do {
        _ = try await iterator.next()
        Issue.record("Expected an active protocol mismatch")
    } catch let error as TrailClientError {
        #expect(error.code == .protocolMismatch)
    }
    #expect(await socket.closeCount() == 1)
}

private func replaceStreamBigEndian<T: FixedWidthInteger>(
    _ value: T,
    in data: inout Data,
    at offset: Int
) {
    var bigEndian = value.bigEndian
    withUnsafeBytes(of: &bigEndian) { bytes in
        data.replaceSubrange(offset ..< offset + bytes.count, with: bytes)
    }
}

private struct StreamIdentity: Sendable {
    let streamID: String
    let sessionID: String
    let generation: UInt64

    static let first = StreamIdentity(
        streamID: "stream-first",
        sessionID: "session-first",
        generation: 7
    )
    static let second = StreamIdentity(
        streamID: "stream-second",
        sessionID: StreamIdentity.first.sessionID,
        generation: StreamIdentity.first.generation
    )
}

private func openStream(
    factory: FakeScreenStreamSocketFactory,
    clock: any ScreenStreamReconnectClock = FakeScreenStreamReconnectClock(),
    deviceSelector: String = streamDeviceID,
    watch: Bool = false
) async throws -> ScreenStream {
    try await ScreenStreamProtocol.open(
        endpoint: streamEndpoint,
        deviceID: deviceSelector,
        clientKind: .test,
        clientInstanceID: "stream-client-test",
        watch: watch,
        socketFactory: factory,
        clock: clock
    )
}

private let streamEndpoint = DaemonEndpoint(
    baseURL: URL(string: "http://127.0.0.1:43123")!,
    canonicalHost: "127.0.0.1:43123",
    bearerToken: String(repeating: "a", count: 64),
    daemonBootID: "daemon-stream-test",
    processID: 42,
    protocolVersion: TrailProtocolVersion(major: 0, minor: 1)
)

private func streamEndpoint(advertising version: TrailProtocolVersion) -> DaemonEndpoint {
    DaemonEndpoint(
        baseURL: streamEndpoint.baseURL,
        canonicalHost: streamEndpoint.canonicalHost,
        bearerToken: streamEndpoint.bearerToken,
        daemonBootID: streamEndpoint.daemonBootID,
        processID: streamEndpoint.processID,
        protocolVersion: version
    )
}

private let streamInteractiveEndpoint = DaemonEndpoint(
    baseURL: streamEndpoint.baseURL,
    canonicalHost: streamEndpoint.canonicalHost,
    bearerToken: streamEndpoint.bearerToken,
    daemonBootID: streamEndpoint.daemonBootID,
    processID: streamEndpoint.processID,
    protocolVersion: .current
)

private func streamFrame(
    kind: ScreenStreamChunkKind,
    sequence: UInt64,
    epoch: UInt64 = 1,
    codec: ScreenStreamCodec = .h264
) throws -> Data {
    try ScreenStreamBinaryCodec.encode(EncodedScreenChunk(
        kind: kind,
        codec: codec,
        format: .avcc,
        epoch: ScreenStreamEpoch(rawValue: epoch),
        sequence: sequence,
        capturedAtMonotonicNanoseconds: sequence * 1_000,
        geometry: ScreenStreamGeometry(width: 1_290, height: 2_796),
        payload: Data([0, 0, 0, 1, UInt8(truncatingIfNeeded: sequence)])
    ))
}

private func sampleStatistics() throws -> ScreenStreamStatistics {
    let histogram = try ScreenStreamDurationHistogram(
        sampleCount: 1,
        totalNanoseconds: 1_000,
        maximumNanoseconds: 1_000,
        cumulativeBucketCounts: Array(repeating: 1, count: 15)
    )
    return ScreenStreamStatistics(
        sampledAtMonotonicNanoseconds: 12_000,
        epoch: try ScreenStreamEpoch(rawValue: 1),
        producer: ScreenStreamProducerStatistics(
            capturedFrameCount: 10,
            coalescedFrameCount: 1,
            producerDroppedFrameCount: 0,
            encodedFrameCount: 9,
            keyframeCount: 1,
            encodedByteCount: 4_096,
            stablePixelCopyCount: 9,
            stablePixelCopiedByteCount: 40_960,
            encodedPayloadMaterializationCount: 9,
            encodedPayloadMaterializedByteCount: 4_096,
            activeSourceCount: 1,
            activeEncoderCount: 1,
            activeSubscriberCount: 1,
            registeredFramebufferCallbackCount: 1,
            encodeInFlightCount: 0,
            pendingFrameCount: 0,
            captureToEncodeStartNanoseconds: histogram,
            encodeNanoseconds: histogram
        ),
        subscriber: ScreenStreamSubscriberStatistics(
            droppedFrameCount: 2,
            resynchronizationCount: 1,
            bufferedChunkCount: 0,
            bufferedByteCount: 0,
            awaitingKeyframeCount: 0,
            queueNanoseconds: histogram,
            firstSynchronizationPointNanoseconds: histogram
        ),
        transport: ScreenStreamTransportStatistics(
            writtenMediaCount: 9,
            writtenMediaByteCount: 4_096,
            wirePayloadMaterializationCount: 0,
            wirePayloadMaterializedByteCount: 0,
            bufferedElementCount: 0,
            bufferedByteCount: 0,
            writeInFlightCount: 0,
            pendingSendCount: 0,
            activeStreamTaskCount: 1,
            queueNanoseconds: histogram,
            writeNanoseconds: histogram
        )
    )
}

private func textEvent(
    identity: StreamIdentity = .first,
    sequence: UInt64,
    type: String,
    correlationID: String,
    reason: String? = nil,
    errorCode: String? = nil,
    errorMessage: String? = nil,
    retryable: Bool? = nil,
    statistics: ScreenStreamStatistics? = nil,
    protocolVersion: TrailProtocolVersion = streamEndpoint.protocolVersion,
    codec: String = "h264",
    format: String = "avcc",
    activeError: Bool = false,
    clientSentAtMonotonicNanoseconds: UInt64? = nil,
    serverReceivedAtMonotonicNanoseconds: UInt64? = nil,
    serverSentAtMonotonicNanoseconds: UInt64? = nil,
    additionalFields: [String: Any] = [:]
) throws -> String {
    var event: [String: Any] = [
        "version": ["major": protocolVersion.major, "minor": protocolVersion.minor],
        "sequence": sequence,
        "type": type,
        "correlationId": correlationID,
    ]
    let carriesIdentity = type != "stream.error" || activeError
    if carriesIdentity {
        event["streamId"] = identity.streamID
        event["deviceId"] = streamDeviceID
        event["sessionId"] = identity.sessionID
        event["generation"] = identity.generation
    }
    if type == "stream.opened" {
        event["codec"] = codec
        event["format"] = format
    }
    if let reason { event["reason"] = reason }
    if let errorCode { event["errorCode"] = errorCode }
    if let errorMessage { event["errorMessage"] = errorMessage }
    if let retryable { event["retryable"] = retryable }
    if let clientSentAtMonotonicNanoseconds {
        event["clientSentAtMonotonicNanoseconds"] = clientSentAtMonotonicNanoseconds
    }
    if let serverReceivedAtMonotonicNanoseconds {
        event["serverReceivedAtMonotonicNanoseconds"] = serverReceivedAtMonotonicNanoseconds
    }
    if let serverSentAtMonotonicNanoseconds {
        event["serverSentAtMonotonicNanoseconds"] = serverSentAtMonotonicNanoseconds
    }
    if let statistics {
        event["statistics"] = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(statistics)
        )
    }
    for (key, value) in additionalFields { event[key] = value }
    return String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self)
}

private func retryableDisconnect() -> TrailClientError {
    TrailClientError(
        code: .daemonUnavailable,
        message: "connection lost",
        retryable: true
    )
}

private struct SentStreamEnvelope: Decodable, Sendable {
    let type: String
    let requestID: String
    let deviceID: String?
    let clientKind: String?
    let clientInstanceID: String?
    let clientSentAtMonotonicNanoseconds: UInt64?
    let gestureID: String?
    let gestureSequence: UInt64?
    let contacts: [Contact]?
    let command: String?
    let text: String?
    let degrees: Double?
    let orientation: String?

    struct Contact: Decodable, Sendable {
        let id: Int
        let phase: String
        let point: Point

        struct Point: Decodable, Sendable {
            let x: Double
            let y: Double
        }
    }

    /// The frame's phase as a whole, as the daemon echoes it.
    var phase: String? {
        guard let phases = contacts?.map(\.phase), !phases.isEmpty else { return nil }
        if phases.allSatisfy({ $0 == "began" }) { return "began" }
        if phases.allSatisfy({ $0 == "ended" || $0 == "cancelled" }) {
            return phases.contains("cancelled") ? "cancelled" : "ended"
        }
        return "moved"
    }

    private enum CodingKeys: String, CodingKey {
        case type
        case requestID = "requestId"
        case deviceID = "deviceId"
        case clientKind
        case clientInstanceID = "clientInstanceId"
        case clientSentAtMonotonicNanoseconds
        case gestureID = "gestureId"
        case gestureSequence
        case contacts
        case command
        case text
        case degrees
        case orientation
    }
}

private actor FakeScreenStreamSocket: ScreenStreamSocket {
    enum OpenResponse: Sendable {
        case pending
        case opened
        case openedProfile(codec: String, format: String)
        case openedWithUnknownField
        case preOpenError(unknownField: Bool)
        case activeError(reason: String, errorCode: String, retryable: Bool, unknownField: Bool)
    }

    enum Step: Sendable {
        case message(ScreenStreamSocketMessage)
        case failure(TrailClientError)
    }

    private let identity: StreamIdentity
    private let afterOpen: [Step]
    private let openResponse: OpenResponse
    private let eventProtocolVersion: TrailProtocolVersion
    private let acknowledgeControls: Bool
    private let controlSendFailure: TrailClientError?
    private let resumesReceiverOnClose: Bool
    private let mediaBeforeCloseAcknowledgement: [Step]
    private var inbound: [Step] = []
    private var receiver: CheckedContinuation<ScreenStreamSocketMessage, any Error>?
    private var sent: [SentStreamEnvelope] = []
    private var closes = 0
    private var receiveCalls = 0
    private var receiveWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private let closed = AsyncStream<Void>.makeStream()
    private var nextControlSequence: UInt64 = 2

    init(
        identity: StreamIdentity,
        afterOpen: [Step] = [],
        openResponse: OpenResponse = .opened,
        eventProtocolVersion: TrailProtocolVersion = streamEndpoint.protocolVersion,
        acknowledgeControls: Bool = true,
        controlSendFailure: TrailClientError? = nil,
        resumesReceiverOnClose: Bool = true,
        mediaBeforeCloseAcknowledgement: [Step] = []
    ) {
        self.identity = identity
        self.afterOpen = afterOpen
        self.openResponse = openResponse
        self.eventProtocolVersion = eventProtocolVersion
        self.acknowledgeControls = acknowledgeControls
        self.controlSendFailure = controlSendFailure
        self.resumesReceiverOnClose = resumesReceiverOnClose
        self.mediaBeforeCloseAcknowledgement = mediaBeforeCloseAcknowledgement
    }

    func send(text: String) async throws {
        guard closes == 0 else { throw TrailClientError(code: .cancelled, message: "closed") }
        let envelope = try JSONDecoder().decode(SentStreamEnvelope.self, from: Data(text.utf8))
        sent.append(envelope)
        switch envelope.type {
        case "stream.open":
            switch openResponse {
            case .pending:
                return
            case .opened:
                deliver(.message(.text(try textEvent(
                    identity: identity,
                    sequence: 1,
                    type: "stream.opened",
                    correlationID: envelope.requestID,
                    protocolVersion: eventProtocolVersion
                ))))
            case let .openedProfile(codec, format):
                deliver(.message(.text(try textEvent(
                    identity: identity,
                    sequence: 1,
                    type: "stream.opened",
                    correlationID: envelope.requestID,
                    protocolVersion: eventProtocolVersion,
                    codec: codec,
                    format: format
                ))))
            case .openedWithUnknownField:
                deliver(.message(.text(try textEvent(
                    identity: identity,
                    sequence: 1,
                    type: "stream.opened",
                    correlationID: envelope.requestID,
                    protocolVersion: eventProtocolVersion,
                    additionalFields: ["future": true]
                ))))
            case let .preOpenError(unknownField):
                deliver(.message(.text(try textEvent(
                    identity: identity,
                    sequence: 1,
                    type: "stream.error",
                    correlationID: envelope.requestID,
                    errorCode: "device_not_ready",
                    errorMessage: "The device is not ready.",
                    retryable: true,
                    protocolVersion: eventProtocolVersion,
                    additionalFields: unknownField ? ["future": true] : [:]
                ))))
            case let .activeError(reason, errorCode, retryable, unknownField):
                deliver(.message(.text(try textEvent(
                    identity: identity,
                    sequence: 1,
                    type: "stream.error",
                    correlationID: envelope.requestID,
                    reason: reason,
                    errorCode: errorCode,
                    errorMessage: "The admitted stream failed.",
                    retryable: retryable,
                    protocolVersion: eventProtocolVersion,
                    activeError: true,
                    additionalFields: unknownField ? ["future": true] : [:]
                ))))
            }
            for step in afterOpen { deliver(step) }
        case "stream.requestKeyframe":
            if let controlSendFailure { throw controlSendFailure }
            guard acknowledgeControls else { return }
            deliver(.message(.text(try textEvent(
                identity: identity,
                sequence: allocateControlSequence(),
                type: "stream.keyframeRequested",
                correlationID: envelope.requestID,
                protocolVersion: eventProtocolVersion
            ))))
        case "stream.setRate":
            if let controlSendFailure { throw controlSendFailure }
        case "ping":
            if let controlSendFailure { throw controlSendFailure }
            guard acknowledgeControls else { return }
            deliver(.message(.text(try textEvent(
                identity: identity,
                sequence: allocateControlSequence(),
                type: "stream.pong",
                correlationID: envelope.requestID,
                protocolVersion: eventProtocolVersion,
                clientSentAtMonotonicNanoseconds: envelope.clientSentAtMonotonicNanoseconds,
                serverReceivedAtMonotonicNanoseconds:
                    (envelope.clientSentAtMonotonicNanoseconds ?? 0) + 1,
                serverSentAtMonotonicNanoseconds:
                    (envelope.clientSentAtMonotonicNanoseconds ?? 0) + 2
            ))))
        case "stream.pointer":
            if let controlSendFailure { throw controlSendFailure }
            guard acknowledgeControls else { return }
            deliver(.message(.text(try textEvent(
                identity: identity,
                sequence: allocateControlSequence(),
                type: "stream.pointerAccepted",
                correlationID: envelope.requestID,
                protocolVersion: eventProtocolVersion,
                additionalFields: [
                    "gestureId": envelope.gestureID ?? "",
                    "gestureSequence": envelope.gestureSequence ?? 0,
                    "phase": envelope.phase ?? "",
                ]
            ))))
        case "stream.command":
            if let controlSendFailure { throw controlSendFailure }
            guard acknowledgeControls else { return }
            deliver(.message(.text(try textEvent(
                identity: identity,
                sequence: allocateControlSequence(),
                type: "stream.commandAccepted",
                correlationID: envelope.requestID,
                protocolVersion: eventProtocolVersion,
                additionalFields: ["command": envelope.command ?? ""]
            ))))
        case "stream.close":
            // Frames the daemon wrote before it read the close overtake its acknowledgement.
            for step in mediaBeforeCloseAcknowledgement { deliver(step) }
            deliver(.message(.text(try textEvent(
                identity: identity,
                sequence: allocateControlSequence(),
                type: "stream.closed",
                correlationID: envelope.requestID,
                reason: "clientRequest",
                protocolVersion: eventProtocolVersion
            ))))
        default:
            throw TrailClientError(code: .protocolMismatch, message: "Unexpected test control")
        }
    }

    func receive() async throws -> ScreenStreamSocketMessage {
        receiveCalls += 1
        resumeReceiveWaiters()
        if !inbound.isEmpty { return try consume(inbound.removeFirst()) }
        return try await withCheckedThrowingContinuation { continuation in
            receiver = continuation
        }
    }

    func close() {
        guard closes == 0 else { return }
        closes = 1
        if resumesReceiverOnClose, let receiver {
            self.receiver = nil
            receiver.resume(throwing: TrailClientError(
                code: .cancelled,
                message: "The fake screen stream socket closed."
            ))
        }
        closed.continuation.finish()
    }

    func sentEnvelopes() -> [SentStreamEnvelope] { sent }
    func closeCount() -> Int { closes }
    func receiveCount() -> Int { receiveCalls }

    func enqueue(_ step: Step) {
        deliver(step)
    }

    func waitUntilReceiveCount(_ count: Int) async {
        guard receiveCalls < count else { return }
        await withCheckedContinuation { continuation in
            receiveWaiters.append((count, continuation))
        }
    }
    func waitUntilClosed() async {
        var iterator = closed.stream.makeAsyncIterator()
        _ = await iterator.next()
    }

    private func deliver(_ step: Step) {
        if case let .message(.text(text)) = step,
           let data = text.data(using: .utf8),
           let event = try? JSONDecoder().decode(TestSequence.self, from: data)
        {
            nextControlSequence = max(nextControlSequence, event.sequence + 1)
        }
        if let receiver {
            self.receiver = nil
            do {
                receiver.resume(returning: try consume(step))
            } catch {
                receiver.resume(throwing: error)
            }
        } else {
            inbound.append(step)
        }
    }

    private func consume(_ step: Step) throws -> ScreenStreamSocketMessage {
        switch step {
        case let .message(message): return message
        case let .failure(error): throw error
        }
    }

    private func allocateControlSequence() -> UInt64 {
        defer { nextControlSequence += 1 }
        return nextControlSequence
    }

    private func resumeReceiveWaiters() {
        var remaining: [(Int, CheckedContinuation<Void, Never>)] = []
        for waiter in receiveWaiters {
            if receiveCalls >= waiter.0 {
                waiter.1.resume()
            } else {
                remaining.append(waiter)
            }
        }
        receiveWaiters = remaining
    }

    private struct TestSequence: Decodable {
        let sequence: UInt64
    }
}

private actor FakeScreenStreamSocketFactory: ScreenStreamSocketFactory {
    enum Action: Sendable {
        case socket(FakeScreenStreamSocket)
        case failure(TrailClientError)
    }

    private var actions: [Action]
    private var connections = 0
    private var timeouts: [UInt64] = []
    private var endpoints: [DaemonEndpoint] = []

    init(actions: [Action]) {
        self.actions = actions
    }

    func connect(
        to endpoint: DaemonEndpoint,
        timeoutNanoseconds: UInt64
    ) async throws -> any ScreenStreamSocket {
        connections += 1
        timeouts.append(timeoutNanoseconds)
        endpoints.append(endpoint)
        guard !actions.isEmpty else {
            throw TrailClientError(code: .internal, message: "No fake socket action")
        }
        switch actions.removeFirst() {
        case let .socket(socket): return socket
        case let .failure(error): throw error
        }
    }

    func connectCount() -> Int { connections }
    func requestedProtocolVersions() -> [TrailProtocolVersion] {
        endpoints.map(\.protocolVersion)
    }
}

private actor FakeScreenStreamReconnectClock: ScreenStreamReconnectClock {
    private var now: UInt64 = 0
    private var sleeps: [UInt64] = []

    func nowNanoseconds() -> UInt64 { now }

    func sleep(nanoseconds: UInt64) async throws {
        sleeps.append(nanoseconds)
        now += nanoseconds
    }

    func recordedSleeps() -> [UInt64] { sleeps }

    func advance(nanoseconds: UInt64) {
        now += nanoseconds
    }
}
