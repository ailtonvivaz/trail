import TrailRuntime
import TrailTools
import TrailAPITypes

extension DaemonWireMapper {
    static func cameraPreviewHeaders(
        _ source: CameraPreviewResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Operations.CaptureCameraPreview.Output.Ok.Headers {
        guard let frame = source.frame else {
            throw TrailError(code: .internal, message: "Camera preview frame is absent.")
        }
        return try .init(
            xTrailProtocolVersion: DaemonWireProtocol.text(for: selectedVersion),
            cacheControl: .noStore,
            xTrailCorrelationID: correlationID,
            xTrailDeviceID: source.deviceID.rawValue,
            xTrailSessionID: source.sessionID,
            xTrailSessionGeneration: cameraExactInt(source.generation),
            xTrailCameraPreviewOrigin: .init(rawValue: frame.origin.rawValue),
            xTrailPixelWidth: frame.width,
            xTrailPixelHeight: frame.height,
            xTrailSafeAreaX: Double(frame.safeArea.x),
            xTrailSafeAreaY: Double(frame.safeArea.y),
            xTrailSafeAreaWidth: Double(frame.safeArea.width),
            xTrailSafeAreaHeight: Double(frame.safeArea.height),
        )
    }

    static func cameraPreviewNoContentHeaders(
        _ source: CameraPreviewResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Operations.CaptureCameraPreview.Output.NoContent.Headers {
        try .init(
            xTrailProtocolVersion: DaemonWireProtocol.text(for: selectedVersion),
            cacheControl: .noStore,
            xTrailCorrelationID: correlationID,
            xTrailDeviceID: source.deviceID.rawValue,
            xTrailSessionID: source.sessionID,
            xTrailSessionGeneration: cameraExactInt(source.generation),
        )
    }

    static func cameraCodes(
        _ source: CameraCodesResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.CameraCodeReadResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: cameraExactInt(source.generation),
            codes: source.codes?.map {
                .init(payload: $0.payload, symbology: .init(rawValue: $0.symbology.rawValue)!)
            },
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion),
        )
    }

    static func cameraDescription(
        _ source: CameraDescriptionResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.CameraDescriptionResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: cameraExactInt(source.generation),
            description: cameraDescription(source.description),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion),
        )
    }

    static func cameraMutation(
        _ source: CameraMutationResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.CameraMutationResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: cameraExactInt(source.generation),
            report: cameraReport(source.report),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion),
        )
    }

    static func cameraRuntimeHealth(
        _ source: CameraRuntimeHealthResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.CameraRuntimeHealthResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: cameraExactInt(source.generation),
            healthy: source.healthy,
            runtime: cameraRuntime(source.runtime),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion),
        )
    }

    /// The `camera` observation topic's value: the Camera health route's payload, from the state
    /// the Camera controller published.
    static func cameraState(
        _ source: DaemonCameraState,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.CameraRuntimeHealthResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: cameraExactInt(source.generation),
            healthy: source.healthy,
            runtime: cameraRuntime(source.runtime),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion),
        )
    }

    static func cameraActivationConfirmation(
        _ source: CameraActivationConfirmationResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.CameraActivationConfirmationResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: cameraExactInt(source.generation),
            confirmed: source.confirmed,
            runtime: cameraRuntime(source.runtime),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion),
        )
    }

    static func cameraSource(_ source: TrailTools.CameraSource) -> Components.Schemas.CameraSource {
        .init(
            kind: .init(rawValue: source.kind.rawValue)!,
            path: source.path,
            webcamId: source.webcamID,
            fit: .init(rawValue: source.fit.rawValue)!,
            mirror: source.mirror,
        )
    }

    private static func cameraDescription(
        _ source: CameraCapabilityDescription,
    ) -> Components.Schemas.CameraDescription {
        .init(
            supportedSources: source.supportedSources.map {
                .init(rawValue: $0.rawValue)!
            },
            requiresColdBoot: source.requiresColdBoot.map {
                .init(rawValue: $0.rawValue)!
            },
            fitSources: source.fitSources.map {
                .init(rawValue: $0.rawValue)!
            },
            mirrorSources: source.mirrorSources.map {
                .init(rawValue: $0.rawValue)!
            },
            coldBootPolicy: .init(rawValue: source.coldBootPolicy.rawValue)!,
            coldBootHint: source.coldBootHint,
            appliesOn: .init(rawValue: source.appliesOn.rawValue)!,
            surfaces: source.surfaces.map {
                .init(id: $0.id, supported: $0.supported, note: $0.note)
            },
            previewOrigin: source.previewOrigin.map {
                .init(rawValue: $0.rawValue)!
            },
            frame: source.frame.map {
                .init(
                    width: $0.width,
                    height: $0.height,
                    safeArea: $0.safeArea.map {
                        .init(x: $0.x, y: $0.y, width: $0.width, height: $0.height)
                    },
                    source: .init(rawValue: $0.source.rawValue)!,
                )
            },
            runtime: cameraRuntime(source.runtime),
            warnings: source.warnings.map(cameraDiagnostic),
        )
    }

    private static func cameraRuntime(
        _ source: CameraRuntimeSnapshot,
    ) -> Components.Schemas.CameraRuntimeSnapshot {
        .init(
            state: .init(rawValue: source.state.rawValue)!,
            captureState: source.captureState.flatMap { .init(rawValue: $0.rawValue) },
            activeSource: source.activeSource.map(cameraSource),
            pendingSource: source.pendingSource.map(cameraSource),
            applicationId: source.applicationID,
            processId: source.processID,
            diagnostic: source.diagnostic.map(cameraDiagnostic),
        )
    }

    private static func cameraReport(
        _ source: CameraTransactionReport,
    ) -> Components.Schemas.CameraTransactionReport {
        .init(
            operation: .init(rawValue: source.operation.rawValue)!,
            disposition: .init(rawValue: source.disposition.rawValue)!,
            previous: cameraRuntime(source.previous),
            current: cameraRuntime(source.current),
            failure: source.failure.map(cameraDiagnostic),
            rollbackFailure: source.rollbackFailure.map(cameraDiagnostic),
        )
    }

    private static func cameraExactInt(_ source: UInt64) throws -> Int {
        guard let value = Int(exactly: source) else {
            throw TrailError(
                code: .internal,
                message: "Camera generation does not fit the wire integer.",
            )
        }
        return value
    }

    private static func cameraDiagnostic(
        _ source: SafeDiagnostic,
    ) -> Components.Schemas.SafeDiagnostic {
        .init(
            code: source.code,
            message: source.message,
            fields: source.fields.isEmpty ? nil : source.fields.map {
                .init(key: $0.key, value: $0.value)
            },
        )
    }
}
