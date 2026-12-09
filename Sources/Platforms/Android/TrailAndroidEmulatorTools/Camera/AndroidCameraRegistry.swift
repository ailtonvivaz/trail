import Foundation
import TrailInstallation
import TrailAndroidEmulator
import TrailAndroidEmulatorControl
import TrailRuntime
import TrailTools

/// How Trail reaches a running Emulator's camera.
enum AndroidCameraEmulatorTarget: Sendable {
    /// Booted by Trail (`-camera-back virtualscene`, token gRPC): sources switch live.
    case live(control: any AndroidEmulatorControlling, environmentFile: AndroidEmulatorEnvironmentFile)
    /// Booted some other way (Android Studio, another `-camera-back`), or not running: the scene
    /// can only be staged in `environment.ini` for the next boot Trail starts. `cameraBack` is
    /// what this boot's camera shows.
    case staged(cameraBack: String?, environmentFile: AndroidEmulatorEnvironmentFile)
}

protocol AndroidCameraEmulatorLocating: Sendable {
    /// The Emulator of the Session in `context`. A live target rides the Session's own gRPC
    /// connection.
    func target(for context: ToolSessionContext) throws -> AndroidCameraEmulatorTarget
    /// The Session's gRPC connection to its Emulator, whatever scene it was booted with. Fails
    /// when the Emulator has no control endpoint (not started by Trail): there is no console
    /// fallback.
    func control(for context: ToolSessionContext) throws -> any AndroidEmulatorControlling
}

extension AndroidCameraEmulatorLocating {
    func control(for context: ToolSessionContext) throws -> any AndroidEmulatorControlling {
        guard case let .live(control, _) = try target(for: context) else {
            throw AndroidEmulatorControlUnavailable.error(deviceID: context.deviceID.rawValue)
        }
        return control
    }
}

enum AndroidEmulatorControlUnavailable {
    static func error(deviceID: String) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "The Android Emulator's control endpoint is not available. Restart the device from Trail.",
            details: [
                .init(key: "reason", value: "emulator_control_endpoint_unavailable"),
                .init(key: "deviceId", value: deviceID),
            ]
        )
    }
}

/// Reads the Emulator's own discovery file; without one (not running) the AVD's file is staged.
struct AndroidCameraDiscoveryLocator: AndroidCameraEmulatorLocating {
    let avdHome: URL
    let sessionConnections: AndroidEmulatorSessionConnections

    func target(for context: ToolSessionContext) throws -> AndroidCameraEmulatorTarget {
        let avdName = context.deviceID.nativeIdentifier
        let fallback = AndroidEmulatorEnvironmentFile(avdName: avdName, avdHome: avdHome)
        guard let endpoint = AndroidEmulatorControlEndpointLocator.endpoint(avdName: avdName) else {
            return .staged(cameraBack: nil, environmentFile: fallback)
        }
        let file = endpoint.avdDirectory.map(AndroidEmulatorEnvironmentFile.init(avdDirectory:)) ?? fallback
        guard endpoint.cameraBack == AndroidEmulatorCameraScene.cameraBackValue,
              endpoint.token != nil
        else {
            return .staged(cameraBack: endpoint.cameraBack, environmentFile: file)
        }
        guard let session = sessionConnections.connection(
            deviceID: context.deviceID,
            generation: context.generation
        ) else {
            throw TrailError(
                code: .sessionStale,
                message: "The Android Session's Emulator connection is gone; the generation ended.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                    .init(key: "generation", value: String(context.generation)),
                ]
            )
        }
        return .live(control: try session.connection(), environmentFile: file)
    }
}

extension AndroidCameraDiscoveryLocator {
    func control(for context: ToolSessionContext) throws -> any AndroidEmulatorControlling {
        guard let session = sessionConnections.connection(
            deviceID: context.deviceID,
            generation: context.generation
        ) else {
            throw TrailError(
                code: .sessionStale,
                message: "The Android Session's Emulator connection is gone; the generation ended.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                    .init(key: "generation", value: String(context.generation)),
                ]
            )
        }
        return try session.connection()
    }
}

/// The Android Camera source, read from the device every time: the Emulator's environment scene
/// is the truth, and Trail's saved selection only adds what the scene cannot hold (the original
/// image path, fit and app).
actor AndroidCameraRegistry {
    private struct Owner: Sendable, Hashable {
        let sessionID: String
        let generation: UInt64
    }

    private struct Grounded {
        let target: AndroidCameraEmulatorTarget
        /// The scene this boot shows (live), or the one the next Trail boot will show (staged).
        let scene: AndroidEmulatorCameraScene
        let snapshot: CameraRuntimeSnapshot
    }

    private struct ResolvedSource: Hashable {
        let source: CameraSource
        let applicationID: String?
    }

    private let storage: AndroidCameraStorage
    private let selections: AndroidCameraSelectionStore
    private let locator: any AndroidCameraEmulatorLocating
    private let hostCameraInventory: (any HostCameraInventory)?
    private let videoPreparer: any AndroidCameraVideoPreparing
    private let logger: TrailLogger
    private var owners: [DeviceID: Owner] = [:]

    init(
        configuration: AndroidEmulatorConfiguration,
        hostCameraInventory: (any HostCameraInventory)?,
        locator: (any AndroidCameraEmulatorLocating)? = nil,
        videoPreparer: any AndroidCameraVideoPreparing = AndroidCameraVideoComposer(),
        logger: TrailLogger = TrailLogger(.android, "camera"),
    ) {
        storage = AndroidCameraStorage(dataDirectory: configuration.dataDirectory)
        selections = AndroidCameraSelectionStore(dataDirectory: configuration.dataDirectory)
        self.locator = locator ?? AndroidCameraDiscoveryLocator(
            avdHome: AndroidAVDHome.directory(),
            sessionConnections: .process
        )
        self.hostCameraInventory = hostCameraInventory
        self.videoPreparer = videoPreparer
        self.logger = logger
    }

    init(
        storage: AndroidCameraStorage,
        locator: any AndroidCameraEmulatorLocating,
        hostCameraInventory: (any HostCameraInventory)? = nil,
        videoPreparer: any AndroidCameraVideoPreparing = AndroidCameraVideoComposer(),
        logger: TrailLogger = TrailLogger(.android, "camera"),
    ) {
        self.storage = storage
        selections = AndroidCameraSelectionStore(dataDirectory: storage.dataDirectory)
        self.locator = locator
        self.hostCameraInventory = hostCameraInventory
        self.videoPreparer = videoPreparer
        self.logger = logger
    }

    func describe(context: ToolSessionContext) async throws -> CameraCapabilityDescription {
        let grounded = try await ground(context: context)
        let live = if case .live = grounded.target { true } else { false }
        return CameraCapabilityDescription(
            supportedSources: CameraSourceKind.allCases,
            requiresColdBoot: live ? [] : CameraSourceKind.allCases,
            fitSources: Self.fitSources,
            mirrorSources: Self.mirrorSources,
            // Live, nothing needs a reboot; the wire contract pairs that with `.unsupported`.
            coldBootPolicy: live ? .unsupported : .userApprovalRequired,
            coldBootHint: live ? nil : Self.requiredFlag,
            appliesOn: live ? .immediate : .nextCameraOpen,
            surfaces: Self.surfaces,
            previewOrigin: .injectedSource,
            frame: CameraFrameGeometry(
                width: storage.canvas.width,
                height: storage.canvas.height,
                safeArea: storage.canvas.safeArea,
                source: .platformDictated,
            ),
            runtime: grounded.snapshot,
            warnings: grounded.snapshot.diagnostic.map { [$0] } ?? [],
        )
    }

    func setSource(
        _ selection: CameraSourceSelection,
        context: ToolSessionContext,
    ) async throws -> CameraMutationPayload {
        let requested = try Self.effectiveSelection(selection)
        let previous = try await ground(context: context)
        let scene = try await scene(for: requested.source, context: context)
        let selection = try Self.recordedSelection(requested, scene: scene)
        try await apply(scene, target: previous.target, context: context)
        try selections.save(
            AndroidCameraSelectionRecord(sceneMode: scene.sceneMode, selection: selection),
            for: context.deviceID
        )
        cleanSceneFiles(keeping: scene.filePath, deviceID: context.deviceID)
        let current = try await ground(context: context)
        return mutation(operation: .setSource, previous: previous.snapshot, current: current.snapshot)
    }

    func clear(context: ToolSessionContext) async throws -> CameraMutationPayload {
        let previous = try await ground(context: context)
        try await apply(.off, target: previous.target, context: context)
        try selections.remove(for: context.deviceID)
        cleanSceneFiles(keeping: nil, deviceID: context.deviceID)
        let current = try await ground(context: context)
        return mutation(operation: .clear, previous: previous.snapshot, current: current.snapshot)
    }

    func health(context: ToolSessionContext) async throws -> CameraRuntimeHealthPayload {
        let runtime = try await ground(context: context).snapshot
        return CameraRuntimeHealthPayload(healthy: runtime.state != .failed, runtime: runtime)
    }

    /// Reloads the current scene: a webcam scene reopens the Mac camera.
    func restart(context: ToolSessionContext) async throws -> CameraMutationPayload {
        let grounded = try await ground(context: context)
        guard case let .live(control, _) = grounded.target else {
            throw coldBootRequired(operation: .restartRuntime, context: context)
        }
        try await control.setEnvironment(grounded.scene.environment)
        let current = try await ground(context: context)
        return mutation(operation: .restartRuntime, previous: grounded.snapshot, current: current.snapshot)
    }

    /// The source lives in the Emulator (a webcam is captured only while the guest camera is
    /// open), so Trail holds no producer to stop: release leaves the source as it is.
    func release(context: ToolSessionContext) async throws -> CameraMutationPayload {
        let grounded = try await ground(context: context)
        return mutation(operation: .releaseRuntime, previous: grounded.snapshot, current: grounded.snapshot)
    }

    func confirm(context: ToolSessionContext) async throws -> CameraActivationConfirmationPayload {
        let runtime = try await ground(context: context).snapshot
        return CameraActivationConfirmationPayload(confirmed: runtime.state == .active, runtime: runtime)
    }

    func preview(
        _ request: CameraPreviewRequest,
        context: ToolSessionContext,
    ) async throws -> CameraPreviewPayload {
        guard request.format == .png else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Android Camera preview currently supports PNG output only.",
                details: [
                    .init(key: "format", value: request.format.rawValue),
                    .init(key: "operation", value: "preview"),
                ],
            )
        }
        let grounded = try await ground(context: context)
        let runtime = grounded.snapshot
        // An image is the frame Trail composed; a video previews its first frame as the Emulator
        // frame shows it. A webcam has no frame Trail holds: the Mac camera plays in the Emulator.
        var png: Data
        switch (runtime.activeSource ?? runtime.pendingSource)?.kind {
        case .image:
            guard let stored = try storage.readSource(for: context.deviceID) else {
                return CameraPreviewPayload(frame: nil)
            }
            png = stored
        case .video:
            let path: String? = if case let .video(scenePath) = grounded.scene {
                scenePath
            } else {
                (runtime.activeSource ?? runtime.pendingSource)?.path
            }
            guard let path, FileManager.default.isReadableFile(atPath: path) else {
                return CameraPreviewPayload(frame: nil)
            }
            png = try await videoPreparer.posterPNG(of: URL(fileURLWithPath: path), canvas: storage.canvas)
        case .webcam, nil:
            return CameraPreviewPayload(frame: nil)
        }
        let dimensions: (width: Int, height: Int)
        if let maxWidth = request.maxWidth,
           let sourceDimensions = AndroidCameraPNG.dimensions(of: png),
           maxWidth < sourceDimensions.width
        {
            png = try AndroidCameraPNG.thumbnail(png, maxWidth: maxWidth)
            guard let thumbnailDimensions = AndroidCameraPNG.dimensions(of: png) else {
                throw TrailError(
                    code: .protocolMismatch,
                    message: "The Android Camera thumbnail encoder returned an invalid PNG.",
                    details: [.init(key: "operation", value: "preview")],
                )
            }
            dimensions = thumbnailDimensions
        } else {
            dimensions = try AndroidCameraPNG.validatedDimensions(of: png)
        }
        return CameraPreviewPayload(
            frame: CameraPreviewFrame(
                format: .png,
                data: png,
                width: dimensions.width,
                height: dimensions.height,
                origin: .injectedSource,
                safeArea: scaledSafeArea(for: dimensions),
            ),
        )
    }

    /// The Mac cameras the Emulator can use, by AVFoundation unique ID. A live Emulator answers
    /// itself; otherwise the host inventory (the same AVFoundation devices) stands in.
    func hostCameras(context: ToolSessionContext) async throws -> [AndroidEmulatorHostCamera] {
        if case let .live(control, _) = try locator.target(for: context) {
            return try await control.hostCameras()
        }
        return (hostCameraInventory?.entries() ?? []).map {
            AndroidEmulatorHostCamera(id: $0.uniqueID, name: $0.name)
        }
    }

    func sourceURL(for deviceID: DeviceID) throws -> URL {
        try storage.sourceURL(for: deviceID)
    }

    // MARK: - Grounding

    private func ground(context: ToolSessionContext) async throws -> Grounded {
        try Task.checkCancellation()
        let owner = Owner(sessionID: context.sessionID, generation: context.generation)
        owners[context.deviceID] = owner
        let target = try locator.target(for: context)
        let record: AndroidCameraSelectionRecord?
        do {
            record = try selections.load(for: context.deviceID)
        } catch {
            logger.debug(
                "Android Camera selection record is unreadable; reading the device scene only.",
                ["error": .error(error)]
            )
            record = nil
        }

        let scene: AndroidEmulatorCameraScene
        let snapshot: CameraRuntimeSnapshot
        switch target {
        case let .live(control, _):
            scene = AndroidEmulatorCameraScene(environment: try await control.environment())
            snapshot = Self.snapshot(active: Self.source(of: scene, record: record), pending: nil, diagnostic: nil)
        case let .staged(cameraBack, file):
            scene = file.scene() ?? .off
            let showing = cameraBack.flatMap(Self.source(ofCameraBack:))
            let next = Self.source(of: scene, record: record)
            if let showing {
                // This boot keeps its own camera until a Trail boot replaces it. With nothing
                // staged that is a clear waiting for the restart (the daemon and the inspector
                // read `_clear_requires_cold_boot` as "turns off when the device restarts").
                snapshot = Self.snapshot(
                    active: showing,
                    pending: next.flatMap { $0.source == showing.source ? nil : $0 },
                    diagnostic: Self.restartDiagnostic(
                        code: next == nil
                            ? "android_camera_clear_requires_cold_boot"
                            : "android_camera_switch_requires_cold_boot"
                    )
                )
            } else if let next {
                snapshot = Self.snapshot(
                    active: nil,
                    pending: next,
                    diagnostic: Self.restartDiagnostic(code: "android_camera_cold_boot_required")
                )
            } else {
                snapshot = Self.snapshot(active: nil, pending: nil, diagnostic: nil)
            }
        }
        try Task.checkCancellation()
        guard owners[context.deviceID] == owner else { throw staleSessionError(context: context) }
        return Grounded(target: target, scene: scene, snapshot: snapshot)
    }

    /// The source a scene shows. Trail's saved selection describes it when it produced this exact
    /// scene; any other scene is reported as what it is.
    private static func source(
        of scene: AndroidEmulatorCameraScene,
        record: AndroidCameraSelectionRecord?
    ) -> ResolvedSource? {
        if let record, record.sceneMode == scene.sceneMode {
            // A record saved before `mirror` existed decodes a webcam as mirrored; the Emulator
            // never mirrors, so report what it shows.
            let effective = (try? effectiveSelection(record.selection)) ?? record.selection
            return ResolvedSource(source: effective.source, applicationID: effective.applicationID)
        }
        let source: CameraSource? = switch scene {
        case .off, .other: nil
        case let .image(path): try? CameraSource(kind: .image, path: path)
        case let .video(path): try? CameraSource(kind: .video, path: path)
        case let .webcam(id): try? CameraSource(kind: .webcam, webcamID: id, fit: .cover, mirror: false)
        }
        return source.map { ResolvedSource(source: $0, applicationID: nil) }
    }

    /// What a non-Trail boot's `-camera-back` shows.
    private static func source(ofCameraBack value: String) -> ResolvedSource? {
        let source: CameraSource? = if value.hasPrefix("imagefile:") {
            try? CameraSource(kind: .image, path: String(value.dropFirst("imagefile:".count)))
        } else if value.hasPrefix("videofile:") {
            try? CameraSource(kind: .video, path: String(value.dropFirst("videofile:".count)))
        } else if value.hasPrefix("webcam") {
            try? CameraSource(kind: .webcam, webcamID: value, fit: .cover, mirror: false)
        } else {
            nil
        }
        return source.map { ResolvedSource(source: $0, applicationID: nil) }
    }

    private static func snapshot(
        active: ResolvedSource?,
        pending: ResolvedSource?,
        diagnostic: SafeDiagnostic?
    ) -> CameraRuntimeSnapshot {
        let state: CameraRuntimeState = if active != nil {
            .active
        } else if pending != nil {
            .pending
        } else {
            .off
        }
        return CameraRuntimeSnapshot(
            state: state,
            activeSource: active?.source,
            pendingSource: pending?.source,
            applicationID: active?.applicationID ?? pending?.applicationID,
            diagnostic: diagnostic,
        )
    }

    // MARK: - Applying

    private func scene(
        for source: CameraSource,
        context: ToolSessionContext,
    ) async throws -> AndroidEmulatorCameraScene {
        switch source.kind {
        case .image:
            try requireReadableFile(source.path)
            return try .image(path: storage.prepareImageScene(source, for: context.deviceID))
        case .video:
            try requireReadableFile(source.path)
            return try await .video(
                path: storage.prepareVideoScene(source, for: context.deviceID, preparer: videoPreparer)
            )
        case .webcam:
            return try await .webcam(id: resolveWebcam(source.webcamID, context: context).id)
        }
    }

    @discardableResult
    private func requireReadableFile(_ path: String?) throws -> String {
        guard let path else { throw invalidSourceField("path") }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              FileManager.default.isReadableFile(atPath: path)
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "The Android Camera source file is unavailable.",
                details: [
                    .init(key: "field", value: "path"),
                    .init(key: "reason", value: "source_file_unavailable"),
                ]
            )
        }
        return path
    }

    /// `nil` takes the first Mac camera; a `webcam<N>` label takes the Nth.
    private func resolveWebcam(
        _ requested: String?,
        context: ToolSessionContext,
    ) async throws -> AndroidEmulatorHostCamera {
        let cameras = try await hostCameras(context: context)
        var match: AndroidEmulatorHostCamera?
        if let requested {
            match = cameras.first { $0.id == requested }
            if match == nil, requested.hasPrefix("webcam"),
               let index = Int(requested.dropFirst("webcam".count)), cameras.indices.contains(index)
            {
                match = cameras[index]
            }
        } else {
            match = cameras.first
        }
        guard let match else {
            throw TrailError(
                code: .invalidArgument,
                message: "The Mac camera chosen as the Android Camera source is not connected. "
                    + "Connect it, or choose another camera or source.",
                details: [
                    .init(key: "field", value: "webcamId"),
                    .init(key: "reason", value: "webcam_unavailable"),
                    .init(key: "webcamId", value: requested ?? "default"),
                ]
            )
        }
        return match
    }

    /// Live: the Emulator swaps the scene now (it builds the new scene before dropping the old
    /// one, so a failure leaves the camera as it was) and the result is read back. Staged: the
    /// scene waits in `environment.ini` for the next boot Trail starts.
    private func apply(
        _ scene: AndroidEmulatorCameraScene,
        target: AndroidCameraEmulatorTarget,
        context: ToolSessionContext,
    ) async throws {
        try Task.checkCancellation()
        switch target {
        case let .live(control, _):
            try await control.setEnvironment(scene.environment)
            let shown = AndroidEmulatorCameraScene(environment: try await control.environment())
            guard shown == scene else {
                throw TrailError(
                    code: .protocolMismatch,
                    message: "The Android Emulator did not switch its camera to the requested source.",
                    retryable: true,
                    details: [
                        .init(key: "deviceId", value: context.deviceID.rawValue),
                        .init(key: "requested", value: scene.sceneMode),
                        .init(key: "shown", value: shown.sceneMode),
                    ]
                )
            }
        case let .staged(_, file):
            try file.write(scene)
        }
    }

    private func cleanSceneFiles(keeping path: String?, deviceID: DeviceID) {
        do {
            try storage.removeSceneFiles(except: path, for: deviceID)
        } catch {
            logger.debug(
                "Android Camera could not remove an old scene image.",
                ["error": .error(error)]
            )
        }
    }

    // MARK: - Payloads

    private func mutation(
        operation: CameraMutationOperation,
        previous: CameraRuntimeSnapshot,
        current: CameraRuntimeSnapshot,
    ) -> CameraMutationPayload {
        CameraMutationPayload(
            report: CameraTransactionReport(
                operation: operation,
                disposition: previous == current ? .unchanged : .committed,
                previous: previous,
                current: current,
            ),
        )
    }

    /// The selection as the Emulator applies it. A webcam scene has no fit: the Emulator crops
    /// the Mac camera to fill its frame (`webcam_source_mac.mm` crops to 16:9, then
    /// `ImageScaler::AspectFitZoom` center-crops into the frame), so a webcam reads `cover`.
    /// Nothing on the Emulator mirrors (`mirrorSources` is empty), so a requested mirror reads
    /// `false` instead of being silently dropped.
    static func effectiveSelection(_ selection: CameraSourceSelection) throws -> CameraSourceSelection {
        let source = selection.source
        let webcamNeedsCover = source.kind == .webcam && source.fit != .cover
        guard webcamNeedsCover || source.mirror else { return selection }
        return try CameraSourceSelection(
            source: CameraSource(
                kind: source.kind,
                path: source.path,
                webcamID: source.webcamID,
                fit: webcamNeedsCover ? .cover : source.fit,
                mirror: false,
            ),
            applicationID: selection.applicationID,
        )
    }

    /// A webcam is recorded by the Mac camera the scene opened (its AVFoundation unique ID),
    /// not by the default or `webcamN` label it was asked by: what runs names the camera.
    static func recordedSelection(
        _ selection: CameraSourceSelection,
        scene: AndroidEmulatorCameraScene
    ) throws -> CameraSourceSelection {
        guard case let .webcam(id) = scene, selection.source.webcamID != id else { return selection }
        return try CameraSourceSelection(
            source: CameraSource(kind: .webcam, webcamID: id, fit: selection.source.fit, mirror: false),
            applicationID: selection.applicationID,
        )
    }

    /// Sources whose fit Trail bakes into what the Emulator reads.
    static let fitSources: [CameraSourceKind] = [.image, .video]

    /// The Emulator scenes cannot flip what they show: no source takes a mirror.
    static let mirrorSources: [CameraSourceKind] = []

    /// The boot flag a Trail cold boot adds; restarting the device from Trail applies it.
    static let requiredFlag = "-camera-back \(AndroidEmulatorCameraScene.cameraBackValue)"

    private static func restartDiagnostic(code: String) -> SafeDiagnostic {
        SafeDiagnostic(
            code: code,
            message: "This Emulator was not started by Trail, so its camera switches after the device "
                + "restarts from Trail.",
            fields: [.init(key: "requiredFlag", value: requiredFlag)],
        )
    }

    private func coldBootRequired(operation: CameraMutationOperation, context: ToolSessionContext) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "This Android Emulator was not started by Trail; restart the device from Trail "
                + "to switch its camera live.",
            retryable: true,
            details: [
                .init(key: "operation", value: operation.rawValue),
                .init(key: "reason", value: "cold_boot_required"),
                .init(key: "deviceId", value: context.deviceID.rawValue),
                .init(key: "requiredFlag", value: Self.requiredFlag),
            ]
        )
    }

    private func scaledSafeArea(for dimensions: (width: Int, height: Int)) -> CameraFrameRect {
        let canonical = storage.canvas.safeArea
        let x = canonical.x * dimensions.width / storage.canvas.width
        let y = canonical.y * dimensions.height / storage.canvas.height
        let scaledWidth = Int(
            (Double(canonical.width) * Double(dimensions.width) / Double(storage.canvas.width))
                .rounded(),
        )
        let scaledHeight = Int(
            (Double(canonical.height) * Double(dimensions.height) / Double(storage.canvas.height))
                .rounded(),
        )
        return CameraFrameRect(
            x: x,
            y: y,
            width: min(dimensions.width - x, max(1, scaledWidth)),
            height: min(dimensions.height - y, max(1, scaledHeight)),
        )
    }

    private func invalidSourceField(_ field: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: "The Android Camera source is incomplete.",
            details: [.init(key: "field", value: field)],
        )
    }

    private func staleSessionError(context: ToolSessionContext) -> TrailError {
        TrailError(
            code: .sessionStale,
            message: "The Android Camera request targets a stale Session generation.",
            details: [.init(key: "deviceId", value: context.deviceID.rawValue)],
        )
    }

    private static let surfaces: [CameraSurfaceCoverage] = [
        .init(id: "preview", supported: true),
        .init(id: "photo", supported: true),
        .init(id: "frames", supported: true),
        .init(
            id: "metadata",
            supported: true,
            note: "Barcode libraries in the guest app receive the injected frames.",
        ),
        .init(
            id: "picker",
            supported: true,
            note: "ACTION_IMAGE_CAPTURE uses the same injected Emulator Camera device.",
        ),
        .init(
            id: "mirroring",
            supported: false,
            note: "The Emulator Camera backend does not expose a Trail mirroring control.",
        ),
        .init(
            id: "backgroundRemoval",
            supported: false,
            note: "Host background removal is not part of the Emulator Camera backend.",
        ),
        .init(
            id: "systemFrames",
            supported: false,
            note: "System Camera UI frames are outside the Emulator Camera injection surface.",
        ),
    ]
}

/// The selection that produced a scene: the scene keeps only the composed image, so the original
/// path, fit and app are saved beside it, keyed by the exact `scene.mode` they produced.
struct AndroidCameraSelectionRecord: Codable, Hashable, Sendable {
    let sceneMode: String
    let selection: CameraSourceSelection
}

struct AndroidCameraSelectionStore: Sendable {
    private struct Envelope: Codable {
        let version: Int
        let deviceID: String
        let record: AndroidCameraSelectionRecord
    }

    private static let version = 2
    private let root: URL

    init(dataDirectory: URL) {
        root = TrailPaths(dataHome: dataDirectory.standardizedFileURL).runtime
            .appendingPathComponent("android-camera", isDirectory: true)
    }

    /// Nil when absent, or when an earlier Trail wrote it (no migration before launch).
    func load(for deviceID: DeviceID) throws -> AndroidCameraSelectionRecord? {
        let target = url(for: deviceID)
        guard FileManager.default.fileExists(atPath: target.path) else { return nil }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(contentsOf: target)),
              envelope.version == Self.version,
              envelope.deviceID == deviceID.rawValue
        else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The Android Camera selection record is from another Trail version.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)],
            )
        }
        return envelope.record
    }

    func save(_ record: AndroidCameraSelectionRecord, for deviceID: DeviceID) throws {
        let target = url(for: deviceID)
        do {
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try JSONEncoder().encode(
                Envelope(version: Self.version, deviceID: deviceID.rawValue, record: record)
            ).write(to: target, options: .atomic)
        } catch {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android Camera selection could not be saved.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)],
            )
        }
    }

    func remove(for deviceID: DeviceID) throws {
        let target = url(for: deviceID)
        guard FileManager.default.fileExists(atPath: target.path) else { return }
        do {
            try FileManager.default.removeItem(at: target)
        } catch {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android Camera selection could not be removed.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)],
            )
        }
    }

    private func url(for deviceID: DeviceID) -> URL {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in deviceID.rawValue.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        let unpadded = String(hash, radix: 16, uppercase: false)
        let key = String(repeating: "0", count: 16 - unpadded.count) + unpadded
        return root.appendingPathComponent("\(key).json")
    }
}
