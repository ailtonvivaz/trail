import TrailAPITypes

public extension TrailClient {
    func microphone(deviceID: String) async throws -> MicrophoneState {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.microphone(
                deviceID: deviceID, clientKind: clientKind, clientInstanceID: clientInstanceID
            )
        }
    }

    func setMicrophone(_ selection: MicrophoneSelection, deviceID: String) async throws -> MicrophoneState {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.setMicrophone(
                selection, deviceID: deviceID, clientKind: clientKind, clientInstanceID: clientInstanceID
            )
        }
    }
}

public extension TrailObservationTopic where Value == MicrophoneState {
    static func microphone(deviceID: String) -> Self {
        Self(
            name: "microphone",
            deviceID: deviceID,
            wire: Components.Schemas.MicrophoneState.self,
            map: MicrophoneState.init(wire:)
        )
    }
}

extension TrailClientWire {
    func microphone(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> MicrophoneState {
        throw TrailClientError(code: .capabilityUnavailable, message: "Microphone is unavailable.")
    }

    func setMicrophone(
        _ selection: MicrophoneSelection,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> MicrophoneState {
        throw TrailClientError(code: .capabilityUnavailable, message: "Microphone is unavailable.")
    }
}

extension OpenAPIWireClient {
    func microphone(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> MicrophoneState {
        do {
            switch try await api.getMicrophone(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: .init(rawValue: clientKind.rawValue) ?? .unknown,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return try MicrophoneState(wire: response.body.json)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw try GeneratedModelMapper.clientError(response.body.json.error)
            }
        } catch { throw normalize(error) }
    }

    func setMicrophone(
        _ selection: MicrophoneSelection,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> MicrophoneState {
        do {
            switch try await api.setMicrophone(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: .init(rawValue: clientKind.rawValue) ?? .unknown,
                    clientInstanceId: clientInstanceID,
                    source: selection.source,
                    applicationId: selection.applicationID,
                    path: selection.path,
                    loop: selection.loop,
                    text: selection.text,
                    voice: selection.voice,
                    language: selection.language
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return try MicrophoneState(wire: response.body.json)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw try GeneratedModelMapper.clientError(response.body.json.error)
            }
        } catch { throw normalize(error) }
    }
}

private extension MicrophoneState {
    init(wire: Components.Schemas.MicrophoneState) throws {
        try validateResolvedDeviceID(wire.deviceId, context: "microphone")
        if let level = wire.level, !(0...1).contains(level) {
            throw TrailClientError(code: .protocolMismatch, message: "The daemon returned an invalid microphone level.")
        }
        self.init(
            deviceID: wire.deviceId,
            supportedSources: wire.supportedSources,
            unsupportedReason: wire.unsupportedReason,
            source: wire.source,
            applicationID: wire.applicationId,
            injecting: wire.injecting,
            pending: wire.pending,
            permission: wire.permission,
            history: wire.history.map {
                MicrophoneEvent(
                    source: $0.source,
                    kind: $0.kind,
                    timestamp: $0.timestamp,
                    duration: $0.duration,
                    text: $0.text,
                    fileName: $0.fileName
                )
            },
            level: wire.level
        )
    }
}
