import Foundation
import Observation
import TrailLogging

@MainActor
@Observable
final class CameraController {
    private(set) var presentationState: CameraPresentationState = .inactive
    private(set) var description: DesktopCameraDescription?
    private(set) var runtime: DesktopCameraRuntime?
    private(set) var health: DesktopCameraHealth?
    private(set) var preview: DesktopCameraPreview?
    private(set) var previewUnavailable = false
    private(set) var codesState: DesktopCameraCodesState = .notRequested
    private(set) var lastMutation: DesktopCameraMutation?
    private(set) var applicationID: String?
    private(set) var selectedSourceKind: DesktopCameraSourceKind = .image
    private(set) var selectedFileURL: URL?
    private(set) var selectedWebcamID: String?
    private(set) var fit: DesktopCameraSourceFit = .contain
    /// The person's mirror choice for the chosen kind; nil follows the kind's default.
    private(set) var mirrorOverride: Bool?
    private(set) var lastActivationConfirmed: Bool?
    private(set) var coldBootRequest: DesktopCameraColdBootRequest?
    private(set) var isRefreshing = false
    private(set) var isMutating = false
    private(set) var isCheckingHealth = false
    private(set) var isCapturingPreview = false
    private(set) var isReadingCodes = false
    /// The person turned the replacement on but no source runs yet (still choosing one).
    private(set) var isChoosingSource = false
    /// A live source was turned off: the app keeps the replaced camera until it reopens it, so
    /// the tab says "turning off" instead of "off" until a read after the app reopened shows off.
    private(set) var isStopping = false
    /// The error the tab shows as an alert. A capability the device does not have is never a modal:
    /// the tool is hidden (`ToolAvailabilityController`) and the state says it, so it is dropped here
    /// after being logged by the caller.
    var presentedError: PresentationError? {
        didSet {
            if presentedError?.kind == .capability { presentedError = nil }
        }
    }

    let isInstance: Bool
    private let deviceID: String
    private let service: any DesktopCameraServicing
    private var lifecycleRevision: UInt64 = 0
    private var lifecycleTransitionInFlight = false
    private var loadTask: Task<Void, Never>?
    private var mutationTask: Task<Void, Never>?
    private var healthTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var codesTask: Task<Void, Never>?
    private var reopenTask: Task<Void, Never>?
    private var reloadTask: Task<Void, Never>?
    private var healthWatchTask: Task<Void, Never>?
    /// The tab asked to follow the daemon's Camera state (visible); a reload that cancelled the
    /// follow starts it again once ready.
    private var wantsHealthWatch = false
    private var lastHostAuthorization: DesktopHostCameraAuthorization?
    private var lastApprovedColdBootRequest: DesktopCameraColdBootRequest?
    private var clearStartedWhileActive = false
    /// The person picked a source the runtime does not run yet (for example Webcam while an image
    /// runs, before the Mac camera grant). A description read must not put the running source back.
    private var hasUnappliedSelection = false
    /// The Mac camera to apply once a grant read completes: Webcam was chosen before access existed.
    private var webcamAwaitingGrant: String?
    /// The newest push that arrived while an operation owned the state; applied when it ends.
    private var deferredPush: DesktopCameraHealth?
    private let fileExists: @Sendable (String) -> Bool

    var canApplyFile: Bool {
        guard !isMutating,
              let applicationID,
              !applicationID.isEmpty,
              selectedFileURL != nil,
              selectedSourceKind.isFileSource,
              description?.supportedSources.contains(selectedSourceKind) == true
        else { return false }
        return true
    }

    var canApplyWebcam: Bool {
        guard !isMutating,
              let applicationID,
              !applicationID.isEmpty,
              selectedWebcamID != nil,
              selectedSourceKind == .webcam,
              description?.supportsWebcam == true
        else { return false }
        return true
    }

    var supportsClear: Bool { !isInstance || description?.supportedSources.contains(.pattern) == true }

    var canClear: Bool {
        supportsClear && !isMutating && runtime?.state != .off
    }

    var canConfirm: Bool {
        !isMutating && runtime?.state == .pending
    }

    var canRestartRuntime: Bool {
        guard !isMutating,
              description?.coldBootPolicy != .userApprovalRequired
        else { return false }
        return (
            health?.healthy == false
                || runtime?.state == .active
                || runtime?.state == .failed
        )
    }

    var selectedSourceRequiresColdBoot: Bool {
        description?.requiresColdBoot.contains(selectedSourceKind) == true
    }

    var canRequestColdBoot: Bool {
        guard !isMutating,
              coldBootRequest == nil,
              let description,
              description.coldBootPolicy == .userApprovalRequired
        else { return false }
        // Turning off waits for the restart: the restart has no source to bring up.
        if isClearAwaitingColdBoot { return true }
        guard let source = coldBootSource else { return false }
        if runtime?.state == .pending,
           lastApprovedColdBootRequest?.applicationID == applicationID,
           lastApprovedColdBootRequest?.source == source
        {
            return false
        }
        return description.requiresColdBoot.contains(source.kind)
    }

    var canCapturePreview: Bool {
        !isCapturingPreview && description?.previewOrigin != nil
    }

    /// The replacement switch: on while a source runs (or failed) or while one is being chosen.
    /// A source being turned off reads as off; `isStopping` tells it is not off yet.
    var isReplacing: Bool {
        if isChoosingSource { return true }
        if isClearAwaitingColdBoot { return false }
        return switch runtime?.state {
        case .pending, .active, .failed: true
        case .off, nil: false
        }
    }

    /// The backend turned the camera off, but the device keeps the source until it restarts
    /// (Android: the Emulator only drops a webcam or video on a cold boot). This is the backend's
    /// own state, unlike `isStopping`, which waits for the app to reopen its camera.
    var isClearAwaitingColdBoot: Bool {
        runtime?.diagnostic?.code == Self.clearRequiresColdBootCode
    }

    /// The source the runtime holds, live or waiting for the app.
    var runtimeSource: DesktopCameraSource? {
        runtime?.activeSource ?? runtime?.pendingSource
    }

    /// The pending source only applies after an approved device restart.
    var needsColdBoot: Bool {
        runtime?.state == .pending && canRequestColdBoot
    }

    /// The chosen image or video was moved or deleted after it was picked; the choice is kept.
    var isSelectedFileMissing: Bool {
        guard selectedSourceKind.isFileSource, let selectedFileURL else { return false }
        return !fileExists(selectedFileURL.path)
    }

    /// The producer stopped sending frames for a reason a camera restart can fix. A missing Mac
    /// camera grant also stops frames, but the grant row, not a restart, fixes that. A pending
    /// source waiting for the app to reopen the camera (iOS after a daemon restart) has no frames
    /// to lose yet: it shows the relaunch notice, not a stall.
    var isProducerStalled: Bool {
        guard !isAwaitingAppRelaunch else { return false }
        guard health?.healthy == false || runtime?.state == .failed else { return false }
        return !hasHostAuthorizationDiagnostic && !isClearAwaitingColdBoot
    }

    /// The source is chosen but the app must reopen the camera before frames flow (iOS, after a
    /// daemon restart): the daemon says so with `ios_camera_app_relaunch_required`.
    var isAwaitingAppRelaunch: Bool {
        runtime?.state == .pending
            && runtime?.diagnostic?.code == Self.appRelaunchRequiredCode
    }

    /// `describe()` warnings about what the source does not reach, without the Mac camera grant
    /// ones (the webcam picker already shows the grant).
    var sourceWarnings: [DesktopCameraDiagnostic] {
        (description?.warnings ?? []).filter { !Self.isHostAuthorizationDiagnostic($0) }
    }

    init(
        deviceID: String,
        service: any DesktopCameraServicing,
        isInstance: Bool = false,
        fileExists: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) {
        self.deviceID = deviceID
        self.isInstance = isInstance
        self.service = service
        self.fileExists = fileExists
    }

    /// Reads the camera description again when the Mac camera grant changes (for example after
    /// "Allow Access…" or System Settings), so the sources and state follow without reopening.
    /// The first reading only records the grant. Webcam chosen before access was granted applies
    /// `defaultWebcamID` (the Mac's default camera) once the grant is read: the choice survives
    /// the prompt instead of falling back to the source that ran before.
    func hostCameraAuthorizationChanged(
        to authorization: DesktopHostCameraAuthorization?,
        defaultWebcamID: String? = nil
    ) {
        defer { lastHostAuthorization = authorization ?? lastHostAuthorization }
        guard let authorization,
              let previous = lastHostAuthorization,
              previous != authorization
        else { return }
        if authorization == .authorized,
           isReplacing,
           selectedSourceKind == .webcam,
           selectedWebcamID == nil
        {
            webcamAwaitingGrant = defaultWebcamID
        }
        reloadDescription(reason: "host_authorization")
    }

    /// Follows the Camera state the daemon pushes (`camera` topic) while the tab is visible:
    /// every lifecycle change from any client (this tab, the CLI, an agent) and every health read
    /// arrives here; nothing is read on a timer. Starts once the description is ready (a reload
    /// that cancelled it starts it again) and ends on `stopHealthWatch()`, deactivation, or an
    /// app or device change. It also follows while the description failed: the first reading after
    /// that retries the description, so the tab has no retry button.
    func startHealthWatch() {
        wantsHealthWatch = true
        guard healthWatchTask == nil, canFollowHealth else { return }
        let revision = lifecycleRevision
        let targetApplicationID = applicationID
        healthWatchTask = Task { [weak self, service, deviceID] in
            let pushes = await service.observeCameraHealth(deviceID: deviceID)
            do {
                for try await observed in pushes {
                    guard let self, self.isCurrent(revision: revision, applicationID: targetApplicationID) else {
                        return
                    }
                    self.receivePushedHealth(observed)
                }
                DesktopLog.application.debug("Camera state observation finished")
            } catch is CancellationError {
                DesktopLog.application.debug("Camera state observation cancelled")
            } catch {
                DesktopLog.application.debug(
                    "Camera state observation ended code=\(error: error)"
                )
            }
            guard let self, self.isCurrent(revision: revision, applicationID: targetApplicationID) else { return }
            self.healthWatchTask = nil
        }
    }

    func stopHealthWatch() {
        wantsHealthWatch = false
        healthWatchTask?.cancel()
        healthWatchTask = nil
    }

    /// A state the daemon pushed. A mutation, a load or a health read in flight owns the state
    /// until it ends (its own result applies first), so a push then is kept and applied when the
    /// operation ends: the daemon sends each state once and never repeats a missed one, and it
    /// publishes a change before answering the operation, so the kept push is never older than
    /// the operation's result. A source another client started is adopted as the selection unless
    /// the person picked one not applied yet.
    private func receivePushedHealth(_ observed: DesktopObserved<Result<DesktopCameraHealth, any Error>>) {
        // The description is a one-shot read that backs this screen: the daemon speaking again is
        // the moment to try it again, by itself.
        if case .value = observed, isDescriptionUnreadable, loadTask == nil {
            DesktopLog.application.debug("Camera description retried on the next reading")
            loadDescription(revision: lifecycleRevision, retrying: true)
        }
        switch observed {
        case let .value(.success(pushed)):
            guard isIdleForPush else {
                deferredPush = pushed
                DesktopLog.application.debug("Camera state push deferred while an operation owns the state")
                return
            }
            deferredPush = nil
            adoptPushed(pushed)
        case let .value(.failure(error)):
            // No alert for a background state: the last one stays until the next push.
            DesktopLog.application.debug(
                "Camera state unavailable; keeping the last one code=\(error: error)"
            )
        case let .stale(error):
            DesktopLog.application.debug(
                "Camera state observation stale; the client reconnects code=\(error: error)"
            )
        case .gap, .current:
            break
        }
    }

    private var canFollowHealth: Bool {
        switch presentationState {
        case .ready, .unavailable, .failed: true
        case .inactive, .loading: false
        }
    }

    private var isDescriptionUnreadable: Bool {
        switch presentationState {
        case .unavailable, .failed: true
        case .inactive, .loading, .ready: false
        }
    }

    private var isIdleForPush: Bool {
        presentationState == .ready && !isMutating && !isRefreshing && !isCheckingHealth
    }

    /// Applies the push kept during an operation once nothing owns the state any more.
    private func applyDeferredPushIfIdle() {
        guard let pushed = deferredPush, isIdleForPush else { return }
        deferredPush = nil
        DesktopLog.application.debug("Camera state push applied after the operation ended")
        adoptPushed(pushed)
    }

    private func adoptPushed(_ pushed: DesktopCameraHealth) {
        let previousCaptureState = runtime?.captureState
        if !hasUnappliedSelection,
           let source = pushed.runtime.activeSource ?? pushed.runtime.pendingSource,
           source != runtimeSource,
           description?.supportedSources.contains(source.kind) == true
        {
            adoptSelection(from: source)
        }
        health = pushed
        runtime = pushed.runtime
        if pushed.runtime.state == .off {
            if isInstance { isChoosingSource = false }
            isStopping = false
        }
        if pushed.runtime.captureState == .streaming, previousCaptureState != .streaming {
            refreshObservations(includeHealth: false)
        }
    }

    private func resumeHealthWatchIfWanted() {
        guard wantsHealthWatch else { return }
        startHealthWatch()
    }

    var isWatchingHealth: Bool { healthWatchTask != nil }

    /// The chosen Mac camera went away (unplugged, Continuity iPhone gone): the runtime's webcam
    /// is not in the host catalog any more. Unknown while the catalog is not read with access.
    func isWebcamDisconnected(in catalog: DesktopHostCameraCatalog?) -> Bool {
        guard let catalog,
              catalog.authorization == .authorized,
              let source = runtimeSource,
              source.kind == .webcam,
              let webcamID = source.webcamID
        else { return false }
        return !catalog.devices.contains { $0.id == webcamID }
    }

    func activate(applicationID: String?) async {
        let nextApplicationID = Self.normalizedApplicationID(applicationID)
        guard lifecycleTransitionInFlight
                || self.applicationID != nextApplicationID
                || presentationState == .inactive
        else {
            return
        }
        lifecycleRevision &+= 1
        let revision = lifecycleRevision
        lifecycleTransitionInFlight = true
        await cancelTasks()
        guard !Task.isCancelled, revision == lifecycleRevision else {
            if revision == lifecycleRevision {
                lifecycleTransitionInFlight = false
            }
            return
        }
        lifecycleTransitionInFlight = false
        self.applicationID = nextApplicationID
        resetPresentation()
        loadDescription(revision: revision)
    }

    func deactivate() async {
        await transitionToInactive()
    }

    func stop() async {
        await transitionToInactive()
    }

    func selectSourceKind(_ kind: DesktopCameraSourceKind) {
        guard !isMutating, description?.supportedSources.contains(kind) == true else { return }
        selectedSourceKind = kind
        mirrorOverride = nil
        selectedFileURL = nil
        selectedWebcamID = nil
        webcamAwaitingGrant = nil
        // Coming back to the kind that runs shows its source again instead of an empty choice.
        if let source = runtimeSource, source.kind == kind {
            adoptSelection(from: source)
        } else {
            hasUnappliedSelection = true
            if kind.isGenerated { applyTestSource() }
        }
    }

    /// Turns the replacement on or off. On shows the source rows and applies a complete choice
    /// right away; off clears the runtime. A live source keeps reaching the app until it reopens
    /// the camera, so turning a live source off reads as stopping, never as off at once.
    func setReplacing(_ on: Bool) {
        if on {
            isChoosingSource = true
            isStopping = false
            if isInstance, description?.supportedSources.contains(.pattern) == true {
                selectSourceKind(.pattern)
            } else if selectedSourceKind.isFileSource {
                if !isSelectedFileMissing { applySelectedFile() }
            } else {
                applySelectedWebcam()
            }
        } else {
            isChoosingSource = false
            clear()
        }
    }

    /// Picking a file is applying it: there is no separate Apply step.
    func chooseFile(_ url: URL) {
        selectFile(url)
        applySelectedFile()
    }

    /// Picking a Mac camera is applying it.
    func chooseWebcam(id: String?) {
        selectWebcam(id: id)
        applySelectedWebcam()
    }

    /// Whether the chosen kind takes a fit on this device (the Android Emulator crops a webcam
    /// itself, so there it does not).
    var selectedSourceTakesFit: Bool {
        description?.fitSources.contains(selectedSourceKind) == true
    }

    /// Changing the fit re-applies the chosen source with it.
    func chooseFit(_ fit: DesktopCameraSourceFit) {
        guard fit != self.fit, selectedSourceTakesFit else { return }
        selectFit(fit)
        if selectedSourceKind.isFileSource {
            if !isSelectedFileMissing { applySelectedFile() }
        } else {
            applySelectedWebcam()
        }
    }

    func selectFit(_ fit: DesktopCameraSourceFit) {
        self.fit = fit
    }

    /// Whether the chosen kind can be mirrored on this device (the Android Emulator cannot flip
    /// its webcam, so there it cannot).
    var selectedSourceTakesMirror: Bool {
        description?.mirrorSources.contains(selectedSourceKind) == true
    }

    /// What the app receives: the person's choice, else the kind's default (a webcam is mirrored
    /// like a selfie camera, an image and a video are not). Never mirrored where the platform
    /// cannot flip the kind.
    var mirror: Bool {
        guard selectedSourceTakesMirror else { return false }
        return mirrorOverride ?? (selectedSourceKind == .webcam)
    }

    /// Changing the mirror re-applies the chosen source with it.
    func chooseMirror(_ mirror: Bool) {
        guard mirror != self.mirror, selectedSourceTakesMirror else { return }
        mirrorOverride = mirror
        if selectedSourceKind.isFileSource {
            if !isSelectedFileMissing { applySelectedFile() }
        } else {
            applySelectedWebcam()
        }
    }

    func selectFile(_ url: URL) {
        guard selectedSourceKind.isFileSource else { return }
        selectedFileURL = url
    }

    func selectWebcam(id: String?) {
        guard selectedSourceKind == .webcam else {
            selectedWebcamID = nil
            return
        }
        let normalized = id?.trimmingCharacters(in: .whitespacesAndNewlines)
        selectedWebcamID = normalized?.isEmpty == false ? normalized : nil
    }

    func completeFileImport(_ result: Result<[URL], any Error>) {
        switch result {
        case let .success(urls):
            guard let url = urls.first else {
                let mapped = PresentationError(
                    kind: .invalidRequest,
                    localizationKey: "error.invalid_request",
                    technicalCode: "camera_file_import_empty",
                    retryable: true
                )
                presentedError = mapped
                DesktopLog.application.error("Camera file import returned no selection")
                return
            }
            chooseFile(url)
        case let .failure(error):
            let mapped = Self.presentationError(error)
            presentedError = mapped
            DesktopLog.application.error(
                "Camera file import failed code=\(error: error)"
            )
        }
    }

    func applySelectedFile() {
        guard canApplyFile,
              let applicationID,
              let selectedFileURL
        else { return }

        let revision = lifecycleRevision
        let targetApplicationID = applicationID
        let source = DesktopCameraSource(
            kind: selectedSourceKind,
            path: selectedFileURL.path,
            webcamID: nil,
            fit: fit,
            mirror: mirror
        )
        isMutating = true
        lastMutation = nil
        lastActivationConfirmed = nil
        lastApprovedColdBootRequest = nil
        mutationTask?.cancel()
        mutationTask = Task { [weak self, service, deviceID] in
            let accessed = selectedFileURL.startAccessingSecurityScopedResource()
            defer {
                if accessed { selectedFileURL.stopAccessingSecurityScopedResource() }
            }
            do {
                let mutation = try await service.setCameraSource(
                    deviceID: deviceID,
                    applicationID: targetApplicationID,
                    source: source
                )
                try Task.checkCancellation()
                guard let self, self.isCurrent(revision: revision, applicationID: targetApplicationID) else {
                    return
                }
                apply(mutation)
            } catch is CancellationError {
                DesktopLog.application.debug("Camera source mutation cancelled")
            } catch {
                self?.finishOperation(
                    error,
                    revision: revision,
                    applicationID: targetApplicationID,
                    operation: "set_source"
                )
            }
        }
    }

    func applyTestSource(qr: String? = nil) {
        guard isInstance, !isMutating, let applicationID,
              selectedSourceKind.isGenerated,
              description?.supportedSources.contains(selectedSourceKind) == true
        else { return }
        if let qr {
            guard runtime?.hasQRCode != nil, !qr.isEmpty, qr.utf8.count <= 256, !qr.utf8.contains(0) else { return }
        }
        let source = DesktopCameraSource(
            kind: selectedSourceKind, path: nil, webcamID: nil, fit: .contain, qr: qr
        )
        runMutation(operation: "set_source") { [service, deviceID] in
            try await service.setCameraSource(deviceID: deviceID, applicationID: applicationID, source: source)
        }
    }

    func applySelectedWebcam() {
        guard canApplyWebcam,
              let applicationID,
              let selectedWebcamID
        else { return }
        let source = DesktopCameraSource(
            kind: .webcam,
            path: nil,
            webcamID: selectedWebcamID,
            fit: fit,
            mirror: mirror
        )
        runMutation(operation: "set_webcam") { [service, deviceID] in
            try await service.setCameraSource(
                deviceID: deviceID,
                applicationID: applicationID,
                source: source
            )
        }
    }

    func clear() {
        guard canClear else { return }
        clearStartedWhileActive = !isInstance && runtime?.state == .active
            && (runtime?.captureState == nil || runtime?.captureState == .streaming)
        runMutation(operation: "clear") { [service, deviceID] in
            try await service.clearCamera(deviceID: deviceID)
        }
    }

    func confirmActive() {
        guard canConfirm else { return }
        let revision = lifecycleRevision
        let targetApplicationID = applicationID
        isMutating = true
        mutationTask?.cancel()
        mutationTask = Task { [weak self, service, deviceID] in
            do {
                let result = try await service.confirmCameraActive(deviceID: deviceID)
                try Task.checkCancellation()
                guard let self, self.isCurrent(revision: revision, applicationID: targetApplicationID) else {
                    return
                }
                runtime = result.runtime
                lastActivationConfirmed = result.confirmed
                isMutating = false
                mutationTask = nil
                applyDeferredPushIfIdle()
                refreshObservations(includeHealth: false)
            } catch is CancellationError {
                DesktopLog.application.debug("Camera activation confirmation cancelled")
            } catch {
                self?.finishOperation(
                    error,
                    revision: revision,
                    applicationID: targetApplicationID,
                    operation: "confirm_active"
                )
            }
        }
    }

    /// `presentsErrors` is false for the automatic reads after a change: their failure is logged
    /// and leaves the preview empty instead of interrupting with an alert.
    func checkHealth(presentsErrors: Bool = true) {
        guard !isCheckingHealth else { return }
        let revision = lifecycleRevision
        let targetApplicationID = applicationID
        isCheckingHealth = true
        healthTask?.cancel()
        healthTask = Task { [weak self, service, deviceID] in
            do {
                let result = try await service.cameraHealth(deviceID: deviceID)
                try Task.checkCancellation()
                guard let self, self.isCurrent(revision: revision, applicationID: targetApplicationID) else {
                    return
                }
                health = result
                runtime = result.runtime
                isCheckingHealth = false
                healthTask = nil
                applyDeferredPushIfIdle()
            } catch is CancellationError {
                DesktopLog.application.debug("Camera health check cancelled")
            } catch {
                self?.finishAuxiliaryOperation(
                    error,
                    revision: revision,
                    applicationID: targetApplicationID,
                    operation: "health",
                    presentsError: presentsErrors
                ) { controller in
                    controller.isCheckingHealth = false
                    controller.healthTask = nil
                    controller.applyDeferredPushIfIdle()
                }
            }
        }
    }

    func restartRuntime() {
        guard canRestartRuntime else { return }
        runMutation(operation: "restart_runtime") { [service, deviceID] in
            try await service.restartCameraRuntime(deviceID: deviceID)
        }
    }

    func requestColdBootConfirmation() {
        guard canRequestColdBoot,
              let applicationID,
              let description
        else { return }
        // A restart that finishes turning the camera off brings no source to confirm.
        let source = isClearAwaitingColdBoot ? nil : coldBootSource
        guard isClearAwaitingColdBoot || source != nil else { return }
        coldBootRequest = DesktopCameraColdBootRequest(
            applicationID: applicationID,
            source: source,
            hint: description.coldBootHint,
            correlationID: lastMutation?.correlationID ?? description.correlationID
        )
    }

    func cancelColdBootConfirmation() {
        coldBootRequest = nil
    }

    func acceptColdBootConfirmation() -> DesktopCameraColdBootRequest? {
        guard let request = coldBootRequest else { return nil }
        coldBootRequest = nil
        isMutating = true
        presentedError = nil
        return request
    }

    func reconcileAfterColdBoot(_ request: DesktopCameraColdBootRequest) async throws {
        guard let targetApplicationID = Self.normalizedApplicationID(request.applicationID) else {
            throw CameraReconciliationError.missingApplication
        }
        lifecycleRevision &+= 1
        let revision = lifecycleRevision
        lifecycleTransitionInFlight = true
        await cancelTasks()
        try Task.checkCancellation()
        guard revision == lifecycleRevision else { throw CancellationError() }

        lifecycleTransitionInFlight = false
        self.applicationID = targetApplicationID
        lastApprovedColdBootRequest = request
        resetPresentation()
        presentationState = .loading
        isRefreshing = true
        isMutating = true

        do {
            _ = try await service.describeCamera(deviceID: deviceID)
            try Task.checkCancellation()
            guard isCurrent(revision: revision, applicationID: targetApplicationID) else {
                throw CancellationError()
            }

            // A restart that turned the camera off has nothing to confirm: read the state only.
            var confirmed: Bool?
            if request.source != nil {
                confirmed = try await service.confirmCameraActive(deviceID: deviceID).confirmed
                try Task.checkCancellation()
            }
            let reconciledHealth = try await service.cameraHealth(deviceID: deviceID)
            try Task.checkCancellation()
            let reconciledDescription = try await service.describeCamera(deviceID: deviceID)
            try Task.checkCancellation()
            guard isCurrent(revision: revision, applicationID: targetApplicationID) else {
                throw CancellationError()
            }

            description = reconciledDescription
            runtime = reconciledDescription.runtime
            health = reconciledHealth
            lastActivationConfirmed = confirmed
            normalizeSelectedSource(using: reconciledDescription)
            presentationState = .ready
            isRefreshing = false
            isMutating = false
            applyDeferredPushIfIdle()
            refreshObservations(includeHealth: false)
            resumeHealthWatchIfWanted()
        } catch is CancellationError {
            DesktopLog.application.debug("Camera cold boot reconciliation cancelled")
            guard isCurrent(revision: revision, applicationID: targetApplicationID) else {
                throw CancellationError()
            }
            isRefreshing = false
            isMutating = false
            applyDeferredPushIfIdle()
            throw CancellationError()
        } catch {
            guard isCurrent(revision: revision, applicationID: targetApplicationID) else {
                throw CancellationError()
            }
            let mapped = Self.presentationError(error)
            presentationState = mapped.kind == .capability ? .unavailable(mapped) : .failed(mapped)
            presentedError = mapped
            isRefreshing = false
            isMutating = false
            DesktopLog.application.error(
                "Camera cold boot reconciliation failed code=\(error: error)"
            )
            throw error
        }
    }

    /// `emptyFrameRetries` waits for the first frame of a source that just started.
    func capturePreview(maxWidth: Int? = 900, emptyFrameRetries: Int = 0, presentsErrors: Bool = true) {
        guard canCapturePreview else { return }
        let revision = lifecycleRevision
        let targetApplicationID = applicationID
        isCapturingPreview = true
        previewUnavailable = false
        previewTask?.cancel()
        previewTask = Task { [weak self, service, deviceID] in
            do {
                var result = try await service.captureCameraPreview(
                    deviceID: deviceID,
                    maxWidth: maxWidth
                )
                var retriesLeft = emptyFrameRetries
                while result == nil, retriesLeft > 0 {
                    retriesLeft -= 1
                    try await Task.sleep(for: Self.emptyFrameRetryDelay)
                    result = try await service.captureCameraPreview(
                        deviceID: deviceID,
                        maxWidth: maxWidth
                    )
                }
                try Task.checkCancellation()
                guard let self, self.isCurrent(revision: revision, applicationID: targetApplicationID) else {
                    return
                }
                preview = result
                previewUnavailable = result == nil
                isCapturingPreview = false
                previewTask = nil
            } catch is CancellationError {
                DesktopLog.application.debug("Camera preview capture cancelled")
            } catch {
                self?.finishAuxiliaryOperation(
                    error,
                    revision: revision,
                    applicationID: targetApplicationID,
                    operation: "preview",
                    presentsError: presentsErrors
                ) { controller in
                    controller.isCapturingPreview = false
                    controller.previewTask = nil
                }
            }
        }
    }

    func readCodes(presentsErrors: Bool = true) {
        guard !isReadingCodes else { return }
        let revision = lifecycleRevision
        let targetApplicationID = applicationID
        isReadingCodes = true
        codesTask?.cancel()
        codesTask = Task { [weak self, service, deviceID] in
            do {
                let result = try await service.readCameraCodes(deviceID: deviceID)
                try Task.checkCancellation()
                guard let self, self.isCurrent(revision: revision, applicationID: targetApplicationID) else {
                    return
                }
                codesState = result
                isReadingCodes = false
                codesTask = nil
            } catch is CancellationError {
                DesktopLog.application.debug("Camera code read cancelled")
            } catch {
                self?.finishAuxiliaryOperation(
                    error,
                    revision: revision,
                    applicationID: targetApplicationID,
                    operation: "codes",
                    presentsError: presentsErrors
                ) { controller in
                    controller.isReadingCodes = false
                    controller.codesTask = nil
                }
            }
        }
    }

    /// The app was relaunched or quit: a camera it reopens takes the pending source, and a source
    /// being turned off is gone once the app no longer holds it. Reads the runtime again, confirms
    /// a pending source and refreshes the preview.
    func applicationReopened() {
        guard presentationState == .ready, !isMutating, !isRefreshing else { return }
        guard isStopping || runtime?.state == .pending || runtime?.state == .active else { return }
        let revision = lifecycleRevision
        let targetApplicationID = applicationID
        isRefreshing = true
        reopenTask?.cancel()
        reopenTask = Task { [weak self, service, deviceID] in
            do {
                let described = try await service.describeCamera(deviceID: deviceID)
                try Task.checkCancellation()
                guard let self, self.isCurrent(revision: revision, applicationID: targetApplicationID) else {
                    return
                }
                description = described
                runtime = described.runtime
                if described.runtime.state == .off { isStopping = false }
                if described.runtime.state == .pending, !needsColdBoot {
                    let confirmation = try await service.confirmCameraActive(deviceID: deviceID)
                    try Task.checkCancellation()
                    guard self.isCurrent(revision: revision, applicationID: targetApplicationID) else { return }
                    runtime = confirmation.runtime
                    lastActivationConfirmed = confirmation.confirmed
                }
                isRefreshing = false
                reopenTask = nil
                applyDeferredPushIfIdle()
                refreshObservations(includeHealth: true)
            } catch is CancellationError {
                DesktopLog.application.debug("Camera reconciliation after app reopen cancelled")
            } catch {
                self?.finishAuxiliaryOperation(
                    error,
                    revision: revision,
                    applicationID: targetApplicationID,
                    operation: "application_reopened"
                ) { controller in
                    controller.isRefreshing = false
                    controller.reopenTask = nil
                    controller.applyDeferredPushIfIdle()
                }
            }
        }
    }

    /// Reads the description again without leaving the tab: sources, state and selection follow.
    func reloadDescription(reason: String) {
        guard presentationState == .ready, !isMutating else {
            webcamAwaitingGrant = nil
            DesktopLog.application.debug("Camera description reload skipped reason=\(reason, privacy: .private)")
            return
        }
        let revision = lifecycleRevision
        let targetApplicationID = applicationID
        reloadTask?.cancel()
        reloadTask = Task { [weak self, service, deviceID] in
            do {
                let described = try await service.describeCamera(deviceID: deviceID)
                try Task.checkCancellation()
                guard let self, self.isCurrent(revision: revision, applicationID: targetApplicationID) else {
                    return
                }
                description = described
                runtime = described.runtime
                normalizeSelectedSource(using: described)
                reloadTask = nil
                if let webcamID = webcamAwaitingGrant {
                    webcamAwaitingGrant = nil
                    if selectedSourceKind == .webcam, selectedWebcamID == nil {
                        chooseWebcam(id: webcamID)
                        return
                    }
                }
                refreshObservations(includeHealth: true)
            } catch is CancellationError {
                DesktopLog.application.debug("Camera description reload cancelled reason=\(reason, privacy: .private)")
            } catch {
                self?.finishAuxiliaryOperation(
                    error,
                    revision: revision,
                    applicationID: targetApplicationID,
                    operation: "reload_\(reason)",
                    presentsError: false
                ) { controller in
                    controller.reloadTask = nil
                }
            }
        }
    }

    private var coldBootSource: DesktopCameraSource? {
        runtime?.pendingSource ?? runtime?.activeSource
    }
}

private extension CameraController {
    typealias MutationOperation = @Sendable () async throws -> DesktopCameraMutation

    static func normalizedApplicationID(_ applicationID: String?) -> String? {
        guard let normalized = applicationID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !normalized.isEmpty
        else { return nil }
        return normalized
    }

    func transitionToInactive() async {
        lifecycleRevision &+= 1
        let revision = lifecycleRevision
        lifecycleTransitionInFlight = true
        await cancelTasks()
        guard !Task.isCancelled, revision == lifecycleRevision else {
            if revision == lifecycleRevision {
                lifecycleTransitionInFlight = false
            }
            return
        }
        lifecycleTransitionInFlight = false
        applicationID = nil
        resetPresentation()
        presentationState = .inactive
    }

    /// `retrying`: a failed description tried again on a reading; the failure stays on screen
    /// (no spinner flash, no second alert) until the read succeeds.
    func loadDescription(revision: UInt64, retrying: Bool = false) {
        if !retrying { presentationState = .loading }
        isRefreshing = true
        loadTask?.cancel()
        let targetApplicationID = applicationID
        loadTask = Task { [weak self, service, deviceID] in
            do {
                let result = try await service.describeCamera(deviceID: deviceID)
                try Task.checkCancellation()
                guard let self, self.isCurrent(revision: revision, applicationID: targetApplicationID) else {
                    return
                }
                description = result
                runtime = result.runtime
                normalizeSelectedSource(using: result)
                presentationState = .ready
                presentedError = nil
                isRefreshing = false
                loadTask = nil
                applyDeferredPushIfIdle()
                refreshObservations(includeHealth: true)
                resumeHealthWatchIfWanted()
            } catch is CancellationError {
                DesktopLog.application.debug("Camera description cancelled")
            } catch {
                guard let self, self.isCurrent(revision: revision, applicationID: targetApplicationID) else {
                    return
                }
                let mapped = Self.presentationError(error)
                presentationState = mapped.kind == .capability ? .unavailable(mapped) : .failed(mapped)
                if !retrying { presentedError = mapped }
                isRefreshing = false
                loadTask = nil
                DesktopLog.application.error(
                    "Camera description failed code=\(error: error)"
                )
                // The follow waits for the next reading, which retries this read.
                resumeHealthWatchIfWanted()
            }
        }
    }

    func runMutation(
        operation: String,
        _ action: @escaping MutationOperation
    ) {
        guard !isMutating else { return }
        let revision = lifecycleRevision
        let targetApplicationID = applicationID
        isMutating = true
        lastMutation = nil
        lastActivationConfirmed = nil
        lastApprovedColdBootRequest = nil
        mutationTask?.cancel()
        mutationTask = Task { [weak self] in
            do {
                let mutation = try await action()
                try Task.checkCancellation()
                guard let self, self.isCurrent(revision: revision, applicationID: targetApplicationID) else {
                    return
                }
                apply(mutation)
            } catch is CancellationError {
                DesktopLog.application.debug("Camera mutation cancelled operation=\(operation, privacy: .private)")
            } catch {
                self?.finishOperation(
                    error,
                    revision: revision,
                    applicationID: targetApplicationID,
                    operation: operation
                )
            }
        }
    }

    func apply(_ mutation: DesktopCameraMutation) {
        lastMutation = mutation
        runtime = mutation.runtime
        health = nil
        isMutating = false
        mutationTask = nil
        if mutation.committed {
            if isInstance { isChoosingSource = false }
            switch mutation.operation {
            case .setSource, .restartRuntime:
                hasUnappliedSelection = false
                isStopping = false
                preview = nil
                previewUnavailable = false
                codesState = .notRequested
                // A source that just started has no frame history to judge yet: no health read.
                refreshObservations(includeHealth: false)
            case .clear:
                // No explicit stopping state comes back: a live source stays in the app until
                // it reopens the camera, so a clear of a live source reads as stopping.
                // Android answers the clear with a restart to wait for (`isClearAwaitingColdBoot`):
                // that state comes from the backend, not from this app-reopen flag.
                isStopping = clearStartedWhileActive
                    && mutation.runtime.diagnostic?.code != Self.clearRequiresColdBootCode
                preview = nil
                previewUnavailable = false
                codesState = .notRequested
            case .releaseRuntime:
                break
            }
        }
        clearStartedWhileActive = false
        if !mutation.committed { restoreGeneratedChoice() }
        applyDeferredPushIfIdle()
        if !mutation.committed {
            let error = PresentationError(
                kind: .unexpected,
                localizationKey: "error.unexpected",
                technicalCode: mutation.failure?.code ?? "camera_mutation_not_committed",
                retryable: true,
                correlationID: mutation.correlationID
            )
            presentedError = error
        }
    }

    static let emptyFrameRetryDelay: Duration = .milliseconds(400)
    static let emptyFrameRetries = 3
    static let hostAuthorizationCodeMarker = "_camera_host_authorization_"
    static let appRelaunchRequiredCode = "ios_camera_app_relaunch_required"
    static let clearRequiresColdBootCode = "android_camera_clear_requires_cold_boot"

    static func isRunning(_ state: DesktopCameraRuntimeState?) -> Bool {
        state == .active || state == .pending
    }

    static func isHostAuthorizationDiagnostic(_ diagnostic: DesktopCameraDiagnostic) -> Bool {
        diagnostic.code.contains(hostAuthorizationCodeMarker)
    }

    var hasHostAuthorizationDiagnostic: Bool {
        let diagnostics = [runtime?.diagnostic, lastMutation?.failure].compactMap { $0 }
            + (description?.warnings ?? [])
        return diagnostics.contains(where: Self.isHostAuthorizationDiagnostic)
    }

    /// Reads what the app receives once a source runs: the preview, the codes in it and, for a
    /// live source, whether the producer still sends frames. No manual capture step.
    func refreshObservations(includeHealth: Bool) {
        guard let state = runtime?.state, state == .active || state == .pending else { return }
        if includeHealth, state == .active { checkHealth(presentsErrors: false) }
        // A webcam in demand-driven standby intentionally holds no frames while the app is not capturing.
        let webcamInStandby = selectedSourceKind == .webcam
            && (state == .pending || runtime?.captureState == .waiting || runtime?.captureState == .closed)
        if !webcamInStandby && !isInstance {
            capturePreview(emptyFrameRetries: Self.emptyFrameRetries, presentsErrors: false)
            readCodes(presentsErrors: false)
        }
    }

    func adoptSelection(from source: DesktopCameraSource) {
        hasUnappliedSelection = false
        selectedSourceKind = source.kind
        // A source the platform shapes itself reports the fit it gets (a webcam on Android reads
        // cover); that is not the person's choice for the sources that take one.
        if description?.fitSources.contains(source.kind) != false {
            fit = source.fit
        }
        // Same for the mirror: only a kind the platform can flip carries the person's choice.
        mirrorOverride = description?.mirrorSources.contains(source.kind) != false ? source.mirror : nil
        if source.kind.isFileSource {
            selectedFileURL = source.path.map { URL(fileURLWithPath: $0) }
            selectedWebcamID = nil
        } else {
            selectedFileURL = nil
            selectedWebcamID = source.webcamID
        }
    }

    private func restoreGeneratedChoice() {
        guard isInstance, selectedSourceKind.isGenerated else { return }
        hasUnappliedSelection = false
        isChoosingSource = false
        if let source = runtimeSource { adoptSelection(from: source) }
    }

    func finishOperation(
        _ error: any Error,
        revision: UInt64,
        applicationID: String?,
        operation: String
    ) {
        guard isCurrent(revision: revision, applicationID: applicationID) else { return }
        let mapped = Self.presentationError(error)
        isMutating = false
        mutationTask = nil
        presentedError = mapped
        restoreGeneratedChoice()
        applyDeferredPushIfIdle()
        DesktopLog.application.error(
            "Camera operation failed operation=\(operation, privacy: .private) code=\(error: error)"
        )
    }

    func finishAuxiliaryOperation(
        _ error: any Error,
        revision: UInt64,
        applicationID: String?,
        operation: String,
        presentsError: Bool = true,
        cleanup: (CameraController) -> Void
    ) {
        guard isCurrent(revision: revision, applicationID: applicationID) else { return }
        let mapped = Self.presentationError(error)
        cleanup(self)
        if presentsError { presentedError = mapped }
        DesktopLog.application.error(
            "Camera operation failed operation=\(operation, privacy: .private) code=\(error: error)"
        )
    }

    func normalizeSelectedSource(using description: DesktopCameraDescription) {
        // A source the person picked and that has not run yet stays picked: a read in between
        // (the Mac camera grant answered, for one) must not swap it for the running source.
        if hasUnappliedSelection, description.supportedSources.contains(selectedSourceKind) {
            return
        }
        // What runs is what the tab shows, including after a relaunch of the Desktop.
        if let source = description.runtime.activeSource ?? description.runtime.pendingSource,
           description.supportedSources.contains(source.kind)
        {
            adoptSelection(from: source)
            return
        }
        guard !description.supportedSources.contains(selectedSourceKind) else { return }
        selectedSourceKind = isInstance && description.supportedSources.contains(.pattern)
            ? .pattern : (description.fileSources.first ?? description.supportedSources.first ?? .image)
        selectedFileURL = nil
        selectedWebcamID = nil
    }

    func isCurrent(revision: UInt64, applicationID: String?) -> Bool {
        revision == lifecycleRevision && self.applicationID == applicationID
    }

    func resetPresentation() {
        description = nil
        runtime = nil
        selectedFileURL = nil
        selectedWebcamID = nil
        fit = .contain
        mirrorOverride = nil
        isChoosingSource = false
        isStopping = false
        hasUnappliedSelection = false
        webcamAwaitingGrant = nil
        resetTransientResults()
        presentationState = .inactive
    }

    func resetTransientResults() {
        health = nil
        preview = nil
        previewUnavailable = false
        codesState = .notRequested
        lastMutation = nil
        lastActivationConfirmed = nil
        coldBootRequest = nil
        presentedError = nil
        isRefreshing = false
        isMutating = false
        isCheckingHealth = false
        isCapturingPreview = false
        isReadingCodes = false
        clearStartedWhileActive = false
        deferredPush = nil
    }

    func cancelTasksWithoutWaiting() {
        loadTask?.cancel()
        mutationTask?.cancel()
        healthTask?.cancel()
        previewTask?.cancel()
        codesTask?.cancel()
        reopenTask?.cancel()
        reloadTask?.cancel()
        healthWatchTask?.cancel()
        loadTask = nil
        mutationTask = nil
        healthTask = nil
        previewTask = nil
        codesTask = nil
        reopenTask = nil
        reloadTask = nil
        healthWatchTask = nil
    }

    func cancelTasks() async {
        let tasks = [loadTask, mutationTask, healthTask, previewTask, codesTask, reopenTask, reloadTask, healthWatchTask].compactMap { $0 }
        cancelTasksWithoutWaiting()
        for task in tasks { await task.value }
    }

    static func presentationError(_ error: any Error) -> PresentationError {
        if let serviceError = error as? DesktopCameraServiceError {
            return PresentationError(
                kind: .unexpected,
                localizationKey: "error.unexpected",
                technicalCode: serviceError.technicalCode,
                retryable: true
            )
        }
        return PresentationError.map(error)
    }
}

private enum CameraReconciliationError: Error {
    case missingApplication
}
