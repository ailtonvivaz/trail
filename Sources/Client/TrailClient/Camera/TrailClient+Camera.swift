public extension TrailClient {
    func describeCamera(deviceID: String) async throws -> CameraDescriptionResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.describeCamera(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    func setCameraSource(
        deviceID: String,
        selection: CameraSourceSelection
    ) async throws -> CameraMutationResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.setCameraSource(
                deviceID: deviceID,
                selection: selection,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    func clearCamera(deviceID: String) async throws -> CameraMutationResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.clearCamera(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    func cameraRuntimeHealth(deviceID: String) async throws -> CameraRuntimeHealthResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.cameraRuntimeHealth(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    func restartCameraRuntime(deviceID: String) async throws -> CameraMutationResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.restartCameraRuntime(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    func releaseCameraRuntime(deviceID: String) async throws -> CameraMutationResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.releaseCameraRuntime(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    func confirmCameraActive(deviceID: String) async throws
        -> CameraActivationConfirmationResult
    {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.confirmCameraActive(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    func captureCameraPreview(
        deviceID: String,
        maxWidth: Int? = nil,
        format: CameraPreviewFormat = .png
    ) async throws -> CameraPreviewResult {
        try validateOperationIdentity(deviceID: deviceID)
        let request = try CameraPreviewRequest(maxWidth: maxWidth, format: format)
        return try await withEnsuredHostWire { wire in
            try await wire.captureCameraPreview(
                deviceID: deviceID,
                request: request,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    func readCameraCodes(deviceID: String) async throws -> CameraCodesResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.readCameraCodes(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }
}

extension TrailClientWire {
    func describeCamera(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> CameraDescriptionResult { throw cameraUnavailable() }

    func setCameraSource(
        deviceID: String,
        selection: CameraSourceSelection,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> CameraMutationResult { throw cameraUnavailable() }

    func clearCamera(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> CameraMutationResult { throw cameraUnavailable() }

    func cameraRuntimeHealth(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> CameraRuntimeHealthResult { throw cameraUnavailable() }

    func restartCameraRuntime(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> CameraMutationResult { throw cameraUnavailable() }

    func releaseCameraRuntime(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> CameraMutationResult { throw cameraUnavailable() }

    func confirmCameraActive(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> CameraActivationConfirmationResult { throw cameraUnavailable() }

    func captureCameraPreview(
        deviceID: String,
        request: CameraPreviewRequest,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> CameraPreviewResult { throw cameraUnavailable() }

    func readCameraCodes(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> CameraCodesResult { throw cameraUnavailable() }

    private func cameraUnavailable() -> TrailClientError {
        TrailClientError(code: .capabilityUnavailable, message: "Camera is unavailable.")
    }
}
