import TrailAPITypes

public extension TrailClient {
    /// Where the device plays on the Mac. Opens no Session and never asks for a permission.
    func soundOutput(deviceID: String) async throws -> SoundOutputState {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.soundOutput(deviceID: deviceID, clientKind: clientKind, clientInstanceID: clientInstanceID)
        }
    }

    func changeSoundOutput(_ change: SoundOutputChange, deviceID: String) async throws -> SoundOutputState {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.changeSoundOutput(
                change, deviceID: deviceID, clientKind: clientKind, clientInstanceID: clientInstanceID
            )
        }
    }
}

public extension TrailObservationTopic where Value == SoundOutputState {
    /// The device's sound output now and each change of it, its level included.
    static func soundOutput(deviceID: String) -> Self {
        Self(
            name: "soundOutput",
            deviceID: deviceID,
            wire: Components.Schemas.SoundOutputState.self,
            map: SoundOutputState.init(wire:)
        )
    }
}

extension TrailClientWire {
    func soundOutput(
        deviceID _: String, clientKind _: TrailClientKind, clientInstanceID _: String
    ) async throws -> SoundOutputState {
        throw TrailClientError(code: .capabilityUnavailable, message: "Sound output is unavailable.")
    }

    func changeSoundOutput(
        _: SoundOutputChange, deviceID _: String, clientKind _: TrailClientKind, clientInstanceID _: String
    ) async throws -> SoundOutputState {
        throw TrailClientError(code: .capabilityUnavailable, message: "Sound output is unavailable.")
    }
}

extension OpenAPIWireClient {
    func soundOutput(
        deviceID: String, clientKind: TrailClientKind, clientInstanceID: String
    ) async throws -> SoundOutputState {
        do {
            switch try await api.getSoundOutput(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: .init(rawValue: clientKind.rawValue) ?? .unknown,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return try SoundOutputState(wire: response.body.json)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw try GeneratedModelMapper.clientError(response.body.json.error)
            }
        } catch { throw normalize(error) }
    }

    func changeSoundOutput(
        _ change: SoundOutputChange, deviceID: String, clientKind: TrailClientKind, clientInstanceID: String
    ) async throws -> SoundOutputState {
        let (output, muted, muteForAgents): (String?, Bool?, Bool?) = switch change {
        case let .output(output): (output, nil, nil)
        case let .muted(muted): (nil, muted, nil)
        case let .muteForAgents(mute): (nil, nil, mute)
        }
        do {
            switch try await api.setSoundOutput(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: .init(rawValue: clientKind.rawValue) ?? .unknown,
                    clientInstanceId: clientInstanceID,
                    output: output,
                    muted: muted,
                    muteForAgents: muteForAgents
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return try SoundOutputState(wire: response.body.json)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw try GeneratedModelMapper.clientError(response.body.json.error)
            }
        } catch { throw normalize(error) }
    }
}

private extension SoundOutputState {
    init(wire: Components.Schemas.SoundOutputState) throws {
        try validateResolvedDeviceID(wire.deviceId, context: "soundOutput")
        if let level = wire.level, !(0...1).contains(level) {
            throw TrailClientError(code: .protocolMismatch, message: "The daemon returned an invalid sound level.")
        }
        self.init(
            deviceID: wire.deviceId, unsupportedReason: wire.unsupportedReason, needsDriver: wire.needsDriver,
            output: wire.output, outputName: wire.outputName, outputAvailable: wire.outputAvailable, muted: wire.muted, muteForAgents: wire.muteForAgents, silence: wire.silence, agentUsing: wire.agentUsing,
            recentAgent: wire.recentAgent, played: wire.played, showsControl: wire.showsControl, level: wire.level,
            outputs: wire.outputs.map { Output(id: $0.id, name: $0.name) }, defaultOutput: wire.defaultOutput
        )
    }
}
