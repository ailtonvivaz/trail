import Synchronization
import TrailAndroidEmulator
import TrailRuntime
import TrailTools

extension AndroidEmulatorToolsProvider: CameraToolProvider {
    package func listHostCameras(
        for context: ToolSessionContext,
    ) async throws -> HostCameraCatalog {
        let instance = try await requireCameraContext(context)
        let description = try await cameraRegistry.describe(context: context)
        try Task.checkCancellation()
        let cameras = try await cameraRegistry.hostCameras(context: context)
        try Task.checkCancellation()
        try await confirmInstance(instance, for: context)

        let selectedSource = description.runtime.activeSource ?? description.runtime.pendingSource
        let inventory = hostCameraInventory?.entries() ?? []
        let devices = try cameras.enumerated().map { index, camera in
            let selected: Bool? = if selectedSource?.kind != .webcam {
                false
            } else if let selectedID = selectedSource?.webcamID {
                camera.id == selectedID
            } else {
                nil
            }
            // The Emulator names a camera; the host inventory knows what it is.
            let kind = inventory.first { $0.uniqueID == camera.id }?.kind ?? .unknown
            return try HostCameraDevice(
                id: camera.id,
                name: camera.name,
                kind: kind,
                supported: true,
                selected: selected,
                isDefault: index == 0,
                diagnostics: []
            )
        }
        return try HostCameraCatalog(
            authorization: hostCameraInventory?.authorization() ?? .notApplicable,
            devices: devices,
            diagnostics: []
        )
    }

    package func describeCamera(
        for context: ToolSessionContext,
    ) async throws -> CameraCapabilityDescription {
        let instance = try await requireCameraContext(context)
        let description = try await cameraRegistry.describe(context: context)
        try await confirmInstance(instance, for: context)
        guard let grantDiagnostic = hostCameraGrantDiagnostic(for: description.runtime) else {
            return description
        }
        return CameraCapabilityDescription(
            supportedSources: description.supportedSources,
            requiresColdBoot: description.requiresColdBoot,
            fitSources: description.fitSources,
            mirrorSources: description.mirrorSources,
            coldBootPolicy: description.coldBootPolicy,
            coldBootHint: description.coldBootHint,
            appliesOn: description.appliesOn,
            surfaces: description.surfaces,
            previewOrigin: description.previewOrigin,
            frame: description.frame,
            runtime: description.runtime,
            warnings: description.warnings + [grantDiagnostic],
        )
    }

    package func setCameraSource(
        _ selection: CameraSourceSelection,
        for context: ToolSessionContext,
    ) async throws -> CameraMutationPayload {
        let instance = try await requireCameraContext(context)
        if selection.source.kind == .webcam {
            try await requireHostCameraGrant(context: context)
        }
        let mutation = try await cameraRegistry.setSource(selection, context: context)
        try await confirmInstance(instance, for: context)
        return mutation
    }

    package func clearCamera(
        for context: ToolSessionContext,
    ) async throws -> CameraMutationPayload {
        let instance = try await requireCameraContext(context)
        let mutation = try await cameraRegistry.clear(context: context)
        try await confirmInstance(instance, for: context)
        return mutation
    }

    package func cameraRuntimeHealth(
        for context: ToolSessionContext,
    ) async throws -> CameraRuntimeHealthPayload {
        let instance = try await requireCameraContext(context)
        let health = try await cameraRegistry.health(context: context)
        try await confirmInstance(instance, for: context)
        // A webcam without Trail's grant boots and opens, yet the guest never gets a frame.
        guard hostCameraGrantDiagnostic(for: health.runtime) != nil else { return health }
        return CameraRuntimeHealthPayload(healthy: false, runtime: health.runtime)
    }

    package func restartCameraRuntime(
        for context: ToolSessionContext,
    ) async throws -> CameraMutationPayload {
        let instance = try await requireCameraContext(context)
        let mutation = try await cameraRegistry.restart(context: context)
        try await confirmInstance(instance, for: context)
        return mutation
    }

    package func releaseCameraRuntime(
        for context: ToolSessionContext,
    ) async throws -> CameraMutationPayload {
        let instance = try await requireCameraContext(context)
        let mutation = try await cameraRegistry.release(context: context)
        try await confirmInstance(instance, for: context)
        return mutation
    }

    package func confirmCameraActive(
        for context: ToolSessionContext,
    ) async throws -> CameraActivationConfirmationPayload {
        let instance = try await requireCameraContext(context)
        let confirmation = try await cameraRegistry.confirm(context: context)
        try await confirmInstance(instance, for: context)
        return confirmation
    }

    package func cameraPreview(
        _ request: CameraPreviewRequest,
        for context: ToolSessionContext,
    ) async throws -> CameraPreviewPayload {
        let instance = try await requireCameraContext(context)
        let preview = try await cameraRegistry.preview(request, context: context)
        try await confirmInstance(instance, for: context)
        return preview
    }

    package func readCameraCodes(
        for context: ToolSessionContext,
    ) async throws -> CameraCodesPayload {
        _ = try await requireCameraContext(context)
        throw cameraUnavailable(operation: "codes", reason: "host_decoder_unavailable")
    }

    var cameraCapabilities: ToolCapabilityAvailability {
        if let hostToolDiagnostic {
            let operations = Self.cameraOperationIDs.map { operation in
                ToolOperationAvailability(
                    id: operation,
                    status: .unavailable,
                    diagnostic: cameraUnavailableDiagnostic(
                        operation: operation,
                        fallback: hostToolDiagnostic,
                    ),
                )
            }
            return ToolCapabilityAvailability(
                id: .camera,
                status: .unavailable,
                operations: operations,
                diagnostic: cameraUnavailableDiagnostic(
                    operation: nil,
                    fallback: hostToolDiagnostic,
                ),
            )
        }

        let unavailable = Set(["codes"])
        return ToolCapabilityAvailability(
            id: .camera,
            status: .degraded,
            operations: Self.cameraOperationIDs.map { operation in
                switch operation {
                case "clear":
                    return ToolOperationAvailability(
                        id: operation,
                        status: .degraded,
                        diagnostic: SafeDiagnostic(
                            code: "android_camera_clear_cold_boot_conditional",
                            message:
                            "Clear applies immediately when Trail started the Emulator; otherwise on its next Trail boot.",
                            fields: [.init(key: "providerId", value: providerID)],
                        ),
                    )
                case "set":
                    return ToolOperationAvailability(
                        id: operation,
                        status: .degraded,
                        diagnostic: SafeDiagnostic(
                            code: "android_camera_set_cold_boot_conditional",
                            message:
                            "Every source applies immediately when Trail started the Emulator; "
                                + "otherwise on its next Trail boot.",
                            fields: [.init(key: "providerId", value: providerID)],
                        ),
                    )
                case "preview":
                    return ToolOperationAvailability(
                        id: operation,
                        status: .degraded,
                        diagnostic: SafeDiagnostic(
                            code: "android_camera_preview_format_limited",
                            message: "Android Camera preview supports PNG output only.",
                            fields: [
                                .init(key: "providerId", value: providerID),
                                .init(key: "supportedFormat", value: CameraPreviewFormat.png.rawValue),
                            ],
                        ),
                    )
                case "confirm":
                    return ToolOperationAvailability(
                        id: operation,
                        status: .degraded,
                        diagnostic: SafeDiagnostic(
                            code: "android_camera_confirmation_boot_mode_only",
                            message: "Android Camera confirmation verifies boot mode and source selection only.",
                            fields: [.init(key: "providerId", value: providerID)],
                        ),
                    )
                case "health":
                    return ToolOperationAvailability(
                        id: operation,
                        status: .degraded,
                        diagnostic: SafeDiagnostic(
                            code: "android_camera_health_state_only",
                            message:
                            "Android Camera health reports the source state machine without a host producer.",
                            fields: [.init(key: "providerId", value: providerID)],
                        ),
                    )
                case "restart":
                    return ToolOperationAvailability(
                        id: operation,
                        status: .degraded,
                        diagnostic: SafeDiagnostic(
                            code: "android_camera_restart_reloads_scene",
                            message:
                            "Android Camera restart reloads the Emulator scene; an Emulator Trail did not "
                                + "start needs the user-approved device restart.",
                            fields: [.init(key: "providerId", value: providerID)],
                        ),
                    )
                default:
                    break
                }
                guard unavailable.contains(operation) else {
                    return ToolOperationAvailability(id: operation, status: .ready)
                }
                return ToolOperationAvailability(
                    id: operation,
                    status: .unavailable,
                    diagnostic: cameraUnavailableDiagnostic(
                        operation: operation,
                        fallback: nil,
                    ),
                )
            },
            diagnostic: SafeDiagnostic(
                code: "android_camera_partially_available",
                message:
                "Android Camera injection is available without host code decoding or implicit Emulator reboot.",
                fields: [.init(key: "providerId", value: providerID)],
            ),
        )
    }

    private func requireCameraContext(
        _ context: ToolSessionContext,
    ) async throws -> AndroidEmulatorRunningInstance {
        try validate(context)
        guard tools != nil else {
            throw cameraUnavailable(operation: "camera", reason: "host_tools_unavailable")
        }
        _ = try await context.access.ping()
        return try await requireInstance(for: context)
    }

    private func cameraUnavailable(operation: String, reason: String) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "The Android Camera operation is unavailable.",
            details: [
                .init(key: "providerId", value: providerID),
                .init(key: "operation", value: operation),
                .init(key: "reason", value: reason),
            ],
        )
    }

    private func cameraUnavailableDiagnostic(
        operation: String?,
        fallback: SafeDiagnostic?,
    ) -> SafeDiagnostic {
        var fields = [
            DiagnosticField(key: "providerId", value: providerID),
            DiagnosticField(key: "capability", value: ToolCapabilityID.camera.rawValue),
        ]
        if let operation { fields.append(.init(key: "operation", value: operation)) }
        if let fallback { fields.append(.init(key: "cause", value: fallback.code)) }
        let reason: String = switch operation {
        case "codes": "host_decoder_unavailable"
        default: fallback?.code ?? "operation_unavailable"
        }
        fields.append(.init(key: "reason", value: reason))
        return SafeDiagnostic(
            code: "android_camera_operation_unavailable",
            message: "The Android Camera operation is unavailable.",
            fields: fields,
        )
    }

    private static let cameraOperationIDs = [
        "clear", "codes", "confirm", "describe", "health", "host-cameras", "preview", "release",
        "restart", "set",
    ]
}

extension AndroidEmulatorToolsProvider {
    /// How long a webcam choice waits for an undecided macOS camera prompt before answering.
    static let promptGraceNanoseconds: UInt64 = 3_000_000_000

    /// The grant if the user decides within `nanoseconds`, `.notDetermined` otherwise. The request
    /// keeps running (its prompt stays on screen) after this returns.
    private static func firstAnswer(
        _ inventory: any HostCameraInventory,
        within nanoseconds: UInt64
    ) async -> HostCameraAuthorizationState {
        let answer = AndroidCameraFirstAnswer()
        return await withCheckedContinuation { continuation in
            answer.install(continuation)
            Task { answer.resume(with: await inventory.requestAuthorizationIfNeeded()) }
            Task {
                do {
                    try await Task.sleep(nanoseconds: nanoseconds)
                } catch {
                    // Unreachable: this task is never cancelled; answer anyway.
                }
                answer.resume(with: .notDetermined)
            }
        }
    }

    /// Why a webcam source shows no frame: the Emulator opens the Mac camera as a child of Trail,
    /// and without Trail's grant the guest camera stays black while every state reads active.
    func hostCameraGrantDiagnostic(for runtime: CameraRuntimeSnapshot) -> SafeDiagnostic? {
        let source = runtime.activeSource ?? runtime.pendingSource
        guard source?.kind == .webcam, let hostCameraInventory else { return nil }
        let state = hostCameraInventory.authorization()
        switch state {
        case .authorized, .notApplicable:
            return nil
        case .denied, .restricted, .notDetermined:
            let reason = state == .notDetermined ? "not_determined" : state.rawValue
            return SafeDiagnostic(
                code: "android_camera_host_authorization_\(reason)",
                message: "Trail has no access to the Mac camera (\(state.rawValue)), so the webcam sends no "
                    + "frame. Allow it in System Settings, Privacy & Security, Camera.",
                fields: [
                    .init(key: "capability", value: ToolCapabilityID.camera.rawValue),
                    .init(key: "source", value: CameraSourceKind.webcam.rawValue),
                    .init(key: "authorization", value: state.rawValue),
                ]
            )
        }
    }

    /// The Emulator captures the Mac camera as a child of Trail, so a webcam source needs Trail's
    /// camera grant. The prompt appears while the source is chosen, never during discovery, and
    /// a refused grant fails here instead of switching the Emulator to a black camera.
    ///
    /// The macOS prompt waits for the user for as long as it takes, and the Camera mutation holds
    /// the device meanwhile (every other Camera call reads `claim_conflict`). So an undecided
    /// grant is asked for in the background and this call answers at once; the user chooses the
    /// webcam again after answering. A grant decided within `promptGrace` goes straight on.
    func requireHostCameraGrant(context: ToolSessionContext) async throws {
        guard let hostCameraInventory else { return }
        var state = hostCameraInventory.authorization()
        if state == .notDetermined {
            state = await Self.firstAnswer(
                hostCameraInventory,
                within: Self.promptGraceNanoseconds
            )
        }
        switch state {
        case .authorized, .notApplicable:
            return
        case .notDetermined:
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Trail is asking macOS for access to the Mac camera. Answer the prompt, "
                    + "then choose the webcam again.",
                retryable: true,
                details: [
                    .init(key: "operation", value: "set"),
                    .init(key: "source", value: CameraSourceKind.webcam.rawValue),
                    .init(key: "authorization", value: state.rawValue),
                    .init(key: "reason", value: "host_camera_authorization_prompted"),
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                ]
            )
        case .denied, .restricted:
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Trail has no access to the Mac camera (\(state.rawValue)). "
                    + "Allow it in System Settings, Privacy & Security, Camera.",
                details: [
                    .init(key: "operation", value: "set"),
                    .init(key: "source", value: CameraSourceKind.webcam.rawValue),
                    .init(key: "authorization", value: state.rawValue),
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                ]
            )
        }
    }
}

/// Resumes a continuation once, with whichever answer comes first.
private final class AndroidCameraFirstAnswer: Sendable {
    private let state = Mutex<(continuation: CheckedContinuation<HostCameraAuthorizationState, Never>?, done: Bool)>(
        (nil, false)
    )

    func install(_ continuation: CheckedContinuation<HostCameraAuthorizationState, Never>) {
        state.withLock { $0.continuation = continuation }
    }

    func resume(with value: HostCameraAuthorizationState) {
        let continuation = state.withLock { current -> CheckedContinuation<HostCameraAuthorizationState, Never>? in
            guard !current.done else { return nil }
            current.done = true
            defer { current.continuation = nil }
            return current.continuation
        }
        continuation?.resume(returning: value)
    }
}
