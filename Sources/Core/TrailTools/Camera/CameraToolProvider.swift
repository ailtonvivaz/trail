import TrailRuntime

public protocol CameraToolProvider: ToolProvider {
    func listHostCameras(
        for context: ToolSessionContext
    ) async throws -> HostCameraCatalog

    func describeCamera(
        for context: ToolSessionContext
    ) async throws -> CameraCapabilityDescription

    func setCameraSource(
        _ selection: CameraSourceSelection,
        for context: ToolSessionContext
    ) async throws -> CameraMutationPayload

    func clearCamera(
        for context: ToolSessionContext
    ) async throws -> CameraMutationPayload

    /// Turns the Camera off for a cleanup the person did not ask for (daemon shutdown, a Session
    /// retiring), keeping their chosen source so a later daemon can restore it. A platform that
    /// keeps no choice of its own clears as usual.
    func clearCameraKeepingSelection(
        for context: ToolSessionContext
    ) async throws -> CameraMutationPayload

    func cameraRuntimeHealth(
        for context: ToolSessionContext
    ) async throws -> CameraRuntimeHealthPayload

    func restartCameraRuntime(
        for context: ToolSessionContext
    ) async throws -> CameraMutationPayload

    func releaseCameraRuntime(
        for context: ToolSessionContext
    ) async throws -> CameraMutationPayload

    func confirmCameraActive(
        for context: ToolSessionContext
    ) async throws -> CameraActivationConfirmationPayload

    func cameraPreview(
        _ request: CameraPreviewRequest,
        for context: ToolSessionContext
    ) async throws -> CameraPreviewPayload

    func readCameraCodes(
        for context: ToolSessionContext
    ) async throws -> CameraCodesPayload
}

public extension CameraToolProvider {
    func listHostCameras(
        for _: ToolSessionContext
    ) async throws -> HostCameraCatalog {
        throw TrailError(
            code: .capabilityUnavailable,
            message: "The Camera provider does not expose a host Camera catalog.",
            details: [
                .init(key: "providerId", value: providerID),
                .init(key: "operation", value: "host-cameras"),
            ],
        )
    }
}

public extension CameraToolProvider {
    func clearCameraKeepingSelection(
        for context: ToolSessionContext
    ) async throws -> CameraMutationPayload {
        try await clearCamera(for: context)
    }
}
