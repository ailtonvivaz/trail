import AppKit
import Foundation
import Observation
import TrailAppUI
import TrailLogging
import TrailClient
import TrailMedia
import TrailMirror

enum DevicePowerAction: Hashable, Sendable {
    case start
    case stop
    case restart
}

enum ScreenshotExportPresentationState: Hashable, Sendable {
    case idle
    case capturing
    case awaitingDestination(revision: UInt64)
    case succeeded(URL)
    case failed(PresentationError)
}

@MainActor
@Observable
final class DeviceWorkspaceController {
    private(set) var device: DesktopDevice
    let instanceClock = InstanceClock()
    /// The cable of this physical device connecting or disconnecting, as the catalog pushes it.
    let cableNotices = DeviceCableNoticeController()
    private(set) var state: DeviceWorkspaceState = .idle {
        didSet {
            if state != oldValue { syncWatch() }
        }
    }
    private(set) var geometry: MirrorScreenGeometry? {
        didSet {
            settleAskedAndroidTurnsIfAnswered()
            if geometry != oldValue {
                DesktopLog.stream.debug(
                    "Screen geometry orientation=\(self.geometry?.physicalOrientation ?? "none", privacy: .private) pixels=\(self.geometry?.pixelWidth ?? 0, privacy: .public)x\(self.geometry?.pixelHeight ?? 0, privacy: .public) contentRotation=\(self.geometry?.contentRotation.rawValue ?? -1, privacy: .public) stream=\(Int(self.stream.geometry?.size.width ?? 0), privacy: .public)x\(Int(self.stream.geometry?.size.height ?? 0), privacy: .public)"
                )
            }
            foldDriver.geometryChanged(geometry)
        }
    }
    private(set) var screenshot: DesktopScreenshot?
    private(set) var screenshotExportRequest: ScreenshotExportRequest?
    private(set) var screenshotExportState: ScreenshotExportPresentationState = .idle
    private(set) var inputState: OperationPresentationState = .idle
    private(set) var stopDeviceConfirmationRequested = false
    /// Delete Device is running on this device: the canvas shows the Deleting card (no mirror) until the
    /// device leaves the list or the delete fails.
    private(set) var isBeingDeleted = false {
        didSet {
            if isBeingDeleted != oldValue { syncWatch() }
        }
    }
    /// The Desktop asks before restarting: open apps close and a locked Android asks for its PIN.
    /// The CLI and MCP restart directly.
    private(set) var restartDeviceConfirmationRequested = false
    /// Counts the times the mirror was asked to take the keyboard without a click (`giveMirrorKeyboard`).
    private(set) var mirrorKeyboardRequests = 0
    /// The person turned the reader on away from its tool: by its shortcut or the Device menu.
    @ObservationIgnored var onScreenReaderShortcutTurnsOn: () -> Void = {}
    /// The sheet that lists the screen reader's keyboard shortcuts.
    var showsScreenReaderShortcuts = false
    /// The restart began under a live mirror (a device that restarts inside its Session): the
    /// stream stays open under the restarting card, so the device is back without reconnecting.
    private(set) var restartKeepsMirror = false
    /// What a `.failed` state was doing: turning the device on or off, or nil while opening it.
    private(set) var failedPowerAction: DevicePowerAction?
    private(set) var isShowingDevice = false
    /// The fold of a foldable device; nil on a single-panel device or before the first read.
    var fold: MirrorDeviceFold? { foldDriver.fold }
    /// The poses the daemon last said this foldable can hold; the pose pill offers only these.
    var supportedPoses: [FoldPoseName] { foldDriver.supportedPoses }
    var presentedError: PresentationError?

    let stream: ScreenStreamController
    /// Watch-only mirror of the Session another Trail on this Mac holds on this device.
    private(set) var watchStream: MirrorStreamSession?
    /// The fold, its drives and the device's turns, as Trail Mobile drives them too.
    let foldDriver: FoldDeviceDriver
    /// Who else uses the device (another Trail Desktop, the CLI, MCP): the ring and the pill.
    let presence: DevicePresenceController
    /// The 3D mirror of a foldable device; idle on any other device.
    var foldMirror: FoldMirrorController { foldDriver.mirror }
    let deviceFrame: DeviceFrameController
    let applications: ApplicationController
    /// "Turn On Wi-Fi Connection" on the card of a physical device on its cable.
    let wifiConnection: DeviceWifiConnectionController
    let perception: PerceptionController
    let logs: LogsController
    let crashes: CrashesController
    let accessibility: AccessibilityController
    /// What the device's provider has no channel for; those tools and sections are hidden.
    let toolAvailability: ToolAvailabilityController
    let permissions: PermissionsController
    let services: SimulatorServicesController
    /// Language, region, time zone and time (Info).
    let regional: RegionalSettingsController
    let biometrics: BiometricsController
    let appData: AppDataController
    let deepLinks: DeepLinksController
    let screenReader: ScreenReaderController
    let performance: PerformanceController
    let location: LocationController
    let network: NetworkController
    let reactNative: ReactNativeController
    let camera: CameraController
    let hostCamera: HostCameraController
    let microphone: MicrophoneController
    /// Screens the guest hides from captures (Android), so the mirror says what its black is.
    let protectedScreen: ProtectedScreenController
    /// "Girar automaticamente" of a physical device; followed only there.
    let rotationLock: RotationLockController
    /// Every device's sound on the Mac; this one's is `soundOutput`.
    var soundOutputs: SoundOutputDirectory?

    private let service: any DesktopServicing
    private let requiresVisibleMirror: Bool
    private let screenCommandSender: any ScreenCommandSending
    private let probeRetryPolicy: DeviceWorkspaceProbeRetryPolicy
    private let onDeviceUpdate: @MainActor (DesktopDevice) -> Void
    private let onDeviceCatalogReconciliation: @MainActor (DesktopDeviceCatalog) -> Void
    private let pointerPump = ScreenPointerPump()
    private var startTask: Task<Void, Never>?
    private var operationTask: Task<Void, Never>?
    /// Follows the daemon's `screenGeometry` topic while the workspace is open.
    private var geometryWatchTask: Task<Void, Never>?
    /// The probe waiting for the topic's first reading (`followGeometry`).
    @ObservationIgnored private var firstGeometryWaiter: CheckedContinuation<Void, any Error>?
    /// Advances with each follow, so a cancelled one that is still winding down never answers
    /// the probe waiting on its successor.
    @ObservationIgnored private var geometryWatchGeneration: UInt64 = 0
    private var deviceStopTask: Task<Void, Never>?
    /// Waits on the live catalog (`updateDevice`), such as a stop waiting for the device to land.
    @ObservationIgnored private var deviceUpdateWaiters: [UUID: AsyncStream<DesktopDevice>.Continuation] = [:]
    /// Counts the catalog updates applied (`updateDevice`), so a listing that a newer pushed
    /// catalog overtook while it was in flight never puts its older device back.
    @ObservationIgnored private var deviceUpdateCount: UInt64 = 0
    private var deviceRestartTask: Task<Void, Never>?
    private var cameraColdBootTask: Task<Void, Never>?
    /// The slider's angle while the hinge is being driven live; nil otherwise.
    var hingeDriveAngle: Double? { foldDriver.hingeDriveAngle }
    /// The orientation the rotate buttons last set, until the screen geometry reports it.
    private var heldOrientation: DevicePhysicalOrientation? { foldDriver.heldOrientation }
    /// Physical Android: the device turn the rotate buttons just asked for, shown at once until
    /// the device answers (its rotation lock took the turn, or the interface drew it) or refuses
    /// the command; `askedAndroidTurnsExpiry` only covers an answer that never comes.
    private var askedAndroidTurns: Int?
    @ObservationIgnored private var askedAndroidTurnsExpiry: Task<Void, Never>?

    /// Physical Android: clockwise quarter turns the mirror is shown at (`PhysicalAndroidHold`):
    /// the asked turn first, then the turn the rotation is locked at, and on a device following its
    /// sensor how it is held (else the interface's own turn). An app that keeps its orientation never
    /// moves the device: it stays turned with the picture lying inside. nil on any other device.
    var physicalAndroidHeldTurns: Int? {
        guard device.platform == .android, device.isPhysical else { return nil }
        return PhysicalAndroidHold.heldTurns(
            asked: askedAndroidTurns,
            lock: rotationLock.state,
            contentTurns: geometry?.contentRotation.rawValue,
            physicalTurns: PhysicalAndroidHold.turns(held: geometry?.physicalOrientation)
        )
    }

    /// The turn just asked for, else the shape the screen reports (`turnsBetweenTwoPositions`).
    var bareScreenTurns: Int? {
        guard device.turnsBetweenTwoPositions, canRotate, foldability != true, deviceFrame.frame == nil,
              let geometry else { return nil }
        if let heldOrientation { return heldOrientation == .portrait ? 0 : 1 }
        return geometry.viewportWidth > geometry.viewportHeight ? 1 : 0
    }

    /// Clockwise quarter turns the device is held at on screen (landscape-right is one): the turn
    /// the rotate buttons just set, else the reported one; nil while unknown and on a foldable,
    /// which the 3D mirror turns.
    var heldQuarterTurns: Int? {
        guard geometry?.isFoldable != true else { return nil }
        let orientation = heldOrientation
            ?? geometry?.physicalOrientation.flatMap(DevicePhysicalOrientation.init(rawValue:))
        switch orientation {
        case .portrait: return 0
        case .landscapeRight: return 1
        case .portraitUpsideDown: return 2
        case .landscapeLeft: return 3
        default: return nil
        }
    }
    /// The shell as the 2D canvas draws it now: its width over height after the device's hold (what
    /// `HeldDeviceView` lays out) and the room its hardware buttons take beside it. The one source
    /// the main window sizes itself from; nil until the device's shell has resolved.
    var drawnShape: DrawnDeviceShape? {
        guard let shell = drawnShell else { return nil }
        return DrawnDeviceShape(deviceID: device.id, aspect: shell.aspect, buttonRoom: shell.buttonRoom,
                                hasButtons: shell.buttonRoom > 0 || shell.topButtons || shell.bottomButtons)
    }

    /// Whether the lit screen shows wider than tall on the canvas, however the interface is
    /// drawn: the panel's shape at rest (a phone and the Duo's cover tall, the Duo's inner panel
    /// open wide), turned by how the device is held. The rotate button draws this shape.
    var screenShowsWide: Bool {
        if let turns = physicalAndroidHeldTurns {
            return !turns.isMultiple(of: 2)
        }
        let panel = geometry?.foldPanel ?? fold?.panel
        let held = (fold?.physicalOrientation ?? heldOrientation?.rawValue ?? geometry?.physicalOrientation)
            .flatMap(DevicePhysicalOrientation.init(rawValue:))
        let sideways = held == .landscapeLeft || held == .landscapeRight
        return (panel == .inner) != sideways
    }
    private var screenshotExportSequence = ScreenshotExportRequestSequence()
    private var activationOrigin: ContinuousClock.Instant = .now
    /// Advances when the device's Runner becomes ready after its user unlocked it: inspection
    /// that waited for the unlock loads again on its own.
    private(set) var inspectionEpoch: UInt64 = 0

    /// What the mirror last showed of this device, kept by the app
    /// while another device is shown, so coming back starts where it was.
    var presentation: DeviceWorkspacePresentation {
        DeviceWorkspacePresentation(geometry: geometry, fold: fold, picture: stream.lastPicture)
    }

    /// Starts from what the mirror last showed: the shell, the 3D placement and the hold are
    /// right from the first frame; the live reads correct whatever changed meanwhile.
    func restore(_ presentation: DeviceWorkspacePresentation?) {
        guard let presentation, geometry == nil, fold == nil else { return }
        geometry = presentation.geometry
        foldDriver.restore(fold: presentation.fold)
        if let picture = presentation.picture { stream.restorePicture(picture) }
    }

    init(
        device: DesktopDevice,
        service: any DesktopServicing,
        requiresVisibleMirror: Bool = false,
        screenCommandSender: (any ScreenCommandSending)? = nil,
        probeRetryPolicy: DeviceWorkspaceProbeRetryPolicy = .live,
        frameLibrary: DeviceFrameLibrary = DeviceFrameLibrary(),
        onDeviceUpdate: @escaping @MainActor (DesktopDevice) -> Void = { _ in },
        onDeviceCatalogReconciliation: @escaping @MainActor (DesktopDeviceCatalog) -> Void = { _ in },
        onDaemonIdentityObserved: @escaping @MainActor @Sendable (
            DesktopDaemonIdentity
        ) -> Void = { _ in }
    ) {
        self.device = device
        self.service = service
        self.requiresVisibleMirror = requiresVisibleMirror
        self.probeRetryPolicy = probeRetryPolicy
        self.onDeviceUpdate = onDeviceUpdate
        self.onDeviceCatalogReconciliation = onDeviceCatalogReconciliation
        let stream = ScreenStreamController(
            deviceID: device.id,
            service: service,
            requiresVisibleSurface: requiresVisibleMirror,
            onDaemonIdentityObserved: onDaemonIdentityObserved
        )
        self.stream = stream
        let remoteTouches = stream.remoteTouches
        self.presence = DevicePresenceController(
            deviceID: device.id,
            service: service,
            appearances: stream.driverAppearances,
            lastToucher: { remoteTouches.lastAuthor },
            driversChanged: { remoteTouches.presenceChanged($0) }
        )
        let screenCommandSender = screenCommandSender ?? stream
        self.screenCommandSender = screenCommandSender
        let foldMirror = FoldMirrorController(
            stream: stream,
            // The daemon resolves and serves every fold's model (the Duo's from Xcode, an Android
            // fold's skin art), so the app reads neither: the same path as Trail Mobile.
            modelSource: { [service] model, deviceID, shell in
                guard let url = try await service.deviceModel(deviceID: deviceID) else { return nil }
                return try await model.loadServed(from: url, shell: shell)
            },
            shell: .system
        )
        self.foldDriver = FoldDeviceDriver(
            deviceID: device.id,
            service: service,
            // The Mac's appearance as the system sets it until the 3D view tells its own.
            mirror: foldMirror,
            sender: { command in try await screenCommandSender.sendCommand(command) }
        )
        self.deviceFrame = DeviceFrameController(
            deviceID: device.id,
            service: service,
            library: frameLibrary,
            onResolved: { [weak foldMirror] in foldMirror?.retryUnavailableModel() }
        )
        self.applications = ApplicationController(
            deviceID: device.id,
            service: service,
            canClearData: !device.isInstance && !(device.isPhysical && device.platform == .iOS),
            changesOnlyAppUnderTest: device.isPhysical && device.platform == .iOS
        )
        self.wifiConnection = DeviceWifiConnectionController(
            deviceID: device.id,
            service: service as? any WifiConnectionServicing
        )
        self.perception = PerceptionController(deviceID: device.id, service: service)
        self.logs = LogsController(deviceID: device.id, service: service)
        self.crashes = CrashesController(deviceID: device.id, service: service)
        self.accessibility = AccessibilityController(deviceID: device.id, service: service)
        self.toolAvailability = ToolAvailabilityController(
            deviceID: device.id,
            isPhysical: device.isPhysical,
            kind: DeviceToolKind(platform: device.platform, isPhysical: device.isPhysical),
            isInstance: device.isInstance,
            instanceOperations: Set(device.appInstance?.operations ?? []),
            service: service
        )
        self.permissions = PermissionsController(deviceID: device.id, service: service)
        self.services = SimulatorServicesController(deviceID: device.id, service: service)
        self.regional = RegionalSettingsController(deviceID: device.id, service: service)
        self.biometrics = BiometricsController(
            deviceID: device.id,
            service: service,
            enrollmentDrivesDeviceUI: device.enrollmentDrivesDeviceUI
        )
        self.appData = AppDataController(deviceID: device.id, service: service)
        self.deepLinks = DeepLinksController(service: service)
        self.screenReader = ScreenReaderController(
            deviceID: device.id,
            service: service
        )
        self.performance = PerformanceController(deviceID: device.id, service: service)
        self.location = LocationController(
            deviceID: device.id,
            isPhysical: device.isPhysical,
            service: service
        )
        self.network = NetworkController(
            deviceID: device.id, platform: device.platform, service: service, isInstance: device.isInstance,
            canInspectAppMetro: device.appInstance?.operations.contains("get_react_native") == true
        )
        self.reactNative = ReactNativeController(deviceID: device.id, service: service)
        self.camera = CameraController(deviceID: device.id, service: service)
        self.hostCamera = HostCameraController(deviceID: device.id, service: service)
        self.microphone = MicrophoneController(deviceID: device.id, service: service)
        self.protectedScreen = ProtectedScreenController(deviceID: device.id, service: service)
        self.rotationLock = RotationLockController(deviceID: device.id, service: service)
        self.protectedScreen.onProtectedScreenLeft = { [stream] in
            stream.resynchronize(reason: "protected_screen_left")
        }
        self.stream.onGeometryChange { [weak self] _ in
            self?.refreshGeometryAfterStreamChange()
        }
        foldDriver.host = self
        foldDriver.foldModel = device.foldModel
        self.rotationLock.onFailure = { [weak self] error in self?.presentedError = PresentationError.map(error) }
        self.rotationLock.onStateChange = { [weak self] in self?.settleAskedAndroidTurnsIfAnswered() }
        #if DEBUG
        installFoldDebugHooks()
        #endif
        self.foldMirror.onStaleGeometry = { [weak self] in
            guard let self, !foldDriver.isRefreshingGeometry else { return }
            refreshGeometryAfterStreamChange()
        }
        // The crash pill follows the selected app whichever inspector tool is shown.
        if !toolAvailability.hides(.crashes) {
            self.applications.onSelectedApplicationChange = { [crashes] applicationID in
                crashes.setTarget(applicationID: applicationID)
            }
            crashes.setTarget(applicationID: applications.selectedApplicationID)
        }
        toolAvailability.allowsRefresh = { [weak self] in self?.device.allowsWorkspaceSession ?? false }
        screenReader.onEnabledChange = { [toolAvailability] in toolAvailability.refresh() }
        screenReader.onHiddenError = { [weak self] error in
            // The device turned off or restarted with a command on its way: the canvas already says so.
            guard error.localizationKey.key != "error.device_unavailable" else {
                DesktopLog.runtime.debug("Screen reader shortcut lost its device code=\(error.technicalCode, privacy: .private)")
                return
            }
            self?.presentedError = error
        }
        // The reader's speech and cursor are followed where the daemon reports their reads ready.
        toolAvailability.observeReports { [screenReader] availability in
            let capability = ToolCapabilityID.screenReader.rawValue
            Task {
                await screenReader.setReadable(
                    speech: availability.isReady(capability, operation: ScreenReaderController.speechReadOperation) ?? true,
                    cursor: availability.isReady(capability, operation: ScreenReaderController.cursorReadOperation) ?? true
                )
            }
        }
        // The shell is known from host metadata in every device state, so it loads with the
        // workspace instead of waiting for the live Session.
        if !device.isInstance { deviceFrame.refresh() }
    }

    func updateDevice(_ device: DesktopDevice) {
        if let instance = device.appInstance, instance.id == self.device.id,
           instance.operations != self.device.appInstance?.operations {
            toolAvailability.instanceOperations = Set(instance.operations)
            if isReady { toolAvailability.refresh() }
        }
        let previousDevice = self.device
        let previousState = self.device.state
        if let cableEvent = DeviceCableEvent.between(previous: self.device, current: device) {
            cableNotices.report(cableEvent)
        }
        self.device = device
        if device.appInstance?.statusBar != previousDevice.appInstance?.statusBar {
            instanceClock.refresh(device.appInstance?.statusBar)
        }
        if let dismissed = dismissedHolder,
           device.holder.map(WatchedTargetKey.init) != dismissed
        {
            dismissedHolder = nil
        }
        defer { syncWatch() }
        deviceUpdateCount &+= 1
        for waiter in deviceUpdateWaiters.values { waiter.yield(device) }
        // Another hardware model: the mirror swaps its 3D model, or goes back to 2D.
        foldDriver.foldModel = device.foldModel
        // A physical device opens only while the daemon says it is in use: its usage, not its power
        // state, drives the workspace (pushed with the devices topic, never polled).
        if device.opensOnDemand {
            reconcileUsage(previous: previousDevice)
            return
        }
        // A power action of this workspace owns the transitions it causes.
        guard deviceStopTask == nil, deviceRestartTask == nil, cameraColdBootTask == nil else { return }
        // Another Trail took over this started simulator or emulator: stop local owners while
        // `syncWatch` streams its screen watch-only.
        if previousDevice.holder == nil,
           device.holder != nil,
           device.isStarted,
           state != .idle
        {
            startTask?.cancel()
            startTask = Task { [weak self] in
                await self?.quiesceLocalOwners(keepingPresentation: true)
                guard !Task.isCancelled else { return }
                self?.deviceFrame.refresh()
            }
            return
        }
        // The other Trail let go of this started simulator or emulator: reopen normally instead of
        // staying on the stale `device_in_use` failure, the watch stream or the parked probe.
        // A Take Over of this workspace reopens on its own.
        if previousDevice.holder != nil,
           device.holder == nil,
           device.isStarted,
           state != .idle,
           !isTakingOver
        {
            stream.retry()
            start()
            return
        }
        guard previousState != device.state else { return }
        // The catalog is pushed while this workspace powers the device on; the power action
        // owns that transition and starts the Session when the boot lands. A device reported
        // stopped still ends it.
        if case .starting = state, device.state != .stopped { return }
        if device.isStarted {
            // Booted elsewhere (CLI, MCP, `simctl`): it reads started before its guest finished
            // booting, so it takes the power-on path, which waits for the boot like Ligar does.
            startDevice()
        } else if previousState == .started {
            // Turned off elsewhere (Device Hub, CLI): the controls go off now, not once the
            // local owners have let go.
            state = .stopping
            startTask?.cancel()
            startTask = Task { [weak self] in
                await self?.deactivateForCurrentDeviceState()
            }
        } else if device.state == .transitioning || device.isInstance {
            start()
        } else if device.state == .stopped {
            state = .stopped
        }
    }

    /// A physical device Trail may not open: reachable (or asked for) and not in use. Nothing opens
    /// before the user's Use; a device the Mac does not reach and nobody asked for keeps the
    /// unavailable guidance instead.
    private var waitsForUse: Bool {
        guard device.opensOnDemand, !device.isInUse else { return false }
        return device.isStarted || device.usage?.requested == true
    }

    /// The usage moved (or the device came and went): open when it became in use, close everything
    /// when it left, otherwise settle which card the canvas shows.
    private static func sameUse(_ lhs: DesktopDeviceUsage?, _ rhs: DesktopDeviceUsage?) -> Bool {
        guard let lhs else { return rhs == nil }
        return lhs.sameUse(as: rhs)
    }

    private func reconcileUsage(previous: DesktopDevice) {
        guard state != .idle else { return }
        if device.isInUse {
            // Opens when the device just became in use, or the workspace sits closed; a Session
            // already open (or probing) is left alone, and a failed probe is not retried on every
            // push.
            guard !previous.isInUse || state == .notInUse else { return }
            start()
            return
        }
        let changed = previous.isInUse
            || !Self.sameUse(previous.usage, device.usage)
            || previous.state != device.state
            || previous.presence != device.presence
            || previous.holder != device.holder
        guard changed else { return }
        if waitsForUse {
            DesktopLog.runtime.info("Physical device not in use device=\(self.device.id, privacy: .id) usage=\(self.device.usage?.state.rawValue ?? "none", privacy: .private)")
            start()
        } else {
            // Gone (cable out, nobody asked for it): close everything and show why.
            startTask?.cancel()
            startTask = Task { [weak self] in
                await self?.deactivateForCurrentDeviceState()
            }
        }
    }

    /// Asks Trail to use the physical device (the user clicked Use or Try Again). The daemon
    /// opens its Session and says so on the devices topic; the canvas shows Opening… meanwhile.
    func useDevice() {
        guard device.canUse, usageTask == nil else { return }
        isRequestingUse = true
        presentedError = nil
        let deviceID = device.id
        usageTask = Task { [weak self] in
            guard let self else { return }
            defer {
                usageTask = nil
                isRequestingUse = false
            }
            do {
                try await service.useDevice(deviceID: deviceID)
            } catch is CancellationError {
                DesktopLog.runtime.debug("Use device cancelled device=\(deviceID, privacy: .id)")
            } catch {
                DesktopLog.runtime.notice("Use device failed device=\(deviceID, privacy: .id) error=\(error: error)")
                presentedError = PresentationError.map(error)
            }
        }
    }

    /// Stops using the physical device: the daemon ends its whole Session. The devices topic pushes
    /// the result and the workspace closes then.
    func stopUsing() {
        guard device.canStopUsing, usageTask == nil else { return }
        presentedError = nil
        let deviceID = device.id
        usageTask = Task { [weak self] in
            guard let self else { return }
            defer { usageTask = nil }
            do {
                try await service.releaseDevice(deviceID: deviceID)
            } catch is CancellationError {
                DesktopLog.runtime.debug("Stop using cancelled device=\(deviceID, privacy: .id)")
            } catch {
                DesktopLog.runtime.notice("Stop using failed device=\(deviceID, privacy: .id) error=\(error: error)")
                presentedError = PresentationError.map(error)
            }
        }
    }

    /// Set by the app state: asks to stop using this device, with the confirmation when an agent
    /// or the CLI also uses it.
    @ObservationIgnored var onRequestStopUsing: (String) -> Void = { _ in }

    func requestStopUsing() {
        onRequestStopUsing(device.id)
    }

    /// Between the click on Use and the devices topic's first word about it.
    private(set) var isRequestingUse = false
    private var usageTask: Task<Void, Never>?

    func start() {
        startTask?.cancel()
        if waitsForUse {
            // Closes whatever the last use left open, at once for the controls, then settles.
            state = .notInUse
            startTask = Task { [weak self] in
                await self?.quiesceLocalOwners()
                // A newer start (Stop Using, then Use) cancelled this one: its geometry is not ours to clear.
                guard !Task.isCancelled else { return }
                self?.geometry = nil
            }
            return
        }
        switch device.state {
        case .started:
            if catalogHolder != nil {
                state = .probing
                startTask = Task { [weak self] in
                    await self?.quiesceLocalOwners(keepingPresentation: true)
                    guard !Task.isCancelled else { return }
                    self?.deviceFrame.refresh()
                }
                return
            }
            break
        case .stopped:
            state = .stopped
            return
        case .transitioning:
            if device.isInstance {
                state = .stopping
                return
            }
            startDevice()
            return
        case .unavailable, .unknown:
            let error = PresentationError(
                kind: .device,
                localizationKey: device.isInstance ? "error.instance_cleanup" : "error.device_not_ready",
                technicalCode: device.diagnosticCode ?? "device_unavailable",
                retryable: !device.isInstance
            )
            failedPowerAction = nil
            state = .failed(error)
            return
        }
        startTask = Task { [weak self] in
            await self?.probeAndStart()
        }
    }

    func startDevice() {
        guard !device.isInstance else { return }
        startTask?.cancel()
        state = .starting
        startTask = Task { [weak self] in
            await self?.powerOnAndStart()
        }
    }

    /// `startDevice`, then why it failed to turn on, or nil.
    func startDeviceAndWait() async -> PresentationError? {
        startDevice()
        await startTask?.value
        if failedPowerAction == .start, case let .failed(error) = state { return error }
        return nil
    }

    var isReady: Bool {
        guard watchStream == nil else { return false }
        if case .ready = state { return true }
        return false
    }

    /// Whether the device's controls take a press. A touch on the mirror is left out: the pointer
    /// pump is not observed, so a control turned off by a touch would stay off once it lifts, and
    /// the mouse can't press a control while it holds the screen anyway. An operation started under
    /// a touch is still refused (`runInputOperation`), and typed text waits for it (`pointerIsDown`).
    var acceptsInput: Bool {
        isReady
            && !biometrics.isEnrollingOnDevice
            && operationTask == nil
            && !foldDriver.isRefreshingGeometry
            && cameraColdBootTask == nil
    }

    /// A touch on the mirror is down, or its last frames are still on their way to the device.
    var pointerIsDown: Bool { pointerPump.isActive }

    /// Whether the mirror's screen takes the pointer's touches: the device is ready and the stream
    /// open. Unlike `acceptsInput` it ignores short holds (an operation, a geometry refresh), so the
    /// touch pointer doesn't blink on every key typed.
    var mirrorTakesTouches: Bool {
        isReady && scannedPages == nil
            && !biometrics.isEnrollingOnDevice
            && cameraColdBootTask == nil
            && stream.state.acceptsInput
    }

    /// What keeps `acceptsInput` off, for the log: a control left disabled says why.
    var inputBlockers: [String] {
        var blockers: [String] = []
        if !isReady { blockers.append("state=\(String(describing: state))") }
        if biometrics.isEnrollingOnDevice { blockers.append("enrollingOnDevice") }
        if operationTask != nil { blockers.append("operationTask") }
        if foldDriver.isRefreshingGeometry { blockers.append("geometryRefreshTask") }
        if cameraColdBootTask != nil { blockers.append("cameraColdBootTask") }
        return blockers
    }

    /// App actions wait for the Session like input does, so the app pill stays off while the
    /// device powers on or off; once the Session is up they work even without input.
    var acceptsApplicationActions: Bool {
        guard watchStream == nil else { return false }
        return switch state {
        case .ready, .inputUnavailable: true
        default: false
        }
    }

    /// The iOS Simulator turns any device through its orientation control (Device Hub's picker).
    var canRotate: Bool {
        (device.platform == .iOS || device.platform == .android) && device.supports("rotate_device")
    }

    /// Only a multi-panel display offers poses.
    var isFoldable: Bool {
        geometry?.isFoldable == true
    }

    /// Whether the device folds, as soon as anything tells: the live geometry, else the cached
    /// shell; nil until either is known.
    var foldability: Bool? {
        geometry?.isFoldable ?? deviceFrame.frame?.screenGeometry.isFoldable
    }

    var canStopDevice: Bool {
        !device.isInstance && device.isStarted
            && deviceStopTask == nil
            && deviceRestartTask == nil
            && cameraColdBootTask == nil
    }

    /// Restart reboots a device that is on; a stopped or transitioning device has nothing to
    /// restart (Ligar turns it on).
    var canRestartDevice: Bool {
        !device.isInstance && device.isStarted
            && deviceStopTask == nil
            && deviceRestartTask == nil
            && cameraColdBootTask == nil
            && state != .starting
            && state != .stopping
            && state != .restarting
    }

    var canShowDevice: Bool {
        !device.isInstance && device.platform == .iOS
            && device.isStarted
            && !isShowingDevice
            && deviceStopTask == nil
            && deviceRestartTask == nil
    }

    /// Keeps the Info's language, region and time current while it is open: the CLI, the MCP, an
    /// agent or another Desktop may change them through Trail. Each reading goes to the controller,
    /// which keeps a section's pending edit.
    func keepRegionalCurrent() async {
        let observation = await service.observeRegional(deviceID: device.id)
        do {
            for try await observed in observation {
                switch observed {
                case let .value(.success(result)):
                    // The reading itself: no second read of the device.
                    regional.observed(.success(result.settings))
                case let .value(.failure(error)):
                    regional.observed(.failure(error))
                case let .stale(error):
                    DesktopLog.runtime.debug("Following the regional settings lost the daemon; the client reconnects. device=\(self.device.id, privacy: .id) code=\(error: error)")
                case .current, .gap:
                    break
                }
            }
        } catch {
            DesktopLog.runtime.debug("Following the regional settings ended. device=\(self.device.id, privacy: .id) cause=\(error: error)")
        }
    }

    /// Explicit user action only; Trail never opens a host application implicitly. Which one it
    /// is — Device Hub on Xcode 27, Simulator on Xcode 26 — is the daemon's to decide.
    func showDevice() {
        guard canShowDevice else { return }
        isShowingDevice = true
        Task { [weak self, service, deviceID = device.id] in
            do {
                try await service.showDevice(deviceID: deviceID)
                self?.isShowingDevice = false
            } catch {
                let mapped = PresentationError.map(error)
                DesktopLog.runtime.error(
                    "Device presentation failed device=\(deviceID, privacy: .id) code=\(error: error)"
                )
                guard let self else { return }
                isShowingDevice = false
                presentedError = mapped
            }
        }
    }

    func requestDeviceStopConfirmation() {
        guard canStopDevice else { return }
        stopDeviceConfirmationRequested = true
    }

    func cancelDeviceStopConfirmation() {
        stopDeviceConfirmationRequested = false
    }

    func confirmDeviceStop() {
        guard canStopDevice else {
            stopDeviceConfirmationRequested = false
            return
        }
        stopDeviceConfirmationRequested = false
        state = .stopping
        presentedError = nil
        let pendingStart = startTask
        startTask = nil
        pendingStart?.cancel()
        deviceStopTask = Task { [weak self] in
            guard let self else { return }
            defer { deviceStopTask = nil }
            await pendingStart?.value
            guard !Task.isCancelled else { return }
            await quiesceLocalOwners()
            guard !Task.isCancelled else { return }
            await powerOffDevice()
        }
    }

    /// Lets go of everything this window holds on the device (mirror, probes, observers) before the daemon
    /// deletes it: retiring the Session otherwise waits on them and times out
    /// (`runner_unavailable`, `cleanupCode: timeout`). A device that is off holds nothing.
    func prepareForDelete() async {
        isBeingDeleted = true
        guard device.isStarted else { return }
        state = .stopping
        presentedError = nil
        let pendingStart = startTask
        startTask = nil
        pendingStart?.cancel()
        await pendingStart?.value
        await quiesceLocalOwners()
    }

    /// The delete failed or was refused: the device is still there, open it again.
    func resumeAfterFailedDelete() {
        isBeingDeleted = false
        guard device.isStarted else { return }
        start()
    }

    /// Turns an Emulator opened outside Trail off and on through Trail, which boots it with the
    /// control endpoint the mirror needs (a restart reboots the same Emulator, still without it).
    func reopenThroughTrail() {
        guard canStopDevice else { return }
        state = .stopping
        presentedError = nil
        let pendingStart = startTask
        startTask = nil
        pendingStart?.cancel()
        deviceStopTask = Task { [weak self] in
            guard let self else { return }
            defer { deviceStopTask = nil }
            await pendingStart?.value
            guard !Task.isCancelled else { return }
            await quiesceLocalOwners()
            guard !Task.isCancelled else { return }
            await powerOffDevice()
            guard !Task.isCancelled, case .stopped = state else { return }
            state = .starting
            await powerOnAndStart()
        }
    }

    func requestDeviceRestartConfirmation() {
        guard canRestartDevice else { return }
        restartDeviceConfirmationRequested = true
    }

    func cancelDeviceRestartConfirmation() {
        restartDeviceConfirmationRequested = false
    }

    /// Restarts the device through the daemon (the Session is retired first, like a stop), then
    /// reopens the workspace on the new boot. A device with a screen lock comes back locked.
    /// The confirmed action of `requestDeviceRestartConfirmation`, and a failed restart's retry.
    /// The other Trail on this Mac that drives this device, when opening it said so. The canvas
    /// then says who has it and offers to take it over instead of reconnecting.
    var foreignHolder: TrailDeviceHolder? {
        if isTakingOver { return nil }
        let candidate: TrailDeviceHolder?
        if case let .failed(error) = state, let holder = error.deviceHolder {
            candidate = holder
        } else if case let .inputUnavailable(error) = state, let holder = error.deviceHolder {
            candidate = holder
        } else if case let .failed(failure) = stream.state,
                  let holder = PresentationError.map(failure).deviceHolder {
            candidate = holder
        } else {
            candidate = nil
        }
        guard let candidate, dismissedHolder != WatchedTargetKey(candidate) else { return nil }
        return candidate
    }

    private enum TakeOverPhase {
        case closingWatch
        case requestingOwnership
    }

    private var takeOverPhase: TakeOverPhase?
    var isTakingOver: Bool { takeOverPhase != nil }
    @ObservationIgnored private var takeOverTask: Task<Void, Never>?

    /// Identifies one holding daemon instance (`dataHome` + `processID`), so a restart or handoff
    /// to another Trail reopens the watch stream while unrelated catalog pushes leave it alone.
    private struct WatchedTargetKey: Equatable {
        let dataHome: String
        let processID: Int32

        init(_ holder: TrailDeviceHolder) {
            dataHome = holder.dataHome
            processID = holder.processID
        }
    }

    @ObservationIgnored private var watchedTargetKey: WatchedTargetKey?
    @ObservationIgnored private var watchStopTask: Task<Void, Never>?
    /// A holder this workspace already took over, ignored until the device catalog catches up.
    private var dismissedHolder: WatchedTargetKey?

    /// The holder the daemon's device catalog reports for `inUseByOtherTrail`, excluding one this
    /// workspace already took over while waiting for the catalog push.
    var catalogHolder: TrailDeviceHolder? {
        guard device.displayState == .inUseByOtherTrail, let holder = device.holder else { return nil }
        if dismissedHolder == WatchedTargetKey(holder) { return nil }
        return holder
    }

    /// The other Trail on this Mac holding this device when this workspace is eligible to watch
    /// it; nil while inactive, powering, or taking over. Includes `.ready` because another Trail
    /// taking over a live workspace updates the catalog while `state` stays `.ready`.
    var watchedHolder: TrailDeviceHolder? {
        guard !isBeingDeleted, !isTakingOver else { return nil }
        switch state {
        case .idle, .stopped, .starting, .stopping, .restarting:
            return nil
        case .notInUse, .probing, .inputUnavailable, .failed, .ready:
            return foreignHolder ?? catalogHolder
        }
    }

    private func syncWatch() {
        guard let target = watchedHolder, !target.dataHome.isEmpty else {
            stopWatchStream()
            return
        }
        let key = WatchedTargetKey(target)
        guard watchedTargetKey != key || watchStream == nil else { return }
        stopWatchStream()
        let session = MirrorStreamSession(
            deviceID: device.id,
            host: DesktopWatchStreamHost(service: service),
            requiresVisibleSurface: requiresVisibleMirror
        )
        watchStream = session
        watchedTargetKey = key
        session.start()
    }

    private func stopWatchStream() {
        guard let old = watchStream else { return }
        watchStream = nil
        watchedTargetKey = nil
        let previous = watchStopTask
        watchStopTask = Task {
            await previous?.value
            await old.stop()
        }
    }

    /// Takes the device over from the other Trail that drives it (the user clicked Take Over):
    /// any active watch stream closes first, that Trail ends its Session, then this workspace
    /// opens the device again.
    func takeOverDevice() {
        guard !isTakingOver else { return }
        let takenHolder = watchedHolder.map(WatchedTargetKey.init)
        takeOverPhase = .closingWatch
        presentedError = nil
        let deviceID = device.id
        stopWatchStream()
        let pendingWatchStop = watchStopTask
        takeOverTask = Task { [weak self] in
            await pendingWatchStop?.value
            guard let self else { return }
            defer {
                takeOverTask = nil
                takeOverPhase = nil
                if !Task.isCancelled { syncWatch() }
            }
            guard !Task.isCancelled else { return }
            watchStopTask = nil
            takeOverPhase = .requestingOwnership
            do {
                try await service.takeOverDevice(deviceID: deviceID)
            } catch {
                DesktopLog.runtime.notice(
                    "Take over failed device=\(deviceID, privacy: .id) error=\(error: error)"
                )
                guard !Task.isCancelled else { return }
                presentedError = PresentationError.map(error)
                return
            }
            guard !Task.isCancelled else { return }
            // The catalog may already have dropped the holder while the request ran.
            if let takenHolder, device.holder.map(WatchedTargetKey.init) == takenHolder {
                dismissedHolder = takenHolder
            }
            if !waitsForUse, device.isStarted { state = .probing }
            stream.retry()
            start()
        }
    }

    func restartDevice() {
        restartDeviceConfirmationRequested = false
        guard canRestartDevice else { return }
        restartKeepsMirror = stream.state.isLive
        state = .restarting
        presentedError = nil
        let pendingStart = startTask
        startTask = nil
        pendingStart?.cancel()
        deviceRestartTask = Task { [weak self] in
            guard let self else { return }
            defer {
                deviceRestartTask = nil
                restartKeepsMirror = false
            }
            await pendingStart?.value
            guard !Task.isCancelled else { return }
            // The mirror stays open: a device that restarts inside its Session (Android
            // Emulator) streams its boot; on one that restarts cold the daemon ends the stream
            // and the loop reconnects to the new boot.
            await quiesceLocalOwners(keepingStream: true)
            guard !Task.isCancelled else { return }
            guard await rebootDevice(), !Task.isCancelled else { return }
            // The restart is over, so its probe (which may wait for the user to unlock) never
            // holds the power controls. A mirror still live only needs input proved again.
            if stream.state.isLive {
                resumeAfterRestart()
            } else {
                start()
            }
        }
    }

    /// The device rebooted under a live mirror: prove the Session's input again, keep the stream.
    private func resumeAfterRestart() {
        startTask?.cancel()
        startTask = Task { [weak self] in
            guard let self else { return }
            activationOrigin = .now
            state = .probing
            deviceFrame.refresh()
            await probeInputReadiness()
        }
    }

    func confirmCameraColdBoot() {
        guard isReady,
              deviceStopTask == nil,
              cameraColdBootTask == nil,
              let request = camera.acceptColdBootConfirmation()
        else { return }

        state = .stopping
        presentedError = nil
        let pendingStart = startTask
        startTask = nil
        pendingStart?.cancel()
        cameraColdBootTask = Task { [weak self] in
            guard let self else { return }
            defer { cameraColdBootTask = nil }
            await pendingStart?.value
            guard !Task.isCancelled else { return }
            await quiesceLocalOwners()
            guard !Task.isCancelled else { return }
            await performCameraColdBoot(request)
        }
    }

    func retry() {
        if case .inputUnavailable = state, device.isStarted {
            // The live screen stays up; only input/inspection readiness is retried.
            startTask?.cancel()
            state = .probing
            startTask = Task { [weak self] in
                await self?.probeInputReadiness()
            }
            return
        }
        // A failed shutdown retries the shutdown; turning the device back on would undo the ask.
        if case .failed = state, failedPowerAction == .stop, canStopDevice {
            confirmDeviceStop()
            return
        }
        if case .failed = state, failedPowerAction == .restart, canRestartDevice {
            restartDevice()
            return
        }
        device.isStarted ? start() : startDevice()
    }

    var isPreparingInput: Bool {
        if case .probing = state { return true }
        return false
    }

    /// The live screen is independent of input readiness: it shows while probing and after an
    /// input-readiness failure, and mounts while watching another Trail so the first frame can land.
    var showsLiveScreen: Bool {
        if watchStream != nil { return true }
        return switch state {
        case .probing, .inputUnavailable, .ready: true
        // A device that restarts inside its Session keeps streaming: the mirror shows the boot.
        case .restarting: restartKeepsMirror || stream.state.isLive
        case .idle: device.isStarted && stream.hasPresentedFrame
        case .stopped, .notInUse, .starting, .stopping, .failed: false
        }
    }

    func stop(switchingTo nextDeviceID: String? = nil) async {
        let pendingStart = startTask
        let pendingDeviceStop = deviceStopTask
        let pendingDeviceRestart = deviceRestartTask
        let pendingCameraColdBoot = cameraColdBootTask
        let pendingTakeOver = takeOverTask
        let waitForWatch = nextDeviceID == nil || nextDeviceID == device.id
        // Cancellation and the transition to requesting ownership run on the main actor.
        // Once the request has started, even a different device must wait for it.
        let waitForTakeOver = waitForWatch || takeOverPhase == .requestingOwnership
        pendingStart?.cancel()
        pendingDeviceStop?.cancel()
        pendingDeviceRestart?.cancel()
        pendingCameraColdBoot?.cancel()
        pendingTakeOver?.cancel()
        cableNotices.dismiss()
        startTask = nil
        deviceStopTask = nil
        deviceRestartTask = nil
        cameraColdBootTask = nil
        stopDeviceConfirmationRequested = false
        restartDeviceConfirmationRequested = false
        usageTask?.cancel()
        usageTask = nil
        isRequestingUse = false
        screenshotExportRequest = nil
        screenshotExportState = .idle
        await pendingStart?.value
        await pendingDeviceStop?.value
        await pendingDeviceRestart?.value
        await pendingCameraColdBoot?.value
        if waitForTakeOver { await pendingTakeOver?.value }
        // A watch holds no Session. A different device can start while the old
        // watch drains, even when its opening reply is still pending.
        stopWatchStream()
        let pendingWatchStop = watchStopTask
        watchStopTask = nil
        if waitForWatch {
            await pendingWatchStop?.value
        }
        await quiesceLocalOwners()
        crashes.stop()
        dismissedHolder = nil
        state = .idle
    }

    @ObservationIgnored weak var captureLibrary: CaptureLibrary?
    private var startingPageScan = false
    var scannedPages: Int? {
        captureLibrary?.scans.first { $0.deviceId == device.id }?.pages ?? (startingPageScan ? 0 : nil)
    }

    var canTakeScreenshot: Bool { device.supportsScreenshot && acceptsInput && scannedPages == nil }

    /// Receives every screenshot taken without asking where (the Captures library saves and
    /// copies it).
    @ObservationIgnored var onScreenshotCaptured: ((DesktopScreenshot) -> Void)?
    /// Set by the app: this device's saved-capture toast, if one shows (`CaptureLibrary.canvasToast`).
    @ObservationIgnored var captureToast: () -> CanvasToast? = { nil }
    /// Set by the app: opens a Scenario file dropped on this device, and the window of a Run on it.
    @ObservationIgnored var openScenarioFile: (URL) -> Void = { _ in }
    @ObservationIgnored var openScenarioRun: (TrailScenarioRun) -> Void = { _ in }
    /// An image capture started with the mirror's picture of the screen: the toast shows it at once.
    @ObservationIgnored var onScreenshotStarted: ((NSImage) -> Void)?
    /// The capture `onScreenshotStarted` announced failed or was cancelled.
    @ObservationIgnored var onScreenshotAbandoned: (() -> Void)?
    /// Runs before an image is kept: the 3D view shown now reaches the daemon first.
    @ObservationIgnored var prepareImageCapture: (@MainActor @Sendable () async -> Void)?

    /// Saves straight to the Captures library and copies, as macOS does; `askingWhere` (Option)
    /// asks for a destination instead.
    func captureScreenshot(askingWhere: Bool = false, fullPage: Bool = false) {
        guard canTakeScreenshot, !fullPage || !device.isInstance else { return }
        let started = ContinuousClock.now
        let prepare = askingWhere || fullPage ? nil : prepareImageCapture
        let applicationID = device.appInstance?.applicationID ?? applications.selectedApplicationID
        // With the mirror live, its picture is the preview while the device's lossless PNG is on its way
        // (0.2-1 s over Wi-Fi): the click answers at once. Without it, the toast waits for the capture as before.
        // Only the surface is taken here; its pixels are read off the main thread (the first conversion of a session
        // held the main thread 3.7 s), and the preview shows if the capture is still on its way.
        let picked = ContinuousClock.now
        let source = askingWhere || fullPage || canvasMirrorIsDown ? nil : canvasStream?.currentPicture()
        DesktopLog.runtime.debug(
            "Screenshot preview source picked=\(source != nil, privacy: .public) ms=\(Int(picked.duration(to: .now) / .milliseconds(1)), privacy: .public)"
        )
        var abandon: (@MainActor () -> Void)?
        if source != nil {
            abandon = { [weak self] in self?.onScreenshotAbandoned?() }
        }
        let running = runInputOperation(
            presentation: askingWhere ? .screenshotExport : .screenshotCapture,
            undo: { [weak self] in
                self?.startingPageScan = false
                abandon?()
            },
            completed: { [weak self] _ in self?.startingPageScan = false }
        ) { [service, deviceID = device.id] in
            await prepare?()
            // Kept in the gallery unless asked where (a look saved to a file of one's choosing).
            let capture = askingWhere
                ? try await service.screenshot(deviceID: deviceID)
                : try await service.captureImage(deviceID: deviceID, applicationID: applicationID, fullPage: fullPage)
            let elapsed = started.duration(to: .now)
            DesktopLog.runtime.info(
                "Screenshot captured device=\(deviceID, privacy: .id) ms=\(Int(elapsed / .milliseconds(1)), privacy: .public)"
            )
            return .screenshot(capture)
        }
        if running && fullPage {
            if captureLibrary?.toast?.deviceID == device.id { captureLibrary?.dismissToast() }
            startingPageScan = true
        }
        if running, let source {
            let asked = ContinuousClock.now
            // This capture's own operation: a later capture's must not take this preview.
            let operation = operationTask
            Task { [weak self] in
                let preview = await Task.detached(priority: .userInitiated) { source.image() }.value
                guard let self, let preview else { return }
                DesktopLog.runtime.debug(
                    "Screenshot preview ready ms=\(Int(asked.duration(to: .now) / .milliseconds(1)), privacy: .public)"
                )
                // The capture may have landed (or failed) first: then the toast already shows it, or nothing.
                guard let operation, operationTask == operation else { return }
                onScreenshotStarted?(NSImage(cgImage: preview, size: CGSize(width: preview.width, height: preview.height)))
            }
        }
    }

    func screenshotExportSucceeded(at url: URL) {
        screenshotExportRequest = nil
        screenshotExportState = .succeeded(url)
    }

    func screenshotExportFailed(_ error: any Error) {
        screenshotExportRequest = nil
        let documentError = error as? ScreenshotDocumentError
        let mapped = PresentationError(
            kind: .unexpected,
            localizationKey: documentError?.localizationKey ?? "error.screenshot_save",
            technicalCode: documentError?.technicalCode ?? "screenshot_export_failed",
            retryable: true
        )
        screenshotExportState = .failed(mapped)
        inputState = .failed(mapped)
        DesktopLog.runtime.error(
            "Screenshot export failed device=\(self.device.id, privacy: .id) code=\(mapped.technicalCode, privacy: .private)"
        )
    }

    func cancelScreenshotExport() {
        screenshotExportRequest = nil
        if case .awaitingDestination = screenshotExportState {
            screenshotExportState = .idle
        }
    }

    func dismissScreenshotExportFeedback() {
        switch screenshotExportState {
        case .succeeded, .failed:
            screenshotExportState = .idle
        case .idle, .capturing, .awaitingDestination:
            break
        }
    }

    func tap(at point: CGPoint) {
        runInputOperation { [service, deviceID = device.id] in
            _ = try await service.tap(deviceID: deviceID, point: point)
            return .receipt
        }
    }

    func swipe(from: CGPoint, to: CGPoint) {
        runInputOperation { [service, deviceID = device.id] in
            _ = try await service.swipe(deviceID: deviceID, from: from, to: to)
            return .receipt
        }
    }

    @discardableResult
    func pointerBegan(at point: CGPoint) -> Bool {
        pointerBegan(at: [point])
    }

    @discardableResult
    func pointerBegan(at points: [CGPoint]) -> Bool {
        if let instance = device.appInstance, points.count != 1 || !instance.operations.contains("pointer") { return false }
        if let block = touchBlock {
            presence.notifyBlockedTouch(block)
            return false
        }
        guard isReady,
              !biometrics.isEnrollingOnDevice,
              operationTask == nil,
              !foldDriver.isRefreshingGeometry
        else { return false }
        return pointerPump.begin(
            points: points,
            sender: { [stream] event in
                try await stream.sendPointer(event)
            },
            onFailure: { [weak self] error in
                self?.handlePointerFailure(error)
            }
        )
    }

    func pointerMoved(to points: [CGPoint]) {
        pointerPump.move(to: points)
    }

    func pointerEnded(at points: [CGPoint]) {
        pointerPump.end(at: points)
    }

    func pointerMoved(to point: CGPoint) {
        pointerPump.move(to: point)
    }

    func pointerEnded(at point: CGPoint) {
        pointerPump.end(at: point)
    }

    func pointerCancelled() {
        pointerPump.cancel()
    }

    func type(_ text: String) {
        guard !text.isEmpty, device.appInstance?.operations.contains("type_focused") != false else { return }
        runInputOperation { [screenCommandSender, deviceID = device.id] in
            do {
                try await screenCommandSender.sendCommand(.type(text))
            } catch let error as TrailClientError where error.code == .targetNotActionable {
                // Keys typed on the mirror with no field to take them go nowhere, as on the device
                // itself: no alert.
                DesktopLog.runtime.debug(
                    "Mirror typing ignored, nothing takes text device=\(deviceID, privacy: .id) code=\(error: error)"
                )
            }
            return .receipt
        }
    }

    func pressKey(_ key: InputKey) {
        guard device.appInstance?.operations.contains("press_key") != false else { return }
        runInputOperation { [service, deviceID = device.id] in
            _ = try await service.pressKey(deviceID: deviceID, key: key)
            return .receipt
        }
    }

    /// Who drives the device's reader from the keyboard also types on the device: what is typed next goes
    /// there, as after a click on the mirror.
    func giveMirrorKeyboard() { mirrorKeyboardRequests &+= 1 }

    /// A reader command from the menu or the keyboard, refused like any key while someone else holds the device.
    func performScreenReader(_ command: ScreenReaderCommand) {
        guard isReady, screenReader.isEnabled, !refusesKeyInput() else { return }
        screenReader.perform(command)
    }

    /// The Screen Reader menu and its keys.
    func run(_ shortcut: ScreenReaderShortcut) {
        guard device.supports("get_screen_reader") else { return }
        if shortcut == .shortcutList {
            showsScreenReaderShortcuts = true
            return
        }
        guard isReady else { return }
        if shortcut == .toggle {
            screenReader.setEnabled(!screenReader.isEnabled)
            if screenReader.pendingEnabled == true { onScreenReaderShortcutTurnsOn() }
            return
        }
        if let command = shortcut.command {
            performScreenReader(command)
            return
        }
        guard screenReader.isEnabled, !refusesKeyInput() else { return }
        switch shortcut {
        case .speakItem: screenReader.speakItem()
        case .captionPanel: screenReader.captionPanel.map { screenReader.setCaptionPanel(!$0) }
        case .increaseSpeechRate: screenReader.stepSpeechRate(up: true)
        case .decreaseSpeechRate: screenReader.stepSpeechRate(up: false)
        case .home: home()
        default: break
        }
    }

    func home() {
        guard device.appInstance?.operations.contains("go_home") != false else { return }
        runInputOperation { [screenCommandSender] in
            try await screenCommandSender.sendCommand(.home)
            return .receipt
        }
    }

    func back() {
        guard device.appInstance?.operations.contains("go_back") != false else { return }
        runInputOperation { [screenCommandSender] in
            try await screenCommandSender.sendCommand(.back)
            return .receipt
        }
    }

    /// The protected-screen notice's Back: leaves the screen in one press. A keyboard up over it
    /// is as hidden as the screen and would take the first Back, so it is closed in the same
    /// press. The mirror's own Back stays one key, as on the device.
    @discardableResult
    func leaveProtectedScreen() -> Bool {
        let keyboardShown = protectedScreen.screen?.keyboardShown == true
        return runInputOperation { [screenCommandSender] in
            if keyboardShown {
                try await screenCommandSender.sendCommand(.back)
            }
            try await screenCommandSender.sendCommand(.back)
            return .receipt
        }
    }

    func appSwitcher() {
        guard device.supports("open_app_switcher") else { return }
        runInputOperation { [screenCommandSender] in
            try await screenCommandSender.sendCommand(.appSwitcher)
            return .receipt
        }
    }

    /// Buttons this window holds down, released when let go, or when the window stops driving
    /// the device (the daemon also releases them when the stream closes).
    private(set) var heldHardwareButtons: Set<MirrorHardwareButton> = []
    @ObservationIgnored private var hardwareButtonEdges: Task<Void, Never>?

    /// One edge of a hardware button a person holds: `down` on press, `up` on release, as a
    /// finger on the device. Bypasses the one-operation gate on purpose: a person can hold Volume
    /// while touching the screen, and an `up` must never be dropped behind another operation.
    func hardwareButton(_ button: MirrorHardwareButton, phase: HardwareButtonPhase) {
        guard let wire = HardwareButton(rawValue: button.rawValue) else { return }
        switch phase {
        case .down:
            guard isReady, !heldHardwareButtons.contains(button),
                  !device.isInstance || hardwareButtons.contains(button) else { return }
            heldHardwareButtons.insert(button)
        case .up:
            guard heldHardwareButtons.remove(button) != nil else { return }
        }
        // Edges go out in the order they happened: each waits for the one before it.
        let previous = hardwareButtonEdges
        hardwareButtonEdges = Task { [screenCommandSender, deviceID = device.id] in
            await previous?.value
            do {
                try await screenCommandSender.sendCommand(.button(wire, phase))
            } catch {
                DesktopLog.runtime.notice(
                    "Hardware button edge failed device=\(deviceID, privacy: .id) button=\(button, privacy: .public) phase=\(phase, privacy: .public) error=\(error: error)"
                )
            }
        }
    }

    /// The buttons the device has: the ones its frame draws (iOS, from DeviceKit). The Android
    /// Emulator draws none on its frame, so the keys every emulator has stand in until a skin
    /// says where its buttons are.
    var hardwareButtons: [MirrorHardwareButton] {
        if device.isInstance { return device.instanceButtons }
        let drawn = deviceFrame.frame?.hardwareButtons.map(\.button) ?? []
        if !drawn.isEmpty { return drawn }
        return device.platform == .android ? [.volumeUp, .volumeDown, .power] : []
    }

    /// A press from a menu or the keyboard: down and up, with the short hold of a click.
    func pressHardwareButton(_ button: MirrorHardwareButton) {
        guard !device.isInstance || hardwareButtons.contains(button) else { return }
        guard let wire = HardwareButton(rawValue: button.rawValue) else { return }
        runInputOperation { [screenCommandSender] in
            do {
                try await screenCommandSender.sendCommand(.button(wire, .down))
                do {
                    try await Task.sleep(for: .milliseconds(100))
                } catch {
                    DesktopLog.runtime.debug("Hardware button hold interrupted; releasing")
                }
                try await screenCommandSender.sendCommand(.button(wire, .up))
            } catch {
                DesktopLog.runtime.notice(
                    "Hardware button press failed button=\(button, privacy: .public) error=\(error: error)"
                )
                throw error
            }
            return .receipt
        }
    }

    func releaseHeldHardwareButtons() {
        for button in heldHardwareButtons {
            hardwareButton(button, phase: .up)
        }
    }

    /// Bumped on every shake the user asks for; the mirror wobbles on it.
    private(set) var shakeCount = 0

    func shake() {
        guard device.appInstance?.operations.contains("shake") != false else { return }
        shakeCount &+= 1
        foldMirror.shake()
        runInputOperation { [screenCommandSender] in
            try await screenCommandSender.sendCommand(.shake)
            return .receipt
        }
    }

    // MARK: Fold (`FoldDeviceDriver`)

    /// Explicit user action only. The daemon decides how the device ends up held (the tent and
    /// the laptop turn to their own orientation; every other pose keeps it).
    func setPose(_ pose: FoldPoseName) {
        foldDriver.setPose(pose)
    }

    func restsInShape(of pose: FoldPoseName) -> Bool {
        foldDriver.restsInShape(of: pose)
    }

    func driveHinge(to degrees: Double) {
        foldDriver.driveHinge(to: degrees)
    }

    func endHingeDrive() {
        foldDriver.endHingeDrive()
    }

    func beginEdgeDrag() -> Bool {
        foldDriver.beginEdgeDrag()
    }

    func edgeDragged(by translation: CGSize) {
        foldDriver.edgeDragged(by: translation)
    }

    func endEdgeDrag() {
        foldDriver.endEdgeDrag()
    }

    func beginTurn(_ input: FoldMirrorController.TurnInput) -> Bool {
        foldDriver.beginTurn(input)
    }

    func turned(pan: CGSize? = nil, roll: Double? = nil) {
        foldDriver.turned(pan: pan, roll: roll)
    }

    func endTurn(_ input: FoldMirrorController.TurnInput) {
        foldDriver.endTurn(input)
    }

    func rotateDevice(clockwise: Bool) {
        guard device.supports("rotate_device") else { return }
        if let turns = bareScreenTurns {
            foldDriver.driveOrientation(to: turns == 0 ? .landscapeRight : .portrait)
        } else {
            foldDriver.rotateDevice(clockwise: clockwise)
        }
    }

    func driveOrientation(to orientation: DevicePhysicalOrientation) {
        guard device.appInstance?.operations.contains("rotate_device") != false else { return }
        foldDriver.driveOrientation(to: orientation)
    }

    #if DEBUG
    /// Verification hooks (Debug builds only): another process drives the same paths as the
    /// hinge slider and rotate buttons, so the 3D mirror can be checked without UI input.
    private func installFoldDebugHooks() {
        let center = DistributedNotificationCenter.default()
        center.addObserver(
            forName: Notification.Name("app.vivaz.trail.desktop.fold3d.driveHinge"),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let degrees = (notification.object as? String).flatMap(Double.init)
            MainActor.assumeIsolated {
                guard let self, let degrees else { return }
                self.driveHinge(to: degrees)
                self.endHingeDrive()
            }
        }
        // "dx,dy,milliseconds": the edge grip grabbed and moved by (dx, dy) points and back at
        // 60 Hz, through the same solver as a pointer drag, then released.
        center.addObserver(
            forName: Notification.Name("app.vivaz.trail.desktop.fold3d.dragGrip"),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let values = (notification.object as? String)?.split(separator: ",").compactMap { Double($0) } ?? []
            MainActor.assumeIsolated {
                guard let self, values.count == 3 else { return }
                let (dx, dy, milliseconds) = (values[0], values[1], values[2])
                Task { @MainActor [weak self] in
                    guard let self, self.beginEdgeDrag() else { return }
                    let steps = max(Int(milliseconds / 16), 1)
                    for step in Array(1 ... steps) + Array((0 ..< steps).reversed()) {
                        let t = Double(step) / Double(steps)
                        self.edgeDragged(by: CGSize(width: dx * t, height: dy * t))
                        DesktopLog.stream.debug(
                            "Fold grip drag step dx=\(dx * t, privacy: .public) hinge=\(self.hingeDriveAngle ?? -1, privacy: .public) edge=\(self.foldMirror.edgeGrip.map { "\(Int($0.edge.x)),\(Int($0.edge.y))" } ?? "none", privacy: .private)"
                        )
                        try? await Task.sleep(for: .milliseconds(16))
                    }
                    self.endEdgeDrag()
                }
            }
        }
        // "dx,dy,roll,milliseconds": the model turned by hand, a background drag of (dx, dy)
        // points and a trackpad rotate of `roll` degrees played at 60 Hz, then let go.
        center.addObserver(
            forName: Notification.Name("app.vivaz.trail.desktop.fold3d.turn"),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let values = (notification.object as? String)?.split(separator: ",").compactMap { Double($0) } ?? []
            MainActor.assumeIsolated {
                guard let self, values.count == 4 else { return }
                let (dx, dy, roll, milliseconds) = (values[0], values[1], values[2], values[3])
                Task { @MainActor [weak self] in
                    guard let self, self.beginTurn(.pan) else { return }
                    let steps = max(Int(milliseconds / 16), 1)
                    for step in 1 ... steps {
                        let t = Double(step) / Double(steps)
                        self.turned(pan: CGSize(width: dx * t, height: dy * t), roll: roll * t)
                        try? await Task.sleep(for: .milliseconds(16))
                    }
                    self.endTurn(.pan)
                }
            }
        }
        // "from,to,milliseconds": a slider drag played at 60 Hz, then released.
        center.addObserver(
            forName: Notification.Name("app.vivaz.trail.desktop.fold3d.dragHinge"),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let values = (notification.object as? String)?.split(separator: ",").compactMap { Double($0) } ?? []
            MainActor.assumeIsolated {
                guard let self, values.count == 3 else { return }
                let (from, to, milliseconds) = (values[0], values[1], values[2])
                Task { @MainActor [weak self] in
                    let steps = max(1, Int(milliseconds / 16.7))
                    for step in 0 ... steps {
                        self?.driveHinge(to: from + (to - from) * Double(step) / Double(steps))
                        try? await Task.sleep(for: .milliseconds(16.7))
                    }
                    self?.endHingeDrive()
                }
            }
        }
        center.addObserver(
            forName: Notification.Name("app.vivaz.trail.desktop.fold3d.setPose"),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let pose = (notification.object as? String).flatMap(FoldPoseName.init(rawValue:))
            MainActor.assumeIsolated {
                guard let self, let pose else { return }
                self.setPose(pose)
            }
        }
        center.addObserver(
            forName: Notification.Name("app.vivaz.trail.desktop.fold3d.rotate"),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let clockwise = (notification.object as? String) == "clockwise"
            MainActor.assumeIsolated {
                self?.rotateDevice(clockwise: clockwise)
            }
        }
    }
    #endif

    private func askAndroidTurns(_ turns: Int) {
        askedAndroidTurns = turns
        askedAndroidTurnsExpiry?.cancel()
        // The rotation lock answers every turn, even under an app that keeps its orientation.
        // Only an answer that never comes (the lock unreadable) lets the asked turn expire, and
        // the mirror then shows what the device last reported.
        askedAndroidTurnsExpiry = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                return
            }
            guard let self, self.askedAndroidTurns == turns else { return }
            DesktopLog.runtime.debug(
                "Android turn unanswered, asked turn dropped turns=\(turns, privacy: .public) reported=\(self.geometry?.contentRotation.rawValue ?? -1, privacy: .public)"
            )
            self.settleAskedAndroidTurns()
        }
    }

    private func settleAskedAndroidTurnsIfAnswered() {
        guard let asked = askedAndroidTurns,
              PhysicalAndroidHold.answers(
                  asked: asked,
                  lock: rotationLock.state,
                  contentTurns: geometry?.contentRotation.rawValue
              )
        else { return }
        settleAskedAndroidTurns()
    }

    private func settleAskedAndroidTurns() {
        askedAndroidTurns = nil
        askedAndroidTurnsExpiry?.cancel()
        askedAndroidTurnsExpiry = nil
    }

    /// A device with a 3D model shows it in every state: live, its fold and pictures; otherwise
    /// at rest, dark, in the posture it boots in (`FoldDeviceModel.bootPanel`, else its stopped
    /// shell's: an AVD boots in its hinge default).
    func syncFoldRest() {
        guard let model = device.foldModel else { return }
        if showsLiveScreen {
            foldMirror.endOfflineRest()
            return
        }
        // Not live, the reused scene's pose is not shown: it is how the device was, not how it rests.
        // Until the resting posture is known only the loading indicator shows, never the 2D shell.
        foldDriver.activateMirror(showsCachedPose: false)
        // The posture it boots in: the model's own (the Duo boots closed), else the shell resolved
        // while not live, never one from when it ran (it may have been folded); without a shell,
        // open. Stopped and booting rest alike: Trail boots a fold in that
        // posture. Other states keep what shows (a stop from live, a workspace still opening).
        let panel: FoldPanel
        if let bootPanel = model.bootPanel {
            panel = bootPanel
        } else {
            guard Self.restsInBootPosture(state) else { return }
            switch deviceFrame.restShell {
            case .none:
                deviceFrame.refresh(atRest: true)
                return
            case .resolving:
                return
            case let .resolved(foldPanel):
                panel = foldPanel ?? .inner
            case .unavailable:
                panel = .inner
            }
        }
        foldMirror.restOffline(panel: panel)
    }

    /// A device with a 3D model rests dark in its boot posture while stopped or booting.
    static func restsInBootPosture(_ state: DeviceWorkspaceState) -> Bool {
        switch state {
        case .stopped, .notInUse, .starting: true
        case .idle, .probing, .inputUnavailable, .ready, .stopping, .restarting, .failed: false
        }
    }
    private func probeAndStart() async {
        // The geometry and fold kept from the last visit (`restore`) stay: they place the cached
        // 3D scene until the live reads correct them. Clearing them here left it blank.
        await quiesceLocalOwners(keepingPresentation: true)
        activationOrigin = .now
        state = .probing
        // A foldable known from its cached shell decodes for the 3D mirror from the stream's first
        // synchronization point; one learned from the live geometry switches decoding on later.
        if device.foldModel != nil { foldDriver.activateMirror() }
        // Stream first: the SimulatorKit/host stream holds its own Session lease and never waits
        // for (or starts) the Runner, so the live screen shows while input becomes ready.
        if device.appInstance?.operations.contains("set_regional_settings.clock") == true {
            stream.onPresentedFrame { [weak self] picture in
                guard let self else { return }
                self.instanceClock.present(picture, bar: self.device.appInstance?.statusBar)
            }
        }
        stream.start(measuringFrom: activationOrigin)
        if !device.isInstance { deviceFrame.refresh() }
        await probeInputReadiness()
    }

    /// Probes the Session's host substrate and the geometry used for input. The Desktop never
    /// needs the Runner, so this never waits for one.
    /// Failure keeps the live screen streaming and surfaces input readiness separately.
    private func probeInputReadiness() async {
        var attempt = 1
        let probeStarted = ContinuousClock.now
        while !Task.isCancelled {
            do {
                let probe = try await service.probe(deviceID: device.id)
                try Task.checkCancellation()
                guard probe.readiness == .ready, probe.released else {
                    throw WorkspaceProbeError.notReady
                }
                // The topic's first reading opens the workspace; later ones follow every turn.
                try await followGeometry()
                try Task.checkCancellation()
                state = .ready(probe)
                presentedError = nil
                DesktopLog.runtime.info(
                    "Workspace input ready device=\(self.device.id, privacy: .id) elapsedMs=\(Int(self.activationOrigin.duration(to: .now) / .milliseconds(1)), privacy: .public)"
                )
                applications.start()
                toolAvailability.refresh()
                if device.isInstance {
                    if device.appInstance?.operations.contains("get_fold") == true { foldDriver.start() }
                    return
                }
                deviceFrame.refresh()
                foldDriver.start()
                await screenReader.followState()
                // Only a device in the user's hand has a sensor that fights a turn from Trail.
                if device.isPhysical { rotationLock.start() }
                if probe.deviceLock?.holdsSessionBack == true {
                    await followUnlock()
                }
                return
            } catch is CancellationError {
                DesktopLog.runtime.debug("Workspace probe cancelled device=\(self.device.id, privacy: .id)")
                return
            } catch {
                let mapped = error is WorkspaceProbeError
                    ? PresentationError(
                        kind: .device,
                        localizationKey: "error.device_not_ready",
                        technicalCode: "probe_not_ready",
                        retryable: true
                    )
                    // The geometry topic's failed reading arrives already mapped.
                    : (error as? PresentationError) ?? PresentationError.map(error)
                // A started device whose Session is not ready yet (a boot that began elsewhere)
                // keeps being probed for the boot grace before the workspace gives up on it.
                let booting = mapped.kind == .device && device.isStarted
                    && probeStarted.duration(to: .now) < probeRetryPolicy.bootGrace
                guard mapped.retryable, attempt < probeRetryPolicy.maximumAttempts || booting else {
                    stopFollowingGeometry()
                    state = .inputUnavailable(mapped)
                    DesktopLog.runtime.error("Workspace probe failed device=\(self.device.id, privacy: .id) code=\(mapped.technicalCode, privacy: .private)")
                    return
                }

                DesktopLog.runtime.info(
                    "Workspace probe retry scheduled device=\(self.device.id, privacy: .id) attempt=\(attempt + 1, privacy: .public) code=\(mapped.technicalCode, privacy: .private)"
                )
                do {
                    try await Task.sleep(
                        for: probeRetryPolicy.delay(afterFailedAttempt: attempt)
                    )
                } catch {
                    DesktopLog.runtime.debug(
                        "Workspace probe retry delay cancelled device=\(self.device.id, privacy: .id)"
                    )
                    return
                }
                attempt += 1
            }
        }
    }

    /// A locked device is ready for the mirror and input (its user unlocks it there), not for
    /// what needs the Runner. Follow the daemon's `deviceLock` observation (the Session probe,
    /// read there once a second) until the unlock lands, then let inspection load again. No
    /// notice: the mirror itself shows the lock screen.
    private func followUnlock() async {
        DesktopLog.runtime.info("Workspace follows the device lock device=\(self.device.id, privacy: .id)")
        do {
            for try await observed in await service.observeDeviceLock(deviceID: device.id) {
                try Task.checkCancellation()
                let probe: DesktopDeviceProbe
                switch observed {
                case let .value(.success(read)):
                    probe = read
                case let .value(.failure(error)):
                    DesktopLog.runtime.debug(
                        "Workspace unlock probe failed device=\(self.device.id, privacy: .id) error=\(error: error)"
                    )
                    continue
                case let .stale(error):
                    DesktopLog.runtime.debug(
                        "Workspace unlock observation stale device=\(self.device.id, privacy: .id) code=\(error: error)"
                    )
                    continue
                case .current, .gap:
                    continue
                }
                if case let .ready(current) = state, current.deviceLock != probe.deviceLock {
                    state = .ready(probe)
                }
                guard probe.deviceLock?.holdsSessionBack != true else { continue }
                // How the device is held, which the lock screen's host read could not tell, comes
                // on the `screenGeometry` topic: the daemon re-reads once the Runner's signal is back.
                inspectionEpoch &+= 1
                DesktopLog.runtime.info("Workspace unlocked device=\(self.device.id, privacy: .id)")
                deviceFrame.refresh()
                applications.start()
                foldDriver.refresh()
                toolAvailability.refresh()
                await screenReader.followState()
                return
            }
            DesktopLog.runtime.debug(
                "Workspace unlock observation ended before the unlock device=\(self.device.id, privacy: .id)"
            )
        } catch is CancellationError {
            DesktopLog.runtime.debug("Workspace unlock wait cancelled device=\(self.device.id, privacy: .id)")
        } catch {
            DesktopLog.runtime.debug(
                "Workspace unlock observation failed device=\(self.device.id, privacy: .id) error=\(error: error)"
            )
        }
    }

    private func powerOnAndStart() async {
        do {
            let started = try await service.startDevice(deviceID: device.id)
            try Task.checkCancellation()
            device = started
            onDeviceUpdate(started)
            await probeAndStart()
        } catch is CancellationError {
            DesktopLog.runtime.debug("Device start wait cancelled device=\(self.device.id, privacy: .id)")
        } catch {
            let mapped = PresentationError.map(error)
            failedPowerAction = .start
            state = .failed(mapped)
            presentedError = mapped
            DesktopLog.runtime.error("Device start failed device=\(self.device.id, privacy: .id) code=\(error: error)")
        }
    }

    private func powerOffDevice() async {
        do {
            let stopped = try await service.stopDevice(deviceID: device.id)
            try Task.checkCancellation()
            device = stopped
            onDeviceUpdate(stopped)
            state = .stopped
            await reconcileDeviceCatalogAfterStop(primaryError: nil)
        } catch is CancellationError {
            DesktopLog.runtime.debug("Device stop cancelled device=\(self.device.id, privacy: .id)")
        } catch {
            let mapped = PresentationError.map(error)
            let landed = await reconcileDeviceCatalogAfterStop(primaryError: mapped)
            guard !landed else { return }
            failedPowerAction = .stop
            state = .failed(mapped)
            presentedError = mapped
            DesktopLog.runtime.error(
                "Device stop failed device=\(self.device.id, privacy: .id) code=\(error: error)"
            )
        }
    }

    /// Whether the device booted again.
    private func rebootDevice() async -> Bool {
        do {
            let restarted = try await service.restartDevice(deviceID: device.id)
            try Task.checkCancellation()
            device = restarted
            onDeviceUpdate(restarted)
            geometry = nil
            return true
        } catch is CancellationError {
            DesktopLog.runtime.debug("Device restart cancelled device=\(self.device.id, privacy: .id)")
            return false
        } catch {
            let mapped = PresentationError.map(error)
            failedPowerAction = .restart
            state = .failed(mapped)
            presentedError = mapped
            DesktopLog.runtime.error(
                "Device restart failed device=\(self.device.id, privacy: .id) code=\(error: error)"
            )
            return false
        }
    }

    private func performCameraColdBoot(_ request: DesktopCameraColdBootRequest) async {
        var recoveredWorkspace = false
        do {
            let stopped = try await service.stopDevice(deviceID: device.id)
            try Task.checkCancellation()
            device = stopped
            onDeviceUpdate(stopped)

            state = .starting
            let started = try await service.startDevice(deviceID: device.id)
            try Task.checkCancellation()
            device = started
            onDeviceUpdate(started)

            await probeAndStart()
            try Task.checkCancellation()
            guard isReady else {
                throw presentedError ?? PresentationError(
                    kind: .device,
                    localizationKey: "error.device_not_ready",
                    technicalCode: "camera_cold_boot_probe_failed",
                    retryable: true
                )
            }
            recoveredWorkspace = true

            try await camera.reconcileAfterColdBoot(request)
            try Task.checkCancellation()
            presentedError = nil
        } catch is CancellationError {
            DesktopLog.runtime.debug(
                "Camera cold boot cancelled device=\(self.device.id, privacy: .id)"
            )
        } catch {
            let mapped = error as? PresentationError ?? PresentationError.map(error)
            if !recoveredWorkspace {
                failedPowerAction = .start
                state = .failed(mapped)
            }
            presentedError = mapped
            DesktopLog.runtime.error(
                "Camera cold boot failed device=\(self.device.id, privacy: .id) code=\(mapped.technicalCode, privacy: .private)"
            )
        }
    }

    /// Whether the device landed off. A stop request can fail while the device is already going
    /// down (its session ends with it), so a device still shutting down is waited for, never
    /// reported as a failure. One listing reconciles the catalog; the wait itself follows the live
    /// catalog the app state observes (`updateDevice`), never a poll. At the deadline the catalog
    /// is listed once more before giving up, in case the landing push never came.
    private func reconcileDeviceCatalogAfterStop(primaryError: PresentationError?) async -> Bool {
        do {
            let deadline = ContinuousClock.now + .seconds(60)
            guard var refreshed = try await listDeviceAfterStop() else { return false }
            if refreshed.state == .transitioning {
                if let landed = try await deviceLeavingTransition(until: deadline) {
                    refreshed = landed
                } else {
                    DesktopLog.runtime.debug(
                        "Device still transitioning at the stop deadline; listing once more device=\(self.device.id, privacy: .id)"
                    )
                    guard let relisted = try await listDeviceAfterStop() else { return false }
                    refreshed = relisted
                }
            }
            guard refreshed.state == .stopped else {
                DesktopLog.runtime.debug(
                    "Device did not land off after stop device=\(self.device.id, privacy: .id) state=\(String(describing: refreshed.state), privacy: .private)"
                )
                return false
            }
            state = .stopped
            presentedError = nil
            return true
        } catch is CancellationError {
            DesktopLog.runtime.debug(
                "Device catalog reconciliation cancelled after stop device=\(self.device.id, privacy: .id)"
            )
            return primaryError == nil
        } catch {
            DesktopLog.runtime.debug(
                "Device catalog reconciliation failed after stop device=\(self.device.id, privacy: .id) primary=\(primaryError?.technicalCode ?? "none", privacy: .private) error=\(error: error)"
            )
            return primaryError == nil
        }
    }

    /// This device as one listing of the catalog reports it (nil: no longer listed), reconciled
    /// into the app's catalog. A catalog pushed while the listing was in flight is newer: the
    /// listing is dropped and the pushed device stands.
    private func listDeviceAfterStop() async throws -> DesktopDevice? {
        let updatesBefore = deviceUpdateCount
        let catalog = try await service.deviceCatalog()
        try Task.checkCancellation()
        guard deviceUpdateCount == updatesBefore else {
            DesktopLog.runtime.debug(
                "Device listing after stop overtaken by a pushed catalog; keeping the pushed device device=\(self.device.id, privacy: .id)"
            )
            return device
        }
        onDeviceCatalogReconciliation(catalog)
        guard let refreshed = catalog.devices.first(where: { $0.id == device.id }) else {
            return nil
        }
        device = refreshed
        onDeviceUpdate(refreshed)
        return refreshed
    }

    /// The device as the live catalog next reports it out of `transitioning`, or nil when the
    /// deadline passes first. Every catalog the app state applies reaches this workspace through
    /// `updateDevice`, so this waits on that instead of a second observation.
    private func deviceLeavingTransition(until deadline: ContinuousClock.Instant) async throws -> DesktopDevice? {
        let (updates, continuation) = AsyncStream.makeStream(
            of: DesktopDevice.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        let token = UUID()
        deviceUpdateWaiters[token] = continuation
        defer {
            deviceUpdateWaiters[token] = nil
            continuation.finish()
        }
        guard device.state == .transitioning else { return device }
        let deviceID = device.id
        let timeout = Task {
            do {
                try await Task.sleep(until: deadline, clock: .continuous)
            } catch {
                DesktopLog.runtime.debug(
                    "Device transition deadline released before it passed device=\(deviceID, privacy: .id)"
                )
            }
            continuation.finish()
        }
        defer { timeout.cancel() }
        for await updated in updates where updated.state != .transitioning {
            return updated
        }
        try Task.checkCancellation()
        return nil
    }

    private func deactivateForCurrentDeviceState() async {
        await quiesceLocalOwners()
        geometry = nil
        switch device.state {
        case .stopped:
            state = .stopped
        case .transitioning:
            // Only reached after the device left `started`: it is shutting down.
            state = .stopping
        case .started:
            start()
        case .unavailable, .unknown:
            failedPowerAction = nil
            state = .failed(PresentationError(
                kind: .device,
                localizationKey: device.isInstance ? "error.instance_cleanup" : "error.device_not_ready",
                technicalCode: device.diagnosticCode ?? "device_unavailable",
                retryable: !device.isInstance
            ))
        }
    }

    private func quiesceLocalOwners(keepingStream: Bool = false, keepingPresentation: Bool = false) async {
        let pendingOperation = operationTask
        stopFollowingGeometry()
        operationTask = nil
        settleAskedAndroidTurns()
        pendingOperation?.cancel()
        await foldDriver.stop()
        await pendingOperation?.value
        await pointerPump.cancelAndWait()
        if !keepingStream {
            if device.isInstance {
                stream.onPresentedFrame(nil)
                instanceClock.present(nil, bar: nil)
            }
            await stream.stop(keepingPicture: keepingPresentation)
        }
        toolAvailability.stop()
        await logs.stop()
        await accessibility.stop()
        await permissions.stop()
        await biometrics.stop()
        await appData.stop()
        await deepLinks.stop()
        await screenReader.stop()
        await performance.stop()
        await location.stop()
        await network.stop()
        await camera.stop()
        await hostCamera.tearDown()
        await microphone.stop()
        await deviceFrame.stop()
        await applications.stop()
        rotationLock.stop()
        await perception.stop()
        foldDriver.reset(keepingPresentation: keepingPresentation, keepingStream: keepingStream)
        if !keepingPresentation { geometry = nil }
        inputState = .idle
    }

    private enum OperationResult: Sendable {
        case receipt
        case screenshot(DesktopScreenshot)
        case fold(MirrorDeviceFold)
    }

    private enum OperationPresentation: Equatable {
        case input
        /// Saved to the Captures library; only a failure shows over the screen.
        case screenshotCapture
        case screenshotExport
    }

    /// Whether the operation started (it is ignored while another one runs). `undo` reverts what
    /// the caller showed ahead of the result when the operation fails or is cancelled; `completed`
    /// takes the result when it succeeds.
    @discardableResult
    private func runInputOperation(
        presentation: OperationPresentation = .input,
        undo: (@MainActor () -> Void)? = nil,
        completed: (@MainActor (OperationResult) -> Void)? = nil,
        _ operation: @escaping @Sendable () async throws -> OperationResult
    ) -> Bool {
        guard isReady else {
            DesktopLog.runtime.debug("Ignoring device operation before readiness device=\(self.device.id, privacy: .id)")
            return false
        }
        guard operationTask == nil else {
            DesktopLog.runtime.debug("Ignoring concurrent device operation device=\(self.device.id, privacy: .id)")
            return false
        }
        guard !foldDriver.isRefreshingGeometry else {
            DesktopLog.runtime.debug(
                "Ignoring device operation during geometry refresh device=\(self.device.id, privacy: .id)"
            )
            return false
        }
        guard !pointerPump.isActive else {
            DesktopLog.runtime.debug("Ignoring device operation during pointer gesture device=\(self.device.id, privacy: .id)")
            return false
        }
        // Trail is walking the device's Settings to enroll a fingerprint: input would derail it.
        guard presentation != .input || !biometrics.isEnrollingOnDevice else {
            DesktopLog.runtime.debug("Ignoring input while Trail enrolls on the device device=\(self.device.id, privacy: .id)")
            return false
        }
        if presentation != .input {
            screenshotExportRequest = nil
            screenshotExportState = .capturing
        }
        inputState = .running
        operationTask = Task { [weak self] in
            defer { self?.operationTask = nil }
            do {
                let result = try await operation()
                try Task.checkCancellation()
                completed?(result)
                if case let .screenshot(capture) = result {
                    // A stitched image is taller than the display. It must never resize the live mirror.
                    if capture.capture?.image?.isFullPage == true {
                        self?.screenshotExportState = .idle
                        self?.onScreenshotCaptured?(capture)
                        self?.inputState = .succeeded
                        return
                    }
                    // The screenshot's geometry carries no fold reading; keeping the live one's
                    // keeps a foldable's poses from vanishing after a capture.
                    var captured = capture.geometry
                    if let current = self?.geometry, current.isFoldable, !captured.isFoldable {
                        captured.isFoldable = true
                        captured.foldPanel = current.foldPanel
                        captured.contentRotation = current.contentRotation
                    }
                    let geometryChanged = self?.geometry != captured
                    let applying = ContinuousClock.now
                    self?.screenshot = capture
                    self?.geometry = captured
                    if geometryChanged { self?.deviceFrame.refresh() }
                    DesktopLog.runtime.debug(
                        "Screenshot result applied geometryChanged=\(geometryChanged, privacy: .public) ms=\(Int(applying.duration(to: .now) / .milliseconds(1)), privacy: .public)"
                    )
                    if presentation == .screenshotExport, let self {
                        let request = screenshotExportSequence.next(
                            png: capture.png,
                            deviceName: device.name
                        )
                        screenshotExportRequest = request
                        screenshotExportState = .awaitingDestination(revision: request.revision)
                    }
                    if presentation == .screenshotCapture, let self {
                        screenshotExportState = .idle
                        let handing = ContinuousClock.now
                        onScreenshotCaptured?(capture)
                        DesktopLog.runtime.debug(
                            "Screenshot handed to the library ms=\(Int(handing.duration(to: .now) / .milliseconds(1)), privacy: .public)"
                        )
                    }
                }
                self?.inputState = .succeeded
            } catch is CancellationError {
                DesktopLog.runtime.debug("Device operation cancelled")
                undo?()
                self?.inputState = .idle
                if presentation != .input {
                    self?.screenshotExportRequest = nil
                    self?.screenshotExportState = .idle
                }
            } catch {
                let mapped = PresentationError.map(error)
                undo?()
                self?.inputState = .failed(mapped)
                if presentation != .input {
                    self?.screenshotExportRequest = nil
                    self?.screenshotExportState = .failed(mapped)
                } else {
                    self?.presentedError = mapped
                }
                DesktopLog.runtime.error("Device operation failed code=\(error: error)")
            }
        }
        return true
    }

    /// Refuses a key while another Trail or a driver holds the device, with the blocked-input
    /// feedback. Keys still reach a simulator with VoiceOver on.
    func refusesKeyInput() -> Bool {
        guard refusesInput else { return false }
        notifyBlockedInput()
        return true
    }

    private func handlePointerFailure(_ error: any Error) {
        if presence.handleTouchRejection(error) { return }
        let mapped = PresentationError.map(error)
        inputState = .failed(mapped)
        presentedError = mapped
        DesktopLog.runtime.error("Pointer input failed device=\(self.device.id, privacy: .id) code=\(error: error)")
    }

    /// Follows the daemon's `screenGeometry` topic until the workspace quiesces, and returns once
    /// its first reading shows (or throws why there is none): the workspace opens from it, and a
    /// turn or fold made anywhere (the CLI, the MCP, Device Hub, the Emulator's window, the guest)
    /// shows from the next ones, without a read of its own. A retry subscribes again.
    private func followGeometry() async throws {
        stopFollowingGeometry()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                firstGeometryWaiter = continuation
                geometryWatchGeneration &+= 1
                let generation = geometryWatchGeneration
                geometryWatchTask = Task { [weak self] in
                    await self?.watchGeometry(generation: generation)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumeFirstGeometryWaiter(throwing: CancellationError())
            }
        }
    }

    private func watchGeometry(generation: UInt64) async {
        let deviceID = device.id
        let readings = await service.observeScreenGeometry(deviceID: deviceID)
        // Only the current follow answers the probe or shows a reading.
        let answerProbe = { [weak self] (error: (any Error)?) in
            guard let self, generation == self.geometryWatchGeneration else { return }
            self.resumeFirstGeometryWaiter(throwing: error)
        }
        do {
            for try await observed in readings {
                guard generation == geometryWatchGeneration else { return }
                switch observed {
                case let .value(.success(reading)):
                    let opening = firstGeometryWaiter != nil
                    let changed = reading != geometry
                    // An unchanged reading would only redraw the mirror.
                    if changed { geometry = reading }
                    answerProbe(nil)
                    // The shell frames the screen it shows; the probe and a stream switch load
                    // it themselves.
                    if changed, !opening, !foldDriver.isRefreshingGeometry { deviceFrame.refresh() }
                case let .value(.failure(error)):
                    // The last geometry stays; the next reading replaces it.
                    DesktopLog.stream.debug(
                        "Screen geometry unavailable device=\(deviceID, privacy: .id) code=\(error.technicalCode, privacy: .private)"
                    )
                    answerProbe(error)
                case let .stale(error):
                    DesktopLog.stream.debug(
                        "Screen geometry watch stale; the client reconnects device=\(deviceID, privacy: .id) code=\(error: error)"
                    )
                case .gap, .current:
                    continue
                }
            }
            DesktopLog.stream.debug("Screen geometry watch ended device=\(deviceID, privacy: .id)")
            answerProbe(WorkspaceProbeError.notReady)
        } catch is CancellationError {
            DesktopLog.stream.debug("Screen geometry watch cancelled device=\(deviceID, privacy: .id)")
            answerProbe(CancellationError())
        } catch {
            DesktopLog.stream.debug(
                "Screen geometry watch failed device=\(deviceID, privacy: .id) code=\(error: error)"
            )
            answerProbe(error)
        }
    }

    private func resumeFirstGeometryWaiter(throwing error: (any Error)?) {
        guard let waiter = firstGeometryWaiter else { return }
        firstGeometryWaiter = nil
        if let error {
            waiter.resume(throwing: error)
        } else {
            waiter.resume()
        }
    }

    private func stopFollowingGeometry() {
        let watch = geometryWatchTask
        geometryWatchTask = nil
        geometryWatchGeneration &+= 1
        watch?.cancel()
        resumeFirstGeometryWaiter(throwing: CancellationError())
    }

    /// A new stream epoch: the screen geometry is read again (`FoldDeviceDriver.refreshGeometry`),
    /// once the pointer gesture in flight has ended.
    private func refreshGeometryAfterStreamChange() {
        deviceFrame.invalidate()
        foldDriver.refreshGeometry(
            prepare: { [weak self] in await self?.pointerPump.cancelAndWait() },
            apply: { [weak self] geometry in
                self?.geometry = geometry
                self?.deviceFrame.refresh()
            }
        )
    }
}

extension DeviceWorkspaceController: FoldDeviceHost {
    var acceptsFoldInput: Bool { isReady }

    var isOperationInFlight: Bool { operationTask != nil }

    func runFoldOperation(
        _ operation: @escaping @Sendable () async throws -> MirrorDeviceFold,
        undo: @escaping @MainActor () -> Void,
        completion: @escaping @MainActor (MirrorDeviceFold) -> Void
    ) -> Bool {
        runInputOperation(
            undo: undo,
            completed: { result in
                if case let .fold(fold) = result { completion(fold) }
            }
        ) {
            .fold(try await operation())
        }
    }

    var shownDeviceTurns: Int? { physicalAndroidHeldTurns }

    /// Physical Android: optimistic, the mirror turns now, the old picture with it as on a real
    /// device, and stands upright once the device sends the turned picture.
    func showsTurnItself(to orientation: DevicePhysicalOrientation) -> Bool {
        guard device.platform == .android, device.isPhysical else { return false }
        if let turns = PhysicalAndroidHold.turns(held: orientation.rawValue) {
            askAndroidTurns(turns)
        }
        return true
    }

    func turnRefused(to orientation: DevicePhysicalOrientation, error: any Error) {
        if device.platform == .android, device.isPhysical {
            guard let turns = PhysicalAndroidHold.turns(held: orientation.rawValue),
                  askedAndroidTurns == turns
            else { return }
            DesktopLog.runtime.debug("Android turn refused, mirror back")
            settleAskedAndroidTurns()
        } else if device.platform == .iOS, device.isPhysical,
                  let failure = error as? TrailClientError, failure.code == .actionOutcomeUnknown,
                  failure.details.contains(where: { $0.key == "reached" }) {
            // The mirror already went back. A physical iPhone with Portrait Orientation Lock
            // on answers the turn without moving, so the toast names the likely cause.
            cableNotices.reportTurnRefused()
        } else {
            presentedError = PresentationError.map(error)
        }
    }
}

private enum WorkspaceProbeError: Error {
    case notReady
}

/// What the mirror last showed of a device, kept across device switches.
@MainActor
struct DeviceWorkspacePresentation {
    let geometry: MirrorScreenGeometry?
    let fold: MirrorDeviceFold?
    let picture: FrozenMirrorPicture?
}
