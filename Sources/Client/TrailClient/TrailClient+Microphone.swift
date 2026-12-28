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

    /// Reads whether Trail Microphone is installed. Never prompts.
    func microphoneDriver() async throws -> MicrophoneDriverState {
        try await withEnsuredHostWire { wire in
            try await wire.microphoneDriver(clientKind: clientKind, clientInstanceID: clientInstanceID)
        }
    }

    /// Installs or removes Trail Microphone. Shows the macOS administrator prompt and restarts
    /// Core Audio, which interrupts sound on the Mac for a moment and leaves open simulators without
    /// sound. Pass the IDs shown at confirmation so the daemon can reject a stale list.
    func changeMicrophoneDriver(
        _ action: MicrophoneDriverAction,
        restartSimulators: Bool = false,
        confirmedSimulatorIDs: [String]? = nil
    ) async throws -> MicrophoneDriverState {
        try await withEnsuredHostWire { wire in
            try await wire.changeMicrophoneDriver(
                action, restartSimulators: restartSimulators, confirmedSimulatorIDs: confirmedSimulatorIDs,
                clientKind: clientKind, clientInstanceID: clientInstanceID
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
                    language: selection.language,
                    input: selection.input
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
        if let count = wire.completedRecordings, count < 0 || wire.source != "testSignal" {
            throw TrailClientError(code: .protocolMismatch, message: "The daemon returned an invalid recording count.")
        }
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
            completedRecordings: wire.completedRecordings,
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
            level: wire.level,
            selection: wire.selection.map {
                MicrophoneSelection(
                    source: $0.source, applicationID: $0.applicationId, path: $0.path, loop: $0.loop,
                    text: $0.text, voice: $0.voice, language: $0.language, input: $0.input
                )
            },
            audioDuration: wire.audioDuration,
            inputs: (wire.inputs ?? []).map { MicrophoneInput(id: $0.id, name: $0.name) },
            defaultInput: wire.defaultInput
        )
    }
}

extension TrailClientWire {
    func microphoneDriver(
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> MicrophoneDriverState {
        throw TrailClientError(code: .capabilityUnavailable, message: "Microphone driver is unavailable.")
    }

    func changeMicrophoneDriver(
        _ action: MicrophoneDriverAction,
        restartSimulators: Bool,
        confirmedSimulatorIDs: [String]? = nil,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> MicrophoneDriverState {
        throw TrailClientError(code: .capabilityUnavailable, message: "Microphone driver is unavailable.")
    }
}

extension OpenAPIWireClient {
    func microphoneDriver(
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> MicrophoneDriverState {
        do {
            // Reading the report can overlap a restart and wait for CoreSimulator discovery.
            switch try await deviceLifecycleAPI.getMicrophoneDriver(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    clientKind: .init(rawValue: clientKind.rawValue) ?? .unknown,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return try MicrophoneDriverState(wire: response.body.json)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw try GeneratedModelMapper.clientError(response.body.json.error)
            }
        } catch { throw normalize(error) }
    }

    func changeMicrophoneDriver(
        _ action: MicrophoneDriverAction,
        restartSimulators: Bool,
        confirmedSimulatorIDs: [String]? = nil,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> MicrophoneDriverState {
        do {
            // The change waits for the administrator password, for Core Audio to come back and, when asked, for
            // every silenced simulator to restart, so it uses the lifecycle budget instead of the 60-second one.
            switch try await deviceLifecycleAPI.changeMicrophoneDriver(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    clientKind: .init(rawValue: clientKind.rawValue) ?? .unknown,
                    clientInstanceId: clientInstanceID,
                    action: action == .install ? .install : .remove,
                    restartSimulators: restartSimulators ? true : nil,
                    confirmedSimulatorIds: confirmedSimulatorIDs
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return try MicrophoneDriverState(wire: response.body.json)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw try GeneratedModelMapper.clientError(response.body.json.error)
            }
        } catch { throw normalize(error) }
    }
}

private extension MicrophoneDriverState {
    init(wire: Components.Schemas.MicrophoneDriverState) {
        let status: Status = switch wire.status {
        case .installed: .installed
        case .missing: .missing
        case .outdated: .outdated
        case .notLoaded: .notLoaded
        }
        let simulators = { (list: [Components.Schemas.MicrophoneDriverSimulator]) in
            list.map { Simulator(deviceID: $0.deviceId, name: $0.name) }
        }
        self.init(
            status: status,
            openSimulators: simulators(wire.openSimulators),
            simulatorsWithoutSound: simulators(wire.simulatorsWithoutSound)
        )
    }
}

public extension TrailObservationTopic where Value == MicrophoneDriverState {
    /// Trail Microphone and the open simulators without sound, after each install or removal, device
    /// start or stop, and change of the Mac's audio devices.
    static var microphoneDriver: Self {
        Self(name: "microphoneDriver", parameters: [:], wire: Components.Schemas.MicrophoneDriverState.self) {
            MicrophoneDriverState(wire: $0)
        }
    }
}

public extension TrailObservationTopic where Value == MicrophoneInputLevel {
    /// The live level of `input` (nil: the Mac's default input). The daemon opens the input only while
    /// this is observed, and never asks for access.
    static func microphoneInputLevel(input: String?) -> Self {
        Self(
            name: "microphoneInputLevel",
            parameters: input.map { ["input": $0] } ?? [:],
            wire: Components.Schemas.MicrophoneInputLevel.self
        ) { MicrophoneInputLevel(level: $0.level, unavailableReason: $0.unavailableReason) }
    }
}
