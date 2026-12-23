import ArgumentParser
import Foundation
import TrailClient
import TrailInstallation

struct TrailCommandOutput: Sendable {
    private let environment: TrailCommandEnvironment

    init(environment: TrailCommandEnvironment) {
        self.environment = environment
    }

    func success<Payload: Encodable>(
        command: String,
        payload: Payload,
        json: Bool,
        human: String
    ) throws {
        let notice = takeNotice()
        if json {
            try writeJSON(
                SuccessEnvelope(command: command, data: payload, notice: notice?.rawValue),
                to: environment.writeStandardOutput
            )
        } else {
            environment.writeStandardOutput(terminated(human))
        }
    }

    /// A result as its brief type (built once in `TrailClient`, as MCP does) and its text; the
    /// JSON envelope carries the brief as `data` (agent-surface-diet: answers are always brief).
    func result<Brief: Encodable>(
        command: String,
        json: Bool,
        brief: Brief,
        human: @autoclosure () -> String
    ) throws {
        try success(command: command, payload: brief, json: json, human: human())
    }

    func holdEvent(_ event: SessionHoldEvent, json: Bool) throws {
        // The first event of the process carries the coexistence notice, like a one-shot result.
        let notice = takeNotice()?.rawValue
        if json {
            switch event {
            case let .acquired(sequence, correlationID, session):
                try writeJSON(
                    HoldEventEnvelope(
                        type: "session.acquired",
                        sequence: sequence,
                        correlationID: correlationID,
                        data: HoldAcquiredData(session: session),
                        notice: notice
                    ),
                    to: environment.writeStandardOutput
                )
            case let .released(sequence, correlationID, deviceID, sessionID, reason):
                try writeJSON(
                    HoldEventEnvelope(
                        type: "session.released",
                        sequence: sequence,
                        correlationID: correlationID,
                        data: HoldReleasedData(
                            deviceID: deviceID,
                            sessionID: sessionID,
                            reason: reason
                        ),
                        notice: notice
                    ),
                    to: environment.writeStandardOutput
                )
            }
        } else {
            switch event {
            case let .acquired(_, _, session):
                environment.writeStandardOutput(
                    "Session acquired for \(session.deviceID) (\(session.sessionID)). "
                        + "Press Ctrl-C to release.\n"
                )
            case let .released(_, _, deviceID, sessionID, reason):
                environment.writeStandardOutput(
                    "Session released for \(deviceID) (\(sessionID)): \(reason.rawValue).\n"
                )
            }
        }
    }

    func streamEvent(
        _ event: ScreenStreamEvent,
        cadence: StreamCadenceSnapshot?,
        json: Bool
    ) throws {
        // The first event of the process carries the coexistence notice, like a one-shot result.
        let notice = takeNotice()?.rawValue
        if json {
            switch event {
            case let .opened(opened):
                try writeJSON(
                    StreamEventEnvelope(
                        type: "stream.opened",
                        data: StreamOpenedData(opened),
                        notice: notice
                    ),
                    to: environment.writeStreamOutput
                )
            case let .ready(ready):
                try writeJSON(
                    StreamEventEnvelope(
                        type: "stream.ready",
                        data: StreamReadyData(ready),
                        notice: notice
                    ),
                    to: environment.writeStreamOutput
                )
            case let .chunk(chunk):
                try writeJSON(
                    StreamEventEnvelope(
                        type: "stream.chunk",
                        data: StreamChunkData(chunk, cadence: cadence),
                        notice: notice
                    ),
                    to: environment.writeStreamOutput
                )
            case let .companion(chunk):
                try writeJSON(
                    StreamEventEnvelope(
                        type: "stream.companion",
                        data: StreamChunkData(chunk, cadence: nil),
                        notice: notice
                    ),
                    to: environment.writeStreamOutput
                )
            case let .statistics(statistics):
                try writeJSON(
                    StreamEventEnvelope(
                        type: "stream.statistics",
                        data: StreamStatisticsData(statistics, cadence: cadence),
                        notice: notice
                    ),
                    to: environment.writeStreamOutput
                )
            case let .touch(touch):
                try writeJSON(
                    StreamEventEnvelope(
                        type: "stream.touch",
                        data: StreamTouchData(touch),
                        notice: notice
                    ),
                    to: environment.writeStreamOutput
                )
            case let .reconnecting(reconnect):
                try writeJSON(
                    StreamEventEnvelope(
                        type: "stream.reconnecting",
                        data: StreamReconnectData(reconnect),
                        notice: notice
                    ),
                    to: environment.writeStreamOutput
                )
            case let .closed(closed):
                try writeJSON(
                    StreamEventEnvelope(
                        type: "stream.closed",
                        data: StreamClosedData(closed),
                        notice: notice
                    ),
                    to: environment.writeStreamOutput
                )
            }
            return
        }

        switch event {
        case let .opened(opened):
            let reconnect = opened.reconnected ? " (reconnected)" : ""
            try environment.writeStreamOutput(
                "Stream opened for \(opened.deviceID) "
                    + "(stream \(opened.streamID), session \(opened.sessionID), "
                    + "generation \(opened.generation))\(reconnect).\n"
            )
        case let .ready(ready):
            try environment.writeStreamOutput(
                "Stream ready after first frame: epoch=\(ready.epoch.rawValue) "
                    + "sequence=\(ready.sequence) "
                    + "dimensions=\(ready.geometry.width)x\(ready.geometry.height).\n"
            )
        case let .chunk(chunk):
            let cadenceDescription = cadence.map { " " + streamCadenceDescription($0) } ?? ""
            try environment.writeStreamOutput(
                "\(chunk.kind.rawValue): codec=\(chunk.codec.rawValue) "
                    + "format=\(chunk.format.rawValue) epoch=\(chunk.epoch.rawValue) "
                    + "sequence=\(chunk.sequence) "
                    + "timestamp=\(chunk.capturedAtMonotonicNanoseconds)ns "
                    + "dimensions=\(chunk.geometry.width)x\(chunk.geometry.height) "
                    + "bytes=\(chunk.payload.count)\(cadenceDescription).\n"
            )
        case let .companion(chunk):
            try environment.writeStreamOutput(
                "companion \(chunk.kind.rawValue): epoch=\(chunk.epoch.rawValue) "
                    + "sequence=\(chunk.sequence) "
                    + "dimensions=\(chunk.geometry.width)x\(chunk.geometry.height) "
                    + "bytes=\(chunk.payload.count).\n"
            )
        case let .statistics(statistics):
            let cadenceDescription = cadence.map(streamCadenceDescription)
                ?? "cadence=unavailable"
            try environment.writeStreamOutput(
                "Stream statistics: epoch=\(statistics.epoch.rawValue) "
                    + "sampledAt=\(statistics.sampledAtMonotonicNanoseconds)ns "
                    + "captured=\(statistics.producer.capturedFrameCount) "
                    + "encoded=\(statistics.producer.encodedFrameCount) "
                    + "coalesced=\(statistics.producer.coalescedFrameCount) "
                    + "dropped=\(statistics.subscriber.droppedFrameCount) "
                    + "keyframes=\(statistics.producer.keyframeCount) "
                    + "bytes=\(statistics.producer.encodedByteCount) "
                    + "\(cadenceDescription).\n"
            )
        case let .touch(touch):
            // A pointer frame lists each finger with its phase; a gesture lists its path.
            let points = touch.kind == .pointer
                ? touch.contacts
                .map {
                    "#\($0.id):\($0.phase.rawValue)"
                        + "(\(streamTouchCoordinate($0.point.x)),\(streamTouchCoordinate($0.point.y)))"
                }
                .joined(separator: " ")
                : touch.points
                .map { "(\(streamTouchCoordinate($0.x)),\(streamTouchCoordinate($0.y)))@\($0.milliseconds)ms" }
                .joined(separator: " ")
            let duration = touch.durationMilliseconds.map { " duration=\($0)ms" } ?? ""
            let author = touch.author.map { " author=\(streamTouchAuthor($0))" } ?? ""
            try environment.writeStreamOutput(
                "Touch \(touch.kind.rawValue) by \(touch.driver.rawValue): "
                    + "id=\(touch.touchID)\(duration)\(author) points=\(points).\n"
            )
        case let .reconnecting(reconnect):
            try environment.writeStreamOutput(
                "Stream reconnecting: attempt=\(reconnect.attempt) "
                    + "delay=\(reconnect.delayMilliseconds)ms "
                    + "cause=\(reconnect.cause.rawValue).\n"
            )
        case let .closed(closed):
            try environment.writeStreamOutput(
                "Stream closed for \(closed.deviceID) (stream \(closed.streamID), "
                    + "session \(closed.sessionID)): \(closed.reason.rawValue).\n"
            )
        }
    }

    private func streamCadenceDescription(_ cadence: StreamCadenceSnapshot) -> String {
        let framesPerSecond = String(
            format: "%.2f",
            locale: Locale(identifier: "en_US_POSIX"),
            cadence.averageFramesPerSecond
        )
        return "cadence=\(framesPerSecond)fps "
            + "averageInterval=\(cadence.averageIntervalNanoseconds)ns "
            + "observedFrames=\(cadence.observedFrameCount)"
    }

    func streamStopped(_ termination: StreamTermination, json: Bool) throws {
        guard termination != .remoteClosed else { return }
        if json {
            try writeJSON(
                StreamEventEnvelope(
                    type: "stream.stopped",
                    data: StreamStoppedData(reason: termination.rawValue)
                ),
                to: environment.writeStreamOutput
            )
        } else {
            try environment.writeStreamOutput(
                termination == .interrupted
                    ? "Stream stopped after interrupt.\n"
                    : "Stream stopped after its duration elapsed.\n"
            )
        }
    }

    func diagnostics(_ diagnostics: [SafeDiagnostic]) {
        for diagnostic in diagnostics {
            let fields = diagnostic.fields
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: " ")
            let suffix = fields.isEmpty ? "" : " (\(fields))"
            environment.writeStandardError(
                "diagnostic [\(diagnostic.code)]: \(diagnostic.message)\(suffix)\n"
            )
        }
    }

    func diagnostic(code: String, message: String) {
        environment.writeStandardError("diagnostic [\(code)]: \(message)\n")
    }

    func failure(command: String, error: any Error, json: Bool) {
        let notice = takeNotice()
        let normalized = normalize(error)
        if json {
            do {
                if command == "session.hold" {
                    try writeJSON(
                        HoldFailureEnvelope(error: normalized, notice: notice?.rawValue),
                        to: environment.writeStandardOutput
                    )
                } else if command == "stream" {
                    try writeJSON(
                        StreamFailureEnvelope(error: normalized, notice: notice?.rawValue),
                        to: environment.writeStandardOutput
                    )
                } else {
                    try writeJSON(
                        FailureEnvelope(command: command, error: normalized, notice: notice?.rawValue),
                        to: environment.writeStandardOutput
                    )
                }
            } catch {
                environment.writeStandardError(
                    "error [internal]: The JSON error envelope could not be encoded.\n"
                )
            }
        }
        environment.writeStandardError(
            "error [\(normalized.code)]: \(normalized.message)\n"
        )
        let remediation = normalized.details.first { $0.key == "remediation" }
        // A specific scroll repair takes precedence over generic advice to retry the query.
        let hasScrollHint = command == "scroll" && normalized.code == TrailClientErrorCode.targetNotFound.rawValue
            && remediation != nil
        if !hasScrollHint, let guidance = (error as? TrailClientError)?.guidance(for: .cli) {
            environment.writeStandardError("next: \(guidance)\n")
        }
        // A repair the person can run belongs in front of them, not only in `--json`. Someone whose
        // Mac carried only Xcode 26 read "point Trail at an Xcode 27", had none, and never saw the
        // command that would fix the machine, because it crossed the wire as a detail and the CLI
        // printed only the message.
        if let remediation {
            environment.writeStandardError("remediation: \(remediation.value)\n")
        }
        // The rest of the evidence (cause, reason, swipes, candidateCount…) is for the reader
        // too; keys that can carry typed text or selectors are filtered out by key.
        let detailLines = normalized.code == TrailClientErrorCode.confirmationRequired.rawValue
            ? TrailCommandErrorDetails.confirmationLines(for: normalized.details)
            : TrailCommandErrorDetails.lines(for: normalized.details)
        for line in detailLines {
            environment.writeStandardError(line + "\n")
        }
        // The id that ties this error to the daemon's log lines, as the Desktop shows and copies it.
        if !TrailErrorReport.isPlaceholder(correlationID: normalized.correlationID) {
            environment.writeStandardError("  correlationId: \(normalized.correlationID)\n")
        }
    }

    /// Takes the client's coexistence notice (once per process) and warns about it on standard
    /// error. The caller puts the returned value in its `--json` envelope.
    private func takeNotice() -> DaemonCoexistence.Notice? {
        guard let notice = environment.takeDaemonNotice() else { return nil }
        environment.writeStandardError("warning [\(notice.rawValue)]: \(notice.message)\n")
        return notice
    }

    func cleanupFailure(_ error: any Error, operation: String) {
        let normalized = normalize(error)
        environment.writeStandardError(
            "diagnostic [cleanup_failed]: \(operation) failed: "
                + "\(normalized.code): \(normalized.message)\n"
        )
    }

    private func writeJSON<Value: Encodable>(
        _ value: Value,
        to destination: @Sendable (String) throws -> Void
    ) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        guard let line = String(data: data, encoding: .utf8) else {
            throw TrailClientError(
                code: .internal,
                message: "The CLI JSON output could not be represented as UTF-8."
            )
        }
        try destination(line + "\n")
    }

    private func normalize(_ error: any Error) -> CommandErrorPayload {
        if let error = error as? TrailClientError {
            return CommandErrorPayload(
                code: error.code.rawValue,
                message: error.message,
                retryable: error.retryable,
                correlationID: error.correlationID,
                details: error.details,
                causes: error.causes.map(\.rawValue)
            )
        }
        if error is CancellationError {
            return CommandErrorPayload(
                code: TrailClientErrorCode.cancelled.rawValue,
                message: "The CLI operation was cancelled.",
                retryable: false,
                correlationID: "cli",
                details: [],
                causes: []
            )
        }
        return CommandErrorPayload(
            code: TrailClientErrorCode.internal.rawValue,
            message: "The CLI operation failed.",
            retryable: false,
            correlationID: "cli",
            details: [],
            causes: [TrailClientErrorCode.internal.rawValue]
        )
    }

    private func terminated(_ value: String) -> String {
        value.hasSuffix("\n") ? value : value + "\n"
    }
}

private struct SuccessEnvelope<Payload: Encodable>: Encodable {
    let schemaVersion = 1
    let command: String
    let status = "success"
    let data: Payload
    /// `DaemonCoexistence.Notice` raw value; absent when the client observed none.
    let notice: String?
}

private struct FailureEnvelope: Encodable {
    let schemaVersion = 1
    let command: String
    let status = "error"
    let error: CommandErrorPayload
    /// `DaemonCoexistence.Notice` raw value; absent when the client observed none.
    let notice: String?
}

private struct HoldFailureEnvelope: Encodable {
    let schemaVersion = 1
    let command = "session.hold"
    let type = "error"
    let error: CommandErrorPayload
    /// `DaemonCoexistence.Notice` raw value; absent when the client observed none.
    let notice: String?
}

private struct StreamFailureEnvelope: Encodable {
    let schemaVersion = 1
    let command = "stream"
    let type = "error"
    let error: CommandErrorPayload
    /// `DaemonCoexistence.Notice` raw value; absent when the client observed none.
    let notice: String?
}

private struct CommandErrorPayload: Encodable {
    let code: String
    let message: String
    let retryable: Bool
    let correlationID: String
    let details: [TrailErrorDetail]
    let causes: [String]

    private enum CodingKeys: String, CodingKey {
        case code
        case message
        case retryable
        case correlationID = "correlationId"
        case details
        case causes
    }
}

private struct HoldEventEnvelope<Payload: Encodable>: Encodable {
    let schemaVersion = 1
    let command = "session.hold"
    let type: String
    let sequence: UInt64
    let correlationID: String
    let data: Payload
    /// `DaemonCoexistence.Notice` raw value, on the first event only; absent when none.
    var notice: String? = nil

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case command
        case type
        case sequence
        case correlationID = "correlationId"
        case data
        case notice
    }
}

private struct HoldAcquiredData: Encodable {
    let session: SessionSnapshot
}

private struct HoldReleasedData: Encodable {
    let deviceID: String
    let sessionID: String
    let reason: SessionHoldReleaseReason

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case reason
    }
}

private struct StreamEventEnvelope<Payload: Encodable>: Encodable {
    let schemaVersion = 1
    let command = "stream"
    let type: String
    let data: Payload
    /// `DaemonCoexistence.Notice` raw value, on the first event only; absent when none.
    var notice: String? = nil
}

private struct StreamOpenedData: Encodable {
    let streamID: String
    let deviceID: String
    let sessionID: String
    let generation: UInt64
    let reconnected: Bool

    init(_ opened: ScreenStreamOpened) {
        streamID = opened.streamID
        deviceID = opened.deviceID
        sessionID = opened.sessionID
        generation = opened.generation
        reconnected = opened.reconnected
    }

    private enum CodingKeys: String, CodingKey {
        case streamID = "streamId"
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case generation
        case reconnected
    }
}

private struct StreamReadyData: Encodable {
    let epoch: UInt64
    let sequence: UInt64
    let geometry: StreamGeometryData

    init(_ ready: ScreenStreamReady) {
        epoch = ready.epoch.rawValue
        sequence = ready.sequence
        geometry = StreamGeometryData(ready.geometry)
    }
}

private struct StreamChunkData: Encodable {
    let kind: String
    let codec: String
    let format: String
    let epoch: UInt64
    let sequence: UInt64
    let capturedAtMonotonicNanoseconds: UInt64
    let geometry: StreamGeometryData
    let byteCount: Int
    let cadence: StreamCadenceData?

    init(_ chunk: EncodedScreenChunk, cadence: StreamCadenceSnapshot?) {
        kind = chunk.kind.rawValue
        codec = chunk.codec.rawValue
        format = chunk.format.rawValue
        epoch = chunk.epoch.rawValue
        sequence = chunk.sequence
        capturedAtMonotonicNanoseconds = chunk.capturedAtMonotonicNanoseconds
        geometry = StreamGeometryData(chunk.geometry)
        byteCount = chunk.payload.count
        self.cadence = cadence.map(StreamCadenceData.init)
    }
}

private struct StreamGeometryData: Encodable {
    let width: Int
    let height: Int
    /// The interface's turn on the panel the epoch declares; absent when the
    /// daemon declares none.
    let contentRotation: Int?

    init(_ geometry: ScreenStreamGeometry) {
        width = geometry.width
        height = geometry.height
        contentRotation = geometry.contentRotation
    }
}

private struct StreamStatisticsData: Encodable {
    let sampledAtMonotonicNanoseconds: UInt64
    let epoch: UInt64
    let producer: ScreenStreamProducerStatistics
    let subscriber: ScreenStreamSubscriberStatistics
    let transport: ScreenStreamTransportStatistics
    let cadence: StreamCadenceData?

    init(_ statistics: ScreenStreamStatistics, cadence: StreamCadenceSnapshot?) {
        sampledAtMonotonicNanoseconds = statistics.sampledAtMonotonicNanoseconds
        epoch = statistics.epoch.rawValue
        producer = statistics.producer
        subscriber = statistics.subscriber
        transport = statistics.transport
        self.cadence = cadence.map(StreamCadenceData.init)
    }
}

private struct StreamCadenceData: Encodable {
    let source = "captured_frame_timestamps"
    let observedFrameCount: UInt64
    let elapsedNanoseconds: UInt64
    let averageIntervalNanoseconds: UInt64
    let averageFramesPerSecond: Double

    init(_ cadence: StreamCadenceSnapshot) {
        observedFrameCount = cadence.observedFrameCount
        elapsedNanoseconds = cadence.elapsedNanoseconds
        averageIntervalNanoseconds = cadence.averageIntervalNanoseconds
        averageFramesPerSecond = cadence.averageFramesPerSecond
    }
}

private struct StreamReconnectData: Encodable {
    let attempt: Int
    let delayMilliseconds: UInt64
    let cause: String

    init(_ reconnect: ScreenStreamReconnect) {
        attempt = reconnect.attempt
        delayMilliseconds = reconnect.delayMilliseconds
        cause = reconnect.cause.rawValue
    }
}

private struct StreamTouchData: Encodable {
    struct Point: Encodable {
        let x: Double
        let y: Double
        let milliseconds: UInt64
    }

    let touchID: String
    let kind: String
    let driver: String
    let points: [Point]
    let durationMilliseconds: UInt64?
    let contacts: [Contact]?
    let author: TrailClientAuthor?

    struct Contact: Encodable {
        let id: UInt8
        let phase: String
        let x: Double
        let y: Double
    }

    init(_ touch: ScreenTouch) {
        author = touch.author
        touchID = touch.touchID
        kind = touch.kind.rawValue
        driver = touch.driver.rawValue
        points = touch.points.map { Point(x: $0.x, y: $0.y, milliseconds: $0.milliseconds) }
        durationMilliseconds = touch.durationMilliseconds
        // A pointer frame's fingers; a gesture has none.
        contacts = touch.kind == .pointer
            ? touch.contacts.map { Contact(id: $0.id, phase: $0.phase.rawValue, x: $0.point.x, y: $0.point.y) }
            : nil
    }
}

/// A normalized coordinate with three decimals, the same in every locale.
private func streamTouchCoordinate(_ value: Double) -> String {
    String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
}

private struct StreamClosedData: Encodable {
    let streamID: String
    let deviceID: String
    let sessionID: String
    let reason: String

    init(_ closed: ScreenStreamClosed) {
        streamID = closed.streamID
        deviceID = closed.deviceID
        sessionID = closed.sessionID
        reason = closed.reason.rawValue
    }

    private enum CodingKeys: String, CodingKey {
        case streamID = "streamId"
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case reason
    }
}

private struct StreamStoppedData: Encodable {
    let reason: String
}

struct DaemonStatusOutput: Encodable {
    let state: String
    let daemon: RunningDaemon?
    let reason: String?
    var hostReadiness: HostReadinessReport? = nil
}

struct DaemonStopOutput: Encodable {
    let state: String
    let shutdown: DaemonShutdownResult?
}

/// `"Claude Code" (cli cli-claude-…)`, or `cli cli-…` for a client without a name.
func streamTouchAuthor(_ author: TrailClientAuthor) -> String {
    let id = "\(author.kind.rawValue) \(author.instanceID)"
    guard let name = author.name else { return id }
    return "\"\(name)\" (\(id))"
}
