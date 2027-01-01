import Foundation
import TrailCoreAPI

/// Maps the generated wire types of the `TrailCoreAPI` slice to the client's public models, and back
/// for requests. The Mac-only half is `extension GeneratedModelMapper` in the other files.
enum GeneratedModelMapper {
    private static let screenStreamRequestIDMaximumBytes = 256

    private static let screenStreamDeviceIDMaximumBytes = 512

    private static let screenStreamIdentityMaximumBytes = 256

    private static let screenStreamErrorMessageMaximumBytes = 16 * 1024

    static func isCanonicalIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.trimmingCharacters(in: .whitespacesAndNewlines) == value
    }

    static func protocolVersion(
        _ source: Components.Schemas.ProtocolVersion,
    ) throws -> TrailProtocolVersion {
        guard let major = UInt16(exactly: source.major),
              let minor = UInt16(exactly: source.minor)
        else {
            throw invalidWireInteger("protocolVersion")
        }
        return TrailProtocolVersion(major: major, minor: minor)
    }

    static func metadata(_ source: Components.Schemas.ResponseMetadata) throws -> ResponseMetadata {
        try ResponseMetadata(
            protocolVersion: protocolVersion(source.protocolVersion),
            correlationID: source.correlationId,
        )
    }

    static func wireScreenStreamOpen(
        requestID: String,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        watch: Bool = false,
    ) throws -> Components.Schemas.ScreenStreamOpen {
        try requireScreenStreamString(
            requestID,
            field: "requestId",
            maximumBytes: screenStreamRequestIDMaximumBytes,
        )
        try requireScreenStreamString(
            deviceID,
            field: "deviceId",
            maximumBytes: screenStreamDeviceIDMaximumBytes,
        )
        try requireScreenStreamString(
            clientInstanceID,
            field: "clientInstanceId",
            maximumBytes: screenStreamIdentityMaximumBytes,
        )
        guard let wireClientKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) else {
            throw invalidOutputValue("clientKind")
        }
        return .init(
            _type: .stream_open,
            requestId: requestID,
            deviceId: deviceID,
            clientKind: wireClientKind,
            clientInstanceId: clientInstanceID,
            // Absent unless asked: a daemon without the field refuses only a watch.
            watch: watch ? true : nil,
        )
    }

    static func wireScreenStreamRequestKeyframe(
        requestID: String,
    ) throws -> Components.Schemas.ScreenStreamRequestKeyframe {
        try requireScreenStreamRequestID(requestID)
        return .init(_type: .stream_requestKeyframe, requestId: requestID)
    }

    static func wireScreenStreamSetRate(
        requestID: String,
        maximumFramesPerSecond: Int?,
    ) throws -> Components.Schemas.ScreenStreamSetRate {
        try requireScreenStreamRequestID(requestID)
        return .init(
            _type: .stream_setRate,
            requestId: requestID,
            maximumFramesPerSecond: maximumFramesPerSecond.map { min(max($0, 1), 60) },
        )
    }

    static func wireScreenStreamPing(
        requestID: String,
        clientSentAtMonotonicNanoseconds: UInt64,
    ) throws -> Components.Schemas.ScreenStreamPing {
        try requireScreenStreamRequestID(requestID)
        return .init(
            _type: .ping,
            requestId: requestID,
            clientSentAtMonotonicNanoseconds: clientSentAtMonotonicNanoseconds,
        )
    }

    static func wireScreenStreamPointer(
        requestID: String,
        event: ScreenPointerEvent
    ) throws -> Components.Schemas.ScreenStreamPointer {
        try requireScreenStreamRequestID(requestID)
        try requireScreenStreamString(
            event.gestureID,
            field: "gestureId",
            maximumBytes: screenStreamIdentityMaximumBytes
        )
        guard event.sequence > 0 else {
            throw invalidOutputValue("screenStream.pointer")
        }
        let contacts = try event.contacts.map { contact in
            guard let phase = Components.Schemas.ScreenStreamPointerPhase(
                rawValue: contact.phase.rawValue
            ) else {
                throw invalidOutputValue("screenStream.pointer.contact.phase")
            }
            return Components.Schemas.ScreenStreamPointerContact(
                id: Int32(contact.id),
                phase: phase,
                point: wirePoint(contact.point)
            )
        }
        return .init(
            _type: .stream_pointer,
            requestId: requestID,
            gestureId: event.gestureID,
            gestureSequence: event.sequence,
            contacts: contacts
        )
    }

    static func wireScreenStreamCommand(
        requestID: String,
        command: ScreenStreamCommand
    ) throws -> Components.Schemas.ScreenStreamCommand {
        try requireScreenStreamRequestID(requestID)
        let kind: Components.Schemas.ScreenStreamCommandKind
        let text: String?
        var degrees: Double?
        var orientation: Components.Schemas.DevicePhysicalOrientation?
        var button: Components.Schemas.HardwareButton?
        var buttonPhase: Components.Schemas.HardwareButtonPhase?
        switch command {
        case let .type(value):
            try requireScreenStreamString(
                value,
                field: "screenStream.command.text",
                maximumBytes: screenStreamErrorMessageMaximumBytes
            )
            kind = ._type
            text = value
        case .home:
            kind = .home
            text = nil
        case .back:
            kind = .back
            text = nil
        case .appSwitcher:
            kind = .appSwitcher
            text = nil
        case .shake:
            kind = .shake
            text = nil
        case let .hinge(value):
            guard value.isFinite, (0 ... 180).contains(value) else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "The hinge angle must be within 0...180 degrees."
                )
            }
            kind = .hinge
            text = nil
            degrees = value
        case let .orientation(value):
            guard let wire = Components.Schemas.DevicePhysicalOrientation(rawValue: value.rawValue) else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "The device orientation is not supported by the screen stream."
                )
            }
            kind = .orientation
            text = nil
            orientation = wire
        case let .button(value, phase):
            kind = .button
            text = nil
            button = wireHardwareButton(value)
            buttonPhase = phase == .down ? .down : .up
        }
        return .init(
            _type: .stream_command,
            requestId: requestID,
            command: kind,
            text: text,
            degrees: degrees,
            orientation: orientation,
            button: button,
            buttonPhase: buttonPhase
        )
    }

    static func wireScreenStreamClose(
        requestID: String,
    ) throws -> Components.Schemas.ScreenStreamClose {
        try requireScreenStreamRequestID(requestID)
        return .init(_type: .stream_close, requestId: requestID)
    }

    static func screenStreamOpened(
        _ source: Components.Schemas.ScreenStreamOpenedEvent,
        expectedVersion: TrailProtocolVersion,
        expectedCorrelationID: String,
        reconnected: Bool,
    ) throws -> ScreenStreamOpened {
        try validateScreenStreamEventHeader(
            version: source.version,
            sequence: source.sequence,
            correlationID: source.correlationId,
            expectedVersion: expectedVersion,
        )
        guard source.sequence == 1,
              source.correlationId == expectedCorrelationID,
              source.generation > 0
        else {
            throw invalidOutputValue("screenStream.opened")
        }
        try requireScreenStreamIdentity(source.streamId, field: "streamId")
        try requireScreenStreamString(
            source.deviceId,
            field: "deviceId",
            maximumBytes: screenStreamDeviceIDMaximumBytes,
        )
        try requireScreenStreamIdentity(source.sessionId, field: "sessionId")
        // The generated enums are the codec/format allow-list. Mention them here so a future
        // generated model cannot widen this mapper without an explicit Client decision.
        // `opened` announces the stream profile; the HEVC variant is the physical iPhone's native stream.
        guard source.codec == .h264 || source.codec == .hevc, source.format == .avcc else {
            throw invalidOutputValue("screenStream.profile")
        }
        return ScreenStreamOpened(
            streamID: source.streamId,
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: source.generation,
            reconnected: reconnected,
        )
    }

    static func screenStreamStatistics(
        _ source: Components.Schemas.ScreenStreamStatisticsPayload,
    ) throws -> ScreenStreamStatistics {
        guard source.epoch > 0 else {
            throw invalidOutputValue("screenStream.statistics.epoch")
        }
        return try ScreenStreamStatistics(
            sampledAtMonotonicNanoseconds: source.sampledAtMonotonicNanoseconds,
            epoch: ScreenStreamEpoch(rawValue: source.epoch),
            producer: screenStreamProducerStatistics(source.producer),
            subscriber: screenStreamSubscriberStatistics(source.subscriber),
            transport: screenStreamTransportStatistics(source.transport),
        )
    }

    static func validateScreenStreamKeyframeRequested(
        _ source: Components.Schemas.ScreenStreamKeyframeRequestedEvent,
        expectedVersion: TrailProtocolVersion,
        expectedStreamID: String,
        expectedDeviceID: String,
        expectedSessionID: String,
        expectedGeneration: UInt64,
    ) throws {
        try validateScreenStreamActiveIdentity(
            version: source.version,
            sequence: source.sequence,
            correlationID: source.correlationId,
            streamID: source.streamId,
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: source.generation,
            expectedVersion: expectedVersion,
            expectedStreamID: expectedStreamID,
            expectedDeviceID: expectedDeviceID,
            expectedSessionID: expectedSessionID,
            expectedGeneration: expectedGeneration,
        )
    }

    static func validateScreenStreamPong(
        _ source: Components.Schemas.ScreenStreamPongEvent,
        expectedClientSentAtMonotonicNanoseconds: UInt64,
        expectedVersion: TrailProtocolVersion,
        expectedStreamID: String,
        expectedDeviceID: String,
        expectedSessionID: String,
        expectedGeneration: UInt64,
    ) throws {
        try validateScreenStreamActiveIdentity(
            version: source.version,
            sequence: source.sequence,
            correlationID: source.correlationId,
            streamID: source.streamId,
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: source.generation,
            expectedVersion: expectedVersion,
            expectedStreamID: expectedStreamID,
            expectedDeviceID: expectedDeviceID,
            expectedSessionID: expectedSessionID,
            expectedGeneration: expectedGeneration,
        )
        guard source.clientSentAtMonotonicNanoseconds
            == expectedClientSentAtMonotonicNanoseconds,
            source.serverReceivedAtMonotonicNanoseconds
            <= source.serverSentAtMonotonicNanoseconds
        else {
            throw invalidOutputValue("screenStream.pong.timestamps")
        }
    }

    static func validateScreenStreamPointerAccepted(
        _ source: Components.Schemas.ScreenStreamPointerAcceptedEvent,
        expected: ScreenPointerEvent,
        expectedVersion: TrailProtocolVersion,
        expectedStreamID: String,
        expectedDeviceID: String,
        expectedSessionID: String,
        expectedGeneration: UInt64
    ) throws {
        try validateScreenStreamActiveIdentity(
            version: source.version,
            sequence: source.sequence,
            correlationID: source.correlationId,
            streamID: source.streamId,
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: source.generation,
            expectedVersion: expectedVersion,
            expectedStreamID: expectedStreamID,
            expectedDeviceID: expectedDeviceID,
            expectedSessionID: expectedSessionID,
            expectedGeneration: expectedGeneration
        )
        guard source.gestureId == expected.gestureID,
              source.gestureSequence == expected.sequence,
              source.phase.rawValue == expected.phase.rawValue
        else {
            throw invalidOutputValue("screenStream.pointerAccepted")
        }
    }

    static func screenStreamPointerRejected(
        _ source: Components.Schemas.ScreenStreamPointerRejectedEvent,
        expected: ScreenPointerEvent,
        expectedVersion: TrailProtocolVersion,
        expectedStreamID: String,
        expectedDeviceID: String,
        expectedSessionID: String,
        expectedGeneration: UInt64
    ) throws -> TrailClientError {
        try validateScreenStreamActiveIdentity(
            version: source.version,
            sequence: source.sequence,
            correlationID: source.correlationId,
            streamID: source.streamId,
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: source.generation,
            expectedVersion: expectedVersion,
            expectedStreamID: expectedStreamID,
            expectedDeviceID: expectedDeviceID,
            expectedSessionID: expectedSessionID,
            expectedGeneration: expectedGeneration
        )
        guard source.gestureId == expected.gestureID,
              source.gestureSequence == expected.sequence,
              source.phase.rawValue == expected.phase.rawValue
        else {
            throw invalidOutputValue("screenStream.pointerRejected")
        }
        return try screenStreamError(
            code: source.errorCode,
            message: source.errorMessage,
            retryable: source.retryable,
            correlationID: source.correlationId,
            details: source.errorDetails
        )
    }

    static func validateScreenStreamCommandAccepted(
        _ source: Components.Schemas.ScreenStreamCommandAcceptedEvent,
        expected: ScreenStreamCommand,
        expectedVersion: TrailProtocolVersion,
        expectedStreamID: String,
        expectedDeviceID: String,
        expectedSessionID: String,
        expectedGeneration: UInt64
    ) throws {
        try validateScreenStreamActiveIdentity(
            version: source.version,
            sequence: source.sequence,
            correlationID: source.correlationId,
            streamID: source.streamId,
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: source.generation,
            expectedVersion: expectedVersion,
            expectedStreamID: expectedStreamID,
            expectedDeviceID: expectedDeviceID,
            expectedSessionID: expectedSessionID,
            expectedGeneration: expectedGeneration
        )
        guard source.command == wireScreenStreamCommandKind(expected) else {
            throw invalidOutputValue("screenStream.commandAccepted")
        }
    }

    static func screenStreamCommandRejected(
        _ source: Components.Schemas.ScreenStreamCommandRejectedEvent,
        expected: ScreenStreamCommand,
        expectedVersion: TrailProtocolVersion,
        expectedStreamID: String,
        expectedDeviceID: String,
        expectedSessionID: String,
        expectedGeneration: UInt64
    ) throws -> TrailClientError {
        try validateScreenStreamActiveIdentity(
            version: source.version,
            sequence: source.sequence,
            correlationID: source.correlationId,
            streamID: source.streamId,
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: source.generation,
            expectedVersion: expectedVersion,
            expectedStreamID: expectedStreamID,
            expectedDeviceID: expectedDeviceID,
            expectedSessionID: expectedSessionID,
            expectedGeneration: expectedGeneration
        )
        guard source.command == wireScreenStreamCommandKind(expected) else {
            throw invalidOutputValue("screenStream.commandRejected")
        }
        return try screenStreamError(
            code: source.errorCode,
            message: source.errorMessage,
            retryable: source.retryable,
            correlationID: source.correlationId,
            details: source.errorDetails
        )
    }

    private static func wireScreenStreamCommandKind(
        _ command: ScreenStreamCommand
    ) -> Components.Schemas.ScreenStreamCommandKind {
        switch command {
        case .type: ._type
        case .home: .home
        case .back: .back
        case .appSwitcher: .appSwitcher
        case .shake: .shake
        case .hinge: .hinge
        case .orientation: .orientation
        case .button: .button
        }
    }

    static func screenStreamStatisticsEvent(
        _ source: Components.Schemas.ScreenStreamStatisticsEvent,
        expectedVersion: TrailProtocolVersion,
        expectedStreamID: String,
        expectedDeviceID: String,
        expectedSessionID: String,
        expectedGeneration: UInt64,
    ) throws -> ScreenStreamStatistics {
        try validateScreenStreamActiveIdentity(
            version: source.version,
            sequence: source.sequence,
            correlationID: source.correlationId,
            streamID: source.streamId,
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: source.generation,
            expectedVersion: expectedVersion,
            expectedStreamID: expectedStreamID,
            expectedDeviceID: expectedDeviceID,
            expectedSessionID: expectedSessionID,
            expectedGeneration: expectedGeneration,
        )
        return try screenStreamStatistics(source.statistics)
    }

    static func screenStreamTouchEvent(
        _ source: Components.Schemas.ScreenStreamTouchEvent,
        expectedVersion: TrailProtocolVersion,
        expectedStreamID: String,
        expectedDeviceID: String,
        expectedSessionID: String,
        expectedGeneration: UInt64,
    ) throws -> ScreenTouch {
        try validateScreenStreamActiveIdentity(
            version: source.version,
            sequence: source.sequence,
            correlationID: source.correlationId,
            streamID: source.streamId,
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: source.generation,
            expectedVersion: expectedVersion,
            expectedStreamID: expectedStreamID,
            expectedDeviceID: expectedDeviceID,
            expectedSessionID: expectedSessionID,
            expectedGeneration: expectedGeneration,
        )
        let kind: ScreenTouch.Kind = switch source.kind {
        case .tap: .tap
        case .doubleTap: .doubleTap
        case .longPress: .longPress
        case .swipe: .swipe
        case .drag: .drag
        case .pointer: .pointer
        }
        let driver: ScreenTouch.Driver = switch source.driver {
        case .human: .human
        case .agent: .agent
        }
        // A pointer is one frame of fingers; a gesture has a path and a length.
        let isPointer = kind == .pointer
        guard !source.touchId.isEmpty,
              source.touchId.utf8.count <= 256,
              isPointer ? source.points.isEmpty : (1 ... 3).contains(source.points.count),
              isPointer == (source.contacts != nil),
              isPointer == (source.durationMs == nil),
              (source.durationMs ?? 0) >= 0
        else {
            throw invalidOutputValue("screenStream.touch")
        }
        let points = try source.points.map { point in
            guard point.x.isFinite, point.y.isFinite,
                  (0 ... 1).contains(point.x), (0 ... 1).contains(point.y),
                  point.ms >= 0
            else {
                throw invalidOutputValue("screenStream.touch.points")
            }
            return ScreenTouch.Point(x: point.x, y: point.y, milliseconds: UInt64(point.ms))
        }
        let contacts = try (source.contacts ?? []).map { contact in
            guard let id = UInt8(exactly: contact.id),
                  id <= ScreenPointerContact.maximumIdentifier,
                  let phase = ScreenPointerPhase(rawValue: contact.phase.rawValue),
                  contact.point.x.isFinite, contact.point.y.isFinite,
                  (0 ... 1).contains(contact.point.x), (0 ... 1).contains(contact.point.y)
            else {
                throw invalidOutputValue("screenStream.touch.contacts")
            }
            return try ScreenPointerContact(
                id: id,
                phase: phase,
                point: normalizedPoint(contact.point)
            )
        }
        guard !isPointer || (1 ... ScreenPointerEvent.maximumFingerCount).contains(contacts.count),
              Set(contacts.map(\.id)).count == contacts.count
        else {
            throw invalidOutputValue("screenStream.touch.contacts")
        }
        return ScreenTouch(
            touchID: source.touchId,
            kind: kind,
            driver: driver,
            points: points,
            durationMilliseconds: source.durationMs.map { UInt64($0) },
            contacts: contacts,
            author: try source.author.map(clientAuthor)
        )
    }

    /// A client as the daemon names it.
    static func clientAuthor(_ source: Components.Schemas.ClientAuthor) throws -> TrailClientAuthor {
        // The generated `ClientKind` already rejects a kind this build does not know (client and
        // daemon ship together); this only maps the known ones.
        guard let kind = TrailClientKind(rawValue: source.kind.rawValue), !source.instanceId.isEmpty else {
            throw invalidOutputValue("clientAuthor")
        }
        return TrailClientAuthor(kind: kind, instanceID: source.instanceId, name: source.name)
    }

    static func screenStreamClosed(
        _ source: Components.Schemas.ScreenStreamClosedEvent,
        expectedVersion: TrailProtocolVersion,
        expectedStreamID: String,
        expectedDeviceID: String,
        expectedSessionID: String,
        expectedGeneration: UInt64,
    ) throws -> ScreenStreamClosed {
        try validateScreenStreamActiveIdentity(
            version: source.version,
            sequence: source.sequence,
            correlationID: source.correlationId,
            streamID: source.streamId,
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: source.generation,
            expectedVersion: expectedVersion,
            expectedStreamID: expectedStreamID,
            expectedDeviceID: expectedDeviceID,
            expectedSessionID: expectedSessionID,
            expectedGeneration: expectedGeneration,
        )
        guard let reason = ScreenStreamCloseReason(rawValue: source.reason.rawValue) else {
            throw invalidOutputValue("screenStream.closed.reason")
        }
        return ScreenStreamClosed(
            streamID: source.streamId,
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            reason: reason,
        )
    }

    static func screenStreamPreOpenError(
        _ source: Components.Schemas.ScreenStreamPreOpenErrorEvent,
        expectedVersion: TrailProtocolVersion,
        expectedCorrelationID: String,
    ) throws -> TrailClientError {
        try validateScreenStreamEventHeader(
            version: source.version,
            sequence: source.sequence,
            correlationID: source.correlationId,
            expectedVersion: expectedVersion,
        )
        guard source.sequence == 1, source.correlationId == expectedCorrelationID else {
            throw invalidOutputValue("screenStream.preOpenError")
        }
        return try screenStreamError(
            code: source.errorCode,
            message: source.errorMessage,
            retryable: source.retryable,
            correlationID: source.correlationId,
            details: source.errorDetails,
        )
    }

    static func screenStreamAdmissionError(
        _ source: Components.Schemas.ScreenStreamActiveErrorEvent,
        expectedVersion: TrailProtocolVersion,
        expectedCorrelationID: String,
    ) throws -> TrailClientError {
        try validateScreenStreamEventHeader(
            version: source.version,
            sequence: source.sequence,
            correlationID: source.correlationId,
            expectedVersion: expectedVersion,
        )
        guard source.sequence == 1,
              source.correlationId == expectedCorrelationID,
              source.generation > 0
        else {
            throw invalidOutputValue("screenStream.admissionError")
        }
        try requireScreenStreamIdentity(source.streamId, field: "streamId")
        try requireScreenStreamString(
            source.deviceId,
            field: "deviceId",
            maximumBytes: screenStreamDeviceIDMaximumBytes,
        )
        try requireScreenStreamIdentity(source.sessionId, field: "sessionId")
        try validateScreenStreamActiveErrorReason(source)
        return try screenStreamError(
            code: source.errorCode,
            message: source.errorMessage,
            retryable: source.retryable,
            correlationID: source.correlationId,
            details: source.errorDetails,
        )
    }

    static func screenStreamActiveError(
        _ source: Components.Schemas.ScreenStreamActiveErrorEvent,
        expectedVersion: TrailProtocolVersion,
        expectedStreamID: String,
        expectedDeviceID: String,
        expectedSessionID: String,
        expectedGeneration: UInt64,
    ) throws -> TrailClientError {
        try validateScreenStreamActiveIdentity(
            version: source.version,
            sequence: source.sequence,
            correlationID: source.correlationId,
            streamID: source.streamId,
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: source.generation,
            expectedVersion: expectedVersion,
            expectedStreamID: expectedStreamID,
            expectedDeviceID: expectedDeviceID,
            expectedSessionID: expectedSessionID,
            expectedGeneration: expectedGeneration,
        )
        try validateScreenStreamActiveErrorReason(source)
        return try screenStreamError(
            code: source.errorCode,
            message: source.errorMessage,
            retryable: source.retryable,
            correlationID: source.correlationId,
            details: source.errorDetails,
        )
    }

    static func diagnostic(_ source: Components.Schemas.SafeDiagnostic) -> SafeDiagnostic {
        SafeDiagnostic(
            code: source.code,
            message: source.message,
            fields: source.fields?.map(detail) ?? [],
        )
    }

    static func health(_ source: Components.Schemas.HealthResponse) throws -> DaemonHealth {
        try DaemonHealth(
            daemonBootID: source.daemonBootId,
            adapters: source.adapters.map { adapter in
                AdapterHealth(
                    adapterID: adapter.adapterId,
                    status: AdapterStatus(rawValue: adapter.status.rawValue) ?? .unavailable,
                    diagnostic: adapter.diagnostic.map(diagnostic),
                )
            },
            metadata: metadata(source.metadata),
        )
    }

    static func deviceList(_ source: Components.Schemas.DeviceListResponse) throws -> DeviceList {
        try DeviceList(
            devices: source.devices.map(device),
            diagnostics: source.diagnostics.map(diagnostic),
            notConfigured: (source.notConfigured ?? []).map(hostPlatformSetup),
            configurationRequired: source.configurationRequired ?? false,
            metadata: metadata(source.metadata),
        )
    }

    static func hostPlatformSetup(
        _ source: Components.Schemas.HostPlatformSetup
    ) throws -> HostPlatformSetup {
        guard isCanonicalIdentifier(source.adapterId),
              let platform = DevicePlatform(rawValue: source.platform.rawValue),
              let reason = HostPlatformSetupReason(rawValue: source.reason.rawValue)
        else {
            throw invalidOutputValue("hostPlatformSetup")
        }
        return HostPlatformSetup(adapterID: source.adapterId, platform: platform, reason: reason)
    }

    static func deviceStart(
        _ source: Components.Schemas.DeviceStartResponse
    ) throws -> DeviceStartReceipt {
        DeviceStartReceipt(
            device: try device(source.device),
            alreadyStarted: source.alreadyStarted,
            metadata: try metadata(source.metadata)
        )
    }

    static func deviceStop(
        _ source: Components.Schemas.DeviceStopResponse
    ) throws -> DeviceStopReceipt {
        DeviceStopReceipt(
            device: try device(source.device),
            alreadyStopped: source.alreadyStopped,
            metadata: try metadata(source.metadata)
        )
    }

    static func deviceRestart(
        _ source: Components.Schemas.DeviceRestartResponse
    ) throws -> DeviceRestartReceipt {
        DeviceRestartReceipt(
            device: try device(source.device),
            wasStopped: source.wasStopped,
            metadata: try metadata(source.metadata)
        )
    }

    static func deviceUsage(_ source: Components.Schemas.DeviceUsage) throws -> DeviceUsage {
        guard let state = DeviceUsageState(rawValue: source.state.rawValue), source.activeOperations >= 0 else {
            throw invalidWireInteger("deviceUsage")
        }
        return DeviceUsage(
            state: state,
            requested: source.requested,
            activeOperations: source.activeOperations,
            failureCode: source.failureCode?.rawValue,
            failureReason: source.failureReason,
            clients: source.clients.map {
                DeviceUsageClient(kind: $0.kind.rawValue, instanceID: $0.instanceId, name: $0.name, active: $0.active ?? true)
            }
        )
    }

    static func deviceUse(_ source: Components.Schemas.DeviceUseResponse) throws -> DeviceUseReceipt {
        DeviceUseReceipt(
            deviceID: source.deviceId,
            usage: try deviceUsage(source.usage),
            metadata: try metadata(source.metadata)
        )
    }

    static func deviceUseRelease(
        _ source: Components.Schemas.DeviceUseReleaseResponse
    ) throws -> DeviceUseReleaseReceipt {
        DeviceUseReleaseReceipt(
            deviceID: source.deviceId,
            released: source.released,
            metadata: try metadata(source.metadata)
        )
    }

    static func physicalDevicePreferences(
        _ source: Components.Schemas.PhysicalDevicePreferencesResponse
    ) -> PhysicalDevicePreferences {
        PhysicalDevicePreferences(turnOnWirelessWhenPlugged: source.turnOnWirelessWhenPlugged)
    }

    static func deviceTakeOver(
        _ source: Components.Schemas.DeviceTakeOverResponse
    ) throws -> DeviceTakeOverReceipt {
        DeviceTakeOverReceipt(
            deviceID: source.deviceId,
            previousHolder: source.previousHolder.map {
                TrailDeviceHolder(
                    processID: $0.processId,
                    dataHome: $0.dataHome,
                    executable: $0.executable,
                    buildIdentity: $0.buildIdentity,
                    sinceMilliseconds: $0.sinceMilliseconds
                )
            },
            metadata: try metadata(source.metadata)
        )
    }

    static func screenInfo(
        _ source: Components.Schemas.ScreenInfoResponse,
    ) throws -> ScreenInfo {
        guard !source.deviceId.isEmpty,
              !source.sessionId.isEmpty,
              let generation = UInt64(exactly: source.generation),
              generation > 0,
              let capturedAt = UInt64(exactly: source.capturedAtMonotonicNanoseconds)
        else {
            throw invalidOutputValue("screenInfo.provenance")
        }
        return try ScreenInfo(
            deviceID: source.deviceId,
            geometry: screenGeometry(source.geometry),
            sessionID: source.sessionId,
            generation: generation,
            capturedAtMonotonicNanoseconds: capturedAt,
            metadata: metadata(source.metadata),
        )
    }

    static func perceptionSnapshot(
        _ source: Components.Schemas.PerceptionSnapshotResponse,
    ) throws -> PerceptionSnapshot {
        guard !source.snapshotId.isEmpty,
              !source.deviceId.isEmpty,
              !source.applicationId.isEmpty,
              source.applicationId.lengthOfBytes(using: .utf8) <= 255,
              !source.sessionId.isEmpty,
              let generation = UInt64(exactly: source.generation),
              generation > 0,
              let mutationSequence = UInt64(exactly: source.mutationSequence),
              let capturedAt = UInt64(exactly: source.capturedAtMonotonicNanoseconds),
              isCanonicalFingerprint(source.semanticFingerprint),
              source.elements.count <= 10_000,
              (source.omittedElementCount ?? 0) >= 0,
              let quality = PerceptionQuality(rawValue: source.quality.rawValue),
              let projection = PerceptionProjection(rawValue: source.projection.rawValue)
        else {
            throw invalidOutputValue("perceptionSnapshot")
        }

        switch quality {
        case .complete:
            guard !source.truncated, source.truncationReason == nil else {
                throw invalidOutputValue("perceptionSnapshot.quality")
            }
        case .truncated:
            guard source.truncated,
                  let reason = source.truncationReason,
                  !reason.isEmpty,
                  reason.lengthOfBytes(using: .utf8) <= 16 * 1024
            else {
                throw invalidOutputValue("perceptionSnapshot.quality")
            }
        }

        var elements: [PerceptionElement] = []
        elements.reserveCapacity(source.elements.count)
        for (offset, wireElement) in source.elements.enumerated() {
            try elements.append(perceptionElement(
                wireElement,
                projection: projection,
                expectedIndex: offset,
                precedingElements: elements,
            ))
        }

        return try PerceptionSnapshot(
            snapshotID: source.snapshotId,
            projection: projection,
            deviceID: source.deviceId,
            applicationID: source.applicationId,
            geometry: screenGeometry(source.geometry),
            quality: quality,
            truncated: source.truncated,
            truncationReason: source.truncationReason,
            externalControlHint: source.externalControlHint,
            omittedElementCount: source.omittedElementCount ?? 0,
            keyboardVisible: source.keyboardVisible,
            readiness: try source.readiness.map(perceptionReadiness),
            elements: elements,
            offscreen: try perceptionOffscreen(source.offscreen, projection: projection),
            presence: try source.presence.map(snapshotPresence),
            screenReader: source.screenReader.map(screenReaderState),
            sessionID: source.sessionId,
            generation: generation,
            mutationSequence: mutationSequence,
            capturedAtMonotonicNanoseconds: capturedAt,
            semanticFingerprint: source.semanticFingerprint,
            metadata: metadata(source.metadata),
        )
    }

    /// Agent projection only; one hint per side, each naming at least one element.
    private static func perceptionOffscreen(
        _ source: [Components.Schemas.PerceptionOffscreenHint]?,
        projection: PerceptionProjection,
    ) throws -> [PerceptionOffscreenHint]? {
        guard let source else { return nil }
        var hints: [PerceptionOffscreenHint] = []
        for wire in source {
            guard let side = PerceptionOffscreenSide(rawValue: wire.side.rawValue),
                  wire.count >= 1,
                  wire.labels.count <= 5,
                  wire.labels.count <= wire.count
            else {
                throw invalidOutputValue("perceptionSnapshot.offscreen")
            }
            hints.append(PerceptionOffscreenHint(side: side, count: wire.count, labels: wire.labels))
        }
        guard projection == .agent,
              !hints.isEmpty,
              Set(hints.map(\.side)).count == hints.count
        else {
            throw invalidOutputValue("perceptionSnapshot.offscreen")
        }
        return hints
    }

    private static func wireMultiTouch(_ gesture: MultiTouchGesture) -> Components.Schemas.InputAction {
        switch gesture {
        case let .tap(point, fingers):
            .PhysicalTapAction(.init(
                scope: .physical,
                kind: .tap,
                point: wirePoint(point),
                fingers: fingers,
            ))
        case let .swipe(from, to, fingers, duration):
            .PhysicalSwipeAction(.init(
                scope: .physical,
                kind: .swipe,
                from: wirePoint(from),
                to: wirePoint(to),
                durationMilliseconds: Int(duration.milliseconds),
                fingers: fingers,
            ))
        case let .pinch(center, scale, degrees, fingers, duration):
            .PhysicalPinchAction(.init(
                scope: .physical,
                kind: .pinch,
                center: wirePoint(center),
                scale: scale,
                degrees: degrees,
                fingers: fingers,
                durationMilliseconds: Int(duration.milliseconds),
            ))
        case let .paths(from, to, duration):
            .PhysicalMultiTouchAction(.init(
                scope: .physical,
                kind: .multiTouch,
                from: from.map(wirePoint),
                to: to.map(wirePoint),
                durationMilliseconds: Int(duration.milliseconds),
            ))
        }
    }

    static func inputAction(_ source: InputAction) -> Components.Schemas.InputAction {
        switch source {
        case let .physical(action):
            switch action {
            case let .tap(point):
                .PhysicalTapAction(.init(
                    scope: .physical,
                    kind: .tap,
                    point: wirePoint(point),
                ))
            case let .doubleTap(point):
                .PhysicalDoubleTapAction(.init(
                    scope: .physical,
                    kind: .doubleTap,
                    point: wirePoint(point),
                ))
            case let .longPress(point, duration):
                .PhysicalLongPressAction(.init(
                    scope: .physical,
                    kind: .longPress,
                    point: wirePoint(point),
                    durationMilliseconds: Int(duration.milliseconds),
                ))
            case let .swipe(from, to, duration):
                .PhysicalSwipeAction(.init(
                    scope: .physical,
                    kind: .swipe,
                    from: wirePoint(from),
                    to: wirePoint(to),
                    durationMilliseconds: Int(duration.milliseconds),
                ))
            case let .drag(from, to, holdDuration, moveDuration):
                .PhysicalDragAction(.init(
                    scope: .physical,
                    kind: .drag,
                    from: wirePoint(from),
                    to: wirePoint(to),
                    holdDurationMilliseconds: Int(holdDuration.milliseconds),
                    durationMilliseconds: Int(moveDuration.milliseconds),
                ))
            case let .typeFocused(text):
                .PhysicalTypeAction(.init(scope: .physical, kind: ._type, text: text))
            case let .pressKey(key, modifiers):
                .PhysicalPressKeyAction(.init(
                    scope: .physical,
                    kind: .pressKey,
                    key: wireInputKey(key),
                    modifiers: modifiers.isEmpty
                        ? nil
                        : InputKeyModifier.allCases.filter(modifiers.contains).map(wireInputKeyModifier),
                ))
            case .home:
                .PhysicalHomeAction(.init(scope: .physical, kind: .home))
            case let .back(bestEffort):
                .PhysicalBackAction(.init(
                    scope: .physical,
                    kind: .back,
                    bestEffort: bestEffort,
                ))
            case .appSwitcher:
                .PhysicalAppSwitcherAction(.init(scope: .physical, kind: .appSwitcher))
            case .shake:
                .PhysicalShakeAction(.init(scope: .physical, kind: .shake))
            case let .pressButton(button, hold):
                .PhysicalPressButtonAction(.init(
                    scope: .physical,
                    kind: .pressButton,
                    button: wireHardwareButton(button),
                    holdMilliseconds: Int(hold.milliseconds),
                ))
            case let .multiTouch(gesture):
                wireMultiTouch(gesture)
            }
        case let .element(action):
            switch action {
            case let .tap(application, query):
                .ElementTapAction(.init(
                    scope: .element,
                    kind: .tap,
                    application: wireApplicationTarget(application),
                    query: wireElementQuery(query),
                ))
            case let .multiTouch(application, query, .tap(fingers)):
                .ElementTapAction(.init(
                    scope: .element,
                    kind: .tap,
                    application: wireApplicationTarget(application),
                    query: wireElementQuery(query),
                    fingers: fingers,
                ))
            case let .multiTouch(application, query, .pinch(scale, degrees, fingers, duration)):
                .ElementPinchAction(.init(
                    scope: .element,
                    kind: .pinch,
                    application: wireApplicationTarget(application),
                    query: wireElementQuery(query),
                    scale: scale,
                    degrees: degrees,
                    fingers: fingers,
                    durationMilliseconds: Int(duration.milliseconds),
                ))
            case let .doubleTap(application, query):
                .ElementDoubleTapAction(.init(
                    scope: .element,
                    kind: .doubleTap,
                    application: wireApplicationTarget(application),
                    query: wireElementQuery(query),
                ))
            case let .longPress(application, query, duration):
                .ElementLongPressAction(.init(
                    scope: .element,
                    kind: .longPress,
                    application: wireApplicationTarget(application),
                    query: wireElementQuery(query),
                    durationMilliseconds: Int(duration.milliseconds),
                ))
            case let .type(application, query, text):
                .ElementTypeAction(.init(
                    scope: .element,
                    kind: ._type,
                    application: wireApplicationTarget(application),
                    query: wireElementQuery(query),
                    text: text,
                ))
            case let .fill(application, query, text):
                .ElementFillAction(.init(
                    scope: .element,
                    kind: .fill,
                    application: wireApplicationTarget(application),
                    query: wireElementQuery(query),
                    text: text,
                ))
            }
        }
    }

    static func actionReceipt(
        _ source: Components.Schemas.InputActionResponse,
    ) throws -> ActionReceipt {
        let receipt = source.receipt
        guard let generation = UInt64(exactly: receipt.generation), generation > 0,
              let sequence = UInt64(exactly: receipt.sequence), sequence > 0,
              let kind = InputActionKind(rawValue: receipt.kind.rawValue),
              let scope = InputScope(rawValue: receipt.scope.rawValue),
              let outcome = InputOutcome(rawValue: receipt.outcome.rawValue)
        else {
            throw invalidOutputValue("actionReceipt")
        }
        let summary = try inputActionSummary(receipt.action)
        guard summary.kind == kind, summary.scope == scope else {
            throw invalidOutputValue("actionReceipt.action")
        }
        return try ActionReceipt(
            actionID: receipt.actionId,
            deviceID: receipt.deviceId,
            sessionID: receipt.sessionId,
            generation: generation,
            sequence: sequence,
            kind: kind,
            scope: scope,
            outcome: outcome,
            action: summary,
            resolution: receipt.resolution.map(inputResolution),
            timing: actionTiming(receipt.timing),
            synchronization: receipt.synchronization.map { result in
                let target: String?
                if kind == .tap, scope == .element, case let .identifier(id) = summary.application {
                    target = id
                } else {
                    target = nil
                }
                return try synchronizationResult(result, afterTapOn: target)
            },
            typedField: try receipt.typedField.map(typedFieldReading),
            scroll: try receipt.scroll.map(scrollOutcome),
            screenReader: receipt.screenReader.map(screenReaderState),
            metadata: metadata(source.metadata),
        )
    }

    static func scrollOutcome(
        _ source: Components.Schemas.ScrollOutcome,
    ) throws -> ScrollOutcome {
        guard source.swipes >= 0,
              let direction = ScrollDirection(rawValue: source.direction.rawValue),
              source.containerId.map({ $0.hasPrefix("node-") }) ?? true
        else {
            throw invalidOutputValue("scroll")
        }
        return ScrollOutcome(
            swipes: source.swipes,
            direction: direction,
            containerID: source.containerId,
            reachedEnd: source.reachedEnd,
        )
    }

    static func screenReaderState(_ source: Components.Schemas.ScreenReaderState) -> ScreenReaderState {
        let reader: ScreenReaderKind = switch source.reader {
        case .voiceOver: .voiceOver
        case .talkBack: .talkBack
        }
        func variant(_ source: Components.Schemas.ScreenReaderVariant) -> ScreenReaderVariant {
            switch source {
            case .google: .google
            case .samsung: .samsung
            }
        }
        return ScreenReaderState(
            enabled: source.enabled,
            reader: reader,
            variant: source.variant.map(variant),
            installedVariants: source.installedVariants?.map(variant),
            touchReachesReader: source.touchReachesReader
        )
    }

    static func wireScreenReaderExpectation(
        _ source: ScreenReaderExpectation,
    ) -> Components.Schemas.ScreenReaderExpectation {
        switch source {
        case .on: .on
        case .off: .off
        }
    }

    static func typedFieldReading(
        _ source: Components.Schemas.TypedFieldReading,
    ) throws -> TypedFieldReading {
        // A secure field is never echoed; an echo never exceeds its bound.
        guard !source.secure || source.value == nil,
              (source.value?.count ?? 0) <= 512,
              !source.clipped || source.value != nil
        else {
            throw invalidOutputValue("actionReceipt.typedField")
        }
        return TypedFieldReading(value: source.value, secure: source.secure, clipped: source.clipped)
    }

    static func screenGeometry(
        _ source: Components.Schemas.ScreenGeometry,
    ) throws -> ScreenGeometry {
        let viewport = try screenRect(source.viewportInScreenPoints, requiresArea: true)
        guard source.scale.isFinite,
              source.scale > 0,
              let orientation = ScreenOrientation(rawValue: source.orientation.rawValue)
        else {
            throw invalidOutputValue("screenGeometry")
        }

        let expectedOrientation: ScreenOrientation = if viewport.width < viewport.height {
            .portrait
        } else if viewport.width > viewport.height {
            .landscape
        } else {
            .unknown
        }
        guard orientation == expectedOrientation else {
            throw invalidOutputValue("screenGeometry.orientation")
        }

        let pixelSize: ScreenPixelSize?
        if let sourcePixelSize = source.pixelSize {
            guard sourcePixelSize.width > 0, sourcePixelSize.height > 0 else {
                throw invalidOutputValue("screenGeometry.pixelSize")
            }
            pixelSize = ScreenPixelSize(
                width: sourcePixelSize.width,
                height: sourcePixelSize.height,
            )
            guard abs(Double(sourcePixelSize.width) - viewport.width * source.scale) <= 1,
                  abs(Double(sourcePixelSize.height) - viewport.height * source.scale) <= 1
            else {
                throw invalidOutputValue("screenGeometry.scale")
            }
        } else {
            pixelSize = nil
        }

        let physicalOrientation = source.devicePhysicalOrientation.flatMap {
            DevicePhysicalOrientation(rawValue: $0.rawValue)
        }
        if source.devicePhysicalOrientation != nil, physicalOrientation == nil {
            throw invalidOutputValue("screenGeometry.devicePhysicalOrientation")
        }

        return ScreenGeometry(
            viewportInScreenPoints: viewport,
            pixelSize: pixelSize,
            scale: source.scale,
            orientation: orientation,
            devicePhysicalOrientation: physicalOrientation,
            display: try source.display.map(screenDisplay),
            cornerRadii: try source.cornerRadii.map { radii in
                let values = [radii.topLeft, radii.topRight, radii.bottomRight, radii.bottomLeft]
                guard values.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
                    throw invalidOutputValue("screenGeometry.cornerRadii")
                }
                return ScreenCornerRadii(
                    topLeft: radii.topLeft,
                    topRight: radii.topRight,
                    bottomRight: radii.bottomRight,
                    bottomLeft: radii.bottomLeft
                )
            }
        )
    }

    static func screenDisplay(
        _ source: Components.Schemas.ScreenDisplay
    ) throws -> ScreenDisplay {
        guard source.identifier >= 0,
              source.panelCount >= 1,
              (0 ... 3).contains(source.contentRotation),
              source.nativePixelSize.width > 0,
              source.nativePixelSize.height > 0,
              (source.panelCount > 1) == (source.posture != nil)
        else {
            throw invalidOutputValue("screenGeometry.display")
        }
        return ScreenDisplay(
            identifier: source.identifier,
            panelCount: source.panelCount,
            posture: source.posture.map(devicePosture),
            nativePixelSize: ScreenPixelSize(
                width: source.nativePixelSize.width,
                height: source.nativePixelSize.height
            ),
            contentRotation: source.contentRotation
        )
    }

    static func devicePosture(_ source: Components.Schemas.DevicePosture) -> DevicePosture {
        switch source {
        case .folded: .folded
        case .unfolded: .unfolded
        }
    }

    static func devicePosture(_ source: DevicePosture) -> Components.Schemas.DevicePosture {
        switch source {
        case .folded: .folded
        case .unfolded: .unfolded
        }
    }

    static func deviceFoldState(
        _ source: Components.Schemas.DeviceFoldState
    ) throws -> DeviceFoldState {
        guard source.panelCount > 1,
              source.displayIdentifier >= 0,
              source.hingeAngleDegrees.map({ $0.isFinite }) ?? true
        else {
            throw invalidOutputValue("deviceFold.state")
        }
        let orientation = source.orientation.flatMap {
            DevicePhysicalOrientation(rawValue: $0.rawValue)
        }
        if source.orientation != nil, orientation == nil {
            throw invalidOutputValue("deviceFold.state.orientation")
        }
        return DeviceFoldState(
            posture: devicePosture(source.posture),
            hingeAngleDegrees: source.hingeAngleDegrees,
            displayIdentifier: source.displayIdentifier,
            panelCount: source.panelCount,
            orientation: orientation,
            pose: source.pose.map(devicePose),
            supportedPoses: source.supportedPoses.map(devicePose)
        )
    }

    static func devicePose(_ source: Components.Schemas.DevicePose) -> DevicePose {
        switch source {
        case .closed: .closed
        case .tent: .tent
        case .laptop: .laptop
        case .book: .book
        case .open: .open
        }
    }

    static func devicePose(_ source: DevicePose) -> Components.Schemas.DevicePose {
        switch source {
        case .closed: .closed
        case .tent: .tent
        case .laptop: .laptop
        case .book: .book
        case .open: .open
        }
    }

    static func deviceFold(
        _ source: Components.Schemas.DeviceFoldResponse
    ) throws -> DeviceFoldResult {
        guard isCanonicalIdentifier(source.deviceId),
              isCanonicalIdentifier(source.sessionId),
              let generation = UInt64(exactly: source.generation),
              generation > 0
        else {
            throw invalidOutputValue("deviceFold.identity")
        }
        return DeviceFoldResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            state: try deviceFoldState(source.state),
            metadata: try metadata(source.metadata)
        )
    }

    static func deviceRotationLock(
        _ source: Components.Schemas.DeviceRotationLockResponse
    ) throws -> DeviceRotationLockResult {
        guard isCanonicalIdentifier(source.deviceId),
              isCanonicalIdentifier(source.sessionId),
              let generation = UInt64(exactly: source.generation),
              generation > 0
        else {
            throw invalidOutputValue("deviceRotationLock.identity")
        }
        let state = source.state
        // Locked turns exist exactly while the rotation is locked.
        guard (state.lockedTurns == nil) == state.automatic,
              state.lockedTurns.map({ (0 ... 3).contains($0) }) ?? true
        else {
            throw invalidOutputValue("deviceRotationLock.state")
        }
        return DeviceRotationLockResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            state: DeviceRotationLockState(
                automatic: state.automatic,
                changedByTrail: state.changedByTrail,
                lockedTurns: state.lockedTurns
            ),
            metadata: try metadata(source.metadata)
        )
    }

    static func deviceFoldChange(
        _ source: Components.Schemas.DeviceFoldChangeResponse
    ) throws -> DeviceFoldChangeResult {
        guard isCanonicalIdentifier(source.deviceId),
              isCanonicalIdentifier(source.sessionId),
              let generation = UInt64(exactly: source.generation),
              generation > 0,
              let sequence = UInt64(exactly: source.sequence),
              sequence > 0,
              source.durationMilliseconds >= 0
        else {
            throw invalidOutputValue("deviceFoldChange.identity")
        }
        return DeviceFoldChangeResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            sequence: sequence,
            before: try deviceFoldState(source.before),
            after: try deviceFoldState(source.after),
            durationMilliseconds: source.durationMilliseconds,
            metadata: try metadata(source.metadata)
        )
    }

    private static func wirePoint(_ source: NormalizedPoint) -> Components.Schemas.NormalizedPoint {
        .init(x: source.x, y: source.y)
    }

    private static func wireApplicationTarget(
        _ source: ApplicationTarget,
    ) -> Components.Schemas.ApplicationTarget {
        switch source {
        case .foreground:
            .init(kind: .foreground)
        case let .identifier(identifier):
            .init(kind: .identifier, identifier: identifier)
        }
    }

    static func wireElementQuery(
        _ source: ElementQuery,
    ) -> Components.Schemas.ElementQuery {
        .init(
            value: source.value,
            label: source.label,
            accessibilityIdentifier: source.accessibilityIdentifier,
            role: source.role.flatMap { Components.Schemas.PerceptionRole(rawValue: $0.rawValue) },
            index: source.index,
            elementId: source.elementID,
        )
    }

    static func wireCompletionPolicy(
        _ source: InputCompletionPolicy,
    ) -> Components.Schemas.InputCompletionPolicy {
        .init(
            mode: Components.Schemas.SynchronizationMode(rawValue: source.mode.rawValue)
                ?? .dispatch,
            signal: Components.Schemas.SynchronizationSignal(rawValue: source.signal.rawValue),
            applicationId: source.applicationID,
            timeoutMilliseconds: Int(source.timeoutMilliseconds),
            pollIntervalMilliseconds: Int(source.pollIntervalMilliseconds),
            quietWindowMilliseconds: Int(source.quietWindowMilliseconds),
            visualDifferenceThresholdPermille: Int(source.visualDifferenceThresholdPermille),
        )
    }

    private static func inputKeyModifier(
        _ source: Components.Schemas.InputKeyModifier
    ) -> InputKeyModifier {
        switch source {
        case .shift: .shift
        case .control: .control
        case .option: .option
        case .command: .command
        }
    }

    private static func wireInputKeyModifier(
        _ source: InputKeyModifier
    ) -> Components.Schemas.InputKeyModifier {
        switch source {
        case .shift: .shift
        case .control: .control
        case .option: .option
        case .command: .command
        }
    }

    private static func wireInputKey(_ source: InputKey) -> Components.Schemas.InputKey {
        switch source {
        case .return: ._return
        case .deleteBackward: .deleteBackward
        case .tab: .tab
        case .escape: .escape
        case .space: .space
        case .arrowUp: .arrowUp
        case .arrowDown: .arrowDown
        case .arrowLeft: .arrowLeft
        case .arrowRight: .arrowRight
        }
    }

    private static func inputActionSummary(
        _ source: Components.Schemas.InputActionSummary,
    ) throws -> InputActionSummary {
        guard let kind = InputActionKind(rawValue: source.kind.rawValue),
              let scope = InputScope(rawValue: source.scope.rawValue)
        else {
            throw invalidOutputValue("actionReceipt.action")
        }
        let duration = try wireUInt64(source.durationMilliseconds)
        let holdDuration = try wireUInt64(source.holdDurationMilliseconds)
        let key: InputKey?
        if let wireKey = source.key {
            guard let mapped = InputKey(rawValue: wireKey.rawValue) else {
                throw invalidOutputValue("actionReceipt.action.key")
            }
            key = mapped
        } else {
            key = nil
        }
        let button: HardwareButton?
        if let wireButton = source.button {
            guard let mapped = HardwareButton(rawValue: wireButton.rawValue) else {
                throw invalidOutputValue("actionReceipt.action.button")
            }
            button = mapped
        } else {
            button = nil
        }
        return try InputActionSummary(
            kind: kind,
            scope: scope,
            application: source.application.map(applicationTarget),
            query: source.query.map(elementQuery),
            point: source.point.map(normalizedPoint),
            endPoint: source.endPoint.map(normalizedPoint),
            durationMilliseconds: duration,
            holdDurationMilliseconds: holdDuration,
            key: key,
            button: button,
            modifiers: source.modifiers.flatMap { $0.isEmpty ? nil : $0.map(inputKeyModifier) },
            textUTF8ByteCount: source.textUTF8ByteCount,
            fingerCount: source.fingerCount,
        )
    }

    static func wireHardwareButton(_ button: HardwareButton) -> Components.Schemas.HardwareButton {
        switch button {
        case .volumeUp: .volumeUp
        case .volumeDown: .volumeDown
        case .power: .power
        case .action: .action
        case .cameraControl: .cameraControl
        }
    }

    private static func inputResolution(
        _ source: Components.Schemas.InputResolution,
    ) throws -> InputResolution {
        guard let method = InputResolutionMethod(rawValue: source.method.rawValue) else {
            throw invalidOutputValue("actionReceipt.resolution.method")
        }
        return try InputResolution(
            method: method,
            point: source.point.map(normalizedPoint),
            endPoint: source.endPoint.map(normalizedPoint),
            frameInScreenPoints: source.frameInScreenPoints.map {
                try screenRect($0, requiresArea: false)
            },
            geometry: source.geometry.map(screenGeometry),
            matchedBy: source.matchedBy.flatMap { ElementMatchKind(rawValue: $0.rawValue) },
        )
    }

    private static func actionTiming(
        _ source: Components.Schemas.ActionTiming,
    ) throws -> ActionTiming {
        guard let queue = UInt64(exactly: source.queueNanoseconds),
              let resolution = UInt64(exactly: source.resolutionNanoseconds),
              let dispatch = UInt64(exactly: source.dispatchNanoseconds),
              let total = UInt64(exactly: source.totalNanoseconds),
              queue <= total,
              resolution <= total,
              dispatch <= total
        else {
            throw invalidOutputValue("actionReceipt.timing")
        }
        return ActionTiming(
            queueNanoseconds: queue,
            resolutionNanoseconds: resolution,
            dispatchNanoseconds: dispatch,
            totalNanoseconds: total,
        )
    }

    private static func normalizedPoint(
        _ source: Components.Schemas.NormalizedPoint,
    ) throws -> NormalizedPoint {
        try NormalizedPoint(x: source.x, y: source.y)
    }

    private static func applicationTarget(
        _ source: Components.Schemas.ApplicationTarget,
    ) throws -> ApplicationTarget {
        switch source.kind {
        case .foreground:
            guard source.identifier == nil else {
                throw invalidOutputValue("applicationTarget.identifier")
            }
            return .foreground
        case .identifier:
            guard let identifier = source.identifier else {
                throw invalidOutputValue("applicationTarget.identifier")
            }
            return try ApplicationTarget(identifier: identifier)
        }
    }

    private static func elementQuery(
        _ source: Components.Schemas.ElementQuery,
    ) throws -> ElementQuery {
        let role: PerceptionRole?
        if let wireRole = source.role {
            guard let mapped = PerceptionRole(rawValue: wireRole.rawValue) else {
                throw invalidOutputValue("elementQuery.role")
            }
            role = mapped
        } else {
            role = nil
        }
        return try ElementQuery(
            value: source.value,
            label: source.label,
            accessibilityIdentifier: source.accessibilityIdentifier,
            role: role,
            index: source.index,
            elementID: source.elementId,
        )
    }

    private static func observationReference(
        _ source: Components.Schemas.ObservationReference,
    ) throws -> ObservationReference {
        guard !source.snapshotId.isEmpty,
              !source.deviceId.isEmpty,
              !source.applicationId.isEmpty,
              !source.sessionId.isEmpty,
              let generation = UInt64(exactly: source.generation),
              generation > 0,
              let mutationSequence = UInt64(exactly: source.mutationSequence),
              isCanonicalFingerprint(source.semanticFingerprint)
        else {
            throw invalidOutputValue("synchronization.baseline")
        }
        return ObservationReference(
            snapshotID: source.snapshotId,
            deviceID: source.deviceId,
            applicationID: source.applicationId,
            sessionID: source.sessionId,
            generation: generation,
            mutationSequence: mutationSequence,
            semanticFingerprint: source.semanticFingerprint,
        )
    }

    private static func visualObservationReference(
        _ source: Components.Schemas.VisualObservationReference,
    ) throws -> VisualObservationReference {
        guard !source.deviceId.isEmpty,
              !source.sessionId.isEmpty,
              let generation = UInt64(exactly: source.generation),
              generation > 0,
              let mutationSequence = UInt64(exactly: source.mutationSequence),
              let epoch = UInt64(exactly: source.epoch),
              epoch > 0,
              let sequence = UInt64(exactly: source.sequence),
              sequence > 0,
              isCanonicalFingerprint(source.fingerprint)
        else {
            throw invalidOutputValue("synchronization.visualObservation")
        }
        return VisualObservationReference(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            mutationSequence: mutationSequence,
            epoch: epoch,
            sequence: sequence,
            fingerprint: source.fingerprint,
        )
    }

    static func synchronizationResult(
        _ source: Components.Schemas.SynchronizationResult,
        afterTapOn target: String? = nil,
    ) throws -> SynchronizationResult {
        let firstChange = try wireUInt64(source.timing.firstChangeNanoseconds)
        let settle = try wireUInt64(source.timing.settleNanoseconds)
        guard let mode = SynchronizationMode(rawValue: source.mode.rawValue),
              mode != .dispatch,
              let signal = SynchronizationSignal(rawValue: (source.signal ?? .semantic).rawValue),
              let terminal = SynchronizationTerminal(rawValue: source.terminal.rawValue),
              source.observationCount >= 0,
              let total = UInt64(exactly: source.timing.totalNanoseconds)
        else {
            throw invalidOutputValue("synchronization")
        }
        let baseline = try source.baseline.map(observationReference)
        let terminalSnapshot = try source.terminalSnapshot.map(perceptionSnapshot)
        let visualBaseline = try source.visualBaseline.map(visualObservationReference)
        let terminalVisual = try source.terminalVisualObservation.map(visualObservationReference)
        let element = try source.element.map(elementWaitOutcome)
        // An element wait reads the element itself (no baseline; its snapshot is best effort)
        // and is the only mode that ends `satisfied`.
        let isElementWait = mode == .element
        // Dismissing a system dialog can return to the selected app. The action must still
        // name the dialog, and the new screen must follow the tap in the same generation.
        let returnedFromDialog: Bool
        if let target, let baseline, let terminalSnapshot {
            returnedFromDialog = !isElementWait && source.changed && baseline.applicationID == target
                && terminalSnapshot.mutationSequence > baseline.mutationSequence
        } else {
            returnedFromDialog = false
        }
        guard isElementWait || element == nil,
              !isElementWait || element != nil || source.observationCount == 0,
              isElementWait || terminal != .satisfied,
              !isElementWait || (baseline == nil && visualBaseline == nil
                  && [SynchronizationTerminal.satisfied, .timedOut, .failed].contains(terminal)),
              // A `failed` settle (an acknowledged action whose generation retired) carries only
              // the evidence read before the failure, possibly none.
              isElementWait || terminal == .failed || !signal.includesSemantic
              || (baseline != nil && terminalSnapshot != nil),
              isElementWait || terminal == .failed || !signal.includesVisual
              || (visualBaseline != nil && terminalVisual != nil),
              baseline == nil || terminalSnapshot == nil
              || (baseline?.deviceID == terminalSnapshot?.deviceID
                  && (baseline?.applicationID == terminalSnapshot?.applicationID || returnedFromDialog)
                  && baseline?.sessionID == terminalSnapshot?.sessionID
                  && baseline?.generation == terminalSnapshot?.generation),
              visualBaseline == nil || terminalVisual == nil
              || (visualBaseline?.deviceID == terminalVisual?.deviceID
                  && visualBaseline?.sessionID == terminalVisual?.sessionID
                  && visualBaseline?.generation == terminalVisual?.generation),
              baseline == nil || visualBaseline == nil
              || (baseline?.deviceID == visualBaseline?.deviceID
                  && baseline?.sessionID == visualBaseline?.sessionID
                  && baseline?.generation == visualBaseline?.generation),
              terminal != .changed || source.changed,
              // `settled` may end with no change: a wait with no baseline settles on a screen that
              // was already still (D2).
              terminal != .failed || source.failureCode != nil
        else {
            throw invalidOutputValue("synchronization.provenance")
        }
        // The wire carries both ends of the comparison even when the wait never completed a
        // read. Validate both, but only present a screen or frame actually observed in the wait.
        let observed = source.observationCount > 0
        return SynchronizationResult(
            mode: mode,
            signal: signal,
            terminal: terminal,
            changed: source.changed,
            observationCount: source.observationCount,
            baseline: baseline,
            terminalSnapshot: observed ? terminalSnapshot : nil,
            visualBaseline: visualBaseline,
            terminalVisualObservation: observed ? terminalVisual : nil,
            timing: SynchronizationTiming(
                firstChangeNanoseconds: firstChange,
                settleNanoseconds: settle,
                totalNanoseconds: total,
            ),
            failureCode: source.failureCode.flatMap {
                TrailClientErrorCode(rawValue: $0.rawValue)
            },
            element: element,
        )
    }

    static func elementWaitOutcome(
        _ source: Components.Schemas.ElementWaitOutcome,
    ) throws -> ElementWaitOutcome {
        guard let until = ElementWaitUntil(rawValue: source.until.rawValue),
              let state = ElementWaitState(rawValue: source.state.rawValue),
              source.candidateCount >= 0
        else {
            throw invalidOutputValue("synchronization.element")
        }
        let element = try source.element.map { element in
            ElementWaitElement(
                accessibilityIdentifier: element.accessibilityIdentifier,
                label: element.label,
                title: element.title,
                value: element.value,
                role: try element.role.map { wireRole in
                    guard let role = PerceptionRole(rawValue: wireRole.rawValue) else {
                        throw invalidOutputValue("synchronization.element.role")
                    }
                    return role
                },
                frameInScreenPoints: try element.frameInScreenPoints.map {
                    try screenRect($0, requiresArea: false)
                },
                enabled: element.enabled,
                onScreen: element.onScreen,
            )
        }
        return ElementWaitOutcome(
            until: until,
            satisfied: source.satisfied,
            state: state,
            matchedBy: source.matchedBy.flatMap { ElementMatchKind(rawValue: $0.rawValue) },
            textMatchedBy: source.textMatchedBy.flatMap { ElementMatchKind(rawValue: $0.rawValue) },
            candidateCount: source.candidateCount,
            element: element,
            coveredBy: source.coveredBy,
            systemOwner: source.systemOwner,
        )
    }

    static func wireUInt64(_ source: Int?) throws -> UInt64? {
        guard let source else { return nil }
        guard let value = UInt64(exactly: source) else {
            throw invalidOutputValue("actionReceipt.duration")
        }
        return value
    }

    static func clientError(_ source: Components.Schemas.TrailError) -> TrailClientError {
        TrailClientError(
            code: TrailClientErrorCode(rawValue: source.code.rawValue) ?? .internal,
            message: source.message,
            retryable: source.retryable,
            correlationID: source.correlationId,
            details: source.details.map(detail),
            causes: source.causes.map {
                TrailClientErrorCode(rawValue: $0.rawValue) ?? .internal
            },
        )
    }

    static func session(_ source: Components.Schemas.SessionSnapshot) throws -> SessionSnapshot {
        guard let generation = UInt64(exactly: source.generation),
              let createdAt = UInt64(exactly: source.createdMonotonicNanoseconds),
              let staleReleaseCount = UInt64(exactly: source.staleReleaseCount),
              source.refcount >= 0
        else {
            throw invalidWireInteger("session")
        }
        let idleSince: UInt64?
        if let sourceIdleSince = source.idleSinceMonotonicNanoseconds {
            guard let converted = UInt64(exactly: sourceIdleSince) else {
                throw invalidWireInteger("session.idleSinceMonotonicNanoseconds")
            }
            idleSince = converted
        } else {
            idleSince = nil
        }

        return try SessionSnapshot(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            daemonBootID: source.daemonBootId,
            generation: generation,
            bootIdentity: source.bootIdentity,
            state: SessionState(rawValue: source.state.rawValue) ?? .quarantined,
            readiness: SessionReadiness(rawValue: source.readiness.rawValue) ?? .failed,
            owners: source.owners.map(owner),
            claims: source.claims.map {
                SessionClaim(claimID: $0.claimId, kind: $0.kind.rawValue, ownerID: $0.ownerId)
            },
            refcount: source.refcount,
            health: SessionHealth(rawValue: source.health.rawValue) ?? .unknown,
            createdMonotonicNanoseconds: createdAt,
            idleSinceMonotonicNanoseconds: idleSince,
            lastFailure: source.lastFailure.flatMap {
                TrailClientErrorCode(rawValue: $0.rawValue)
            },
            staleReleaseCount: staleReleaseCount,
        )
    }

    private static func device(
        _ source: Components.Schemas.DeviceDescriptor,
    ) throws -> DeviceDescriptor {
        guard let observedAt = UInt64(exactly: source.observedMonotonicNanoseconds),
              let platform = DevicePlatform(rawValue: source.platform.rawValue),
              let environment = DeviceEnvironment(rawValue: source.environment.rawValue),
              let state = DeviceObservedState(rawValue: source.observedState.rawValue),
              let readiness = SessionReadiness(rawValue: source.sessionReadiness.rawValue)
        else {
            throw invalidWireInteger("device")
        }
        let presence = try source.presence.map { wire in
            guard let value = DevicePresence(rawValue: wire.rawValue) else { throw invalidWireInteger("device") }
            return value
        }
        let lastTransport = try source.lastTransport.map { wire in
            guard let value = DeviceTransport(rawValue: wire.rawValue) else { throw invalidWireInteger("device") }
            return value
        }
        let displayState = try source.displayState.map { wire in
            guard let value = DeviceDisplayState(rawValue: wire.rawValue) else { throw invalidWireInteger("device") }
            return value
        }
        return DeviceDescriptor(
            deviceID: source.deviceId,
            reference: source.reference,
            platform: platform,
            environment: environment,
            name: source.name,
            runtime: source.runtime,
            hardwareModel: source.hardwareModel,
            modelName: source.modelName,
            manufacturer: source.manufacturer,
            observedState: state,
            bootIdentity: source.bootIdentity,
            sessionReadiness: readiness,
            diagnostic: source.diagnostic.map(diagnostic),
            screenReader: source.screenReader.map(screenReaderState),
            physicalConnection: try source.physicalConnection.map(physicalConnection),
            observedMonotonicNanoseconds: observedAt,
            holder: source.holder.map {
                TrailDeviceHolder(
                    processID: $0.processId,
                    dataHome: $0.dataHome,
                    executable: $0.executable,
                    buildIdentity: $0.buildIdentity,
                    sinceMilliseconds: $0.sinceMilliseconds
                )
            },
            presence: presence,
            isKnown: source.known ?? false,
            lastSeenMilliseconds: source.lastSeenMilliseconds,
            lastTransport: lastTransport,
            displayState: displayState,
            usage: try source.usage.map(deviceUsage),
        )
    }

    private static func physicalConnection(
        _ source: Components.Schemas.PhysicalDeviceConnection,
    ) throws -> PhysicalDeviceConnection {
        let transports = source.transports.compactMap { DeviceTransport(rawValue: $0.rawValue) }
        guard transports.count == source.transports.count,
              let active = DeviceTransport(rawValue: source.activeTransport.rawValue)
        else {
            throw invalidOutputValue("device.physicalConnection")
        }
        return PhysicalDeviceConnection(
            transports: transports,
            activeTransport: active,
            hardwareModel: source.hardwareModel,
            wirelessSetUp: source.wirelessSetUp,
            networkAddress: source.networkAddress,
        )
    }

    private static func owner(_ source: Components.Schemas.SessionOwner) throws -> SessionOwner {
        guard let acquiredAt = UInt64(exactly: source.acquiredMonotonicNanoseconds),
              let clientKind = TrailClientKind(rawValue: source.clientKind.rawValue)
        else {
            throw invalidWireInteger("session.owner")
        }
        return SessionOwner(
            ownerID: source.ownerId,
            clientKind: clientKind,
            clientInstanceID: source.clientInstanceId,
            operation: source.operation,
            correlationID: source.correlationId,
            acquiredMonotonicNanoseconds: acquiredAt,
        )
    }

    private static func perceptionElement(
        _ source: Components.Schemas.PerceptionElement,
        projection: PerceptionProjection,
        expectedIndex: Int,
        precedingElements: [PerceptionElement],
    ) throws -> PerceptionElement {
        // An agent projection leaves out `index` and `depth`: its list is flat and
        // renumbered, so `elementId` says the position and depth is 0. A canonical tree carries both.
        guard projection == .agent || (source.index != nil && source.depth != nil) else {
            throw invalidOutputValue("perceptionSnapshot.elements[\(expectedIndex)]")
        }
        let index = source.index ?? expectedIndex
        let depth = source.depth ?? 0
        guard index == expectedIndex,
              index >= 0,
              depth >= 0,
              source.elementId == "node-\(index)",
              let role = PerceptionRole(rawValue: source.role.rawValue),
              !source.platformRole.isEmpty,
              source.platformRole.lengthOfBytes(using: .utf8) <= 255
        else {
            throw invalidOutputValue("perceptionSnapshot.elements[\(expectedIndex)]")
        }

        // Canonical elements form one pre-order tree rooted at node-0; the agent projection is a
        // flat, re-indexed list whose only grounding reference is `stableId`.
        let expectedDepth: Int
        if projection == .agent {
            guard source.parentElementId == nil else {
                throw invalidOutputValue(
                    "perceptionSnapshot.elements[\(expectedIndex)].parentElementId"
                )
            }
            expectedDepth = 0
        } else if expectedIndex == 0 {
            guard source.parentElementId == nil else {
                throw invalidOutputValue("perceptionSnapshot.elements[0].parentElementId")
            }
            expectedDepth = 0
        } else {
            guard let parentID = source.parentElementId,
                  parentID.hasPrefix("node-"),
                  let parentIndex = Int(parentID.dropFirst("node-".count)),
                  parentIndex >= 0,
                  parentIndex < expectedIndex,
                  precedingElements[parentIndex].elementID == parentID
            else {
                throw invalidOutputValue(
                    "perceptionSnapshot.elements[\(expectedIndex)].parentElementId",
                )
            }
            expectedDepth = precedingElements[parentIndex].depth + 1
        }
        guard depth == expectedDepth else {
            throw invalidOutputValue("perceptionSnapshot.elements[\(expectedIndex)].depth")
        }

        for (field, value) in [
            ("accessibilityIdentifier", source.accessibilityIdentifier),
            ("label", source.label),
            ("title", source.title),
            ("value", source.value),
            ("placeholder", source.placeholder),
        ] {
            guard value?.lengthOfBytes(using: .utf8) ?? 0 <= 16 * 1024 else {
                throw invalidOutputValue(
                    "perceptionSnapshot.elements[\(expectedIndex)].\(field)",
                )
            }
        }

        return try PerceptionElement(
            elementID: source.elementId,
            stableID: source.stableId,
            parentElementID: source.parentElementId,
            index: index,
            depth: depth,
            role: role,
            platformRole: source.platformRole,
            accessibilityIdentifier: source.accessibilityIdentifier,
            label: source.label,
            title: source.title,
            value: source.value,
            placeholder: source.placeholder,
            frameInScreenPoints: screenRect(source.frameInScreenPoints, requiresArea: false),
            enabled: source.enabled,
            focused: source.focused,
            selected: source.selected,
            heading: source.heading,
            checkable: source.checkable,
            checked: try perceptionChecked(source, expectedIndex: expectedIndex),
            systemOwner: try perceptionSystemOwner(source, role: role, expectedIndex: expectedIndex),
            scrollable: source.scrollable,
            canScrollForward: source.canScrollForward,
            canScrollBackward: source.canScrollBackward,
            clippedFields: try perceptionClippedFields(
                source,
                projection: projection,
                expectedIndex: expectedIndex,
            ),
            offscreen: source.offscreen.flatMap { PerceptionOffscreenSide(rawValue: $0.rawValue) },
            coveredBy: source.coveredBy,
        )
    }

    /// `systemOwner` belongs to a `window` only; anywhere else the payload is malformed.
    private static func perceptionSystemOwner(
        _ source: Components.Schemas.PerceptionElement,
        role: PerceptionRole,
        expectedIndex: Int,
    ) throws -> String? {
        guard let owner = source.systemOwner else { return nil }
        guard role == .window, !owner.isEmpty, owner.lengthOfBytes(using: .utf8) <= 255 else {
            throw invalidOutputValue("perceptionSnapshot.elements[\(expectedIndex)].systemOwner")
        }
        return owner
    }

    private static func perceptionReadiness(
        _ wire: Components.Schemas.PerceptionReadiness
    ) throws -> PerceptionReadiness {
        guard let readiness = PerceptionReadiness(rawValue: wire.rawValue) else {
            throw invalidOutputValue("perceptionSnapshot.readiness")
        }
        return readiness
    }

    private static func snapshotPresence(
        _ wire: Components.Schemas.ApplicationPresence
    ) throws -> ApplicationPresence {
        guard let presence = ApplicationPresence(rawValue: wire.rawValue) else {
            throw invalidOutputValue("perceptionSnapshot.presence")
        }
        return presence
    }

    /// Only the agent projection cuts text, and it names each field once.
    private static func perceptionClippedFields(
        _ source: Components.Schemas.PerceptionElement,
        projection: PerceptionProjection,
        expectedIndex: Int,
    ) throws -> [PerceptionClippedField]? {
        guard let wire = source.clippedFields else { return nil }
        let fields = wire.compactMap { PerceptionClippedField(rawValue: $0.rawValue) }
        guard projection == .agent,
              !fields.isEmpty,
              fields.count == wire.count,
              Set(fields).count == fields.count
        else {
            throw invalidOutputValue("perceptionSnapshot.elements[\(expectedIndex)].clippedFields")
        }
        return fields
    }

    private static func perceptionChecked(
        _ source: Components.Schemas.PerceptionElement,
        expectedIndex: Int,
    ) throws -> Bool? {
        guard source.checked == nil || source.checkable == true else {
            throw invalidOutputValue("perceptionSnapshot.elements[\(expectedIndex)].checked")
        }
        return source.checked
    }

    private static func isCanonicalFingerprint(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { byte in
            (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
        }
    }

    static func screenRect(
        _ source: Components.Schemas.ScreenRect,
        requiresArea: Bool,
    ) throws -> ScreenRect {
        guard source.x.isFinite,
              source.y.isFinite,
              source.width.isFinite,
              source.height.isFinite,
              source.width >= 0,
              source.height >= 0,
              !requiresArea || (source.width > 0 && source.height > 0)
        else {
            throw invalidOutputValue("screenRect")
        }
        return ScreenRect(x: source.x, y: source.y, width: source.width, height: source.height)
    }

    private static func detail(_ source: Components.Schemas.ErrorDetail) -> TrailErrorDetail {
        TrailErrorDetail(key: source.key, value: source.value)
    }

    private static func screenStreamDurationHistogram(
        _ source: Components.Schemas.ScreenStreamDurationHistogram,
    ) throws -> ScreenStreamDurationHistogram {
        do {
            return try ScreenStreamDurationHistogram(
                sampleCount: source.sampleCount,
                totalNanoseconds: source.totalNanoseconds,
                maximumNanoseconds: source.maximumNanoseconds,
                cumulativeBucketCounts: source.cumulativeBucketCounts,
            )
        } catch {
            throw invalidOutputValue("screenStream.statistics.histogram")
        }
    }

    private static func screenStreamProducerStatistics(
        _ source: Components.Schemas.ScreenStreamProducerStatistics,
    ) throws -> ScreenStreamProducerStatistics {
        try ScreenStreamProducerStatistics(
            capturedFrameCount: source.capturedFrameCount,
            coalescedFrameCount: source.coalescedFrameCount,
            producerDroppedFrameCount: source.producerDroppedFrameCount,
            encodedFrameCount: source.encodedFrameCount,
            keyframeCount: source.keyframeCount,
            encodedByteCount: source.encodedByteCount,
            stablePixelCopyCount: source.stablePixelCopyCount,
            stablePixelCopiedByteCount: source.stablePixelCopiedByteCount,
            encodedPayloadMaterializationCount: source.encodedPayloadMaterializationCount,
            encodedPayloadMaterializedByteCount: source.encodedPayloadMaterializedByteCount,
            activeSourceCount: source.activeSourceCount,
            activeEncoderCount: source.activeEncoderCount,
            activeSubscriberCount: source.activeSubscriberCount,
            registeredFramebufferCallbackCount: source.registeredFramebufferCallbackCount,
            encodeInFlightCount: source.encodeInFlightCount,
            pendingFrameCount: source.pendingFrameCount,
            captureToEncodeStartNanoseconds: screenStreamDurationHistogram(
                source.captureToEncodeStartNanoseconds,
            ),
            encodeNanoseconds: screenStreamDurationHistogram(source.encodeNanoseconds),
        )
    }

    private static func screenStreamSubscriberStatistics(
        _ source: Components.Schemas.ScreenStreamSubscriberStatistics,
    ) throws -> ScreenStreamSubscriberStatistics {
        try ScreenStreamSubscriberStatistics(
            droppedFrameCount: source.droppedFrameCount,
            resynchronizationCount: source.resynchronizationCount,
            bufferedChunkCount: source.bufferedChunkCount,
            bufferedByteCount: source.bufferedByteCount,
            awaitingKeyframeCount: source.awaitingKeyframeCount,
            queueNanoseconds: screenStreamDurationHistogram(source.queueNanoseconds),
            firstSynchronizationPointNanoseconds: screenStreamDurationHistogram(
                source.firstSynchronizationPointNanoseconds,
            ),
        )
    }

    private static func screenStreamTransportStatistics(
        _ source: Components.Schemas.ScreenStreamTransportStatistics,
    ) throws -> ScreenStreamTransportStatistics {
        try ScreenStreamTransportStatistics(
            writtenMediaCount: source.writtenMediaCount,
            writtenMediaByteCount: source.writtenMediaByteCount,
            wirePayloadMaterializationCount: source.wirePayloadMaterializationCount,
            wirePayloadMaterializedByteCount: source.wirePayloadMaterializedByteCount,
            bufferedElementCount: source.bufferedElementCount,
            bufferedByteCount: source.bufferedByteCount,
            writeInFlightCount: source.writeInFlightCount,
            pendingSendCount: source.pendingSendCount,
            activeStreamTaskCount: source.activeStreamTaskCount,
            queueNanoseconds: screenStreamDurationHistogram(source.queueNanoseconds),
            writeNanoseconds: screenStreamDurationHistogram(source.writeNanoseconds),
        )
    }

    private static func validateScreenStreamEventHeader(
        version: Components.Schemas.ScreenStreamProtocolVersion,
        sequence: UInt64,
        correlationID: String,
        expectedVersion: TrailProtocolVersion,
    ) throws {
        guard version.major == ._0,
              expectedVersion.major == TrailProtocolVersion.current.major,
              version.minor == Int(expectedVersion.minor),
              sequence > 0
        else {
            throw invalidOutputValue("screenStream.versionOrSequence")
        }
        try requireScreenStreamRequestID(correlationID)
    }

    private static func validateScreenStreamActiveIdentity(
        version: Components.Schemas.ScreenStreamProtocolVersion,
        sequence: UInt64,
        correlationID: String,
        streamID: String,
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        expectedVersion: TrailProtocolVersion,
        expectedStreamID: String,
        expectedDeviceID: String,
        expectedSessionID: String,
        expectedGeneration: UInt64,
    ) throws {
        try validateScreenStreamEventHeader(
            version: version,
            sequence: sequence,
            correlationID: correlationID,
            expectedVersion: expectedVersion,
        )
        try requireScreenStreamIdentity(streamID, field: "streamId")
        try requireScreenStreamString(
            deviceID,
            field: "deviceId",
            maximumBytes: screenStreamDeviceIDMaximumBytes,
        )
        try requireScreenStreamIdentity(sessionID, field: "sessionId")
        guard generation > 0,
              streamID == expectedStreamID,
              deviceID == expectedDeviceID,
              sessionID == expectedSessionID,
              generation == expectedGeneration
        else {
            throw invalidOutputValue("screenStream.identity")
        }
    }

    private static func validateScreenStreamActiveErrorReason(
        _ source: Components.Schemas.ScreenStreamActiveErrorEvent,
    ) throws {
        switch source.reason {
        case .cancelled:
            guard source.errorCode == .cancelled, !source.retryable else {
                throw invalidOutputValue("screenStream.error.reason")
            }
        case .invalidated:
            guard source.errorCode != .cancelled else {
                throw invalidOutputValue("screenStream.error.reason")
            }
        }
    }

    private static func screenStreamError(
        code: Components.Schemas.ErrorCode,
        message: String,
        retryable: Bool,
        correlationID: String,
        details: [Components.Schemas.ErrorDetail]?,
    ) throws -> TrailClientError {
        try requireScreenStreamString(
            message,
            field: "errorMessage",
            maximumBytes: screenStreamErrorMessageMaximumBytes,
        )
        guard let clientCode = TrailClientErrorCode(rawValue: code.rawValue) else {
            throw invalidOutputValue("screenStream.errorCode")
        }
        return TrailClientError(
            code: clientCode,
            message: message,
            retryable: retryable,
            correlationID: correlationID,
            details: details?.map(detail) ?? [],
        )
    }

    private static func requireScreenStreamRequestID(_ value: String) throws {
        try requireScreenStreamString(
            value,
            field: "requestId",
            maximumBytes: screenStreamRequestIDMaximumBytes,
        )
    }

    private static func requireScreenStreamIdentity(_ value: String, field: String) throws {
        try requireScreenStreamString(
            value,
            field: field,
            maximumBytes: screenStreamIdentityMaximumBytes,
        )
    }

    private static func requireScreenStreamString(
        _ value: String,
        field: String,
        maximumBytes: Int,
    ) throws {
        guard !value.isEmpty, value.utf8.count <= maximumBytes else {
            throw invalidOutputValue("screenStream.\(field)")
        }
    }

    static func invalidWireInteger(_ field: String) -> TrailClientError {
        TrailClientError(
            code: .internal,
            message: "The daemon returned an invalid numeric value.",
            details: [.init(key: "field", value: field)],
        )
    }

    static func invalidOutputValue(_ field: String) -> TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "The daemon returned invalid output data.",
            details: [.init(key: "field", value: field)],
        )
    }

    static func physicalDeviceConnection(
        _ source: Components.Schemas.PhysicalDeviceConnectionResponse
    ) throws -> PhysicalDeviceConnectionResult {
        guard source.deviceId.map({ !$0.isEmpty }) ?? true else {
            throw invalidOutputValue("physicalDeviceConnection.deviceId")
        }
        return PhysicalDeviceConnectionResult(
            deviceID: source.deviceId,
            metadata: try metadata(source.metadata)
        )
    }
}
