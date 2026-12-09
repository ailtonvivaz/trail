import Foundation
import TrailLogging
import TrailIOSSimulator
import TrailRuntime
import TrailTools

public typealias IOSSimulatorCameraRuntimeFactory = @Sendable (DeviceID) -> IOSSimulatorCameraRuntime

struct IOSHostCameraCatalogSnapshot: Sendable {
    let authorization: CameraHostAuthorization
    let devices: [CameraHostDevice]
    let defaultDeviceID: String?
}

protocol IOSHostCameraCatalogListing: Sendable {
    func snapshot() async throws -> IOSHostCameraCatalogSnapshot
}

private struct SystemIOSHostCameraCatalog: IOSHostCameraCatalogListing {
    func snapshot() async throws -> IOSHostCameraCatalogSnapshot {
        try Task.checkCancellation()
        let authorization = CameraHostCatalog.authorization()
        let devices = authorization == .authorized ? CameraHostCatalog.devices() : []
        let defaultDeviceID = authorization == .authorized
            ? CameraHostCatalog.defaultDeviceID()
            : nil
        try Task.checkCancellation()
        return IOSHostCameraCatalogSnapshot(
            authorization: authorization,
            devices: devices,
            defaultDeviceID: defaultDeviceID
        )
    }
}

extension IOSSimulatorToolsProvider: CameraToolProvider {
    public func listHostCameras(
        for context: ToolSessionContext
    ) async throws -> HostCameraCatalog {
        try await listHostCameras(for: context, catalog: SystemIOSHostCameraCatalog())
    }

    func listHostCameras(
        for context: ToolSessionContext,
        catalog: any IOSHostCameraCatalogListing
    ) async throws -> HostCameraCatalog {
        try requireCameraContext(context)
        try Task.checkCancellation()
        let runtime = try await cameraRegistry.snapshot(
            context: context,
            configuration: configuration,
            hooks: hooksCoordinator
        )
        let snapshot = try await catalog.snapshot()
        try Task.checkCancellation()
        return try Self.hostCameraCatalog(snapshot: snapshot, runtime: runtime)
    }

    public func describeCamera(
        for context: ToolSessionContext
    ) async throws -> CameraCapabilityDescription {
        try requireCameraContext(context)
        let runtime = try await cameraRegistry.snapshot(
            context: context,
            configuration: configuration,
            hooks: hooksCoordinator
        )
        let hookAvailable = await hooksCoordinator.hookBinaryIsAvailable()
        let hostCatalog = try Self.hostCameraCatalog(
            snapshot: try await SystemIOSHostCameraCatalog().snapshot(),
            runtime: runtime
        )
        let geometry = try await IOSSimulatorCameraProviderRegistry.cameraGeometry(
            context: context
        )

        // Webcam is always listed (spec): choosing it is where the person sees the Mac's grant
        // (not asked yet, denied, restricted) or a missing camera and the action that fixes it.
        // Hiding it until everything is ready made the grant unreachable or, once denied, made the
        // source vanish. Whether it can run is the host catalog's answer, not the menu's.
        let supportedSources: [CameraSourceKind] = [.image, .video, .webcam]
        var warnings = hostCatalog.diagnostics
        if !hookAvailable {
            warnings.append(Self.cameraUnavailableDiagnostic(operation: nil))
        }

        return CameraCapabilityDescription(
            supportedSources: supportedSources,
            requiresColdBoot: [],
            coldBootPolicy: .unsupported,
            appliesOn: .immediate,
            surfaces: Self.cameraSurfaces,
            previewOrigin: .injectedSource,
            frame: CameraFrameGeometry(
                width: geometry.width,
                height: geometry.height,
                safeArea: CameraFrameRect(
                    x: geometry.safeArea.x,
                    y: geometry.safeArea.y,
                    width: geometry.safeArea.width,
                    height: geometry.safeArea.height
                ),
                source: .trailCanonical
            ),
            runtime: runtime,
            warnings: warnings
        )
    }

    public func setCameraSource(
        _ selection: CameraSourceSelection,
        for context: ToolSessionContext
    ) async throws -> CameraMutationPayload {
        try requireCameraContext(context)
        return try await cameraRegistry.setSource(
            selection,
            context: context,
            configuration: configuration,
            hooks: hooksCoordinator
        )
    }

    public func clearCamera(
        for context: ToolSessionContext
    ) async throws -> CameraMutationPayload {
        try requireCameraContext(context)
        return try await cameraRegistry.clear(
            context: context,
            configuration: configuration,
            hooks: hooksCoordinator
        )
    }

    public func clearCameraKeepingSelection(
        for context: ToolSessionContext
    ) async throws -> CameraMutationPayload {
        try requireCameraContext(context)
        return try await cameraRegistry.clear(
            context: context,
            configuration: configuration,
            hooks: hooksCoordinator,
            keepingSelection: true
        )
    }

    public func cameraRuntimeHealth(
        for context: ToolSessionContext
    ) async throws -> CameraRuntimeHealthPayload {
        try requireCameraContext(context)
        return try await cameraRegistry.health(
            context: context,
            configuration: configuration,
            hooks: hooksCoordinator
        )
    }

    public func restartCameraRuntime(
        for context: ToolSessionContext
    ) async throws -> CameraMutationPayload {
        try requireCameraContext(context)
        return try await cameraRegistry.restart(context: context)
    }

    public func releaseCameraRuntime(
        for context: ToolSessionContext
    ) async throws -> CameraMutationPayload {
        try requireCameraContext(context)
        return try await cameraRegistry.release(context: context)
    }

    public func confirmCameraActive(
        for context: ToolSessionContext
    ) async throws -> CameraActivationConfirmationPayload {
        try requireCameraContext(context)
        return try await cameraRegistry.confirm(
            context: context,
            configuration: configuration,
            hooks: hooksCoordinator
        )
    }

    public func cameraPreview(
        _ request: CameraPreviewRequest,
        for context: ToolSessionContext
    ) async throws -> CameraPreviewPayload {
        try requireCameraContext(context)
        return try await cameraRegistry.preview(request, context: context)
    }

    public func readCameraCodes(
        for context: ToolSessionContext
    ) async throws -> CameraCodesPayload {
        try requireCameraContext(context)
        return try await cameraRegistry.readCodes(context: context)
    }

    private func requireCameraContext(_ context: ToolSessionContext) throws {
        guard context.deviceID.namespace == namespace else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Camera hooks require an iOS Simulator Session.",
                details: [.init(key: "deviceId", value: context.deviceID.rawValue)]
            )
        }
    }

    static func cameraUnavailableDiagnostic(operation: String?) -> SafeDiagnostic {
        var fields = [
            DiagnosticField(key: "providerId", value: "ios-simulator-tools"),
            DiagnosticField(key: "capability", value: ToolCapabilityID.camera.rawValue),
        ]
        if let operation {
            fields.append(.init(key: "operation", value: operation))
        }
        return SafeDiagnostic(
            code: "ios_simulator_hooks_binary_unavailable",
            message: "The iOS hooks binary is not installed in the Trail cache.",
            fields: fields
        )
    }

    private static let cameraSurfaces: [CameraSurfaceCoverage] = [
        .init(id: "preview", supported: true),
        .init(id: "photo", supported: true),
        .init(
            id: "frames",
            supported: true,
            note: "BGRA frames are delivered to the capture delegate at the producer frame rate."
        ),
        .init(
            id: "metadata",
            supported: true,
            note: "The injected metadata reader supports QR codes through CoreImage."
        ),
        .init(
            id: "picker",
            supported: false,
            note: "UIImagePickerController is outside the current Camera surface."
        ),
        .init(
            id: "movieFile",
            supported: false,
            note: "AVCaptureMovieFileOutput recording is outside the current Camera surface."
        ),
        .init(
            id: "mirroring",
            supported: false,
            note: "Trail preserves source pixels and does not opt into host Camera mirroring."
        ),
        .init(
            id: "backgroundRemoval",
            supported: false,
            note: "AVFoundation background replacement and removal effects are not applied."
        ),
        .init(
            id: "systemFrames",
            supported: false,
            note: "System Camera UI frames are outside the injected AVFoundation surface."
        ),
    ]

    private static func webcamDiagnostic(
        authorization: CameraHostAuthorization
    ) -> SafeDiagnostic {
        let code: String
        let message: String
        switch authorization {
        case .authorized:
            code = "ios_camera_host_device_unavailable"
            message = "No host camera is currently available."
        case .notDetermined:
            code = "ios_camera_host_authorization_not_determined"
            message = "Host Camera access has not been requested yet."
        case .denied:
            code = "ios_camera_host_authorization_denied"
            message = "Host Camera access was denied."
        case .restricted:
            code = "ios_camera_host_authorization_restricted"
            message = "Host Camera access is restricted."
        }
        return SafeDiagnostic(
            code: code,
            message: message,
            fields: [
                .init(key: "providerId", value: "ios-simulator-tools"),
                .init(key: "capability", value: ToolCapabilityID.camera.rawValue),
                .init(key: "source", value: CameraSourceKind.webcam.rawValue),
            ]
        )
    }

    private static func hostCameraCatalog(
        snapshot: IOSHostCameraCatalogSnapshot,
        runtime: CameraRuntimeSnapshot
    ) throws -> HostCameraCatalog {
        let authorization = hostAuthorization(snapshot.authorization)
        let authorizationDiagnostic = snapshot.authorization == .authorized
            ? nil
            : webcamDiagnostic(authorization: snapshot.authorization)
        let selectedSource = runtime.activeSource ?? runtime.pendingSource
        let devices = try snapshot.devices.map { device in
            let selected: Bool? = if selectedSource?.kind != .webcam {
                false
            } else if let selectedID = selectedSource?.webcamID {
                selectedID == device.id
            } else if let defaultDeviceID = snapshot.defaultDeviceID {
                defaultDeviceID == device.id
            } else {
                nil
            }
            return try HostCameraDevice(
                id: device.id,
                name: device.name,
                kind: hostCameraKind(device.kind),
                supported: snapshot.authorization == .authorized,
                selected: selected,
                isDefault: snapshot.defaultDeviceID.map { $0 == device.id },
                diagnostics: authorizationDiagnostic.map { [$0] } ?? []
            )
        }
        let diagnostics: [SafeDiagnostic]
        if let authorizationDiagnostic {
            diagnostics = [authorizationDiagnostic]
        } else if devices.isEmpty {
            diagnostics = [webcamDiagnostic(authorization: .authorized)]
        } else {
            diagnostics = []
        }
        return try HostCameraCatalog(
            authorization: authorization,
            devices: devices,
            diagnostics: diagnostics
        )
    }

    private static func hostAuthorization(
        _ authorization: CameraHostAuthorization
    ) -> HostCameraAuthorizationState {
        SystemHostCameraInventory.state(authorization)
    }

    private static func hostCameraKind(_ kind: CameraHostDevice.Kind) -> HostCameraKind {
        SystemHostCameraInventory.kind(kind)
    }
}

extension IOSSimulatorToolsProvider: CameraHealthChangeObserving {
    /// The device's host-side producer health each time it changes on its own (the Mac camera
    /// unplugged or taken by another app, a capture that failed or stopped, a video that can no
    /// longer be read). Each element is a health read without the guest hook probe: it never
    /// touches the device, and waits only for a provider Camera transaction already running.
    public func cameraHealthChanges(
        for context: ToolSessionContext
    ) async throws -> AsyncStream<CameraRuntimeHealthPayload> {
        try requireCameraContext(context)
        let registry = cameraRegistry
        let hooks = hooksCoordinator
        let deviceID = context.deviceID
        let signals = await registry.producerHealthSignals(for: deviceID)
        let (payloads, continuation) = AsyncStream<CameraRuntimeHealthPayload>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        let relay = Task {
            for await _ in signals {
                do {
                    let payload = try await registry.producerHealth(deviceID: deviceID, hooks: hooks)
                    continuation.yield(payload)
                } catch is CancellationError {
                    break
                } catch {
                    // The next signal reads again; one failed read must not end the observation.
                    Self.cameraHealthLogger.debug(
                        "Camera producer health read failed for \(deviceID.rawValue, privacy: .id): \(error: error)"
                    )
                }
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in relay.cancel() }
        return payloads
    }

    private static let cameraHealthLogger = TrailLogger(.ios, "camera-health")
}

actor IOSSimulatorCameraProviderRegistry {
    private struct Entry: Sendable {
        let runtime: IOSSimulatorCameraRuntime
        var owner: HookOwnerIdentity?
        var applicationID: String?
        var processID: Int?
        var captureState: CameraAppCaptureState?
        var hookConfigured = false
        /// The Session that last started this runtime's producer (`setSource`, `restart`).
        var runtimeOwner: HookOwnerIdentity?
        /// Sessions whose producer a later Session replaced: a release they still send is stale,
        /// since it would stop the newer Session's producer (a lease released late, after its
        /// device stopped or rebooted).
        var supersededRuntimeOwners: [HookOwnerIdentity] = []

        mutating func claimRuntime(for owner: HookOwnerIdentity) {
            if let current = runtimeOwner, current != owner,
               !supersededRuntimeOwners.contains(current)
            {
                supersededRuntimeOwners.append(current)
                if supersededRuntimeOwners.count > Self.supersededRuntimeOwnerLimit {
                    supersededRuntimeOwners.removeFirst(
                        supersededRuntimeOwners.count - Self.supersededRuntimeOwnerLimit
                    )
                }
            }
            supersededRuntimeOwners.removeAll { $0 == owner }
            runtimeOwner = owner
        }

        private static let supersededRuntimeOwnerLimit = 16
    }

    private struct ExitWatch {
        let processID: Int
        let handle: any IOSCameraProcessExitWatch
    }

    private struct DirectoryWatch {
        let directory: URL
        let handle: any IOSCameraDirectoryWatch
    }

    private var entries: [DeviceID: Entry] = [:]
    private var transactions: Set<DeviceID> = []
    private var waiters: [DeviceID: [CheckedContinuation<Void, Never>]] = [:]
    /// Devices whose saved selection this daemon already tried to restore: the saved choice is
    /// read once per device, so a source that cannot start (webcam unplugged) is not retried on
    /// every read. A new choice or a clear is an intent of its own and also counts as attempted.
    private var restoreAttempted: Set<DeviceID> = []
    /// One exit watch per device, on the app process the hook handshake proved.
    private var exitWatches: [DeviceID: ExitWatch] = [:]
    /// One kqueue directory watch per device hooks directory, waking on handshake and capture-state writes.
    private var directoryWatches: [DeviceID: DirectoryWatch] = [:]
    private let makeRuntime: IOSSimulatorCameraRuntimeFactory
    private let selections: IOSSimulatorCameraSelectionStore?
    private let processExit: any IOSCameraProcessExitWatching
    private let directoryWatcher: any IOSCameraDirectoryWatching
    private let logger = TrailLogger(.ios, "camera")

    /// `selections` nil keeps the choice in memory only (no saved selection to restore).
    init(
        makeRuntime: @escaping IOSSimulatorCameraRuntimeFactory,
        selections: IOSSimulatorCameraSelectionStore? = nil,
        processExit: any IOSCameraProcessExitWatching = DispatchCameraProcessExitWatcher(),
        directoryWatcher: any IOSCameraDirectoryWatching = DispatchCameraDirectoryWatcher()
    ) {
        self.makeRuntime = makeRuntime
        self.selections = selections
        self.processExit = processExit
        self.directoryWatcher = directoryWatcher
    }

    func snapshot(
        context: ToolSessionContext,
        configuration: IOSSimulatorConfiguration,
        hooks: IOSSimulatorHooksCoordinator
    ) async throws -> CameraRuntimeSnapshot {
        let deviceID = context.deviceID
        try await begin(deviceID)
        defer { end(deviceID) }
        try await restoreIfNeeded(context: context, configuration: configuration, hooks: hooks)
        guard var entry = entries[deviceID] else { return Self.offSnapshot }
        try await refreshAttachment(&entry, deviceID: deviceID, hooks: hooks)
        await syncCaptureDemand(for: entry)
        entries[deviceID] = entry
        return try await toolSnapshot(entry)
    }

    func preview(
        _ request: CameraPreviewRequest,
        context: ToolSessionContext
    ) async throws -> CameraPreviewPayload {
        let deviceID = context.deviceID
        try await begin(deviceID)
        defer { end(deviceID) }
        guard let entry = entries[deviceID] else { return CameraPreviewPayload(frame: nil) }
        let frame = try await entry.runtime.preview(request)
        try Task.checkCancellation()
        return CameraPreviewPayload(frame: frame)
    }

    func readCodes(context: ToolSessionContext) async throws -> CameraCodesPayload {
        let deviceID = context.deviceID
        try await begin(deviceID)
        defer { end(deviceID) }
        guard let entry = entries[deviceID] else { return try CameraCodesPayload(codes: nil) }
        let codes = try await entry.runtime.readCodes()
        try Task.checkCancellation()
        return try CameraCodesPayload(codes: codes)
    }

    func setSource(
        _ selection: CameraSourceSelection,
        context: ToolSessionContext,
        configuration: IOSSimulatorConfiguration,
        hooks: IOSSimulatorHooksCoordinator
    ) async throws -> CameraMutationPayload {
        let deviceID = context.deviceID
        try await begin(deviceID)
        defer { end(deviceID) }

        // A new choice replaces whatever was saved: nothing left to restore.
        restoreAttempted.insert(deviceID)
        var entry = entry(for: deviceID)
        let previous = try await toolSnapshot(entry)
        let owner = HookOwnerIdentity(
            sessionID: context.sessionID,
            generation: context.generation
        )
        entry.claimRuntime(for: owner)
        entries[deviceID] = entry
        let frameURL = Self.frameURL(configuration: configuration, deviceID: deviceID)
        let currentRuntime = await entry.runtime.health()

        if try currentRuntime.source?.toolValue == selection.source,
           currentRuntime.phase == .running || currentRuntime.phase == .standby
        {
            if entry.owner == owner,
               entry.applicationID == selection.applicationID,
               entry.hookConfigured
            {
                return CameraMutationPayload(
                    report: CameraTransactionReport(
                        operation: .setSource,
                        disposition: .unchanged,
                        previous: previous,
                        current: previous
                    )
                )
            }
            do {
                _ = try await hooks.activateCamera(
                    nativeIdentifier: deviceID.nativeIdentifier,
                    owner: owner,
                    applicationID: selection.applicationID,
                    framePath: frameURL.path
                )
                entry.owner = owner
                entry.applicationID = selection.applicationID
                entry.processID = nil
                entry.captureState = nil
                entry.hookConfigured = true
                try await refreshAttachment(&entry, deviceID: deviceID, hooks: hooks)
                await syncCaptureDemand(for: entry)
                entries[deviceID] = entry
                persist(selection, deviceID: deviceID)
                let current = try await toolSnapshot(entry)
                return CameraMutationPayload(
                    report: CameraTransactionReport(
                        operation: .setSource,
                        disposition: previous == current ? .unchanged : .committed,
                        previous: previous,
                        current: current
                    )
                )
            } catch {
                if error is CancellationError { throw error }
                return CameraMutationPayload(
                    report: CameraTransactionReport(
                        operation: .setSource,
                        disposition: .rolledBack,
                        previous: previous,
                        current: previous,
                        failure: Self.diagnostic(error, code: "ios_camera_hook_activation_failed")
                    )
                )
            }
        }

        let preparation: IOSCameraRuntimePreparation
        do {
            let geometry = try await Self.cameraGeometry(context: context)
            preparation = try await entry.runtime.prepare(
                source: selection.source,
                geometry: geometry,
                frameURL: frameURL
            )
        } catch {
            if error is CancellationError { throw error }
            return CameraMutationPayload(
                report: CameraTransactionReport(
                    operation: .setSource,
                    disposition: .rolledBack,
                    previous: previous,
                    current: previous,
                    failure: Self.diagnostic(error, code: "ios_camera_source_prepare_failed")
                )
            )
        }

        do {
            _ = try await hooks.activateCamera(
                nativeIdentifier: deviceID.nativeIdentifier,
                owner: owner,
                applicationID: selection.applicationID,
                framePath: frameURL.path
            )
        } catch {
            await entry.runtime.rollback(preparation)
            if error is CancellationError { throw error }
            return CameraMutationPayload(
                report: CameraTransactionReport(
                    operation: .setSource,
                    disposition: .rolledBack,
                    previous: previous,
                    current: previous,
                    failure: Self.diagnostic(error, code: "ios_camera_hook_activation_failed")
                )
            )
        }

        var candidateEntry = entry
        candidateEntry.owner = owner
        candidateEntry.applicationID = selection.applicationID
        candidateEntry.processID = nil
        candidateEntry.captureState = nil
        candidateEntry.hookConfigured = true
        let initialProbe = try await probeAttachment(
            candidateEntry,
            deviceID: deviceID,
            hooks: hooks,
            strict: false
        )
        let startImmediately = initialProbe?.verified == true
            && initialProbe?.captureState == .streaming

        do {
            _ = try await entry.runtime.commit(preparation, startImmediately: startImmediately)
            entry.owner = owner
            entry.applicationID = selection.applicationID
            entry.processID = initialProbe?.verified == true ? initialProbe?.processID : nil
            entry.captureState = initialProbe?.verified == true ? initialProbe?.captureState : nil
            entry.hookConfigured = true
            syncExitWatch(deviceID: deviceID, entry: entry, hooks: hooks)
            syncDirectoryWatch(deviceID: deviceID, entry: entry, hooks: hooks)
            entries[deviceID] = entry
            persist(selection, deviceID: deviceID)
            return CameraMutationPayload(
                report: CameraTransactionReport(
                    operation: .setSource,
                    disposition: .committed,
                    previous: previous,
                    current: try await toolSnapshot(entry, probe: initialProbe)
                )
            )
        } catch {
            let failure = Self.diagnostic(error, code: "ios_camera_source_commit_failed")
            let operationError = error
            do {
                try await restoreHook(
                    previous: previous,
                    currentOwner: owner,
                    frameURL: frameURL,
                    deviceID: deviceID,
                    hooks: hooks
                )
            } catch let rollbackError {
                entry.owner = owner
                entry.applicationID = selection.applicationID
                entry.processID = nil
                entry.hookConfigured = true
                entries[deviceID] = entry
                return CameraMutationPayload(
                    report: CameraTransactionReport(
                        operation: .setSource,
                        disposition: .rollbackFailed,
                        previous: previous,
                        current: try await toolSnapshot(entry),
                        failure: failure,
                        rollbackFailure: Self.diagnostic(
                            rollbackError,
                            code: "ios_camera_hook_rollback_failed"
                        )
                    )
                )
            }
            entry.owner = previous.applicationID == nil ? nil : owner
            entry.applicationID = previous.applicationID
            entry.processID = previous.processID
            entry.hookConfigured = previous.applicationID != nil
            entries[deviceID] = entry
            if operationError is CancellationError { throw operationError }
            return CameraMutationPayload(
                report: CameraTransactionReport(
                    operation: .setSource,
                    disposition: operationError.isCameraRollbackFailure
                        ? .rollbackFailed
                        : .rolledBack,
                    previous: previous,
                    current: try await toolSnapshot(entry),
                    failure: failure,
                    rollbackFailure: operationError.cameraRollbackDiagnostic
                )
            )
        }
    }

    func clear(
        context: ToolSessionContext,
        configuration: IOSSimulatorConfiguration,
        hooks: IOSSimulatorHooksCoordinator,
        keepingSelection: Bool = false
    ) async throws -> CameraMutationPayload {
        let deviceID = context.deviceID
        try await begin(deviceID)
        defer { end(deviceID) }
        // A saved source a restarted daemon has not restored yet is cleared like a live one: its
        // hook is switched off, not left configured behind an empty registry.
        try await restoreIfNeeded(context: context, configuration: configuration, hooks: hooks)
        guard var entry = entries[deviceID] else {
            if !keepingSelection { forgetSelection(deviceID: deviceID) }
            return CameraMutationPayload(
                report: CameraTransactionReport(
                    operation: .clear,
                    disposition: .unchanged,
                    previous: Self.offSnapshot,
                    current: Self.offSnapshot
                )
            )
        }

        let previous = try await toolSnapshot(entry)
        if entry.hookConfigured, let applicationID = entry.applicationID {
            let owner = HookOwnerIdentity(
                sessionID: context.sessionID,
                generation: context.generation
            )
            do {
                if entry.owner != owner {
                    _ = try await hooks.activateCamera(
                        nativeIdentifier: deviceID.nativeIdentifier,
                        owner: owner,
                        applicationID: applicationID,
                        framePath: Self.frameURL(
                            configuration: configuration,
                            deviceID: deviceID
                        ).path
                    )
                    entry.owner = owner
                    entries[deviceID] = entry
                }
                try await hooks.deactivateCamera(
                    nativeIdentifier: deviceID.nativeIdentifier,
                    owner: owner
                )
            } catch {
                if error is CancellationError { throw error }
                return CameraMutationPayload(
                    report: CameraTransactionReport(
                        operation: .clear,
                        disposition: .rolledBack,
                        previous: previous,
                        current: previous,
                        failure: Self.diagnostic(error, code: "ios_camera_hook_clear_failed")
                    )
                )
            }
        }
        _ = await entry.runtime.clear()
        entry.owner = nil
        entry.applicationID = nil
        entry.processID = nil
        entry.captureState = nil
        entry.hookConfigured = false
        entries[deviceID] = entry
        exitWatches.removeValue(forKey: deviceID)?.handle.cancel()
        directoryWatches.removeValue(forKey: deviceID)?.handle.cancel()
        if !keepingSelection { forgetSelection(deviceID: deviceID) }
        return CameraMutationPayload(
            report: CameraTransactionReport(
                operation: .clear,
                disposition: previous.state == .off ? .unchanged : .committed,
                previous: previous,
                current: Self.offSnapshot
            )
        )
    }

    func restart(context: ToolSessionContext) async throws -> CameraMutationPayload {
        let deviceID = context.deviceID
        try await begin(deviceID)
        defer { end(deviceID) }
        var entry = entry(for: deviceID)
        entry.claimRuntime(for: HookOwnerIdentity(
            sessionID: context.sessionID,
            generation: context.generation
        ))
        entries[deviceID] = entry
        let previous = try await toolSnapshot(entry)
        do {
            _ = try await entry.runtime.restart()
            entries[deviceID] = entry
            return CameraMutationPayload(
                report: CameraTransactionReport(
                    operation: .restartRuntime,
                    disposition: previous.state == .off ? .unchanged : .committed,
                    previous: previous,
                    current: try await toolSnapshot(entry)
                )
            )
        } catch {
            entries[deviceID] = entry
            if error is CancellationError { throw error }
            let failure = Self.diagnostic(error, code: "ios_camera_runtime_restart_failed")
            return CameraMutationPayload(
                report: CameraTransactionReport(
                    operation: .restartRuntime,
                    disposition: .rollbackFailed,
                    previous: previous,
                    current: try await toolSnapshot(entry),
                    failure: failure,
                    rollbackFailure: SafeDiagnostic(
                        code: "ios_camera_runtime_restore_failed",
                        message: "The retained Camera producer could not be resumed."
                    )
                )
            )
        }
    }

    func release(context: ToolSessionContext) async throws -> CameraMutationPayload {
        let deviceID = context.deviceID
        try await begin(deviceID)
        defer { end(deviceID) }
        let entry = entry(for: deviceID)
        let owner = HookOwnerIdentity(sessionID: context.sessionID, generation: context.generation)
        guard !entry.supersededRuntimeOwners.contains(owner) else {
            // The registry entry is per device and outlives Sessions: a release from a Session
            // whose producer another Session replaced would stop the newer one.
            throw TrailError(
                code: .sessionStale,
                message: "The Camera release targets a producer another Session replaced.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        let previous = try await toolSnapshot(entry)
        _ = await entry.runtime.release()
        entries[deviceID] = entry
        let current = try await toolSnapshot(entry)
        return CameraMutationPayload(
            report: CameraTransactionReport(
                operation: .releaseRuntime,
                disposition: previous.state == .off ? .unchanged : .committed,
                previous: previous,
                current: current
            )
        )
    }

    func health(
        context: ToolSessionContext,
        configuration: IOSSimulatorConfiguration,
        hooks: IOSSimulatorHooksCoordinator
    ) async throws -> CameraRuntimeHealthPayload {
        let deviceID = context.deviceID
        try await begin(deviceID)
        defer { end(deviceID) }
        try await restoreIfNeeded(context: context, configuration: configuration, hooks: hooks)
        guard var entry = entries[deviceID] else {
            return CameraRuntimeHealthPayload(healthy: true, runtime: Self.offSnapshot)
        }
        var internalSnapshot = await entry.runtime.health()
        var probe: CameraHookProbe?
        if entry.hookConfigured,
           internalSnapshot.phase == .running || internalSnapshot.phase == .standby
        {
            let owner = HookOwnerIdentity(
                sessionID: context.sessionID,
                generation: context.generation
            )
            if entry.owner != owner, let applicationID = entry.applicationID {
                _ = try await hooks.activateCamera(
                    nativeIdentifier: deviceID.nativeIdentifier,
                    owner: owner,
                    applicationID: applicationID,
                    framePath: Self.frameURL(
                        configuration: configuration,
                        deviceID: deviceID
                    ).path
                )
                entry.owner = owner
            }
            probe = try await refreshAttachment(&entry, deviceID: deviceID, hooks: hooks, strict: true)
            internalSnapshot = await syncCaptureDemand(for: entry)
            entries[deviceID] = entry
        }
        let runtime = try await toolSnapshot(entry, internalSnapshot: internalSnapshot, probe: probe)
        return Self.healthPayload(entry: entry, internalSnapshot: internalSnapshot, runtime: runtime)
    }

    /// The runtime of `deviceID`, whose `healthChanges` signal its producer's own changes. The
    /// entry (and its runtime) lives as long as this registry, so the signal outlives a source swap.
    func producerHealthSignals(for deviceID: DeviceID) -> AsyncStream<Void> {
        entry(for: deviceID).runtime.healthChanges()
    }

    /// What `health` reports, without the guest hook probe: the producer's verdict with the hook
    /// state the last operation left. No device I/O, so a producer event never costs a round trip.
    func producerHealth(
        deviceID: DeviceID,
        hooks: IOSSimulatorHooksCoordinator? = nil
    ) async throws -> CameraRuntimeHealthPayload {
        try await begin(deviceID)
        defer { end(deviceID) }
        guard var entry = entries[deviceID] else {
            return CameraRuntimeHealthPayload(healthy: true, runtime: Self.offSnapshot)
        }
        // Reading the handshake file and the process table is not a device round trip: a
        // changed app process (the signal this read answers) must reach the state it reports.
        if let hooks {
            try await refreshAttachment(&entry, deviceID: deviceID, hooks: hooks)
            _ = await syncCaptureDemand(for: entry)
            entries[deviceID] = entry
        }
        let internalSnapshot = await entry.runtime.health()
        let runtime = try await toolSnapshot(entry, internalSnapshot: internalSnapshot)
        return Self.healthPayload(entry: entry, internalSnapshot: internalSnapshot, runtime: runtime)
    }

    /// Healthy when the producer runs (or rests on purpose in standby/released) and a configured
    /// hook is active. A producer that failed on its own says why (over the relaunch hint), unless
    /// the runtime carries its own diagnostic (a failed replacement or restart).
    private static func healthPayload(
        entry: Entry,
        internalSnapshot: IOSCameraRuntimeSnapshot,
        runtime: CameraRuntimeSnapshot
    ) -> CameraRuntimeHealthPayload {
        let producerHealthy = switch internalSnapshot.health {
        case .idle:
            internalSnapshot.phase == .off
                || internalSnapshot.phase == .released
                || internalSnapshot.phase == .standby
        case .running: true
        case .failed: false
        }
        let hookHealthy = !entry.hookConfigured || runtime.state == .active
        var reported = runtime
        if case let .failed(message) = internalSnapshot.health, internalSnapshot.diagnostic == nil {
            reported = CameraRuntimeSnapshot(
                state: runtime.state,
                captureState: runtime.captureState,
                activeSource: runtime.activeSource,
                pendingSource: runtime.pendingSource,
                applicationID: runtime.applicationID,
                processID: runtime.processID,
                diagnostic: SafeDiagnostic(code: producerFailedCode, message: message)
            )
        }
        return CameraRuntimeHealthPayload(
            healthy: producerHealthy && hookHealthy,
            runtime: reported
        )
    }

    static let producerFailedCode = "ios_camera_producer_failed"

    func confirm(
        context: ToolSessionContext,
        configuration: IOSSimulatorConfiguration,
        hooks: IOSSimulatorHooksCoordinator
    ) async throws -> CameraActivationConfirmationPayload {
        let deviceID = context.deviceID
        try await begin(deviceID)
        defer { end(deviceID) }
        try await restoreIfNeeded(context: context, configuration: configuration, hooks: hooks)
        guard var entry = entries[deviceID],
              entry.hookConfigured,
              let applicationID = entry.applicationID
        else {
            let runtime: CameraRuntimeSnapshot
            if let entry = entries[deviceID] {
                runtime = try await toolSnapshot(entry)
            } else {
                runtime = Self.offSnapshot
            }
            return CameraActivationConfirmationPayload(
                confirmed: false,
                runtime: runtime
            )
        }

        let owner = HookOwnerIdentity(
            sessionID: context.sessionID,
            generation: context.generation
        )
        if entry.owner != owner {
            _ = try await hooks.activateCamera(
                nativeIdentifier: deviceID.nativeIdentifier,
                owner: owner,
                applicationID: applicationID,
                framePath: Self.frameURL(configuration: configuration, deviceID: deviceID).path
            )
            entry.owner = owner
        }
        let probe = try await refreshAttachment(&entry, deviceID: deviceID, hooks: hooks, strict: true)
        _ = await syncCaptureDemand(for: entry)
        entries[deviceID] = entry
        return CameraActivationConfirmationPayload(
            confirmed: probe?.verified ?? false,
            runtime: try await toolSnapshot(entry, probe: probe)
        )
    }

    // MARK: - Saved selection

    /// Puts back the source a previous daemon was driving. The saved choice is the person's
    /// intent: the device is open (this runs under a Session), so the host producer is started
    /// again and the hook configured again. What is NOT restored is "the app is attached": that is
    /// re-derived from the handshake and the live process (`refreshAttachment`), so an app that
    /// still runs with the hook from before the restart reads `active` again, and one that does
    /// not reads `pending` with the relaunch diagnostic.
    ///
    /// Best effort: a source that cannot start leaves the device off with the choice still saved
    /// (and the cause in the debug log); it is tried once per daemon, and a new choice replaces it.
    private func restoreIfNeeded(
        context: ToolSessionContext,
        configuration: IOSSimulatorConfiguration,
        hooks: IOSSimulatorHooksCoordinator
    ) async throws {
        let deviceID = context.deviceID
        guard let selections, !restoreAttempted.contains(deviceID) else { return }
        restoreAttempted.insert(deviceID)
        let selection: CameraSourceSelection
        do {
            guard let saved = try selections.load(for: deviceID) else { return }
            selection = saved
        } catch {
            logger.debug(
                "Saved Camera selection could not be read",
                ["device": .private(deviceID.rawValue), "error.type": .type(of: error)]
            )
            return
        }
        var entry = entry(for: deviceID)
        guard entry.applicationID == nil, !entry.hookConfigured,
              await entry.runtime.health().phase == .off
        else { return }

        // Restoring is not the person asking: a saved webcam choice never shows the macOS camera
        // prompt on its own (opening Trail must not ask for the camera). Without the grant the
        // choice stays saved and the camera stays off until they choose a source again.
        if selection.source.kind == .webcam, CameraHostCatalog.authorization() != .authorized {
            logger.debug(
                "Saved webcam selection not restored without the Mac camera grant",
                [
                    "device": .private(deviceID.rawValue),
                    "authorization": .private(CameraHostCatalog.authorization().rawValue),
                ]
            )
            return
        }

        let owner = HookOwnerIdentity(sessionID: context.sessionID, generation: context.generation)
        let frameURL = Self.frameURL(configuration: configuration, deviceID: deviceID)
        let preparation: IOSCameraRuntimePreparation
        do {
            let geometry = try await Self.cameraGeometry(context: context)
            preparation = try await entry.runtime.prepare(
                source: selection.source,
                geometry: geometry,
                frameURL: frameURL
            )
        } catch {
            if error is CancellationError {
                restoreAttempted.remove(deviceID)
                throw error
            }
            logRestoreFailure("prepare", deviceID: deviceID, error: error)
            return
        }
        do {
            _ = try await hooks.activateCamera(
                nativeIdentifier: deviceID.nativeIdentifier,
                owner: owner,
                applicationID: selection.applicationID,
                framePath: frameURL.path
            )
        } catch {
            await entry.runtime.rollback(preparation)
            if error is CancellationError {
                restoreAttempted.remove(deviceID)
                throw error
            }
            logRestoreFailure("hook activation", deviceID: deviceID, error: error)
            return
        }
        var restoredEntry = entry
        restoredEntry.owner = owner
        restoredEntry.applicationID = selection.applicationID
        restoredEntry.hookConfigured = true
        let initialProbe = try await probeAttachment(
            restoredEntry,
            deviceID: deviceID,
            hooks: hooks,
            strict: false
        )
        let startImmediately = initialProbe?.verified == true
            && initialProbe?.captureState == .streaming
        do {
            _ = try await entry.runtime.commit(preparation, startImmediately: startImmediately)
        } catch {
            do {
                try await hooks.deactivateCamera(
                    nativeIdentifier: deviceID.nativeIdentifier,
                    owner: owner
                )
            } catch {
                logRestoreFailure("hook rollback", deviceID: deviceID, error: error)
            }
            if error is CancellationError {
                restoreAttempted.remove(deviceID)
                throw error
            }
            logRestoreFailure("commit", deviceID: deviceID, error: error)
            return
        }
        entry.claimRuntime(for: owner)
        entry.owner = owner
        entry.applicationID = selection.applicationID
        entry.processID = initialProbe?.verified == true ? initialProbe?.processID : nil
        entry.captureState = initialProbe?.verified == true ? initialProbe?.captureState : nil
        entry.hookConfigured = true
        syncExitWatch(deviceID: deviceID, entry: entry, hooks: hooks)
        syncDirectoryWatch(deviceID: deviceID, entry: entry, hooks: hooks)
        entries[deviceID] = entry
    }

    private func logRestoreFailure(_ step: StaticString, deviceID: DeviceID, error: Error) {
        logger.debug(
            "Saved Camera selection could not be restored",
            [
                "device": .private(deviceID.rawValue),
                "step": .public(step),
                "error.type": .type(of: error),
            ]
        )
    }

    /// The saved choice is secondary to the live one: a failed write is logged, not surfaced as a
    /// failed `setSource` (the source is already driving the app).
    private func persist(_ selection: CameraSourceSelection, deviceID: DeviceID) {
        guard let selections else { return }
        do {
            try selections.save(selection, for: deviceID)
        } catch {
            logger.debug(
                "Camera selection could not be saved",
                ["device": .private(deviceID.rawValue), "error.type": .type(of: error)]
            )
        }
    }

    private func forgetSelection(deviceID: DeviceID) {
        guard let selections else { return }
        do {
            try selections.remove(for: deviceID)
        } catch {
            logger.debug(
                "Saved Camera selection could not be removed",
                ["device": .private(deviceID.rawValue), "error.type": .type(of: error)]
            )
        }
    }

    // MARK: - Attachment

    /// Re-derives, from the hook handshake and the live process, which app process (if any) has
    /// the hook loaded, and keeps `entry.processID` equal to that answer. A process id remembered
    /// from an earlier confirmation is never trusted on its own: the app may have been closed or
    /// relaunched outside Trail (`simctl launch` carries no hook), or another app became the
    /// target, and the remembered pid then describes a process that is not the one in front of the
    /// person. Also (re)arms the exit watch that tells observers when the proven process goes.
    @discardableResult
    private func refreshAttachment(
        _ entry: inout Entry,
        deviceID: DeviceID,
        hooks: IOSSimulatorHooksCoordinator,
        strict: Bool = false
    ) async throws -> CameraHookProbe? {
        guard entry.hookConfigured, entry.owner != nil, entry.applicationID != nil else {
            entry.processID = nil
            entry.captureState = nil
            syncExitWatch(deviceID: deviceID, entry: entry, hooks: hooks)
            syncDirectoryWatch(deviceID: deviceID, entry: entry, hooks: hooks)
            return nil
        }
        let probe = try await probeAttachment(
            entry,
            deviceID: deviceID,
            hooks: hooks,
            strict: strict
        )
        entry.processID = probe?.verified == true ? probe?.processID : nil
        entry.captureState = probe?.verified == true ? probe?.captureState : nil
        syncExitWatch(deviceID: deviceID, entry: entry, hooks: hooks)
        syncDirectoryWatch(deviceID: deviceID, entry: entry, hooks: hooks)
        return probe
    }

    private func probeAttachment(
        _ entry: Entry,
        deviceID: DeviceID,
        hooks: IOSSimulatorHooksCoordinator,
        strict: Bool
    ) async throws -> CameraHookProbe? {
        do {
            return try await confirmHook(
                entry,
                deviceID: deviceID,
                expectedProcessID: nil,
                hooks: hooks
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if strict { throw error }
            logger.debug(
                "Camera hook probe failed; the app is reported as not attached",
                ["device": .private(deviceID.rawValue), "error.type": .type(of: error)]
            )
            return nil
        }
    }

    @discardableResult
    private func syncCaptureDemand(for entry: Entry) async -> IOSCameraRuntimeSnapshot {
        let demanded = entry.hookConfigured
            && entry.processID != nil
            && entry.captureState == .streaming
        return await entry.runtime.setCaptureDemanded(demanded)
    }

    private func syncExitWatch(
        deviceID: DeviceID,
        entry: Entry,
        hooks: IOSSimulatorHooksCoordinator
    ) {
        if let current = exitWatches[deviceID], current.processID == entry.processID { return }
        exitWatches.removeValue(forKey: deviceID)?.handle.cancel()
        guard let processID = entry.processID else { return }
        exitWatches[deviceID] = ExitWatch(
            processID: processID,
            handle: processExit.watch(processID: processID) { [weak self] in
                Task { await self?.reconcileHookState(deviceID: deviceID, hooks: hooks) }
            }
        )
    }

    private func syncDirectoryWatch(
        deviceID: DeviceID,
        entry: Entry,
        hooks: IOSSimulatorHooksCoordinator
    ) {
        guard entry.hookConfigured else {
            directoryWatches.removeValue(forKey: deviceID)?.handle.cancel()
            return
        }
        let directory = hooks.cameraHooksDirectory(for: deviceID.nativeIdentifier)
        if let current = directoryWatches[deviceID], current.directory == directory { return }
        directoryWatches.removeValue(forKey: deviceID)?.handle.cancel()
        guard let handle = directoryWatcher.watch(directory: directory, onWrite: { [weak self] in
            Task { await self?.reconcileHookState(deviceID: deviceID, hooks: hooks) }
        }) else {
            return
        }
        directoryWatches[deviceID] = DirectoryWatch(directory: directory, handle: handle)
    }

    /// Re-reads the guest hook handshake and capture-state file when the hooks directory changes or
    /// the app exits, starts/stops the live producer to follow app demand, and signals observers.
    private func reconcileHookState(
        deviceID: DeviceID,
        hooks: IOSSimulatorHooksCoordinator
    ) async {
        do {
            try await begin(deviceID)
        } catch {
            logger.debug(
                "Camera hook reconciliation cancelled while waiting for device lock",
                ["device": .private(deviceID.rawValue), "error.type": .type(of: error)]
            )
            return
        }
        defer { end(deviceID) }
        guard var entry = entries[deviceID], entry.hookConfigured else { return }
        let previousProcessID = entry.processID
        let previousCaptureState = entry.captureState
        let before = await entry.runtime.health()
        do {
            try await refreshAttachment(&entry, deviceID: deviceID, hooks: hooks)
        } catch {
            logger.debug(
                "Camera hook reconciliation failed to refresh attachment",
                ["device": .private(deviceID.rawValue), "error.type": .type(of: error)]
            )
            return
        }
        let after = await syncCaptureDemand(for: entry)
        entries[deviceID] = entry
        if entry.processID != previousProcessID
            || entry.captureState != previousCaptureState
            || after.phase != before.phase
        {
            entry.runtime.signalExternalChange()
        }
    }

    private func entry(for deviceID: DeviceID) -> Entry {
        if let existing = entries[deviceID] { return existing }
        let created = Entry(runtime: makeRuntime(deviceID))
        entries[deviceID] = created
        return created
    }

    private func confirmHook(
        _ entry: Entry,
        deviceID: DeviceID,
        expectedProcessID: Int?,
        hooks: IOSSimulatorHooksCoordinator
    ) async throws -> CameraHookProbe {
        guard let owner = entry.owner, let applicationID = entry.applicationID else {
            return CameraHookProbe(verified: false, reason: "camera-hook-not-configured")
        }
        return try await hooks.probeCamera(
            nativeIdentifier: deviceID.nativeIdentifier,
            owner: owner,
            applicationID: applicationID,
            expectedProcessID: expectedProcessID
        )
    }

    private func restoreHook(
        previous: CameraRuntimeSnapshot,
        currentOwner: HookOwnerIdentity,
        frameURL: URL,
        deviceID: DeviceID,
        hooks: IOSSimulatorHooksCoordinator
    ) async throws {
        if let applicationID = previous.applicationID {
            _ = try await hooks.activateCamera(
                nativeIdentifier: deviceID.nativeIdentifier,
                owner: currentOwner,
                applicationID: applicationID,
                framePath: frameURL.path
            )
        } else {
            try await hooks.deactivateCamera(
                nativeIdentifier: deviceID.nativeIdentifier,
                owner: currentOwner
            )
        }
    }

    private func toolSnapshot(
        _ entry: Entry,
        internalSnapshot provided: IOSCameraRuntimeSnapshot? = nil,
        probe: CameraHookProbe? = nil
    ) async throws -> CameraRuntimeSnapshot {
        let internalSnapshot = if let provided { provided } else { await entry.runtime.health() }
        let source = try internalSnapshot.source?.toolValue
        let state: CameraRuntimeState
        switch internalSnapshot.phase {
        case .off:
            state = .off
        case .failed:
            state = .failed
        case .prepared, .released:
            state = .pending
        case .standby, .running:
            state = entry.hookConfigured && (probe?.verified ?? (entry.processID != nil))
                ? .active
                : .pending
        }
        let diagnostic: SafeDiagnostic?
        if let message = internalSnapshot.diagnostic {
            diagnostic = SafeDiagnostic(code: "ios_camera_runtime", message: message)
        } else if state == .pending, entry.hookConfigured {
            diagnostic = SafeDiagnostic(
                code: "ios_camera_app_relaunch_required",
                message: "Relaunch the target app to activate the Camera hook.",
                fields: entry.applicationID.map {
                    [DiagnosticField(key: "applicationId", value: $0)]
                } ?? []
            )
        } else {
            diagnostic = nil
        }
        let captureState: CameraAppCaptureState? = state == .active
            ? (probe?.captureState ?? entry.captureState ?? .waiting)
            : nil
        return CameraRuntimeSnapshot(
            state: state,
            captureState: captureState,
            activeSource: state == .active ? source : nil,
            pendingSource: state == .pending || state == .failed ? source : nil,
            applicationID: entry.applicationID,
            processID: state == .active ? (probe?.processID ?? entry.processID) : nil,
            diagnostic: diagnostic
        )
    }

    private func begin(_ deviceID: DeviceID) async throws {
        while transactions.contains(deviceID) {
            await withCheckedContinuation { continuation in
                waiters[deviceID, default: []].append(continuation)
            }
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
        transactions.insert(deviceID)
    }

    private func end(_ deviceID: DeviceID) {
        transactions.remove(deviceID)
        let pending = waiters.removeValue(forKey: deviceID) ?? []
        for waiter in pending { waiter.resume() }
    }

    private static func frameURL(
        configuration: IOSSimulatorConfiguration,
        deviceID: DeviceID
    ) -> URL {
        IOSSimulatorHooksPaths(
            configuration: configuration,
            nativeIdentifier: deviceID.nativeIdentifier
        ).directory.appendingPathComponent("camera.frame")
    }

    fileprivate static func cameraGeometry(
        context: ToolSessionContext
    ) async throws -> CameraPixelGeometry {
        let screen = try await context.access.screenGeometry()
        let viewport = screen.geometry.viewportInScreenPoints
        let scale = screen.geometry.scale
        let screenWidth = screen.geometry.pixelSize?.width
            ?? Int((viewport.width * scale).rounded())
        let screenHeight = screen.geometry.pixelSize?.height
            ?? Int((viewport.height * scale).rounded())
        return try CameraPixelGeometry.cameraSensor(
            screenWidth: screenWidth,
            screenHeight: screenHeight,
            longSide: max(screenWidth, screenHeight)
        )
    }

    private static let offSnapshot = CameraRuntimeSnapshot(state: .off)

    private static func diagnostic(_ error: Error, code: String) -> SafeDiagnostic {
        if let runtimeError = error as? IOSCameraRuntimeError,
           case let .hostCameraUnauthorized(authorization) = runtimeError
        {
            let diagnosticCode: String = switch authorization {
            case .authorized: "ios_camera_host_device_unavailable"
            case .denied: "ios_camera_host_authorization_denied"
            case .restricted: "ios_camera_host_authorization_restricted"
            case .notDetermined: "ios_camera_host_authorization_not_determined"
            }
            return SafeDiagnostic(
                code: diagnosticCode,
                message: String(describing: runtimeError),
                fields: [
                    .init(key: "providerId", value: "ios-simulator-tools"),
                    .init(key: "source", value: CameraSourceKind.webcam.rawValue),
                    .init(key: "authorization", value: authorization.rawValue),
                ]
            )
        }
        return SafeDiagnostic(
            code: code,
            message: String(describing: error),
            fields: [.init(key: "errorType", value: String(describing: type(of: error)))]
        )
    }
}

private extension Error {
    var isCameraRollbackFailure: Bool {
        guard let runtimeError = self as? IOSCameraRuntimeError else { return false }
        if case .rollbackFailed = runtimeError { return true }
        return false
    }

    var cameraRollbackDiagnostic: SafeDiagnostic? {
        guard let runtimeError = self as? IOSCameraRuntimeError,
              case let .rollbackFailed(_, rollback) = runtimeError
        else {
            return nil
        }
        return SafeDiagnostic(code: "ios_camera_runtime_rollback_failed", message: rollback)
    }
}


/// Tells when an app process of the Simulator exits, so a Camera state that depends on it can be
/// read again without a timer.
protocol IOSCameraProcessExitWatching: Sendable {
    func watch(processID: Int, onExit: @escaping @Sendable () -> Void) -> any IOSCameraProcessExitWatch
}

protocol IOSCameraProcessExitWatch: Sendable {
    func cancel()
}

/// kqueue process-exit source (`EVFILT_PROC`/`NOTE_EXIT`): Simulator app processes are children
/// of the same user's `launchd_sim`, so no privilege is needed. A pid that is already gone fires
/// at once, which is the right answer for it.
struct DispatchCameraProcessExitWatcher: IOSCameraProcessExitWatching {
    private final class Watch: IOSCameraProcessExitWatch, @unchecked Sendable {
        private let source: any DispatchSourceProcess

        init(processID: pid_t, onExit: @escaping @Sendable () -> Void) {
            let source = DispatchSource.makeProcessSource(
                identifier: processID,
                eventMask: .exit,
                queue: .global(qos: .utility)
            )
            source.setEventHandler {
                onExit()
                source.cancel()
            }
            source.activate()
            self.source = source
        }

        func cancel() { source.cancel() }
    }

    func watch(processID: Int, onExit: @escaping @Sendable () -> Void) -> any IOSCameraProcessExitWatch {
        Watch(processID: pid_t(truncatingIfNeeded: processID), onExit: onExit)
    }
}

/// Tells when the simulator's hooks directory changes (app handshake or capture-state file written)
/// so Camera demand and state update immediately without polling.
protocol IOSCameraDirectoryWatching: Sendable {
    func watch(directory: URL, onWrite: @escaping @Sendable () -> Void) -> (any IOSCameraDirectoryWatch)?
}

protocol IOSCameraDirectoryWatch: Sendable {
    func cancel()
}

/// kqueue vnode watcher (`EVFILT_VNODE`/`NOTE_WRITE`) on the simulator's hooks directory.
struct DispatchCameraDirectoryWatcher: IOSCameraDirectoryWatching {
    private static let logger = TrailLogger(.ios, "camera-watch")

    private final class Watch: IOSCameraDirectoryWatch, @unchecked Sendable {
        private let source: any DispatchSourceFileSystemObject

        init?(directory: URL, onWrite: @escaping @Sendable () -> Void) {
            let descriptor = Darwin.open(directory.path, O_EVTONLY)
            guard descriptor >= 0 else {
                DispatchCameraDirectoryWatcher.logger.debug(
                    "Camera hooks directory watcher could not open directory",
                    ["errno": .public(errno)]
                )
                return nil
            }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor,
                eventMask: .write,
                queue: .global(qos: .utility)
            )
            source.setEventHandler(handler: onWrite)
            source.setCancelHandler { Darwin.close(descriptor) }
            source.activate()
            self.source = source
        }

        func cancel() { source.cancel() }
    }

    func watch(directory: URL, onWrite: @escaping @Sendable () -> Void) -> (any IOSCameraDirectoryWatch)? {
        Watch(directory: directory, onWrite: onWrite)
    }
}
