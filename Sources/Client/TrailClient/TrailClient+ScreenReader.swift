import Foundation
import TrailAPITypes

/// The device's real screen reader: the same operations for the CLI,
/// the MCP server and the Desktop.
public extension TrailClient {
    /// Reads the reader, or turns it on or off when `enabled` is given.
    func screenReaderState(deviceID: String, enabled: Bool? = nil) async throws -> ScreenReaderStateResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.screenReaderState(
                deviceID: deviceID,
                enabled: enabled,
                speechRate: nil,
                captionPanel: nil,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    /// Writes the reader's speech rate, in the reader's own scale (`ScreenReaderSpeechRate.scale`),
    /// and returns the state with the rate read back.
    func setScreenReaderSpeechRate(deviceID: String, value: Double) async throws -> ScreenReaderStateResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.screenReaderState(
                deviceID: deviceID,
                enabled: nil,
                speechRate: value,
                captionPanel: nil,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    /// Shows or hides the reader's own caption panel and returns the state with the panel read back.
    func setScreenReaderCaptionPanel(deviceID: String, shown: Bool) async throws -> ScreenReaderStateResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.screenReaderState(
                deviceID: deviceID,
                enabled: nil,
                speechRate: nil,
                captionPanel: shown,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    func performScreenReaderCommand(
        deviceID: String,
        command: ScreenReaderCommand
    ) async throws -> ScreenReaderCommandResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.screenReaderCommand(
                deviceID: deviceID,
                command: command,
                moveTo: nil,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    func moveScreenReaderCursor(
        deviceID: String,
        to target: ScreenReaderCursorTarget
    ) async throws -> ScreenReaderCommandResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.screenReaderCommand(
                deviceID: deviceID,
                command: nil,
                moveTo: target,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    func readScreenReader(
        deviceID: String,
        _ read: ScreenReaderReadKind,
        since: UInt64? = nil
    ) async throws -> ScreenReaderReadResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.screenReaderRead(
                deviceID: deviceID,
                read: read,
                since: since,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }
}

/// Wire operations of the screen reader. Doubles that never exercise it inherit the refusal.
protocol TrailClientScreenReaderWire: Sendable {
    func screenReaderState(
        deviceID: String,
        enabled: Bool?,
        speechRate: Double?,
        captionPanel: Bool?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ScreenReaderStateResult
    func screenReaderCommand(
        deviceID: String,
        command: ScreenReaderCommand?,
        moveTo: ScreenReaderCursorTarget?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ScreenReaderCommandResult
    func screenReaderRead(
        deviceID: String,
        read: ScreenReaderReadKind,
        since: UInt64?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ScreenReaderReadResult
}

extension TrailClientWire {
    private var screenReaderWire: any TrailClientScreenReaderWire {
        get throws {
            guard let wire = self as? any TrailClientScreenReaderWire else {
                throw TrailClientError(code: .capabilityUnavailable, message: "The screen reader is unavailable.")
            }
            return wire
        }
    }

    func screenReaderState(
        deviceID: String,
        enabled: Bool?,
        speechRate: Double?,
        captionPanel: Bool?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ScreenReaderStateResult {
        try await screenReaderWire.screenReaderState(
            deviceID: deviceID,
            enabled: enabled,
            speechRate: speechRate,
            captionPanel: captionPanel,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID
        )
    }

    func screenReaderCommand(
        deviceID: String,
        command: ScreenReaderCommand?,
        moveTo: ScreenReaderCursorTarget?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ScreenReaderCommandResult {
        try await screenReaderWire.screenReaderCommand(
            deviceID: deviceID, command: command, moveTo: moveTo,
            clientKind: clientKind, clientInstanceID: clientInstanceID
        )
    }

    func screenReaderRead(
        deviceID: String,
        read: ScreenReaderReadKind,
        since: UInt64?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ScreenReaderReadResult {
        try await screenReaderWire.screenReaderRead(
            deviceID: deviceID, read: read, since: since, clientKind: clientKind, clientInstanceID: clientInstanceID
        )
    }
}

extension OpenAPIWireClient: TrailClientScreenReaderWire {

    private func kind(_ clientKind: TrailClientKind) -> Components.Schemas.ClientKind {
        Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
    }

    func screenReaderState(
        deviceID: String,
        enabled: Bool?,
        speechRate: Double?,
        captionPanel: Bool?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ScreenReaderStateResult {
        do {
            switch try await api.screenReaderState(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: kind(clientKind),
                    clientInstanceId: clientInstanceID,
                    enabled: enabled,
                    speechRate: speechRate,
                    captionPanel: captionPanel
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return try Self.screenReaderStateResult(try response.body.json)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func screenReaderCommand(
        deviceID: String,
        command: ScreenReaderCommand?,
        moveTo: ScreenReaderCursorTarget?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ScreenReaderCommandResult {
        do {
            let target: Components.Schemas.ScreenReaderCursorTarget? = moveTo.map {
                switch $0 {
                case let .element(id): .init(elementId: id)
                case let .point(point): .init(point: .init(x: point.x, y: point.y))
                }
            }
            switch try await api.screenReaderCommand(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: kind(clientKind),
                    clientInstanceId: clientInstanceID,
                    command: command.flatMap { .init(rawValue: $0.rawValue) },
                    moveTo: target
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                return try ScreenReaderCommandResult(
                    deviceID: body.deviceId,
                    sessionID: body.sessionId,
                    generation: UInt64(body.generation),
                    command: body.command.flatMap { ScreenReaderCommand(rawValue: $0.rawValue) },
                    path: ScreenReaderCommandPath(rawValue: body.path.rawValue) ?? .gesture,
                    cursor: body.cursor.map(Self.cursor),
                    utterances: body.utterances.map(Self.utterance),
                    effect: body.effect.flatMap { ScreenReaderCommandEffect(rawValue: $0.rawValue) },
                    elapsedMilliseconds: body.elapsedMs,
                    metadata: GeneratedModelMapper.metadata(body.metadata)
                )
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func screenReaderRead(
        deviceID: String,
        read: ScreenReaderReadKind,
        since: UInt64?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ScreenReaderReadResult {
        do {
            switch try await api.screenReaderRead(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: kind(clientKind),
                    clientInstanceId: clientInstanceID,
                    read: .init(rawValue: read.rawValue) ?? .speech,
                    since: since.map { Int(clamping: $0) }
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return try Self.screenReaderReadResult(try response.body.json, requested: read)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    /// Also the `screenReader` observation topic's payload.
    static func screenReaderStateResult(
        _ body: Components.Schemas.ScreenReaderStateResponse
    ) throws -> ScreenReaderStateResult {
        try ScreenReaderStateResult(
            deviceID: body.deviceId,
            sessionID: body.sessionId,
            generation: UInt64(body.generation),
            state: GeneratedModelMapper.screenReaderState(body.state),
            speechRate: body.speechRate.map(GeneratedModelMapper.screenReaderSpeechRate),
            captionPanel: body.captionPanel,
            metadata: GeneratedModelMapper.metadata(body.metadata)
        )
    }

    /// Also the `screenReaderCursor` observation topic's payload.
    static func screenReaderReadResult(
        _ body: Components.Schemas.ScreenReaderReadResponse,
        requested read: ScreenReaderReadKind
    ) throws -> ScreenReaderReadResult {
        try ScreenReaderReadResult(
            deviceID: body.deviceId,
            sessionID: body.sessionId,
            generation: UInt64(body.generation),
            read: ScreenReaderReadKind(rawValue: body.read.rawValue) ?? read,
            cursor: body.cursor.map(Self.cursor),
            utterances: body.utterances?.map(Self.utterance),
            announcements: body.announcements?.map(Self.announcement),
            next: body.next.map { UInt64(max(0, $0)) },
            metadata: GeneratedModelMapper.metadata(body.metadata)
        )
    }

    private static func cursor(_ source: Components.Schemas.ScreenReaderCursor) -> ScreenReaderCursor {
        ScreenReaderCursor(
            elementID: source.elementId,
            frame: source.frame.map { .init(x: $0.x, y: $0.y, width: $0.width, height: $0.height) },
            label: source.label,
            applicationID: source.applicationId,
            rotor: source.rotor
        )
    }

    /// Also each `screenReaderSpeech` observation event.
    static func utterance(_ source: Components.Schemas.ScreenReaderUtterance) -> ScreenReaderUtterance {
        ScreenReaderUtterance(
            text: source.text,
            timestamp: source.timestamp,
            mark: UInt64(max(0, source.mark)),
            group: source.group,
            interrupted: source.interrupted,
            origin: source.origin.flatMap { ScreenReaderUtteranceOrigin(rawValue: $0.rawValue) },
            startedAt: source.startedAt,
            endedAt: source.endedAt
        )
    }

    private static func announcement(_ source: Components.Schemas.ApplicationAnnouncement) -> ApplicationAnnouncement {
        ApplicationAnnouncement(
            text: source.text,
            kind: source.kind.rawValue,
            priority: source.priority?.rawValue,
            applicationID: source.applicationId,
            timestamp: source.timestamp,
            mark: UInt64(max(0, source.mark))
        )
    }
}
