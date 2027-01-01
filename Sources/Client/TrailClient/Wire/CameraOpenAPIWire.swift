import Foundation
import OpenAPIRuntime
import TrailAPITypes

extension OpenAPIWireClient {
    func captureCameraPreview(
        deviceID: String,
        request: CameraPreviewRequest,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> CameraPreviewResult {
        do {
            let output = try await api.captureCameraPreview(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: wireClientKind(clientKind),
                    clientInstanceId: clientInstanceID,
                    maxWidth: request.maxWidth,
                    format: .init(rawValue: request.format.rawValue)!,
                )),
            )
            switch output {
            case let .ok(response):
                let selected = try validateCameraHeader(response.headers.xTrailProtocolVersion)
                let frame = try await cameraPreviewFrame(response)
                return try cameraPreviewResult(
                    deviceID: deviceID,
                    selectedProtocol: selected,
                    headers: response.headers,
                    frame: frame,
                )
            case let .noContent(response):
                let selected = try validateCameraHeader(response.headers.xTrailProtocolVersion)
                return try cameraPreviewResult(
                    deviceID: deviceID,
                    selectedProtocol: selected,
                    headers: response.headers,
                )
            case let .default(_, response):
                _ = try validateCameraHeader(response.headers.xTrailProtocolVersion)
                throw try GeneratedModelMapper.clientError(response.body.json.error)
            }
        } catch { throw normalizeCameraError(error) }
    }

    func readCameraCodes(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> CameraCodesResult {
        do {
            switch try await api.readCameraCodes(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(cameraRequest(deviceID, clientKind, clientInstanceID)),
            ) {
            case let .ok(response):
                let selected = try validateCameraHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                let result = try CameraGeneratedModelMapper.codes(body)
                try validateCameraResult(result.deviceID, result.metadata, deviceID, selected)
                return result
            case let .default(_, response):
                _ = try validateCameraHeader(response.headers.xTrailProtocolVersion)
                throw try GeneratedModelMapper.clientError(response.body.json.error)
            }
        } catch { throw normalizeCameraError(error) }
    }

    func describeCamera(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> CameraDescriptionResult {
        do {
            switch try await api.describeCamera(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(cameraRequest(deviceID, clientKind, clientInstanceID)),
            ) {
            case let .ok(response):
                let selected = try validateCameraHeader(response.headers.xTrailProtocolVersion)
                let result = try CameraGeneratedModelMapper.description(response.body.json)
                try validateCameraResult(result.deviceID, result.metadata, deviceID, selected)
                return result
            case let .default(_, response):
                _ = try validateCameraHeader(response.headers.xTrailProtocolVersion)
                throw try GeneratedModelMapper.clientError(response.body.json.error)
            }
        } catch { throw normalizeCameraError(error) }
    }

    func setCameraSource(
        deviceID: String,
        selection: CameraSourceSelection,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> CameraMutationResult {
        do {
            switch try await api.setCameraSource(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: wireClientKind(clientKind),
                    clientInstanceId: clientInstanceID,
                    applicationId: selection.applicationID,
                    source: CameraGeneratedModelMapper.wireSource(selection.source),
                    qr: selection.qr,
                )),
            ) {
            case let .ok(response):
                return try cameraMutationResult(
                    response.body.json,
                    header: response.headers.xTrailProtocolVersion,
                    deviceID: deviceID,
                )
            case let .default(_, response):
                _ = try validateCameraHeader(response.headers.xTrailProtocolVersion)
                throw try GeneratedModelMapper.clientError(response.body.json.error)
            }
        } catch { throw normalizeCameraError(error) }
    }

    func clearCamera(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> CameraMutationResult {
        do {
            switch try await api.clearCamera(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(cameraRequest(deviceID, clientKind, clientInstanceID)),
            ) {
            case let .ok(response):
                return try cameraMutationResult(
                    response.body.json,
                    header: response.headers.xTrailProtocolVersion,
                    deviceID: deviceID,
                )
            case let .default(_, response):
                _ = try validateCameraHeader(response.headers.xTrailProtocolVersion)
                throw try GeneratedModelMapper.clientError(response.body.json.error)
            }
        } catch { throw normalizeCameraError(error) }
    }

    func cameraRuntimeHealth(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> CameraRuntimeHealthResult {
        do {
            switch try await api.getCameraRuntimeHealth(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(cameraRequest(deviceID, clientKind, clientInstanceID)),
            ) {
            case let .ok(response):
                let selected = try validateCameraHeader(response.headers.xTrailProtocolVersion)
                let result = try CameraGeneratedModelMapper.health(response.body.json)
                try validateCameraResult(result.deviceID, result.metadata, deviceID, selected)
                return result
            case let .default(_, response):
                _ = try validateCameraHeader(response.headers.xTrailProtocolVersion)
                throw try GeneratedModelMapper.clientError(response.body.json.error)
            }
        } catch { throw normalizeCameraError(error) }
    }

    func restartCameraRuntime(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> CameraMutationResult {
        do {
            switch try await api.restartCameraRuntime(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(cameraRequest(deviceID, clientKind, clientInstanceID)),
            ) {
            case let .ok(response):
                return try cameraMutationResult(
                    response.body.json,
                    header: response.headers.xTrailProtocolVersion,
                    deviceID: deviceID,
                )
            case let .default(_, response):
                _ = try validateCameraHeader(response.headers.xTrailProtocolVersion)
                throw try GeneratedModelMapper.clientError(response.body.json.error)
            }
        } catch { throw normalizeCameraError(error) }
    }

    func releaseCameraRuntime(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> CameraMutationResult {
        do {
            switch try await api.releaseCameraRuntime(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(cameraRequest(deviceID, clientKind, clientInstanceID)),
            ) {
            case let .ok(response):
                return try cameraMutationResult(
                    response.body.json,
                    header: response.headers.xTrailProtocolVersion,
                    deviceID: deviceID,
                )
            case let .default(_, response):
                _ = try validateCameraHeader(response.headers.xTrailProtocolVersion)
                throw try GeneratedModelMapper.clientError(response.body.json.error)
            }
        } catch { throw normalizeCameraError(error) }
    }

    func confirmCameraActive(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> CameraActivationConfirmationResult {
        do {
            switch try await api.confirmCameraActive(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(cameraRequest(deviceID, clientKind, clientInstanceID)),
            ) {
            case let .ok(response):
                let selected = try validateCameraHeader(response.headers.xTrailProtocolVersion)
                let result = try CameraGeneratedModelMapper.confirmation(response.body.json)
                try validateCameraResult(result.deviceID, result.metadata, deviceID, selected)
                return result
            case let .default(_, response):
                _ = try validateCameraHeader(response.headers.xTrailProtocolVersion)
                throw try GeneratedModelMapper.clientError(response.body.json.error)
            }
        } catch { throw normalizeCameraError(error) }
    }

    private func cameraMutationResult(
        _ body: Components.Schemas.CameraMutationResponse,
        header: String?,
        deviceID: String,
    ) throws -> CameraMutationResult {
        let selected = try validateCameraHeader(header)
        let result = try CameraGeneratedModelMapper.mutation(body)
        try validateCameraResult(result.deviceID, result.metadata, deviceID, selected)
        return result
    }

    private func cameraRequest(
        _ deviceID: String,
        _ clientKind: TrailClientKind,
        _ clientInstanceID: String,
    ) -> Components.Schemas.CameraDeviceRequest {
        .init(
            deviceId: deviceID,
            clientKind: wireClientKind(clientKind),
            clientInstanceId: clientInstanceID,
        )
    }

    private func wireClientKind(_ value: TrailClientKind) -> Components.Schemas.ClientKind {
        .init(rawValue: value.rawValue) ?? .unknown
    }

    private func cameraPreviewFrame(
        _ response: Operations.CaptureCameraPreview.Output.Ok,
    ) async throws -> CameraPreviewFrame {
        let format: CameraPreviewFormat
        let body: OpenAPIRuntime.HTTPBody
        switch response.body {
        case let .png(value):
            format = .png
            body = value
        case let .jpeg(value):
            format = .jpeg
            body = value
        }
        let data: Data
        do {
            data = try await Data(collecting: body, upTo: 32 * 1024 * 1024)
        } catch {
            throw invalidCameraWire("camera.preview.body")
        }
        let headers = response.headers
        guard !data.isEmpty,
              let width = headers.xTrailPixelWidth,
              let height = headers.xTrailPixelHeight,
              (1 ... 4096).contains(width),
              (1 ... 4096).contains(height),
              let originWire = headers.xTrailCameraPreviewOrigin,
              let origin = CameraPreviewOrigin(rawValue: originWire.rawValue),
              let safeAreaX = exactCameraInt(headers.xTrailSafeAreaX),
              let safeAreaY = exactCameraInt(headers.xTrailSafeAreaY),
              let safeAreaWidth = exactCameraInt(headers.xTrailSafeAreaWidth),
              let safeAreaHeight = exactCameraInt(headers.xTrailSafeAreaHeight),
              safeAreaWidth >= 0,
              safeAreaHeight >= 0,
              safeAreaX >= 0,
              safeAreaY >= 0,
              safeAreaX + safeAreaWidth <= width,
              safeAreaY + safeAreaHeight <= height
        else { throw invalidCameraWire("camera.preview") }
        return CameraPreviewFrame(
            format: format,
            data: data,
            width: width,
            height: height,
            origin: origin,
            safeArea: .init(
                x: safeAreaX,
                y: safeAreaY,
                width: safeAreaWidth,
                height: safeAreaHeight,
            ),
        )
    }

    private func cameraPreviewResult(
        deviceID: String,
        selectedProtocol: TrailProtocolVersion,
        headers: Operations.CaptureCameraPreview.Output.Ok.Headers,
        frame: CameraPreviewFrame,
    ) throws -> CameraPreviewResult {
        try makeCameraPreviewResult(
            requestedDeviceID: deviceID,
            selectedProtocol: selectedProtocol,
            deviceID: headers.xTrailDeviceID,
            sessionID: headers.xTrailSessionID,
            generation: headers.xTrailSessionGeneration,
            correlationID: headers.xTrailCorrelationID,
            frame: frame,
        )
    }

    private func cameraPreviewResult(
        deviceID: String,
        selectedProtocol: TrailProtocolVersion,
        headers: Operations.CaptureCameraPreview.Output.NoContent.Headers,
    ) throws -> CameraPreviewResult {
        try makeCameraPreviewResult(
            requestedDeviceID: deviceID,
            selectedProtocol: selectedProtocol,
            deviceID: headers.xTrailDeviceID,
            sessionID: headers.xTrailSessionID,
            generation: headers.xTrailSessionGeneration,
            correlationID: headers.xTrailCorrelationID,
            frame: nil,
        )
    }

    private func makeCameraPreviewResult(
        requestedDeviceID _: String,
        selectedProtocol: TrailProtocolVersion,
        deviceID: String?,
        sessionID: String?,
        generation: Int?,
        correlationID: String?,
        frame: CameraPreviewFrame?,
    ) throws -> CameraPreviewResult {
        guard let deviceID,
              let sessionID,
              !sessionID.isEmpty,
              let generation,
              let exactGeneration = UInt64(exactly: generation),
              exactGeneration > 0,
              let correlationID,
              !correlationID.isEmpty
        else { throw invalidCameraWire("camera.preview.provenance") }
        try validateResolvedDeviceID(deviceID, context: "camera.preview")
        return CameraPreviewResult(
            deviceID: deviceID,
            sessionID: sessionID,
            generation: exactGeneration,
            frame: frame,
            metadata: .init(protocolVersion: selectedProtocol, correlationID: correlationID),
        )
    }

    private func exactCameraInt(_ value: Double?) -> Int? {
        guard let value, value.isFinite, value.rounded() == value else { return nil }
        return Int(exactly: value)
    }

    private func invalidCameraWire(_ field: String) -> TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "The daemon returned invalid Camera wire data.",
            details: [.init(key: "field", value: field)],
        )
    }

    private func validateCameraHeader(_ value: String?) throws -> TrailProtocolVersion {
        guard let value else {
            throw TrailClientError(
                code: .protocolMismatch,
                message: "The daemon response omitted the protocol version header.",
            )
        }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let major = UInt16(parts[0]),
              let minor = UInt16(parts[1]),
              TrailProtocolVersion(major: major, minor: minor) == requestedProtocol
        else {
            throw TrailClientError(
                code: .protocolMismatch,
                message: "The daemon selected an incompatible Camera protocol version.",
                details: [
                    .init(key: "requested", value: requestedProtocol.description),
                    .init(key: "received", value: value),
                ],
            )
        }
        return TrailProtocolVersion(major: major, minor: minor)
    }

    private func validateCameraResult(
        _ deviceID: String,
        _ metadata: ResponseMetadata,
        _: String,
        _ selectedProtocol: TrailProtocolVersion,
    ) throws {
        try validateResolvedDeviceID(deviceID, context: "camera")
        guard metadata.protocolVersion == selectedProtocol else {
            throw TrailClientError(
                code: .protocolMismatch,
                message: "The daemon returned Camera state for a different request.",
            )
        }
    }

    private func normalizeCameraError(_ error: any Error) -> TrailClientError {
        if let error = error as? TrailClientError { return error }
        if error is CancellationError {
            return TrailClientError(code: .cancelled, message: "The Camera operation was cancelled.")
        }
        return TrailClientError(
            code: .daemonUnavailable,
            message: "The Trail daemon could not be reached for the Camera operation.",
            retryable: true,
            causes: [.internal],
        )
    }
}

/// Generated Camera models to public ones; shared by the Camera routes and the `camera` topic.
enum CameraGeneratedModelMapper {
    static func codes(
        _ source: Components.Schemas.CameraCodeReadResponse,
    ) throws -> CameraCodesResult {
        let codes = try source.codes?.map { value in
            guard let symbology = CameraCodeSymbology(rawValue: value.symbology.rawValue) else {
                throw invalid("camera.codes.symbology")
            }
            return try CameraFrameCode(payload: value.payload, symbology: symbology)
        }
        guard codes.map({ $0.count <= 64 }) ?? true else {
            throw invalid("camera.codes.count")
        }
        return try CameraCodesResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation(source.generation),
            codes: codes,
            metadata: GeneratedModelMapper.metadata(source.metadata),
        )
    }

    static func wireSource(_ source: CameraSource) -> Components.Schemas.CameraSource {
        .init(
            kind: .init(rawValue: source.kind.rawValue)!,
            path: source.path,
            webcamId: source.webcamID,
            fit: .init(rawValue: source.fit.rawValue)!,
            mirror: source.mirror,
        )
    }

    static func description(
        _ source: Components.Schemas.CameraDescriptionResponse,
    ) throws -> CameraDescriptionResult {
        try CameraDescriptionResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation(source.generation),
            description: capability(source.description),
            metadata: GeneratedModelMapper.metadata(source.metadata),
        )
    }

    static func mutation(
        _ source: Components.Schemas.CameraMutationResponse,
    ) throws -> CameraMutationResult {
        try CameraMutationResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation(source.generation),
            report: report(source.report),
            metadata: GeneratedModelMapper.metadata(source.metadata),
        )
    }

    static func health(
        _ source: Components.Schemas.CameraRuntimeHealthResponse,
    ) throws -> CameraRuntimeHealthResult {
        try CameraRuntimeHealthResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation(source.generation),
            healthy: source.healthy,
            runtime: runtime(source.runtime),
            metadata: GeneratedModelMapper.metadata(source.metadata),
        )
    }

    static func confirmation(
        _ source: Components.Schemas.CameraActivationConfirmationResponse,
    ) throws -> CameraActivationConfirmationResult {
        try CameraActivationConfirmationResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation(source.generation),
            confirmed: source.confirmed,
            runtime: runtime(source.runtime),
            metadata: GeneratedModelMapper.metadata(source.metadata),
        )
    }

    private static func capability(
        _ source: Components.Schemas.CameraDescription,
    ) throws -> CameraCapabilityDescription {
        let supported = try source.supportedSources.map(sourceKind)
        let coldBoot = try source.requiresColdBoot.map(sourceKind)
        let fit = try source.fitSources.map { try $0.map(sourceKind) }
        let mirror = try source.mirrorSources.map { try $0.map(sourceKind) }
        let previewOrigin = try source.previewOrigin.map { value in
            guard let result = CameraPreviewOrigin(rawValue: value.rawValue) else {
                throw invalid("camera.description.previewOrigin")
            }
            return result
        }
        guard supported == CameraSourceKind.allCases.filter({ supported.contains($0) }),
              coldBoot == CameraSourceKind.allCases.filter({ coldBoot.contains($0) }),
              coldBoot.allSatisfy(supported.contains),
              fit.map { fit in
                  fit == CameraSourceKind.allCases.filter(fit.contains) && fit.allSatisfy(supported.contains)
              } ?? true,
              mirror.map { mirror in
                  mirror == CameraSourceKind.allCases.filter(mirror.contains) && mirror.allSatisfy(supported.contains)
              } ?? true,
              let coldBootPolicy = CameraColdBootPolicy(rawValue: source.coldBootPolicy.rawValue),
              let appliesOn = CameraApplyTiming(rawValue: source.appliesOn.rawValue),
              Self.validColdBoot(
                  policy: coldBootPolicy,
                  sources: coldBoot,
                  hint: source.coldBootHint,
              )
        else { throw invalid("camera.description") }
        return try CameraCapabilityDescription(
            supportedSources: supported,
            requiresColdBoot: coldBoot,
            fitSources: fit,
            mirrorSources: mirror,
            coldBootPolicy: coldBootPolicy,
            coldBootHint: source.coldBootHint,
            appliesOn: appliesOn,
            surfaces: source.surfaces.map(surface),
            previewOrigin: previewOrigin,
            frame: source.frame.map(frameGeometry),
            runtime: runtime(source.runtime),
            warnings: source.warnings.map(GeneratedModelMapper.diagnostic),
        )
    }

    private static func validColdBoot(
        policy: CameraColdBootPolicy,
        sources: [CameraSourceKind],
        hint: String?,
    ) -> Bool {
        switch policy {
        case .unsupported:
            return sources.isEmpty && hint == nil
        case .userApprovalRequired:
            guard !sources.isEmpty, let hint else { return false }
            return !hint.isEmpty && hint.utf8.count <= 8192
        }
    }

    private static func surface(
        _ source: Components.Schemas.CameraSurfaceCoverage,
    ) throws -> CameraSurfaceCoverage {
        guard validToken(source.id), source.id.utf8.count <= 64,
              source.note.map({ !$0.isEmpty && $0.utf8.count <= 1024 }) ?? true
        else { throw invalid("camera.description.surfaces") }
        return CameraSurfaceCoverage(
            id: source.id,
            supported: source.supported,
            note: source.note,
        )
    }

    private static func frameGeometry(
        _ source: Components.Schemas.CameraFrameGeometry,
    ) throws -> CameraFrameGeometry {
        guard (1 ... 16384).contains(source.width),
              (1 ... 16384).contains(source.height),
              let geometrySource = CameraFrameGeometrySource(rawValue: source.source.rawValue)
        else { throw invalid("camera.description.frame") }
        let safeArea = try source.safeArea.map { rect in
            guard rect.x >= 0, rect.y >= 0,
                  rect.width > 0, rect.height > 0,
                  rect.x + rect.width <= source.width,
                  rect.y + rect.height <= source.height
            else { throw invalid("camera.description.frame.safeArea") }
            return CameraFrameRect(
                x: rect.x,
                y: rect.y,
                width: rect.width,
                height: rect.height,
            )
        }
        return CameraFrameGeometry(
            width: source.width,
            height: source.height,
            safeArea: safeArea,
            source: geometrySource,
        )
    }

    private static func report(
        _ source: Components.Schemas.CameraTransactionReport,
    ) throws -> CameraTransactionReport {
        guard let operation = CameraMutationOperation(rawValue: source.operation.rawValue),
              let disposition = CameraTransactionDisposition(rawValue: source.disposition.rawValue)
        else { throw invalid("camera.transaction") }
        return try CameraTransactionReport(
            operation: operation,
            disposition: disposition,
            previous: runtime(source.previous),
            current: runtime(source.current),
            failure: source.failure.map(GeneratedModelMapper.diagnostic),
            rollbackFailure: source.rollbackFailure.map(GeneratedModelMapper.diagnostic),
        )
    }

    private static func runtime(
        _ source: Components.Schemas.CameraRuntimeSnapshot,
    ) throws -> CameraRuntimeSnapshot {
        guard let state = CameraRuntimeState(rawValue: source.state.rawValue),
              source.processId.map({ $0 > 0 }) ?? true,
              source.applicationId.map(validToken) ?? true
        else { throw invalid("camera.runtime") }
        let captureState: CameraAppCaptureState?
        if let rawCaptureState = source.captureState {
            guard let mapped = CameraAppCaptureState(rawValue: rawCaptureState.rawValue) else {
                throw invalid("camera.runtime.captureState")
            }
            captureState = mapped
        } else {
            captureState = nil
        }
        return try CameraRuntimeSnapshot(
            state: state,
            hasQRCode: source.hasQrCode,
            captureState: captureState,
            activeSource: source.activeSource.map(cameraSource),
            pendingSource: source.pendingSource.map(cameraSource),
            applicationID: source.applicationId,
            processID: source.processId,
            diagnostic: source.diagnostic.map(GeneratedModelMapper.diagnostic),
        )
    }

    private static func cameraSource(
        _ source: Components.Schemas.CameraSource,
    ) throws -> CameraSource {
        guard let kind = CameraSourceKind(rawValue: source.kind.rawValue),
              let fit = CameraSourceFit(rawValue: source.fit.rawValue)
        else { throw invalid("camera.source") }
        return try CameraSource(
            kind: kind,
            path: source.path,
            webcamID: source.webcamId,
            fit: fit,
            mirror: source.mirror,
        )
    }

    private static func sourceKind(
        _ value: Components.Schemas.CameraSourceKind,
    ) throws -> CameraSourceKind {
        guard let result = CameraSourceKind(rawValue: value.rawValue) else {
            throw invalid("camera.sourceKind")
        }
        return result
    }

    private static func generation(_ value: Int) throws -> UInt64 {
        guard let generation = UInt64(exactly: value), generation > 0 else {
            throw invalid("camera.generation")
        }
        return generation
    }

    private static func validToken(_ value: String) -> Bool {
        !value.isEmpty && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func invalid(_ field: String) -> TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "The daemon returned invalid Camera wire data.",
            details: [.init(key: "field", value: field)],
        )
    }
}
