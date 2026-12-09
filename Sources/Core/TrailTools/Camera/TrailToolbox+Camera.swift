import TrailRuntime

public extension TrailToolbox {
    func listHostCameras(using access: DeviceSessionAccess) async throws -> HostCameraCatalog {
        let (context, provider) = try cameraProvider(using: access)
        let catalog = try await provider.listHostCameras(for: context)
        try Task.checkCancellation()
        return catalog
    }

    func describeCamera(using access: DeviceSessionAccess) async throws -> CameraDescriptionResult {
        let (context, provider) = try cameraProvider(using: access)
        let description = try await provider.describeCamera(for: context)
        try Task.checkCancellation()
        return CameraDescriptionResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            description: description
        )
    }

    func setCameraSource(
        _ selection: CameraSourceSelection,
        using access: DeviceSessionAccess
    ) async throws -> CameraMutationResult {
        let (context, provider) = try cameraProvider(using: access)
        let payload = try await provider.setCameraSource(selection, for: context)
        return try cameraMutationResult(payload, context: context)
    }

    func clearCamera(using access: DeviceSessionAccess) async throws -> CameraMutationResult {
        let (context, provider) = try cameraProvider(using: access)
        let payload = try await provider.clearCamera(for: context)
        return try cameraMutationResult(payload, context: context)
    }

    /// Cleanup clear (daemon shutdown, Session retiring): off, with the person's choice kept.
    func clearCameraKeepingSelection(
        using access: DeviceSessionAccess
    ) async throws -> CameraMutationResult {
        let (context, provider) = try cameraProvider(using: access)
        let payload = try await provider.clearCameraKeepingSelection(for: context)
        return try cameraMutationResult(payload, context: context)
    }

    func cameraRuntimeHealth(
        using access: DeviceSessionAccess
    ) async throws -> CameraRuntimeHealthResult {
        let (context, provider) = try cameraProvider(using: access)
        let payload = try await provider.cameraRuntimeHealth(for: context)
        try Task.checkCancellation()
        return CameraRuntimeHealthResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            healthy: payload.healthy,
            runtime: payload.runtime
        )
    }

    func restartCameraRuntime(
        using access: DeviceSessionAccess
    ) async throws -> CameraMutationResult {
        let (context, provider) = try cameraProvider(using: access)
        let payload = try await provider.restartCameraRuntime(for: context)
        return try cameraMutationResult(payload, context: context)
    }

    func releaseCameraRuntime(
        using access: DeviceSessionAccess
    ) async throws -> CameraMutationResult {
        let (context, provider) = try cameraProvider(using: access)
        let payload = try await provider.releaseCameraRuntime(for: context)
        return try cameraMutationResult(payload, context: context)
    }

    func confirmCameraActive(
        using access: DeviceSessionAccess
    ) async throws -> CameraActivationConfirmationResult {
        let (context, provider) = try cameraProvider(using: access)
        let payload = try await provider.confirmCameraActive(for: context)
        try Task.checkCancellation()
        return CameraActivationConfirmationResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            confirmed: payload.confirmed,
            runtime: payload.runtime
        )
    }

    func cameraPreview(
        _ request: CameraPreviewRequest,
        using access: DeviceSessionAccess
    ) async throws -> CameraPreviewResult {
        let (context, provider) = try cameraProvider(using: access)
        let payload = try await provider.cameraPreview(request, for: context)
        try Task.checkCancellation()
        return CameraPreviewResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            frame: payload.frame
        )
    }

    func readCameraCodes(
        using access: DeviceSessionAccess
    ) async throws -> CameraCodesResult {
        let (context, provider) = try cameraProvider(using: access)
        let payload = try await provider.readCameraCodes(for: context)
        try Task.checkCancellation()
        return CameraCodesResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            codes: payload.codes
        )
    }

    private func cameraProvider(
        using access: DeviceSessionAccess
    ) throws -> (ToolSessionContext, any CameraToolProvider) {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let base = try provider(for: context)
        guard let camera = base as? any CameraToolProvider else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Tool provider does not implement Camera.",
                details: [
                    .init(key: "providerId", value: base.providerID),
                    .init(key: "capability", value: ToolCapabilityID.camera.rawValue),
                ]
            )
        }
        return (context, camera)
    }

    private func cameraMutationResult(
        _ payload: CameraMutationPayload,
        context: ToolSessionContext
    ) throws -> CameraMutationResult {
        try Task.checkCancellation()
        return CameraMutationResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            report: payload.report
        )
    }
}
