import Foundation
import TrailRuntime
import TrailAPITypes

enum DaemonScreenStreamOutbound: Sendable, Hashable {
    case text(String, terminal: Bool)
    case binary(ScreenStreamWireSegments)
    /// Configuration + first IDR are one bounded mailbox admission, while remaining two
    /// independent WebSocket binary messages on the wire.
    case binarySynchronizationPoint(
        configuration: ScreenStreamWireSegments,
        keyframe: ScreenStreamWireSegments
    )

    var isTerminal: Bool {
        if case let .text(_, terminal) = self { return terminal }
        return false
    }
}

enum DaemonScreenStreamCloseDisposition: Sendable, Hashable {
    case normal
    case goingAway
    case protocolError
    case policyViolation
    case messageTooLarge
    case unexpectedServerError
}

enum DaemonScreenStreamWireProtocol {
    static func validate(_ selected: ProtocolVersion) throws {
        guard selected == ProtocolVersion.current else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Screen streaming speaks another Trail protocol."
            )
        }
    }
}

/// Transport-neutral state machine for `/v0/screen-streams`.
actor DaemonScreenStreamWireSession {
    typealias TransportStatisticsProvider = @Sendable () async ->
        DaemonScreenStreamTransportStatisticsSnapshot

    /// The discriminator is intentionally the only local decode shape. Once selected, every
    /// message is decoded again through its concrete generated AOT type, whose decoder rejects
    /// additional properties.
    private struct Discriminator: Decodable, Sendable {
        let type: String
    }

    private enum Phase: Sendable {
        case awaitingOpen
        case openingPreIdentity
        case openingIdentified(ScreenStreamController)
        case streaming(ScreenStreamController)
        case closing
        case terminal
    }

    private let application: DaemonApplication
    private let connectionID: String
    private let selectedProtocolVersion: ProtocolVersion
    /// `X-Trail-Client-Name` of the upgrade; the stream's owner carries it.
    private let clientName: String?
    private let maxMessageBytes: Int
    private let logger: TrailLogger
    private let clock: any RuntimeClock
    private let transportStatistics: TransportStatisticsProvider

    private var phase: Phase = .awaitingOpen
    private var sequence: UInt64 = 0
    private var lastCorrelationID: String
    private var openWaiters: [CheckedContinuation<ScreenStreamController?, Never>] = []
    private var openedEventEnqueued = false
    private var mediaGateWaiters: [CheckedContinuation<Bool, Never>] = []
    private var terminalDisposition: DaemonScreenStreamCloseDisposition?

    init(
        application: DaemonApplication,
        connectionID: String,
        selectedProtocolVersion: ProtocolVersion,
        clientName: String? = nil,
        maxMessageBytes: Int = 1_048_576,
        logger: TrailLogger = TrailLogger(.daemon, "screen-stream"),
        clock: (any RuntimeClock)? = nil,
        transportStatistics: @escaping TransportStatisticsProvider = {
            DaemonScreenStreamTransportStatisticsSnapshot(
                writtenMediaCount: 0,
                writtenMediaByteCount: 0,
                bufferedElementCount: 0,
                bufferedByteCount: 0,
                writeInFlightCount: 0,
                pendingSendCount: 0,
                activeStreamTaskCount: 0,
                queueNanoseconds: .init(
                    sampleCount: 0,
                    totalNanoseconds: 0,
                    maximumNanoseconds: 0,
                    cumulativeBucketCounts: Array(repeating: 0, count: 15)
                ),
                writeNanoseconds: .init(
                    sampleCount: 0,
                    totalNanoseconds: 0,
                    maximumNanoseconds: 0,
                    cumulativeBucketCounts: Array(repeating: 0, count: 15)
                )
            )
        }
    ) throws {
        guard !connectionID.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "The screen stream WebSocket connection ID must not be empty."
            )
        }
        guard maxMessageBytes > 0 else {
            throw TrailError(
                code: .invalidArgument,
                message: "The WebSocket message limit must be positive."
            )
        }
        try DaemonScreenStreamWireProtocol.validate(selectedProtocolVersion)

        self.application = application
        self.clientName = clientName
        self.connectionID = connectionID
        self.selectedProtocolVersion = selectedProtocolVersion
        self.maxMessageBytes = maxMessageBytes
        self.logger = logger
        self.clock = clock ?? application.screenStreamClock
        self.transportStatistics = transportStatistics
        self.lastCorrelationID = connectionID
    }

    func receiveText(_ text: String) async throws -> DaemonScreenStreamOutbound? {
        // t1 is sampled at control admission, before decode or any Runtime round trip.
        let receivedAtMonotonicNanoseconds = clock.now()
        guard text.utf8.count <= maxMessageBytes else {
            return try await fail(
                TrailError(
                    code: .invalidArgument,
                    message: "The WebSocket message exceeds the allowed size.",
                    details: [.init(key: "field", value: "frame_size")]
                ),
                disposition: .messageTooLarge
            )
        }

        do {
            let data = Data(text.utf8)
            let discriminator = try JSONDecoder().decode(Discriminator.self, from: data)
            try requireBoundedNonempty(discriminator.type, field: "type", maximumBytes: 64)
            switch phase {
            case .awaitingOpen:
                guard discriminator.type == "stream.open" else {
                    throw invalidMessage(field: "first_message")
                }
                return try await open(data)
            case let .streaming(controller):
                return try await control(
                    discriminator.type,
                    data: data,
                    controller: controller,
                    receivedAtMonotonicNanoseconds: receivedAtMonotonicNanoseconds
                )
            case .openingPreIdentity, .openingIdentified, .closing, .terminal:
                throw invalidMessage(field: "connection_state")
            }
        } catch {
            return try await fail(error, disposition: closeDisposition(for: error))
        }
    }

    func receiveBinary() async throws -> DaemonScreenStreamOutbound? {
        try await fail(
            TrailError(
                code: .invalidArgument,
                message: "Binary client messages are not supported on a screen stream.",
                details: [.init(key: "field", value: "frame_type")]
            ),
            disposition: .protocolError
        )
    }

    func awaitOpenedController() async -> ScreenStreamController? {
        switch phase {
        case let .streaming(controller):
            return controller
        case .closing, .terminal:
            return nil
        case .awaitingOpen, .openingPreIdentity, .openingIdentified:
            return await withCheckedContinuation { continuation in
                openWaiters.append(continuation)
            }
        }
    }

    func nextMedia() async throws -> DaemonScreenStreamOutbound? {
        guard let controller = await awaitOpenedController() else { return nil }
        guard await waitUntilOpenedEventEnqueued() else { return nil }
        guard let event = try await controller.next() else {
            return try await terminateStream(error: nil)
        }
        switch event {
        case let .chunk(chunk):
            if chunk.kind == .configuration {
                guard let synchronizationEvent = try await controller.next(),
                      case let .chunk(keyframe) = synchronizationEvent,
                      keyframe.kind == .keyframe,
                      chunk.sequence < UInt64.max,
                      keyframe.sequence == chunk.sequence + 1,
                      keyframe.epoch == chunk.epoch,
                      keyframe.codec == chunk.codec,
                      keyframe.format == chunk.format,
                      keyframe.capturedAtMonotonicNanoseconds
                          == chunk.capturedAtMonotonicNanoseconds,
                      keyframe.geometry == chunk.geometry
                else {
                    throw ScreenStreamTerminal.producerFailure(TrailError(
                        code: .internal,
                        message: "The Runtime emitted a decoder configuration without its paired IDR."
                    ))
                }
                return .binarySynchronizationPoint(
                    configuration: try ScreenStreamWireCodec.encodeSegments(
                        chunk, declaresContentRotation: true
                    ),
                    keyframe: try ScreenStreamWireCodec.encodeSegments(
                        keyframe, declaresContentRotation: true
                    )
                )
            }
            return .binary(try ScreenStreamWireCodec.encodeSegments(
                chunk, declaresContentRotation: true
            ))
        case let .companion(chunk):
            return .binary(try ScreenStreamWireCodec.encodeSegments(chunk, companion: true))
        case let .statistics(statistics):
            let transport = await transportStatistics()
            guard isStreaming(controller) else { return nil }
            return try statisticsEvent(
                correlationID: lastCorrelationID,
                controller: controller,
                statistics: statistics,
                transport: transport
            )
        }
    }

    /// The opened stream's touches (`stream.touch`), once its `stream.opened` is on the wire; nil
    /// for a stream that never opened.
    func touches() async -> AsyncStream<ScreenTouchEvent>? {
        guard let controller = await awaitOpenedController() else { return nil }
        guard await waitUntilOpenedEventEnqueued() else { return nil }
        return controller.touches
    }

    /// One touch as `stream.touch`, or nil once the stream stopped streaming.
    func touchMessage(_ touch: ScreenTouchEvent) throws -> DaemonScreenStreamOutbound? {
        guard case let .streaming(controller) = phase else { return nil }
        try requireIdentity(controller)
        typealias Point = Components.Schemas.ScreenStreamTouchPoint
        func driver(_ driver: ScreenVideoAction.Driver) -> Components.Schemas.ScreenStreamTouchDriver {
            switch driver {
            case .human: .human
            case .agent: .agent
            }
        }
        let touchID: String
        let kind: Components.Schemas.ScreenStreamTouchKind
        let touchDriver: Components.Schemas.ScreenStreamTouchDriver
        let points: [Point]
        var durationMs: Int64?
        var pointerContacts: [Components.Schemas.ScreenStreamPointerContact]?
        let touchAuthor: ScreenTouchAuthor?
        switch touch {
        case let .gesture(gesture):
            touchID = gesture.touchID
            kind = switch gesture.kind {
            case .tap: .tap
            case .doubleTap: .doubleTap
            case .longPress: .longPress
            case .swipe: .swipe
            case .drag: .drag
            }
            touchDriver = driver(gesture.driver)
            // The channel carries at most three points a touch (start, middle, end): a multi-finger
            // pinch or rotation comes with each finger's whole path, which the video keeps.
            points = Self.wirePath(gesture.points).map { Point(x: $0.x, y: $0.y, ms: Int64(clamping: $0.ms)) }
            durationMs = Int64(clamping: gesture.durationMilliseconds)
            touchAuthor = gesture.author
        case let .pointer(pointer):
            touchID = pointer.gestureID
            kind = .pointer
            touchDriver = driver(pointer.driver)
            // A pointer frame has no path: each finger is a contact with its own phase.
            points = []
            touchAuthor = pointer.author
            pointerContacts = pointer.contacts.map { contact in
                let phase: Components.Schemas.ScreenStreamPointerPhase = switch contact.phase {
                case .began: .began
                case .moved: .moved
                case .ended: .ended
                case .cancelled: .cancelled
                }
                return Components.Schemas.ScreenStreamPointerContact(
                    id: Int32(contact.id),
                    phase: phase,
                    point: .init(x: contact.point.x, y: contact.point.y)
                )
            }
        }
        // The sequence goes back if encoding fails: a hole would hold every later text event in
        // the ordered writer.
        let eventSequence = try nextSequence()
        do {
            return try touchText(
                controller: controller,
                sequence: eventSequence,
                touchID: touchID,
                kind: kind,
                driver: touchDriver,
                points: points,
                durationMs: durationMs,
                contacts: pointerContacts,
                author: touchAuthor.map(DaemonWireMapper.clientAuthor)
            )
        } catch {
            sequence = eventSequence - 1
            throw error
        }
    }

    /// `path` cut to what `stream.touch` carries (1...3 points): the first, the middle and the last.
    static func wirePath<Element>(_ path: [Element]) -> [Element] {
        guard path.count > 3 else { return path }
        return [path[0], path[path.count / 2], path[path.count - 1]]
    }

    private func touchText(
        controller: ScreenStreamController,
        sequence eventSequence: UInt64,
        touchID: String,
        kind: Components.Schemas.ScreenStreamTouchKind,
        driver touchDriver: Components.Schemas.ScreenStreamTouchDriver,
        points: [Components.Schemas.ScreenStreamTouchPoint],
        durationMs: Int64?,
        contacts: [Components.Schemas.ScreenStreamPointerContact]?,
        author: Components.Schemas.ClientAuthor?
    ) throws -> DaemonScreenStreamOutbound {
        .text(try encode(Components.Schemas.ScreenStreamTouchEvent(
            version: protocolVersion(),
            sequence: eventSequence,
            _type: .stream_touch,
            correlationId: lastCorrelationID,
            streamId: controller.streamID,
            deviceId: controller.identity.deviceID.rawValue,
            sessionId: controller.identity.sessionID,
            generation: controller.identity.generation,
            touchId: touchID,
            kind: kind,
            driver: touchDriver,
            points: points,
            durationMs: durationMs,
            contacts: contacts,
            author: author
        )), terminal: false)
    }

    /// The Runtime terminal wrapper is lifecycle-significant. Its typed disposition is never
    /// reconstructed from a Trail error code at this boundary.
    func mediaFailed(_ terminal: ScreenStreamTerminal) async throws -> DaemonScreenStreamOutbound? {
        let disposition: DaemonScreenStreamCloseDisposition = switch terminal.disposition {
        case .producerFailure: .unexpectedServerError
        case .subscriberFailure: .policyViolation
        }
        return try await terminateStream(
            error: terminal.error,
            disposition: disposition
        )
    }

    /// Opens the media gate only after the sole outbound path accepted `stream.opened`.
    func markOpenedEventEnqueued() {
        guard case .streaming = phase, !openedEventEnqueued else { return }
        openedEventEnqueued = true
        resumeMediaGate(with: true)
    }

    func closeDisposition() -> DaemonScreenStreamCloseDisposition {
        terminalDisposition ?? .normal
    }

    /// Fails a client that produces controls faster than the bounded reader can process them.
    /// Once Runtime admission returned a controller, the active error carries its fenced identity
    /// even if the readiness ping is still suspended.
    func controlsOverloaded() async throws -> DaemonScreenStreamOutbound? {
        let error = TrailError(
            code: .invalidArgument,
            message: "Too many screen stream controls are pending.",
            retryable: false,
            details: [.init(key: "field", value: "control_rate")]
        )
        switch phase {
        case .openingPreIdentity:
            phase = .terminal
            terminalDisposition = .policyViolation
            _ = await application.terminatePendingScreenStreamOpen(
                connectionID: connectionID,
                reason: .invalidated
            )
            resumeOpenWaiters(with: nil)
            resumeMediaGate(with: false)
            return try preOpenErrorEvent(error, correlationID: lastCorrelationID)
        case let .openingIdentified(controller), let .streaming(controller):
            phase = .closing
            let release = await controller.close(reason: .invalidated)
            phase = .terminal
            terminalDisposition = .policyViolation
            resumeOpenWaiters(with: nil)
            resumeMediaGate(with: false)
            return try activeErrorEvent(
                error,
                correlationID: lastCorrelationID,
                release: release
            )
        case .awaitingOpen:
            return try await fail(error, disposition: .policyViolation)
        case .closing, .terminal:
            return nil
        }
    }

    @discardableResult
    func disconnect() async -> ScreenStreamRelease? {
        await closeForTransport(reason: .disconnected)
    }

    @discardableResult
    func cancel() async -> ScreenStreamRelease? {
        await closeForTransport(reason: .cancelled)
    }

    private func open(_ data: Data) async throws -> DaemonScreenStreamOutbound? {
        phase = .openingPreIdentity
        let request: Components.Schemas.ScreenStreamOpen
        do {
            request = try JSONDecoder().decode(
                Components.Schemas.ScreenStreamOpen.self,
                from: data
            )
            try requireBoundedNonempty(request.requestId, field: "requestId")
            try requireBoundedNonempty(request.deviceId, field: "deviceId", maximumBytes: 512)
            try requireBoundedNonempty(
                request.clientInstanceId,
                field: "clientInstanceId"
            )
        } catch {
            phase = .awaitingOpen
            throw error
        }

        lastCorrelationID = request.requestId
        do {
            let opened = try await application.openScreenStream(
                connectionID: connectionID,
                deviceID: try await application.resolveDeviceSelector(request.deviceId),
                owner: try SessionOwnerRequest(
                    // Through Trail Remote's listener the daemon names the client itself.
                    clientKind: DaemonRemoteRequest.caller != nil
                        ? .remote
                        : sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: request.watch == true ? "screen.watch" : "screen.stream",
                    correlationID: request.requestId,
                    clientName: clientName
                ),
                watch: request.watch == true
            )

            // Identity exists at this exact transition, before the readiness ping can suspend.
            guard case .openingPreIdentity = phase else {
                _ = await opened.close(reason: .invalidated)
                return nil
            }
            phase = .openingIdentified(opened)

            try await opened.ping()
            try Task.checkCancellation()
            guard case let .openingIdentified(current) = phase, current === opened else {
                return nil
            }

            phase = .streaming(opened)
            resumeOpenWaiters(with: opened)
            return try openedEvent(correlationID: request.requestId, controller: opened)
        } catch {
            switch phase {
            case let .openingIdentified(controller):
                phase = .closing
                let release = await controller.close(
                    reason: error is CancellationError ? .cancelled : .invalidated
                )
                phase = .terminal
                terminalDisposition = closeDisposition(for: release.reason)
                resumeOpenWaiters(with: nil)
                resumeMediaGate(with: false)
                return try activeErrorEvent(
                    error,
                    correlationID: request.requestId,
                    release: release
                )
            case .openingPreIdentity:
                phase = .terminal
                terminalDisposition = closeDisposition(for: error)
                resumeOpenWaiters(with: nil)
                resumeMediaGate(with: false)
                return try preOpenErrorEvent(error, correlationID: request.requestId)
            case .closing, .terminal:
                return nil
            case .awaitingOpen, .streaming:
                throw error
            }
        }
    }

    private func control(
        _ type: String,
        data: Data,
        controller: ScreenStreamController,
        receivedAtMonotonicNanoseconds: UInt64
    ) async throws -> DaemonScreenStreamOutbound {
        switch type {
        case "stream.requestKeyframe":
            let request = try JSONDecoder().decode(
                Components.Schemas.ScreenStreamRequestKeyframe.self,
                from: data
            )
            try requireBoundedNonempty(request.requestId, field: "requestId")
            lastCorrelationID = request.requestId
            controller.requestKeyframe()
            return try keyframeRequestedEvent(
                correlationID: request.requestId,
                controller: controller
            )
        case "ping":
            let request = try JSONDecoder().decode(
                Components.Schemas.ScreenStreamPing.self,
                from: data
            )
            try requireBoundedNonempty(request.requestId, field: "requestId")
            lastCorrelationID = request.requestId
            try await controller.ping()
            return try pongEvent(
                correlationID: request.requestId,
                controller: controller,
                clientSentAtMonotonicNanoseconds: request.clientSentAtMonotonicNanoseconds,
                serverReceivedAtMonotonicNanoseconds: receivedAtMonotonicNanoseconds
            )
        case "stream.pointer":
            let request = try JSONDecoder().decode(
                Components.Schemas.ScreenStreamPointer.self,
                from: data
            )
            try requireBoundedNonempty(request.requestId, field: "requestId")
            try requireBoundedNonempty(request.gestureId, field: "gestureId")
            lastCorrelationID = request.requestId
            // The rejection echoes the frame's phase as a whole (the client compares it with what
            // it sent), so it comes from the wire contacts even when the frame does not decode.
            let rejectedPhase = Self.aggregatePointerPhase(request.contacts.map { interactivePointerPhase($0.phase) })
            let event: InteractivePointerEvent
            do {
                event = try InteractivePointerEvent(
                    gestureID: request.gestureId,
                    sequence: request.gestureSequence,
                    contacts: try request.contacts.map { contact in
                        guard let id = UInt8(exactly: contact.id) else {
                            throw TrailError(
                                code: .invalidArgument,
                                message: "A pointer contact ID must be 0 through \(InteractivePointerContact.maximumIdentifier)."
                            )
                        }
                        return try InteractivePointerContact(
                            id: id,
                            phase: interactivePointerPhase(contact.phase),
                            point: NormalizedPoint(x: contact.point.x, y: contact.point.y)
                        )
                    }
                )
                try await controller.performInteractivePointer(event)
                return try pointerAcceptedEvent(
                    correlationID: request.requestId,
                    controller: controller,
                    event: event
                )
            } catch {
                return try pointerRejectedEvent(
                    error,
                    correlationID: request.requestId,
                    controller: controller,
                    gestureID: request.gestureId,
                    gestureSequence: request.gestureSequence,
                    phase: rejectedPhase
                )
            }
        case "stream.command":
            let request = try JSONDecoder().decode(
                Components.Schemas.ScreenStreamCommand.self,
                from: data
            )
            try requireBoundedNonempty(request.requestId, field: "requestId")
            lastCorrelationID = request.requestId
            do {
                try await controller.performInteractiveCommand(
                    try interactiveCommand(request)
                )
                return try commandAcceptedEvent(
                    correlationID: request.requestId,
                    controller: controller,
                    command: request.command
                )
            } catch {
                return try commandRejectedEvent(
                    error,
                    correlationID: request.requestId,
                    controller: controller,
                    command: request.command
                )
            }
        case "stream.close":
            let request = try JSONDecoder().decode(
                Components.Schemas.ScreenStreamClose.self,
                from: data
            )
            try requireBoundedNonempty(request.requestId, field: "requestId")
            lastCorrelationID = request.requestId
            phase = .closing
            let release = await controller.close(reason: .clientRequest)
            phase = .terminal
            terminalDisposition = .normal
            resumeMediaGate(with: false)
            return try closedEvent(correlationID: request.requestId, release: release)
        default:
            throw invalidMessage(field: "message_type")
        }
    }

    private func terminateStream(
        error: TrailError?,
        disposition: DaemonScreenStreamCloseDisposition? = nil
    ) async throws -> DaemonScreenStreamOutbound? {
        guard case let .streaming(controller) = phase else { return nil }
        phase = .closing
        let release = await controller.close(reason: .invalidated)
        phase = .terminal
        terminalDisposition = disposition
            ?? error.map(closeDisposition(for:))
            ?? closeDisposition(for: release.reason)
        resumeMediaGate(with: false)
        if let error {
            return try activeErrorEvent(
                error,
                correlationID: lastCorrelationID,
                release: release
            )
        }
        return try closedEvent(correlationID: lastCorrelationID, release: release)
    }

    private func fail(
        _ error: any Error,
        disposition: DaemonScreenStreamCloseDisposition
    ) async throws -> DaemonScreenStreamOutbound? {
        switch phase {
        case let .openingIdentified(controller), let .streaming(controller):
            phase = .closing
            let release = await controller.close(
                reason: error is CancellationError ? .cancelled : .invalidated
            )
            phase = .terminal
            terminalDisposition = disposition
            resumeOpenWaiters(with: nil)
            resumeMediaGate(with: false)
            return try activeErrorEvent(
                error,
                correlationID: lastCorrelationID,
                release: release
            )
        case .awaitingOpen, .openingPreIdentity:
            phase = .terminal
            terminalDisposition = disposition
            resumeOpenWaiters(with: nil)
            resumeMediaGate(with: false)
            return try preOpenErrorEvent(error, correlationID: lastCorrelationID)
        case .closing, .terminal:
            return nil
        }
    }

    private func closeForTransport(reason: SessionHoldReleaseReason) async -> ScreenStreamRelease? {
        switch phase {
        case let .openingIdentified(controller), let .streaming(controller):
            phase = .closing
            let release = await controller.close(reason: reason)
            phase = .terminal
            terminalDisposition = closeDisposition(for: release.reason)
            resumeOpenWaiters(with: nil)
            resumeMediaGate(with: false)
            return release
        case .openingPreIdentity:
            phase = .terminal
            terminalDisposition = closeDisposition(for: reason)
            _ = await application.terminatePendingScreenStreamOpen(
                connectionID: connectionID,
                reason: reason
            )
            resumeOpenWaiters(with: nil)
            resumeMediaGate(with: false)
            return nil
        case .awaitingOpen:
            phase = .terminal
            terminalDisposition = closeDisposition(for: reason)
            resumeOpenWaiters(with: nil)
            resumeMediaGate(with: false)
            return nil
        case .closing, .terminal:
            return nil
        }
    }

    private func openedEvent(
        correlationID: String,
        controller: ScreenStreamController
    ) throws -> DaemonScreenStreamOutbound {
        try requireIdentity(controller)
        return .text(try encode(Components.Schemas.ScreenStreamOpenedEvent(
            version: protocolVersion(),
            sequence: try nextSequence(),
            _type: .stream_opened,
            correlationId: correlationID,
            streamId: controller.streamID,
            deviceId: controller.identity.deviceID.rawValue,
            sessionId: controller.identity.sessionID,
            generation: controller.identity.generation,
            codec: controller.codec == .hevc ? .hevc : .h264,
            format: .avcc
        )), terminal: false)
    }

    private func keyframeRequestedEvent(
        correlationID: String,
        controller: ScreenStreamController
    ) throws -> DaemonScreenStreamOutbound {
        try requireIdentity(controller)
        return .text(try encode(Components.Schemas.ScreenStreamKeyframeRequestedEvent(
            version: protocolVersion(),
            sequence: try nextSequence(),
            _type: .stream_keyframeRequested,
            correlationId: correlationID,
            streamId: controller.streamID,
            deviceId: controller.identity.deviceID.rawValue,
            sessionId: controller.identity.sessionID,
            generation: controller.identity.generation
        )), terminal: false)
    }

    private func pongEvent(
        correlationID: String,
        controller: ScreenStreamController,
        clientSentAtMonotonicNanoseconds: UInt64,
        serverReceivedAtMonotonicNanoseconds: UInt64
    ) throws -> DaemonScreenStreamOutbound {
        try requireIdentity(controller)
        let eventSequence = try nextSequence()
        // t2 is intentionally the final sampled value before concrete AOT encoding/enqueue.
        let serverSentAtMonotonicNanoseconds = clock.now()
        return .text(try encode(Components.Schemas.ScreenStreamPongEvent(
            version: protocolVersion(),
            sequence: eventSequence,
            _type: .stream_pong,
            correlationId: correlationID,
            streamId: controller.streamID,
            deviceId: controller.identity.deviceID.rawValue,
            sessionId: controller.identity.sessionID,
            generation: controller.identity.generation,
            clientSentAtMonotonicNanoseconds: clientSentAtMonotonicNanoseconds,
            serverReceivedAtMonotonicNanoseconds: serverReceivedAtMonotonicNanoseconds,
            serverSentAtMonotonicNanoseconds: serverSentAtMonotonicNanoseconds
        )), terminal: false)
    }

    /// The frame's phase as a whole, as `InteractivePointerEvent.phase` defines it.
    private static func aggregatePointerPhase(_ phases: [InteractivePointerPhase]) -> InteractivePointerPhase {
        if phases.allSatisfy({ $0 == .began }) { return .began }
        if phases.allSatisfy({ $0 == .ended || $0 == .cancelled }) {
            return phases.contains(.cancelled) ? .cancelled : .ended
        }
        return .moved
    }

    private func pointerAcceptedEvent(
        correlationID: String,
        controller: ScreenStreamController,
        event: InteractivePointerEvent
    ) throws -> DaemonScreenStreamOutbound {
        try requireIdentity(controller)
        return .text(try encode(Components.Schemas.ScreenStreamPointerAcceptedEvent(
            version: protocolVersion(),
            sequence: try nextSequence(),
            _type: .stream_pointerAccepted,
            correlationId: correlationID,
            streamId: controller.streamID,
            deviceId: controller.identity.deviceID.rawValue,
            sessionId: controller.identity.sessionID,
            generation: controller.identity.generation,
            gestureId: event.gestureID,
            gestureSequence: event.sequence,
            phase: wirePointerPhase(event.phase)
        )), terminal: false)
    }

    private func pointerRejectedEvent(
        _ error: any Error,
        correlationID: String,
        controller: ScreenStreamController,
        gestureID: String,
        gestureSequence: UInt64,
        phase: InteractivePointerPhase
    ) throws -> DaemonScreenStreamOutbound {
        try requireIdentity(controller)
        let normalized = normalize(error)
        logger.debug(
            "Interactive pointer phase rejected",
            [
                "connection": .id(connectionID),
                "cid": .id(correlationID),
                "gesture": .id(gestureID),
                "phase": .public(phase),
                "error.code": .public(normalized.code),
            ]
        )
        return .text(try encode(Components.Schemas.ScreenStreamPointerRejectedEvent(
            version: protocolVersion(),
            sequence: try nextSequence(),
            _type: .stream_pointerRejected,
            correlationId: correlationID,
            streamId: controller.streamID,
            deviceId: controller.identity.deviceID.rawValue,
            sessionId: controller.identity.sessionID,
            generation: controller.identity.generation,
            gestureId: gestureID,
            gestureSequence: gestureSequence,
            phase: wirePointerPhase(phase),
            errorCode: DaemonWireMapper.errorCode(normalized.code),
            errorMessage: normalized.message,
            retryable: normalized.retryable,
            errorDetails: errorDetails(normalized)
        )), terminal: false)
    }

    private func commandAcceptedEvent(
        correlationID: String,
        controller: ScreenStreamController,
        command: Components.Schemas.ScreenStreamCommandKind
    ) throws -> DaemonScreenStreamOutbound {
        try requireIdentity(controller)
        return .text(try encode(Components.Schemas.ScreenStreamCommandAcceptedEvent(
            version: protocolVersion(),
            sequence: try nextSequence(),
            _type: .stream_commandAccepted,
            correlationId: correlationID,
            streamId: controller.streamID,
            deviceId: controller.identity.deviceID.rawValue,
            sessionId: controller.identity.sessionID,
            generation: controller.identity.generation,
            command: command
        )), terminal: false)
    }

    private func commandRejectedEvent(
        _ error: any Error,
        correlationID: String,
        controller: ScreenStreamController,
        command: Components.Schemas.ScreenStreamCommandKind
    ) throws -> DaemonScreenStreamOutbound {
        try requireIdentity(controller)
        let normalized = normalize(error)
        logger.debug(
            "Interactive stream command rejected",
            [
                "connection": .id(connectionID),
                "cid": .id(correlationID),
                "command": .public(command),
                "error.code": .public(normalized.code),
            ]
        )
        return .text(try encode(Components.Schemas.ScreenStreamCommandRejectedEvent(
            version: protocolVersion(),
            sequence: try nextSequence(),
            _type: .stream_commandRejected,
            correlationId: correlationID,
            streamId: controller.streamID,
            deviceId: controller.identity.deviceID.rawValue,
            sessionId: controller.identity.sessionID,
            generation: controller.identity.generation,
            command: command,
            errorCode: DaemonWireMapper.errorCode(normalized.code),
            errorMessage: normalized.message,
            retryable: normalized.retryable,
            errorDetails: errorDetails(normalized)
        )), terminal: false)
    }

    private func statisticsEvent(
        correlationID: String,
        controller: ScreenStreamController,
        statistics: ScreenStreamStatistics,
        transport: DaemonScreenStreamTransportStatisticsSnapshot
    ) throws -> DaemonScreenStreamOutbound {
        try requireIdentity(controller)
        let payload = try statisticsPayload(statistics, transport: transport)
        return .text(try encode(Components.Schemas.ScreenStreamStatisticsEvent(
            version: protocolVersion(),
            sequence: try nextSequence(),
            _type: .stream_statistics,
            correlationId: correlationID,
            streamId: controller.streamID,
            deviceId: controller.identity.deviceID.rawValue,
            sessionId: controller.identity.sessionID,
            generation: controller.identity.generation,
            statistics: payload
        )), terminal: false)
    }

    private func closedEvent(
        correlationID: String,
        release: ScreenStreamRelease
    ) throws -> DaemonScreenStreamOutbound {
        try requireIdentity(release)
        let reason: Components.Schemas.ScreenStreamClosedEvent.ReasonPayload = switch release.reason {
        case .clientRequest: .clientRequest
        case .disconnected: .disconnected
        case .cancelled: .cancelled
        case .daemonShutdown: .daemonShutdown
        case .invalidated: .invalidated
        }
        return .text(try encode(Components.Schemas.ScreenStreamClosedEvent(
            version: protocolVersion(),
            sequence: try nextSequence(),
            _type: .stream_closed,
            correlationId: correlationID,
            streamId: release.streamID,
            deviceId: release.deviceID.rawValue,
            sessionId: release.sessionID,
            generation: release.generation,
            reason: reason
        )), terminal: true)
    }

    private func preOpenErrorEvent(
        _ error: any Error,
        correlationID: String
    ) throws -> DaemonScreenStreamOutbound {
        let normalized = normalizedAndLogged(error, correlationID: correlationID)
        return .text(try encode(Components.Schemas.ScreenStreamPreOpenErrorEvent(
            version: protocolVersion(),
            sequence: try nextSequence(),
            _type: .stream_error,
            correlationId: correlationID,
            errorCode: DaemonWireMapper.errorCode(normalized.code),
            errorMessage: normalized.message,
            retryable: normalized.retryable,
            errorDetails: errorDetails(normalized)
        )), terminal: true)
    }

    private func activeErrorEvent(
        _ error: any Error,
        correlationID: String,
        release: ScreenStreamRelease
    ) throws -> DaemonScreenStreamOutbound {
        try requireIdentity(release)
        let normalized = normalizedAndLogged(error, correlationID: correlationID)
        let reason: Components.Schemas.ScreenStreamActiveErrorEvent.ReasonPayload = switch release.reason {
        case .cancelled, .daemonShutdown: .cancelled
        case .clientRequest, .disconnected, .invalidated: .invalidated
        }
        return .text(try encode(Components.Schemas.ScreenStreamActiveErrorEvent(
            version: protocolVersion(),
            sequence: try nextSequence(),
            _type: .stream_error,
            correlationId: correlationID,
            streamId: release.streamID,
            deviceId: release.deviceID.rawValue,
            sessionId: release.sessionID,
            generation: release.generation,
            reason: reason,
            errorCode: DaemonWireMapper.errorCode(normalized.code),
            errorMessage: normalized.message,
            retryable: normalized.retryable,
            errorDetails: errorDetails(normalized)
        )), terminal: true)
    }

    private func statisticsPayload(
        _ source: ScreenStreamStatistics,
        transport: DaemonScreenStreamTransportStatisticsSnapshot
    ) throws -> Components.Schemas.ScreenStreamStatisticsPayload {
        let source = source.withTransport(try .init(
            writtenMediaCount: transport.writtenMediaCount,
            writtenMediaByteCount: transport.writtenMediaByteCount,
            // TRS1 remains a segmented header + payload write; no Data envelope is materialized.
            wirePayloadMaterializationCount: 0,
            wirePayloadMaterializedByteCount: 0,
            bufferedElementCount: transport.bufferedElementCount,
            bufferedByteCount: transport.bufferedByteCount,
            writeInFlightCount: transport.writeInFlightCount,
            pendingSendCount: transport.pendingSendCount,
            activeStreamTaskCount: transport.activeStreamTaskCount,
            queueNanoseconds: runtimeDurationHistogram(transport.queueNanoseconds),
            writeNanoseconds: runtimeDurationHistogram(transport.writeNanoseconds)
        ))
        return .init(
            sampledAtMonotonicNanoseconds: source.sampledAtMonotonicNanoseconds,
            epoch: source.epoch.rawValue,
            producer: .init(
                capturedFrameCount: source.producer.capturedFrameCount,
                coalescedFrameCount: source.producer.coalescedFrameCount,
                producerDroppedFrameCount: source.producer.producerDroppedFrameCount,
                encodedFrameCount: source.producer.encodedFrameCount,
                keyframeCount: source.producer.keyframeCount,
                encodedByteCount: source.producer.encodedByteCount,
                stablePixelCopyCount: source.producer.stablePixelCopyCount,
                stablePixelCopiedByteCount: source.producer.stablePixelCopiedByteCount,
                encodedPayloadMaterializationCount: source.producer.encodedPayloadMaterializationCount,
                encodedPayloadMaterializedByteCount: source.producer.encodedPayloadMaterializedByteCount,
                activeSourceCount: source.producer.activeSourceCount,
                activeEncoderCount: source.producer.activeEncoderCount,
                activeSubscriberCount: source.producer.activeSubscriberCount,
                registeredFramebufferCallbackCount: source.producer.registeredFramebufferCallbackCount,
                encodeInFlightCount: source.producer.encodeInFlightCount,
                pendingFrameCount: source.producer.pendingFrameCount,
                captureToEncodeStartNanoseconds: try durationHistogram(
                    source.producer.captureToEncodeStartNanoseconds
                ),
                encodeNanoseconds: try durationHistogram(source.producer.encodeNanoseconds)
            ),
            subscriber: .init(
                droppedFrameCount: source.subscriber.droppedFrameCount,
                resynchronizationCount: source.subscriber.resynchronizationCount,
                bufferedChunkCount: source.subscriber.bufferedChunkCount,
                bufferedByteCount: source.subscriber.bufferedByteCount,
                awaitingKeyframeCount: source.subscriber.awaitingKeyframeCount,
                queueNanoseconds: try durationHistogram(source.subscriber.queueNanoseconds),
                firstSynchronizationPointNanoseconds: try durationHistogram(
                    source.subscriber.firstSynchronizationPointNanoseconds
                )
            ),
            transport: .init(
                writtenMediaCount: source.transport.writtenMediaCount,
                writtenMediaByteCount: source.transport.writtenMediaByteCount,
                wirePayloadMaterializationCount: source.transport.wirePayloadMaterializationCount,
                wirePayloadMaterializedByteCount: source.transport.wirePayloadMaterializedByteCount,
                bufferedElementCount: source.transport.bufferedElementCount,
                bufferedByteCount: source.transport.bufferedByteCount,
                writeInFlightCount: source.transport.writeInFlightCount,
                pendingSendCount: source.transport.pendingSendCount,
                activeStreamTaskCount: source.transport.activeStreamTaskCount,
                queueNanoseconds: try durationHistogram(source.transport.queueNanoseconds),
                writeNanoseconds: try durationHistogram(source.transport.writeNanoseconds)
            )
        )
    }

    private func runtimeDurationHistogram(
        _ source: DaemonScreenStreamDurationHistogramSnapshot
    ) throws -> ScreenStreamDurationHistogram {
        try .init(
            sampleCount: source.sampleCount,
            totalNanoseconds: source.totalNanoseconds,
            maximumNanoseconds: source.maximumNanoseconds,
            cumulativeBucketCounts: source.cumulativeBucketCounts
        )
    }

    private func durationHistogram(
        _ source: ScreenStreamDurationHistogram
    ) throws -> Components.Schemas.ScreenStreamDurationHistogram {
        guard source.cumulativeBucketCounts.count == 15 else {
            throw TrailError(
                code: .internal,
                message: "A screen stream duration histogram must contain exactly 15 buckets."
            )
        }
        return .init(
            sampleCount: source.sampleCount,
            totalNanoseconds: source.totalNanoseconds,
            maximumNanoseconds: source.maximumNanoseconds,
            cumulativeBucketCounts: source.cumulativeBucketCounts
        )
    }

    private func errorDetails(_ error: TrailError) -> [Components.Schemas.ErrorDetail]? {
        let details = DaemonWireMapper.safeErrorDetails(error)
        return details.isEmpty ? nil : details
    }

    private func protocolVersion() -> Components.Schemas.ScreenStreamProtocolVersion {
        .init(major: ._0, minor: Int(selectedProtocolVersion.minor))
    }

    private func encode<Model: Encodable>(_ model: Model) throws -> String {
        let data = try JSONEncoder().encode(model)
        guard let text = String(data: data, encoding: .utf8) else {
            throw TrailError(
                code: .internal,
                message: "The daemon could not encode a screen stream event."
            )
        }
        return text
    }

    private func nextSequence() throws -> UInt64 {
        let result = sequence.addingReportingOverflow(1)
        guard !result.overflow, result.partialValue > 0 else {
            throw TrailError(
                code: .internal,
                message: "The screen stream textual sequence was exhausted."
            )
        }
        sequence = result.partialValue
        return sequence
    }

    private func resumeOpenWaiters(with controller: ScreenStreamController?) {
        let waiters = openWaiters
        openWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: controller)
        }
    }

    private func waitUntilOpenedEventEnqueued() async -> Bool {
        if openedEventEnqueued { return true }
        if case .streaming = phase {
            return await withCheckedContinuation { continuation in
                mediaGateWaiters.append(continuation)
            }
        }
        return false
    }

    private func resumeMediaGate(with value: Bool) {
        let waiters = mediaGateWaiters
        mediaGateWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: value)
        }
    }

    private func isStreaming(_ controller: ScreenStreamController) -> Bool {
        guard case let .streaming(current) = phase else { return false }
        return current === controller
    }

    private func requireBoundedNonempty(
        _ value: String,
        field: String,
        maximumBytes: Int = 256
    ) throws {
        guard !value.isEmpty, value.utf8.count <= maximumBytes else {
            throw invalidMessage(field: field)
        }
    }

    private func requireIdentity(_ controller: ScreenStreamController) throws {
        guard controller.identity.generation > 0 else {
            throw TrailError(code: .internal, message: "A screen stream generation must be positive.")
        }
        try requireBoundedNonempty(controller.streamID, field: "streamId", maximumBytes: 512)
        try requireBoundedNonempty(
            controller.identity.deviceID.rawValue,
            field: "deviceId",
            maximumBytes: 512
        )
        try requireBoundedNonempty(
            controller.identity.sessionID,
            field: "sessionId",
            maximumBytes: 512
        )
    }

    private func requireIdentity(_ release: ScreenStreamRelease) throws {
        guard release.generation > 0 else {
            throw TrailError(code: .internal, message: "A screen stream generation must be positive.")
        }
        try requireBoundedNonempty(release.streamID, field: "streamId", maximumBytes: 512)
        try requireBoundedNonempty(
            release.deviceID.rawValue,
            field: "deviceId",
            maximumBytes: 512
        )
        try requireBoundedNonempty(release.sessionID, field: "sessionId", maximumBytes: 512)
    }

private func sessionClientKind(_ source: Components.Schemas.ClientKind) throws -> SessionClientKind {
        try DaemonWireMapper.sessionClientKind(source)
    }

    private func interactivePointerPhase(
        _ source: Components.Schemas.ScreenStreamPointerPhase
    ) -> InteractivePointerPhase {
        switch source {
        case .began: .began
        case .moved: .moved
        case .ended: .ended
        case .cancelled: .cancelled
        }
    }

    private func interactiveCommand(
        _ source: Components.Schemas.ScreenStreamCommand
    ) throws -> ScreenStreamInteractiveCommand {
        // `degrees` belongs to `hinge` and `orientation` to `orientation` only.
        if source.command != .hinge, source.degrees != nil {
            throw invalidMessage(field: "command.degrees")
        }
        if source.command != .orientation, source.orientation != nil {
            throw invalidMessage(field: "command.orientation")
        }
        if source.command != .button, source.button != nil {
            throw invalidMessage(field: "command.button")
        }
        if source.command != .button, source.buttonPhase != nil {
            throw invalidMessage(field: "command.buttonPhase")
        }
        switch source.command {
        case ._type:
            guard let text = source.text else {
                throw invalidMessage(field: "command.text")
            }
            try requireBoundedNonempty(
                text,
                field: "command.text",
                maximumBytes: 16_384
            )
            return .typeFocused(text)
        case .home:
            guard source.text == nil else {
                throw invalidMessage(field: "command.text")
            }
            return .home
        case .back:
            guard source.text == nil else {
                throw invalidMessage(field: "command.text")
            }
            return .back
        case .appSwitcher:
            guard source.text == nil else {
                throw invalidMessage(field: "command.text")
            }
            return .appSwitcher
        case .shake:
            guard source.text == nil else {
                throw invalidMessage(field: "command.text")
            }
            return .shake
        case .hinge:
            guard source.text == nil else {
                throw invalidMessage(field: "command.text")
            }
            guard let degrees = source.degrees, degrees.isFinite, (0 ... 180).contains(degrees) else {
                throw invalidMessage(field: "command.degrees")
            }
            return .foldDrive(.hinge(degrees: degrees))
        case .orientation:
            guard source.text == nil else {
                throw invalidMessage(field: "command.text")
            }
            guard let wire = source.orientation,
                  let orientation = DevicePhysicalOrientation(rawValue: wire.rawValue)
            else {
                throw invalidMessage(field: "command.orientation")
            }
            return .orientation(orientation)
        case .button:
            guard source.text == nil else {
                throw invalidMessage(field: "command.text")
            }
            guard let button = source.button else {
                throw invalidMessage(field: "command.button")
            }
            guard let phase = source.buttonPhase else {
                throw invalidMessage(field: "command.buttonPhase")
            }
            return .button(
                DaemonWireMapper.hardwareButton(button),
                phase == .down ? .down : .up
            )
        }
    }

    private func wirePointerPhase(
        _ source: InteractivePointerPhase
    ) -> Components.Schemas.ScreenStreamPointerPhase {
        switch source {
        case .began: .began
        case .moved: .moved
        case .ended: .ended
        case .cancelled: .cancelled
        }
    }

    private func invalidMessage(field: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: "The WebSocket message did not match the screen stream protocol.",
            details: [.init(key: "field", value: field)]
        )
    }

    private func normalizedAndLogged(_ error: any Error, correlationID: String) -> TrailError {
        let normalized = normalize(error)
        logger.debug(
            "Screen stream terminated with a protocol error",
            [
                "connection": .id(connectionID),
                "cid": .id(correlationID),
                "error.code": .public(normalized.code),
                "error.type": .type(of: error),
            ]
        )
        return normalized
    }

    private func normalize(_ error: any Error) -> TrailError {
        if let error = error as? TrailError { return error }
        if error is CancellationError {
            return TrailError(code: .cancelled, message: "The screen stream was cancelled.")
        }
        if error is DecodingError {
            return TrailError(
                code: .invalidArgument,
                message: "The WebSocket message did not match the screen stream protocol."
            )
        }
        return TrailError(
            code: .internal,
            message: "The daemon could not process the screen stream message.",
            causes: [.internal]
        )
    }

    private func closeDisposition(
        for reason: SessionHoldReleaseReason
    ) -> DaemonScreenStreamCloseDisposition {
        switch reason {
        case .clientRequest, .disconnected: .normal
        case .cancelled, .daemonShutdown: .goingAway
        case .invalidated: .policyViolation
        }
    }

    private func closeDisposition(for error: any Error) -> DaemonScreenStreamCloseDisposition {
        if error is DecodingError { return .protocolError }
        let normalized = normalize(error)
        switch normalized.code {
        case .invalidArgument, .protocolMismatch:
            return .protocolError
        case .internal:
            return .unexpectedServerError
        case .cancelled, .daemonUnavailable:
            return .goingAway
        default:
            return .policyViolation
        }
    }
}
