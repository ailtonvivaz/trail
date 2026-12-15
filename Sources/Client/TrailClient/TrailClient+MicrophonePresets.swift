import TrailAPITypes

public extension TrailClient {
    func microphonePresets(applicationID: String) async throws -> MicrophonePresetCollection {
        try await withEnsuredHostWire { try await $0.microphonePresets(applicationID: applicationID) }
    }

    func saveMicrophonePreset(_ preset: MicrophonePreset) async throws -> MicrophonePresetCollection {
        try await withEnsuredHostWire { try await $0.saveMicrophonePreset(preset) }
    }

    func deleteMicrophonePreset(id: String, applicationID: String) async throws -> MicrophonePresetCollection {
        try await withEnsuredHostWire { try await $0.deleteMicrophonePreset(id: id, applicationID: applicationID) }
    }
}

public extension TrailObservationTopic where Value == MicrophonePresetCollection {
    static func microphonePresets(applicationID: String) -> Self {
        Self(
            name: "microphonePresets",
            parameters: ["applicationId": applicationID],
            wire: Components.Schemas.MicrophonePresetCollection.self
        ) { try MicrophonePresetCollection(wire: $0, applicationID: applicationID) }
    }
}

extension TrailClientWire {
    func microphonePresets(applicationID: String) async throws -> MicrophonePresetCollection {
        throw TrailClientError(code: .capabilityUnavailable, message: "Microphone presets are unavailable.")
    }

    func saveMicrophonePreset(_ preset: MicrophonePreset) async throws -> MicrophonePresetCollection {
        throw TrailClientError(code: .capabilityUnavailable, message: "Microphone presets are unavailable.")
    }

    func deleteMicrophonePreset(id: String, applicationID: String) async throws -> MicrophonePresetCollection {
        throw TrailClientError(code: .capabilityUnavailable, message: "Microphone presets are unavailable.")
    }
}

extension OpenAPIWireClient {
    func microphonePresets(applicationID: String) async throws -> MicrophonePresetCollection {
        do {
            switch try await api.listMicrophonePresets(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(applicationId: applicationID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return try MicrophonePresetCollection(wire: response.body.json, applicationID: applicationID)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw try GeneratedModelMapper.clientError(response.body.json.error)
            }
        } catch { throw normalize(error) }
    }

    func saveMicrophonePreset(_ preset: MicrophonePreset) async throws -> MicrophonePresetCollection {
        let selection = preset.selection
        guard let applicationID = selection.applicationID, !applicationID.isEmpty else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Choose an app for the microphone preset.",
                details: [.init(key: "field", value: "applicationId")]
            )
        }
        do {
            switch try await api.saveMicrophonePreset(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    id: preset.id,
                    name: preset.name,
                    selection: .init(
                        source: selection.source,
                        applicationId: applicationID,
                        path: selection.path,
                        loop: selection.loop,
                        text: selection.text,
                        voice: selection.voice,
                        language: selection.language
                    ),
                    pinned: preset.pinned
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return try MicrophonePresetCollection(wire: response.body.json, applicationID: applicationID)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw try GeneratedModelMapper.clientError(response.body.json.error)
            }
        } catch { throw normalize(error) }
    }

    func deleteMicrophonePreset(id: String, applicationID: String) async throws -> MicrophonePresetCollection {
        do {
            switch try await api.deleteMicrophonePreset(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(id: id, applicationId: applicationID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return try MicrophonePresetCollection(wire: response.body.json, applicationID: applicationID)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw try GeneratedModelMapper.clientError(response.body.json.error)
            }
        } catch { throw normalize(error) }
    }
}

private extension MicrophonePresetCollection {
    init(wire: Components.Schemas.MicrophonePresetCollection, applicationID: String) throws {
        guard wire.applicationId == applicationID,
              wire.presets.allSatisfy({ $0.selection.applicationId == applicationID }) else {
            throw TrailClientError(
                code: .protocolMismatch,
                message: "The daemon returned microphone presets for another app."
            )
        }
        self.init(
            applicationID: applicationID,
            presets: wire.presets.map { preset in
                let selection = preset.selection
                return MicrophonePreset(
                    id: preset.id,
                    name: preset.name,
                    selection: .init(
                        source: selection.source,
                        applicationID: selection.applicationId,
                        path: selection.path,
                        loop: selection.loop,
                        text: selection.text,
                        voice: selection.voice,
                        language: selection.language
                    ),
                    pinned: preset.pinned ?? true,
                    usedAt: preset.usedAt
                )
            }
        )
    }
}
