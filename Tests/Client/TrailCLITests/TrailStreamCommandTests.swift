import Foundation
import Synchronization
import Testing
import TrailClient
import TrailInstallation
@testable import TrailCommandLine

@Suite("Trail CLI stream")
struct TrailStreamCommandTests {
    @Test("stream exposes device, duration, duration-seconds, and NDJSON flags")
    func commandSurface() async throws {
        let command = try await TrailCommand.asyncParseAsRoot([
            "stream", "--device", "ios:one", "--duration", "1.25", "--json",
        ])
        let stream = try #require(command as? StreamCommand)
        #expect(stream.device == "ios:one")
        #expect(stream.durationSeconds == 1.25)
        #expect(stream.json)

        let alias = try await TrailCommand.asyncParseAsRoot([
            "stream", "--duration-seconds", "2",
        ])
        #expect(try #require(alias as? StreamCommand).durationSeconds == 2)
    }

    @Test("an invalid duration fails before device discovery")
    func invalidDurationPrecedesDiscovery() async throws {
        let output = StreamOutputCapture()
        let lifecycle = try StreamLifecycle(events: [])
        let backend = StreamCommandBackend(
            devices: streamDeviceList([streamDevice(id: "ios:one")]),
            lifecycle: lifecycle
        )

        await expectStreamFailure(
            arguments: ["stream", "--duration", "0", "--json"],
            environment: backend.environment(output: output)
        )

        #expect(backend.calls.isEmpty)
        #expect(lifecycle.closeCallCount == 0)
        let error = try #require(
            try streamJSONObject(output.standardOutput)["error"] as? [String: Any]
        )
        #expect(error["code"] as? String == "invalid_argument")
    }

    @Test("stream uses the shared explicit-over-environment device precedence")
    func devicePrecedence() async throws {
        let output = StreamOutputCapture()
        let lifecycle = try StreamLifecycle(events: streamTerminalEvents(deviceID: "ios:explicit"))
        let backend = StreamCommandBackend(
            devices: streamDeviceList([
                streamDevice(id: "ios:explicit"),
                streamDevice(id: "ios:environment"),
            ]),
            lifecycle: lifecycle
        )

        try await TrailCommand.execute(
            arguments: ["stream", "--device", "ios:explicit"],
            environment: backend.environment(
                variables: ["TRAIL_DEVICE": "ios:environment"],
                output: output
            )
        )

        #expect(backend.calls == ["openScreenStream:ios:explicit"])
        #expect(lifecycle.closeCallCount == 1)
    }

    @Test("human output summarizes encoded units without printing payload")
    func humanMetadataOnly() async throws {
        let output = StreamOutputCapture()
        let lifecycle = try StreamLifecycle(events: streamCompleteEvents())
        let backend = StreamCommandBackend(
            devices: streamDeviceList([streamDevice(id: "ios:one")]),
            lifecycle: lifecycle
        )

        try await TrailCommand.execute(
            arguments: ["stream", "--device", "ios:one"],
            environment: backend.environment(output: output)
        )

        #expect(output.standardOutput.contains("Stream opened for ios:one"))
        #expect(output.standardOutput.contains("Stream ready after first frame"))
        #expect(output.standardOutput.contains(
            "configuration: codec=h264 format=avcc epoch=7 sequence=1 "
                + "timestamp=900000000ns dimensions=1170x2532 bytes=21."
        ))
        #expect(output.standardOutput.contains(
            "keyframe: codec=h264 format=avcc epoch=7 sequence=2 "
                + "timestamp=1000000000ns dimensions=1170x2532 bytes=21."
        ))
        #expect(output.standardOutput.contains(
            "delta: codec=h264 format=avcc epoch=7 sequence=3 "
                + "timestamp=1016666667ns dimensions=1170x2532 bytes=21 "
                + "cadence=60.00fps averageInterval=16666667ns observedFrames=2."
        ))
        #expect(output.standardOutput.contains("captured=30 encoded=28"))
        #expect(output.standardOutput.contains("dropped=2"))
        #expect(output.standardOutput.contains(
            "bytes=42000 cadence=60.00fps averageInterval=16666667ns observedFrames=2"
        ))
        #expect(output.standardOutput.contains("Stream reconnecting: attempt=1"))
        #expect(!output.standardOutput.contains("SECRET-BINARY-PAYLOAD"))
        #expect(lifecycle.closeCallCount == 1)
    }


    @Test("a daemon coexistence notice warns once and rides the first stream event")
    func daemonNoticeOnFirstEvent() async throws {
        let output = StreamOutputCapture()
        let lifecycle = try StreamLifecycle(events: streamCompleteEvents())
        let backend = StreamCommandBackend(
            devices: streamDeviceList([streamDevice(id: "ios:one")]),
            lifecycle: lifecycle
        )
        let pending = Mutex<DaemonCoexistence.Notice?>(.newerDaemon)

        try await TrailCommand.execute(
            arguments: ["stream", "--json"],
            environment: backend.environment(
                output: output,
                takeDaemonNotice: { pending.withLock { notice in defer { notice = nil }; return notice } }
            )
        )

        let objects = try output.standardOutput.split(separator: "\n").map(String.init).map(streamJSONObject)
        #expect(objects.first?["notice"] as? String == "newer_daemon")
        #expect(objects.dropFirst().allSatisfy { $0["notice"] == nil })
        #expect(output.standardError.components(separatedBy: "warning [newer_daemon]").count == 2)
    }

    @Test("JSON mode emits stable NDJSON metadata and excludes binary payload")
    func ndjsonMetadataOnly() async throws {
        let output = StreamOutputCapture()
        let lifecycle = try StreamLifecycle(events: streamCompleteEvents())
        let backend = StreamCommandBackend(
            devices: streamDeviceList([streamDevice(id: "ios:one")]),
            lifecycle: lifecycle
        )

        try await TrailCommand.execute(
            arguments: ["stream", "--json"],
            environment: backend.environment(output: output)
        )

        let lines = output.standardOutput.split(separator: "\n").map(String.init)
        let objects = try lines.map(streamJSONObject)
        #expect(objects.map { $0["type"] as? String } == [
            "stream.opened",
            "stream.chunk",
            "stream.chunk",
            "stream.ready",
            "stream.chunk",
            "stream.statistics",
            "stream.reconnecting",
            "stream.opened",
            "stream.closed",
        ])
        #expect(objects.allSatisfy { $0["schemaVersion"] as? Int == 1 })
        #expect(objects.allSatisfy { $0["command"] as? String == "stream" })

        let chunks = try objects.filter { $0["type"] as? String == "stream.chunk" }.map {
            try #require($0["data"] as? [String: Any])
        }
        #expect(chunks.map { $0["kind"] as? String } == [
            "configuration", "keyframe", "delta",
        ])
        #expect(chunks.map { $0["epoch"] as? Int } == [7, 7, 7])
        #expect(chunks.map { $0["sequence"] as? Int } == [1, 2, 3])
        #expect(chunks.map { $0["capturedAtMonotonicNanoseconds"] as? Int } == [
            900_000_000, 1_000_000_000, 1_016_666_667,
        ])
        #expect(chunks.map { $0["byteCount"] as? Int } == [21, 21, 21])
        let geometry = try #require(chunks[0]["geometry"] as? [String: Any])
        #expect(geometry["width"] as? Int == 1_170)
        #expect(geometry["height"] as? Int == 2_532)
        #expect(chunks.allSatisfy { $0["payload"] == nil })
        #expect(chunks[0]["cadence"] == nil)
        #expect(chunks[1]["cadence"] == nil)
        let cadence = try #require(chunks[2]["cadence"] as? [String: Any])
        #expect(cadence["source"] as? String == "captured_frame_timestamps")
        #expect(cadence["observedFrameCount"] as? Int == 2)
        #expect(cadence["elapsedNanoseconds"] as? Int == 16_666_667)
        #expect(cadence["averageIntervalNanoseconds"] as? Int == 16_666_667)
        let framesPerSecond = try #require(cadence["averageFramesPerSecond"] as? Double)
        #expect(framesPerSecond > 59.99 && framesPerSecond < 60.01)

        let statisticsEvent = try #require(
            objects.first { $0["type"] as? String == "stream.statistics" }
        )
        let statistics = try #require(statisticsEvent["data"] as? [String: Any])
        let producer = try #require(statistics["producer"] as? [String: Any])
        let subscriber = try #require(statistics["subscriber"] as? [String: Any])
        #expect(producer["capturedFrameCount"] as? Int == 30)
        #expect(producer["encodedFrameCount"] as? Int == 28)
        #expect(subscriber["droppedFrameCount"] as? Int == 2)
        let statisticsCadence = try #require(statistics["cadence"] as? [String: Any])
        #expect(statisticsCadence["observedFrameCount"] as? Int == 2)
        #expect(statisticsCadence["averageIntervalNanoseconds"] as? Int == 16_666_667)
        #expect(!output.standardOutput.contains("SECRET-BINARY-PAYLOAD"))
        #expect(lifecycle.closeCallCount == 1)
    }

    @Test("cadence uses frame timestamps, ignores configuration, and resets on reconnect")
    func cadenceSemantics() throws {
        let tracker = StreamCadenceTracker()
        let firstEpoch = try ScreenStreamEpoch(rawValue: 7)
        let secondEpoch = try ScreenStreamEpoch(rawValue: 8)
        let geometry = try ScreenStreamGeometry(width: 1_170, height: 2_532)

        #expect(tracker.observe(.chunk(try streamChunk(
            .configuration,
            sequence: 1,
            capturedAt: 900_000_000,
            epoch: firstEpoch,
            geometry: geometry
        ))) == nil)
        #expect(tracker.observe(.chunk(try streamChunk(
            .keyframe,
            sequence: 2,
            capturedAt: 1_000_000_000,
            epoch: firstEpoch,
            geometry: geometry
        ))) == nil)
        let firstCadence = try #require(tracker.observe(.chunk(try streamChunk(
            .delta,
            sequence: 3,
            capturedAt: 1_020_000_000,
            epoch: firstEpoch,
            geometry: geometry
        ))))
        #expect(firstCadence.observedFrameCount == 2)
        #expect(firstCadence.averageIntervalNanoseconds == 20_000_000)
        #expect(firstCadence.averageFramesPerSecond == 50)

        #expect(tracker.observe(.reconnecting(ScreenStreamReconnect(
            attempt: 1,
            delayMilliseconds: 100,
            cause: .daemonUnavailable
        ))) == nil)
        #expect(tracker.observe(.chunk(try streamChunk(
            .keyframe,
            sequence: 4,
            capturedAt: 2_000_000_000,
            epoch: secondEpoch,
            geometry: geometry
        ))) == nil)
        let secondCadence = try #require(tracker.observe(.chunk(try streamChunk(
            .delta,
            sequence: 5,
            capturedAt: 2_010_000_000,
            epoch: secondEpoch,
            geometry: geometry
        ))))
        #expect(secondCadence.observedFrameCount == 2)
        #expect(secondCadence.averageIntervalNanoseconds == 10_000_000)
        #expect(secondCadence.averageFramesPerSecond == 100)
    }

    @Test("explicit and default durations close the stream exactly once", arguments: [true, false])
    func durationClosesOnce(explicit: Bool) async throws {
        let output = StreamOutputCapture()
        let lifecycle = try StreamLifecycle(events: [streamOpenedEvent()])
        let duration = StreamDurationCapture()
        let backend = StreamCommandBackend(
            devices: streamDeviceList([streamDevice(id: "ios:one")]),
            lifecycle: lifecycle
        )

        var arguments = ["stream", "--json"]
        if explicit { arguments += ["--duration", "1.25"] }
        try await TrailCommand.execute(
            arguments: arguments,
            environment: backend.environment(
                output: output,
                waitForInterrupt: waitForStreamTestCancellation,
                waitForDuration: { value in duration.record(value) }
            )
        )

        #expect(duration.value == (explicit ? .milliseconds(1_250) : .seconds(5)))
        #expect(lifecycle.closeCallCount == 1)
        #expect(lifecycle.consumerCancellationCount == 0)
        let last = try #require(output.standardOutput.split(separator: "\n").last)
        let envelope = try streamJSONObject(String(last))
        #expect(envelope["type"] as? String == "stream.stopped")
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(data["reason"] as? String == "duration_elapsed")
    }

    @Test("interrupt terminates deterministically and closes exactly once")
    func interruptClosesOnce() async throws {
        let output = StreamOutputCapture()
        let lifecycle = try StreamLifecycle(events: [streamOpenedEvent()])
        let backend = StreamCommandBackend(
            devices: streamDeviceList([streamDevice(id: "ios:one")]),
            lifecycle: lifecycle
        )

        try await TrailCommand.execute(
            arguments: ["stream", "--json"],
            environment: backend.environment(
                output: output,
                waitForInterrupt: {}
            )
        )

        #expect(lifecycle.closeCallCount == 1)
        #expect(lifecycle.consumerCancellationCount == 0)
        let last = try #require(output.standardOutput.split(separator: "\n").last)
        let envelope = try streamJSONObject(String(last))
        #expect(envelope["type"] as? String == "stream.stopped")
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(data["reason"] as? String == "interrupted")
    }

    @Test("remote terminal closes exactly once without a synthetic stop event")
    func remoteTerminalClosesOnce() async throws {
        let output = StreamOutputCapture()
        let lifecycle = try StreamLifecycle(events: streamTerminalEvents(deviceID: "ios:one"))
        let backend = StreamCommandBackend(
            devices: streamDeviceList([streamDevice(id: "ios:one")]),
            lifecycle: lifecycle
        )

        try await TrailCommand.execute(
            arguments: ["stream", "--json"],
            environment: backend.environment(
                output: output,
                waitForInterrupt: waitForStreamTestCancellation
            )
        )

        #expect(lifecycle.closeCallCount == 1)
        let types = try output.standardOutput.split(separator: "\n").map {
            try streamJSONObject(String($0))["type"] as? String
        }
        #expect(types == ["stream.opened", "stream.closed"])
    }

    @Test("typed stream errors remain typed and still close exactly once")
    func typedErrorClosesOnce() async throws {
        let output = StreamOutputCapture()
        let streamError = TrailClientError(
            code: .deviceChanged,
            message: "The simulator disappeared.",
            retryable: true
        )
        let lifecycle = try StreamLifecycle(events: [], terminalError: streamError)
        let backend = StreamCommandBackend(
            devices: streamDeviceList([streamDevice(id: "ios:one")]),
            lifecycle: lifecycle
        )

        await expectStreamFailure(
            arguments: ["stream", "--json"],
            environment: backend.environment(
                output: output,
                waitForInterrupt: waitForStreamTestCancellation
            )
        )

        #expect(lifecycle.closeCallCount == 1)
        let envelope = try streamJSONObject(output.standardOutput)
        #expect(envelope["type"] as? String == "error")
        let error = try #require(envelope["error"] as? [String: Any])
        #expect(error["code"] as? String == "device_changed")
        #expect(error["retryable"] as? Bool == true)
    }

    @Test("cleanup failure is diagnostic and never replaces the stream error")
    func cleanupFailurePreservesPrimaryError() async throws {
        let output = StreamOutputCapture()
        let streamError = TrailClientError(
            code: .protocolMismatch,
            message: "The stream protocol was invalid."
        )
        let closeError = TrailClientError(
            code: .daemonUnavailable,
            message: "The close acknowledgement was unavailable.",
            retryable: true
        )
        let lifecycle = try StreamLifecycle(
            events: [],
            terminalError: streamError,
            closeError: closeError
        )
        let backend = StreamCommandBackend(
            devices: streamDeviceList([streamDevice(id: "ios:one")]),
            lifecycle: lifecycle
        )

        await expectStreamFailure(
            arguments: ["stream", "--json"],
            environment: backend.environment(
                output: output,
                waitForInterrupt: waitForStreamTestCancellation
            )
        )

        #expect(lifecycle.closeCallCount == 1)
        let envelope = try streamJSONObject(output.standardOutput)
        let error = try #require(envelope["error"] as? [String: Any])
        #expect(error["code"] as? String == "protocol_mismatch")
        #expect(output.standardError.contains("diagnostic [cleanup_failed]"))
        #expect(output.standardError.contains("daemon_unavailable"))
    }

    @Test("close rethrowing the stream's own terminal error is not a cleanup failure")
    func closeRethrowingTerminalIsNotCleanupFailure() async throws {
        let output = StreamOutputCapture()
        let streamError = TrailClientError(
            code: .capabilityUnavailable,
            message: "The Android Emulator was not started by Trail.",
            correlationID: "terminal-correlation"
        )
        let lifecycle = try StreamLifecycle(
            events: [],
            terminalError: streamError,
            closeError: streamError
        )
        let backend = StreamCommandBackend(
            devices: streamDeviceList([streamDevice(id: "ios:one")]),
            lifecycle: lifecycle
        )

        await expectStreamFailure(
            arguments: ["stream", "--json"],
            environment: backend.environment(
                output: output,
                waitForInterrupt: waitForStreamTestCancellation
            )
        )

        let envelope = try streamJSONObject(output.standardOutput)
        let error = try #require(envelope["error"] as? [String: Any])
        #expect(error["code"] as? String == "capability_unavailable")
        #expect(!output.standardError.contains("cleanup_failed"))
    }

    @Test("output failure remains primary and closes exactly once")
    func outputFailureClosesOnce() async throws {
        let output = StreamOutputCapture()
        let lifecycle = try StreamLifecycle(events: [streamOpenedEvent()])
        let backend = StreamCommandBackend(
            devices: streamDeviceList([streamDevice(id: "ios:one")]),
            lifecycle: lifecycle
        )
        let outputError = TrailClientError(
            code: .internal,
            message: "The stream output destination failed."
        )

        await expectStreamFailure(
            arguments: ["stream", "--json"],
            environment: backend.environment(
                output: output,
                writeStreamOutput: { _ in throw outputError }
            )
        )

        #expect(lifecycle.closeCallCount == 1)
        let envelope = try streamJSONObject(output.standardOutput)
        let error = try #require(envelope["error"] as? [String: Any])
        #expect(error["code"] as? String == "internal")
        #expect(error["message"] as? String == "The stream output destination failed.")
    }
}

private final class StreamCommandBackend: Sendable {
    private struct State: Sendable {
        var calls: [String] = []
    }

    private let state = Mutex(State())
    private let deviceList: DeviceList
    private let lifecycle: StreamLifecycle

    init(devices: DeviceList, lifecycle: StreamLifecycle) {
        self.deviceList = devices
        self.lifecycle = lifecycle
    }

    var calls: [String] { state.withLock { $0.calls } }

    func environment(
        variables: [String: String] = [:],
        output: StreamOutputCapture,
        writeStreamOutput: (@Sendable (String) throws -> Void)? = nil,
        waitForInterrupt: @escaping @Sendable () async -> Void = waitForStreamTestCancellation,
        waitForDuration: @escaping @Sendable (Duration) async throws -> Void = { _ in
            await waitForStreamTestCancellation()
        },
        takeDaemonNotice: @escaping @Sendable () -> DaemonCoexistence.Notice? = { nil }
    ) -> TrailCommandEnvironment {
        TrailCommandEnvironment(
            variables: variables,
            daemonStatus: { .stopped },
            ensureDaemon: { throw streamUnexpectedOperation },
            shutdownDaemon: { throw streamUnexpectedOperation },
            devices: {
                self.record("devices")
                return self.deviceList
            },
            sessions: { throw streamUnexpectedOperation },
            probeSession: { _ in throw streamUnexpectedOperation },
            openSessionHold: { _ in throw streamUnexpectedOperation },
            openScreenStream: { deviceID in
                self.record("openScreenStream:\(deviceID)")
                return self.lifecycle.makeStream()
            },
            waitForInterrupt: waitForInterrupt,
            waitForDuration: waitForDuration,
            writeStreamOutput: writeStreamOutput,
            writeStandardOutput: { output.appendStandardOutput($0) },
            writeStandardError: { output.appendStandardError($0) },
            takeDaemonNotice: takeDaemonNotice
        )
    }

    private func record(_ call: String) {
        state.withLock { $0.calls.append(call) }
    }
}

private final class StreamLifecycle: Sendable {
    private struct State: Sendable {
        var closeCallCount = 0
        var consumerCancellationCount = 0
        var terminalEventEnqueued = false
    }

    private let opened: ScreenStreamOpened
    private let events: AsyncThrowingStream<ScreenStreamEvent, any Error>
    private let continuation: AsyncThrowingStream<ScreenStreamEvent, any Error>.Continuation
    private let closeError: TrailClientError?
    private let state = Mutex(State())

    init(
        events: [ScreenStreamEvent],
        terminalError: TrailClientError? = nil,
        closeError: TrailClientError? = nil
    ) throws {
        opened = ScreenStreamOpened(
            streamID: "stream-test",
            deviceID: "ios:one",
            sessionID: "session-test",
            generation: 4,
            reconnected: false
        )
        self.closeError = closeError
        let pair = AsyncThrowingStream<ScreenStreamEvent, any Error>.makeStream(
            bufferingPolicy: .unbounded
        )
        self.events = pair.stream
        continuation = pair.continuation
        for event in events {
            continuation.yield(event)
        }
        state.withLock { state in
            state.terminalEventEnqueued = events.contains(where: { event in
                if case .closed = event { return true }
                return false
            })
        }
        if let terminalError {
            continuation.finish(throwing: terminalError)
        } else if state.withLock({ $0.terminalEventEnqueued }) {
            continuation.finish()
        }
    }

    var closeCallCount: Int { state.withLock { $0.closeCallCount } }
    var consumerCancellationCount: Int {
        state.withLock { $0.consumerCancellationCount }
    }

    func makeStream() -> TrailCommandScreenStream {
        TrailCommandScreenStream(
            opened: opened,
            consumeEvents: { handler in
                defer { self.recordConsumerCompletion(cancelled: Task.isCancelled) }
                for try await event in self.events {
                    try handler(event)
                }
            },
            close: { try self.close() }
        )
    }

    private func close() throws {
        let outcome = state.withLock { state -> (cancelled: Bool, emitTerminal: Bool) in
            state.closeCallCount += 1
            if state.consumerCancellationCount > 0 {
                return (true, false)
            }
            let emitTerminal = !state.terminalEventEnqueued
            state.terminalEventEnqueued = true
            return (false, emitTerminal)
        }
        if outcome.cancelled {
            throw TrailClientError(
                code: .cancelled,
                message: "The fake Client consumer was cancelled before close."
            )
        }
        if outcome.emitTerminal {
            continuation.yield(
                .closed(
                    ScreenStreamClosed(
                        streamID: opened.streamID,
                        deviceID: opened.deviceID,
                        sessionID: opened.sessionID,
                        reason: .clientRequest
                    )
                )
            )
        }
        continuation.finish()
        if let closeError { throw closeError }
    }

    private func recordConsumerCompletion(cancelled: Bool) {
        guard cancelled else { return }
        state.withLock { $0.consumerCancellationCount += 1 }
    }
}

private final class StreamOutputCapture: Sendable {
    private struct State: Sendable {
        var standardOutput = ""
        var standardError = ""
    }

    private let state = Mutex(State())

    var standardOutput: String { state.withLock { $0.standardOutput } }
    var standardError: String { state.withLock { $0.standardError } }

    func appendStandardOutput(_ value: String) {
        state.withLock { $0.standardOutput += value }
    }

    func appendStandardError(_ value: String) {
        state.withLock { $0.standardError += value }
    }
}

private final class StreamDurationCapture: Sendable {
    private let storage = Mutex<Duration?>(nil)

    var value: Duration? { storage.withLock { $0 } }

    func record(_ duration: Duration) {
        storage.withLock { $0 = duration }
    }
}

private func waitForStreamTestCancellation() async {
    let pair = AsyncStream<Void>.makeStream()
    defer { pair.continuation.finish() }
    var iterator = pair.stream.makeAsyncIterator()
    _ = await iterator.next()
}

private func expectStreamFailure(
    arguments: [String],
    environment: TrailCommandEnvironment
) async {
    do {
        try await TrailCommand.execute(arguments: arguments, environment: environment)
        Issue.record("Expected stream command to fail: \(arguments.joined(separator: " "))")
    } catch {
        // The stable error event and stderr diagnostic are the observable contract.
    }
}

private func streamJSONObject(_ json: String) throws -> [String: Any] {
    let data = try #require(json.data(using: .utf8))
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func streamOpenedEvent(
    deviceID: String = "ios:one",
    reconnected: Bool = false
) -> ScreenStreamEvent {
    .opened(
        ScreenStreamOpened(
            streamID: reconnected ? "stream-reconnected" : "stream-test",
            deviceID: deviceID,
            sessionID: "session-test",
            generation: 4,
            reconnected: reconnected
        )
    )
}

private func streamTerminalEvents(deviceID: String) -> [ScreenStreamEvent] {
    [
        streamOpenedEvent(deviceID: deviceID),
        .closed(
            ScreenStreamClosed(
                streamID: "stream-test",
                deviceID: deviceID,
                sessionID: "session-test",
                reason: .disconnected
            )
        ),
    ]
}

private func streamCompleteEvents() throws -> [ScreenStreamEvent] {
    let epoch = try ScreenStreamEpoch(rawValue: 7)
    let geometry = try ScreenStreamGeometry(width: 1_170, height: 2_532)
    return [
        streamOpenedEvent(),
        .chunk(try streamChunk(
            .configuration,
            sequence: 1,
            capturedAt: 900_000_000,
            epoch: epoch,
            geometry: geometry
        )),
        .chunk(try streamChunk(
            .keyframe,
            sequence: 2,
            capturedAt: 1_000_000_000,
            epoch: epoch,
            geometry: geometry
        )),
        .ready(ScreenStreamReady(epoch: epoch, sequence: 2, geometry: geometry)),
        .chunk(try streamChunk(
            .delta,
            sequence: 3,
            capturedAt: 1_016_666_667,
            epoch: epoch,
            geometry: geometry
        )),
        .statistics(try streamStatistics(epoch: epoch)),
        .reconnecting(
            ScreenStreamReconnect(
                attempt: 1,
                delayMilliseconds: 100,
                cause: .daemonUnavailable
            )
        ),
        streamOpenedEvent(reconnected: true),
        .closed(
            ScreenStreamClosed(
                streamID: "stream-reconnected",
                deviceID: "ios:one",
                sessionID: "session-test",
                reason: .daemonShutdown
            )
        ),
    ]
}

private func streamStatistics(epoch: ScreenStreamEpoch) throws -> ScreenStreamStatistics {
    let histogram = try ScreenStreamDurationHistogram(
        sampleCount: 1,
        totalNanoseconds: 1_000,
        maximumNanoseconds: 1_000,
        cumulativeBucketCounts: Array(repeating: 1, count: 15)
    )
    return ScreenStreamStatistics(
        sampledAtMonotonicNanoseconds: 1_100_000_000,
        epoch: epoch,
        producer: ScreenStreamProducerStatistics(
            capturedFrameCount: 30,
            coalescedFrameCount: 1,
            producerDroppedFrameCount: 0,
            encodedFrameCount: 28,
            keyframeCount: 3,
            encodedByteCount: 42_000,
            stablePixelCopyCount: 28,
            stablePixelCopiedByteCount: 84_000,
            encodedPayloadMaterializationCount: 28,
            encodedPayloadMaterializedByteCount: 42_000,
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
            writtenMediaCount: 28,
            writtenMediaByteCount: 42_000,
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

private func streamChunk(
    _ kind: ScreenStreamChunkKind,
    sequence: UInt64,
    capturedAt: UInt64,
    epoch: ScreenStreamEpoch,
    geometry: ScreenStreamGeometry
) throws -> EncodedScreenChunk {
    try EncodedScreenChunk(
        kind: kind,
        codec: .h264,
        format: .avcc,
        epoch: epoch,
        sequence: sequence,
        capturedAtMonotonicNanoseconds: capturedAt,
        geometry: geometry,
        payload: Data("SECRET-BINARY-PAYLOAD".utf8)
    )
}

private let streamMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "correlation-stream-cli"
)

private func streamDeviceList(_ devices: [DeviceDescriptor]) -> DeviceList {
    DeviceList(devices: devices, diagnostics: [], metadata: streamMetadata)
}

private func streamDevice(id: String) -> DeviceDescriptor {
    DeviceDescriptor(
        deviceID: id,
        reference: String(id.prefix(7)),
        platform: .ios,
        environment: .simulator,
        name: id,
        runtime: "iOS 27.2",
        observedState: .started,
        bootIdentity: "boot-\(id)",
        sessionReadiness: .notProbed,
        diagnostic: nil,
        observedMonotonicNanoseconds: 1
    )
}

private let streamUnexpectedOperation = TrailClientError(
    code: .internal,
    message: "Unexpected stream-command test operation."
)
