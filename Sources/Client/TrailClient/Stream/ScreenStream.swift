import Foundation

public struct ScreenStreamOpened: Hashable, Sendable {
    public let streamID: String
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let reconnected: Bool

    public init(
        streamID: String,
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        reconnected: Bool
    ) {
        self.streamID = streamID
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.reconnected = reconnected
    }
}

public struct ScreenStreamReady: Hashable, Sendable {
    public let epoch: ScreenStreamEpoch
    public let sequence: UInt64
    public let geometry: ScreenStreamGeometry

    public init(epoch: ScreenStreamEpoch, sequence: UInt64, geometry: ScreenStreamGeometry) {
        self.epoch = epoch
        self.sequence = sequence
        self.geometry = geometry
    }
}

public struct ScreenStreamDurationHistogram: Codable, Hashable, Sendable {
    public static let bucketCount = 15

    public let sampleCount: UInt64
    public let totalNanoseconds: UInt64
    public let maximumNanoseconds: UInt64
    public let cumulativeBucketCounts: [UInt64]

    public init(
        sampleCount: UInt64,
        totalNanoseconds: UInt64,
        maximumNanoseconds: UInt64,
        cumulativeBucketCounts: [UInt64]
    ) throws {
        guard cumulativeBucketCounts.count == Self.bucketCount,
              cumulativeBucketCounts.elementsEqual(cumulativeBucketCounts.sorted()),
              cumulativeBucketCounts.last == sampleCount,
              (sampleCount > 0 || (totalNanoseconds == 0 && maximumNanoseconds == 0)),
              maximumNanoseconds <= totalNanoseconds
        else {
            throw TrailClientError(
                code: .protocolMismatch,
                message: "The screen stream duration histogram is invalid."
            )
        }
        self.sampleCount = sampleCount
        self.totalNanoseconds = totalNanoseconds
        self.maximumNanoseconds = maximumNanoseconds
        self.cumulativeBucketCounts = cumulativeBucketCounts
    }
}

public struct ScreenStreamProducerStatistics: Codable, Hashable, Sendable {
    public let capturedFrameCount: UInt64
    public let coalescedFrameCount: UInt64
    public let producerDroppedFrameCount: UInt64
    public let encodedFrameCount: UInt64
    public let keyframeCount: UInt64
    public let encodedByteCount: UInt64
    public let stablePixelCopyCount: UInt64
    public let stablePixelCopiedByteCount: UInt64
    public let encodedPayloadMaterializationCount: UInt64
    public let encodedPayloadMaterializedByteCount: UInt64
    public let activeSourceCount: UInt64
    public let activeEncoderCount: UInt64
    public let activeSubscriberCount: UInt64
    public let registeredFramebufferCallbackCount: UInt64
    public let encodeInFlightCount: UInt64
    public let pendingFrameCount: UInt64
    public let captureToEncodeStartNanoseconds: ScreenStreamDurationHistogram
    public let encodeNanoseconds: ScreenStreamDurationHistogram

    public init(
        capturedFrameCount: UInt64,
        coalescedFrameCount: UInt64,
        producerDroppedFrameCount: UInt64,
        encodedFrameCount: UInt64,
        keyframeCount: UInt64,
        encodedByteCount: UInt64,
        stablePixelCopyCount: UInt64,
        stablePixelCopiedByteCount: UInt64,
        encodedPayloadMaterializationCount: UInt64,
        encodedPayloadMaterializedByteCount: UInt64,
        activeSourceCount: UInt64,
        activeEncoderCount: UInt64,
        activeSubscriberCount: UInt64,
        registeredFramebufferCallbackCount: UInt64,
        encodeInFlightCount: UInt64,
        pendingFrameCount: UInt64,
        captureToEncodeStartNanoseconds: ScreenStreamDurationHistogram,
        encodeNanoseconds: ScreenStreamDurationHistogram
    ) {
        self.capturedFrameCount = capturedFrameCount
        self.coalescedFrameCount = coalescedFrameCount
        self.producerDroppedFrameCount = producerDroppedFrameCount
        self.encodedFrameCount = encodedFrameCount
        self.keyframeCount = keyframeCount
        self.encodedByteCount = encodedByteCount
        self.stablePixelCopyCount = stablePixelCopyCount
        self.stablePixelCopiedByteCount = stablePixelCopiedByteCount
        self.encodedPayloadMaterializationCount = encodedPayloadMaterializationCount
        self.encodedPayloadMaterializedByteCount = encodedPayloadMaterializedByteCount
        self.activeSourceCount = activeSourceCount
        self.activeEncoderCount = activeEncoderCount
        self.activeSubscriberCount = activeSubscriberCount
        self.registeredFramebufferCallbackCount = registeredFramebufferCallbackCount
        self.encodeInFlightCount = encodeInFlightCount
        self.pendingFrameCount = pendingFrameCount
        self.captureToEncodeStartNanoseconds = captureToEncodeStartNanoseconds
        self.encodeNanoseconds = encodeNanoseconds
    }
}

public struct ScreenStreamSubscriberStatistics: Codable, Hashable, Sendable {
    public let droppedFrameCount: UInt64
    public let resynchronizationCount: UInt64
    public let bufferedChunkCount: UInt64
    public let bufferedByteCount: UInt64
    public let awaitingKeyframeCount: UInt64
    public let queueNanoseconds: ScreenStreamDurationHistogram
    public let firstSynchronizationPointNanoseconds: ScreenStreamDurationHistogram

    public init(
        droppedFrameCount: UInt64,
        resynchronizationCount: UInt64,
        bufferedChunkCount: UInt64,
        bufferedByteCount: UInt64,
        awaitingKeyframeCount: UInt64,
        queueNanoseconds: ScreenStreamDurationHistogram,
        firstSynchronizationPointNanoseconds: ScreenStreamDurationHistogram
    ) {
        self.droppedFrameCount = droppedFrameCount
        self.resynchronizationCount = resynchronizationCount
        self.bufferedChunkCount = bufferedChunkCount
        self.bufferedByteCount = bufferedByteCount
        self.awaitingKeyframeCount = awaitingKeyframeCount
        self.queueNanoseconds = queueNanoseconds
        self.firstSynchronizationPointNanoseconds = firstSynchronizationPointNanoseconds
    }
}

public struct ScreenStreamTransportStatistics: Codable, Hashable, Sendable {
    public let writtenMediaCount: UInt64
    public let writtenMediaByteCount: UInt64
    public let wirePayloadMaterializationCount: UInt64
    public let wirePayloadMaterializedByteCount: UInt64
    public let bufferedElementCount: UInt64
    public let bufferedByteCount: UInt64
    public let writeInFlightCount: UInt64
    public let pendingSendCount: UInt64
    public let activeStreamTaskCount: UInt64
    public let queueNanoseconds: ScreenStreamDurationHistogram
    public let writeNanoseconds: ScreenStreamDurationHistogram

    public init(
        writtenMediaCount: UInt64,
        writtenMediaByteCount: UInt64,
        wirePayloadMaterializationCount: UInt64,
        wirePayloadMaterializedByteCount: UInt64,
        bufferedElementCount: UInt64,
        bufferedByteCount: UInt64,
        writeInFlightCount: UInt64,
        pendingSendCount: UInt64,
        activeStreamTaskCount: UInt64,
        queueNanoseconds: ScreenStreamDurationHistogram,
        writeNanoseconds: ScreenStreamDurationHistogram
    ) {
        self.writtenMediaCount = writtenMediaCount
        self.writtenMediaByteCount = writtenMediaByteCount
        self.wirePayloadMaterializationCount = wirePayloadMaterializationCount
        self.wirePayloadMaterializedByteCount = wirePayloadMaterializedByteCount
        self.bufferedElementCount = bufferedElementCount
        self.bufferedByteCount = bufferedByteCount
        self.writeInFlightCount = writeInFlightCount
        self.pendingSendCount = pendingSendCount
        self.activeStreamTaskCount = activeStreamTaskCount
        self.queueNanoseconds = queueNanoseconds
        self.writeNanoseconds = writeNanoseconds
    }
}

public struct ScreenStreamStatistics: Codable, Hashable, Sendable {
    public let sampledAtMonotonicNanoseconds: UInt64
    public let epoch: ScreenStreamEpoch
    public let producer: ScreenStreamProducerStatistics
    public let subscriber: ScreenStreamSubscriberStatistics
    public let transport: ScreenStreamTransportStatistics

    public init(
        sampledAtMonotonicNanoseconds: UInt64,
        epoch: ScreenStreamEpoch,
        producer: ScreenStreamProducerStatistics,
        subscriber: ScreenStreamSubscriberStatistics,
        transport: ScreenStreamTransportStatistics
    ) {
        self.sampledAtMonotonicNanoseconds = sampledAtMonotonicNanoseconds
        self.epoch = epoch
        self.producer = producer
        self.subscriber = subscriber
        self.transport = transport
    }
}

public struct ScreenStreamReconnect: Hashable, Sendable {
    public let attempt: Int
    public let delayMilliseconds: UInt64
    public let cause: TrailClientErrorCode

    public init(attempt: Int, delayMilliseconds: UInt64, cause: TrailClientErrorCode) {
        self.attempt = attempt
        self.delayMilliseconds = delayMilliseconds
        self.cause = cause
    }
}

public enum ScreenPointerPhase: String, Codable, Hashable, Sendable, CaseIterable {
    case began
    case moved
    case ended
    case cancelled
}

/// One finger of a live mirror frame. `id` stays the same while the finger is down; it may be
/// reused once the finger has ended or been cancelled.
public struct ScreenPointerContact: Hashable, Sendable {
    /// Highest finger identifier.
    public static let maximumIdentifier: UInt8 = 9

    public let id: UInt8
    public let phase: ScreenPointerPhase
    public let point: NormalizedPoint

    public init(id: UInt8, phase: ScreenPointerPhase, point: NormalizedPoint) throws {
        guard id <= Self.maximumIdentifier else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "A screen pointer contact ID must be 0 through \(Self.maximumIdentifier)."
            )
        }
        self.id = id
        self.phase = phase
        self.point = point
    }
}

/// One frame of a human gesture on the live mirror: every finger down in it, each with its own
/// phase, so fingers come down and lift one by one. Sequence starts at one for the first frame
/// (every contact `began`) and advances by exactly one until a frame whose contacts all lifted
/// (`ended`/`cancelled`). A lifted contact leaves the next frame; a finger still down appears in
/// every frame.
public struct ScreenPointerEvent: Hashable, Sendable {
    /// Most fingers down at once.
    public static let maximumFingerCount = 5

    public let gestureID: String
    public let sequence: UInt64
    /// Every finger of the frame, in a stable order (by first `began`).
    public let contacts: [ScreenPointerContact]

    public var points: [NormalizedPoint] { contacts.map(\.point) }
    /// The first finger: the whole gesture for a single finger.
    public var point: NormalizedPoint { contacts[0].point }
    public var fingerCount: Int { contacts.count }
    /// The frame as a whole: `began` when every contact began, `ended`/`cancelled` when every
    /// contact lifted (cancelled when any was), else `moved`.
    public var phase: ScreenPointerPhase {
        let phases = contacts.map(\.phase)
        if phases.allSatisfy({ $0 == .began }) { return .began }
        if phases.allSatisfy({ $0 == .ended || $0 == .cancelled }) {
            return phases.contains(.cancelled) ? .cancelled : .ended
        }
        return .moved
    }
    /// The frame lifts every finger: the gesture's last frame.
    public var isFinal: Bool { contacts.allSatisfy { $0.phase == .ended || $0.phase == .cancelled } }

    public init(
        gestureID: String,
        sequence: UInt64,
        phase: ScreenPointerPhase,
        point: NormalizedPoint
    ) throws {
        try self.init(gestureID: gestureID, sequence: sequence, phase: phase, points: [point])
    }

    /// Fingers that come down and lift together (ids 0...N-1, all in `phase`).
    public init(
        gestureID: String,
        sequence: UInt64,
        phase: ScreenPointerPhase,
        points: [NormalizedPoint]
    ) throws {
        guard points.count <= Self.maximumFingerCount else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "A screen pointer frame carries 1 through \(Self.maximumFingerCount) fingers."
            )
        }
        try self.init(
            gestureID: gestureID,
            sequence: sequence,
            contacts: points.enumerated().map { index, point in
                try ScreenPointerContact(id: UInt8(index), phase: phase, point: point)
            }
        )
    }

    public init(gestureID: String, sequence: UInt64, contacts: [ScreenPointerContact]) throws {
        guard !gestureID.isEmpty, gestureID.utf8.count <= 256 else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The screen pointer gesture ID must contain 1 through 256 UTF-8 bytes."
            )
        }
        guard sequence > 0 else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The screen pointer sequence must be positive."
            )
        }
        guard (1 ... Self.maximumFingerCount).contains(contacts.count) else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "A screen pointer frame carries 1 through \(Self.maximumFingerCount) fingers."
            )
        }
        guard Set(contacts.map(\.id)).count == contacts.count else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "A screen pointer frame repeats a contact ID."
            )
        }
        self.gestureID = gestureID
        self.sequence = sequence
        self.contacts = contacts
    }
}

public enum ScreenStreamCommand: Hashable, Sendable {
    case type(String)
    case home
    case back
    case appSwitcher
    case shake
    /// A foldable's hinge angle (0 closed, 180 flat), applied at once with no sweep and no wait
    /// for a panel to light. For live controls; poses stay finite fold changes.
    case hinge(degrees: Double)
    /// A foldable's physical orientation, applied at once.
    case orientation(DevicePhysicalOrientation)
    /// One edge of a hardware button a person holds live. The daemon releases
    /// every button still down when the stream closes.
    case button(HardwareButton, HardwareButtonPhase)
}

public enum ScreenStreamCloseReason: String, Codable, Hashable, Sendable, CaseIterable {
    case clientRequest
    case disconnected
    case cancelled
    case daemonShutdown
    case invalidated
}

public struct ScreenStreamClosed: Hashable, Sendable {
    public let streamID: String
    public let deviceID: String
    public let sessionID: String
    public let reason: ScreenStreamCloseReason

    public init(
        streamID: String,
        deviceID: String,
        sessionID: String,
        reason: ScreenStreamCloseReason
    ) {
        self.streamID = streamID
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.reason = reason
    }
}

/// A touch dispatched on the device by anyone but this stream's own lease, live
/// (`stream.touch`): an Input action with its whole path as it is dispatched (an element action
/// once its point resolved), or one frame of another mirror's pointer. A mirror draws it as it
/// draws its own touch. Best effort: a client that lags loses the oldest.
public struct ScreenTouch: Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case tap
        case doubleTap
        case longPress
        case swipe
        case drag
        /// One frame of another mirror's live pointer (`contacts`).
        case pointer
    }

    public enum Driver: String, Codable, Hashable, Sendable, CaseIterable {
        /// A person through the desktop.
        case human
        /// The CLI, MCP, REST or a script.
        case agent
    }

    /// Upright and normalized, at milliseconds from the finger going down.
    public struct Point: Hashable, Sendable {
        public let x: Double
        public let y: Double
        public let milliseconds: UInt64

        public init(x: Double, y: Double, milliseconds: UInt64) {
            self.x = x
            self.y = y
            self.milliseconds = milliseconds
        }
    }

    /// The Input action's id, or the pointer's gesture id.
    public let touchID: String
    public let kind: Kind
    public let driver: Driver
    /// A gesture's path; empty for a pointer.
    public let points: [Point]
    /// A gesture's length; the finger lifts at `max(duration, last point)`. Nil for a pointer.
    public let durationMilliseconds: UInt64?
    /// A pointer frame's fingers, each with its own phase; empty for a gesture.
    public let contacts: [ScreenPointerContact]
    /// The client that made the touch; nil when the daemon could not name it.
    public let author: TrailClientAuthor?

    public init(
        touchID: String,
        kind: Kind,
        driver: Driver,
        points: [Point],
        durationMilliseconds: UInt64?,
        contacts: [ScreenPointerContact] = [],
        author: TrailClientAuthor? = nil
    ) {
        self.touchID = touchID
        self.kind = kind
        self.driver = driver
        self.points = points
        self.durationMilliseconds = durationMilliseconds
        self.contacts = contacts
        self.author = author
    }
}

/// A client as another client sees it (who touched, who uses the device).
public struct TrailClientAuthor: Codable, Hashable, Sendable {
    public let kind: TrailClientKind
    /// Stable for the client's session: what a mirror keys its color and shape by.
    public let instanceID: String
    /// Data, never localized; nil when the client sent none.
    public let name: String?

    public init(kind: TrailClientKind, instanceID: String, name: String?) {
        self.kind = kind
        self.instanceID = instanceID
        self.name = name
    }

    enum CodingKeys: String, CodingKey {
        case kind
        case instanceID = "instanceId"
        case name
    }
}

public enum ScreenStreamEvent: Hashable, Sendable {
    case opened(ScreenStreamOpened)
    case ready(ScreenStreamReady)
    case chunk(EncodedScreenChunk)
    /// A multi-panel device's other panel while it draws during a fold. Its own
    /// H.264 sequence (configuration, keyframe, deltas), in the panel's native buffer layout;
    /// best effort, so it may resume only at its next keyframe.
    case companion(EncodedScreenChunk)
    case statistics(ScreenStreamStatistics)
    /// A touch someone else dispatched on the device (`ScreenTouch`).
    case touch(ScreenTouch)
    case reconnecting(ScreenStreamReconnect)
    case closed(ScreenStreamClosed)
}

public struct ScreenStreamEventSequence: AsyncSequence, Sendable {
    public typealias Element = ScreenStreamEvent

    private let state: ScreenStreamConnectionState

    init(state: ScreenStreamConnectionState) {
        self.state = state
    }

    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(state: state)
    }

    public struct AsyncIterator: AsyncIteratorProtocol, Sendable {
        private let state: ScreenStreamConnectionState
        private let iteratorID: UUID

        fileprivate init(state: ScreenStreamConnectionState) {
            self.state = state
            self.iteratorID = UUID()
        }

        public mutating func next() async throws -> ScreenStreamEvent? {
            try await state.next(iteratorID: iteratorID)
        }
    }
}

/// One connection-scoped screen stream. Calling `close()` releases its Runtime Session lease.
public final class ScreenStream: Sendable {
    public let opened: ScreenStreamOpened
    public let events: ScreenStreamEventSequence

    private let state: ScreenStreamConnectionState

    init(opened: ScreenStreamOpened, state: ScreenStreamConnectionState) {
        self.opened = opened
        self.state = state
        self.events = ScreenStreamEventSequence(state: state)
    }

    public func requestKeyframe() async throws {
        try await state.requestKeyframe()
    }

    /// The most pictures per second this viewer needs; nil is every picture. A device whose video
    /// has one fixed rate ignores it.
    public func setRate(maximumFramesPerSecond: Int?) async throws {
        try await state.setRate(maximumFramesPerSecond: maximumFramesPerSecond)
    }

    /// Verifies that the daemon still owns and serves this connection-scoped stream.
    public func ping() async throws {
        try await state.ping()
    }

    /// Sends one ordered human pointer phase over the stream's existing Session lease.
    public func sendPointer(_ event: ScreenPointerEvent) async throws {
        try await state.sendPointer(event)
    }

    /// Sends one confirmed atomic input through the stream's existing Session lease.
    public func sendCommand(_ command: ScreenStreamCommand) async throws {
        try await state.sendCommand(command)
    }

    /// Closes the WebSocket and releases the connection-scoped Session. Idempotent.
    public func close() async throws {
        try await state.close()
    }

    deinit {
        let state = self.state
        Task { await state.cancelFromDeinit() }
    }
}
