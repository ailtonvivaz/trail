import Foundation
import Observation
import TrailAppUI
import TrailClient
import TrailLogging
import TrailMedia
import TrailMirror
import UIKit

/// One device as this iPhone or iPad works with it, as Trail Desktop's `DeviceWorkspaceController`
/// is on the Mac: its live screen, its fold (the 3D mirror and the driver Trail Desktop runs too),
/// the shared controllers of `TrailAppUI` over the device's Mac (rotation lock, shell, cable
/// notices, who else uses it), and the input this client sends it (touches, keys, turns).
///
/// `RemoteStore` keeps one per device a view has shown, for as long as the device is listed, and
/// hands it the device's every change (`update`). The stream runs only while a view shows the
/// device and the app is in the foreground. With sample data (DEBUG, no Mac) nothing is sent: the
/// controllers read local services and the scenario's surface stands in for the resolved one.
@MainActor
@Observable
final class RemoteDeviceWorkspace {
    /// What every workspace shares with the app.
    struct Environment {
        /// The shells kept on this iPhone or iPad, so a known device shows its shell at once.
        var frameLibrary: DeviceFrameLibrary
        /// The foldables' 3D models, from the Mac and kept by sha256.
        var modelLibrary: DeviceModelLibrary
        /// Something this device was asked for failed; the app shows it.
        var reportError: @MainActor (String) -> Void
        /// What a notice over the device asks of its Mac (Start, Take Over, Use…): the app's
        /// device actions, which also update the list.
        var performSurfaceAction: @MainActor (DeviceSurfaceAction, RemoteDevice) -> Void
        /// Sample data: "Turn On Wi-Fi Connection" worked, so the sample device says it is on.
        var sampleWifiConnectionTurnedOn: @MainActor (RemoteDevice.ID) -> Void
    }

    /// A sample device's state that the scenario sets and no Mac feeds (DEBUG States). Plain data,
    /// so the store builds it only in DEBUG.
    struct SampleSetup {
        var rotationLock: DeviceRotationLockState?
        /// A surface over the device that this client cannot feed yet.
        var surface: DeviceSurface?
        /// A Scenario's Run on the device, one state after the other.
        var scenarioRuns: [TrailScenarioRunResult] = []
        /// A cable notice held on screen for the capture (the real one leaves by itself).
        var cable: DeviceCableEvent.Kind?
        /// The sample shells of `-TrailRemoteSampleFrames`, one file per sample device id.
        var frames: DeviceFrameLibrary?
    }

    private(set) var device: RemoteDevice
    /// The device's Mac connection: its client, who controls its devices and the mirror's link.
    let connection: RemoteHostConnection
    /// Sample data: nothing goes to a Mac.
    let isSample: Bool

    /// "Rotate automatically" of a physical device, followed while its mirror shows.
    let rotationLock: RotationLockController
    /// The device's real shell, resolved by the Mac (never artwork in this app) and kept.
    let deviceFrame: DeviceFrameController
    /// The cable of a physical device plugged in or pulled out, said for a moment under it.
    let cableNotices: DeviceCableNoticeController
    /// Who else uses the device (Trail Desktop, the CLI, an MCP server). Followed by the view that
    /// shows it (`follow()` in a `.task`); the shared canvas brings that view.
    let presence: DevicePresenceController
    /// "Turn On Wi-Fi Connection" of a physical device on its cable, offered on its Use card.
    let wifiConnection: DeviceWifiConnectionController

    /// Between the tap on Use and the Mac's answer: the card says Opening.
    var isRequestingUse: Bool { pendingAction == .use }
    /// The action this device waits on the Mac for (set by the store while its request runs).
    var pendingAction: RemoteDeviceAction? {
        didSet {
            if pendingAction != oldValue { syncWatch() }
        }
    }
    /// Watch-only mirror of the Session another Trail on the paired Mac holds on this device.
    private(set) var watchStream: MirrorStreamSession?
    /// The other Trail let go of the device: the next resume reopens a stream that failed while it held it.
    private var reopensAfterOtherTrail = false
    /// The fold driver while a foldable's fold is followed (its mirror shows, the Mac said it
    /// folds); nil for any other device, with sample data, or before the Mac said so.
    private(set) var foldDriver: FoldDeviceDriver?
    /// A surface the scenario puts over the device (sample data); nil live.
    private(set) var surfaceOverride: DeviceSurface?
    /// The device's screen as its Mac last reported it (read with a foldable's fold); nil for any
    /// other device, which this client does not read it for.
    private(set) var screenGeometry: MirrorScreenGeometry? {
        didSet {
            if askedTurnsPending, reportedTurns == ownHeldTurns { askedTurnsPending = false }
        }
    }
    @ObservationIgnored private var geometryTask: Task<Void, Never>?
    /// Bumps on every shake this client sends, so the device wobbles on screen.
    private(set) var shakeCount = 0
    /// Home, Back or the App Switcher was pressed on the canvas' keys: the haptic's trigger.
    private(set) var keyCount = 0
    /// Clockwise quarter turns this client asked a device that does not fold to be held at (Rotate,
    /// or Full Screen following how this iPhone or iPad is held), shown at once until the device's
    /// reported orientation says it (`askedTurnsPending`).
    private var ownHeldTurns = 0
    /// This client's turn is on its way: the mirror shows it instead of the reported one. Without a
    /// turn of its own the mirror follows the device's reported orientation, which another client
    /// (Trail Desktop, another Remote) may have set (the iPad held sideways
    /// showed its frame upright on the iPhone).
    private var askedTurnsPending = false
    /// The turns the device last accepted, which a refused turn goes back to.
    @ObservationIgnored private var confirmedHeldTurns = 0
    /// The mirror's whole area in window space: a finger that lands anywhere on it off the screen
    /// (and off a pill) is the screen surface's, for a swipe in from the edge.
    /// Read when a finger lands, never by a body.
    @ObservationIgnored var mirrorArea: CGRect = .null
    /// When input trouble last reached the user, so a burst of failures says it once.
    @ObservationIgnored private var lastInputFailureReport: ContinuousClock.Instant?
    /// The pose a sample foldable shows; live, the device's fold is.
    private var samplePose: FoldPoseName = .open

    @ObservationIgnored private let client: TrailClient?
    /// The device's live screen, the same session from start to end of the workspace; nil without a
    /// Mac. `stream` exposes it while the device can be mirrored.
    @ObservationIgnored private let session: MirrorStreamSession?
    @ObservationIgnored private let modelLibrary: DeviceModelLibrary
    @ObservationIgnored private let reportError: @MainActor (String) -> Void
    @ObservationIgnored let performSurfaceAction: @MainActor (DeviceSurfaceAction, RemoteDevice) -> Void
    /// The hardware buttons held down on the shell, so each edge goes out once.
    @ObservationIgnored private var heldHardwareButtons: Set<MirrorHardwareButton> = []
    /// The last hardware button edge sent; the next waits for it, so edges keep their order.
    @ObservationIgnored private var hardwareButtonEdges: Task<Void, Never>?
    /// The fold driver, made the first time a foldable's fold is followed and reused afterwards.
    @ObservationIgnored private var foldInstance: FoldDeviceDriver?
    /// The fold change in flight (one at a time).
    @ObservationIgnored private var foldOperation: Task<Void, Never>?
    @ObservationIgnored private var visibleMirrors: Set<UUID> = []
    private let pictureInPictureSurface = UUID()
    /// The stream and the fold winding down; a start waits for it, so a stop that is still
    /// running never closes the stream that started after it.
    @ObservationIgnored private var stopping: Task<Void, Never>?
    @ObservationIgnored private var watchedHolder: String?
    @ObservationIgnored private var watchStopTask: Task<Void, Never>?
    /// Touches, turns and keys go through the device's stream channel, as on the Desktop: one
    /// pointer gesture in flight (`ScreenPointerPump`), turns in order (`FoldDrivePump`), text and
    /// keys in order (`ScreenTextPump`).
    @ObservationIgnored private var pointerPump: ScreenPointerPump?
    @ObservationIgnored private var drivePump: FoldDrivePump?
    @ObservationIgnored private var keyboardPump: ScreenTextPump?
    /// Tapping "return to app" in the Picture in Picture window: the store shows this device.
    @ObservationIgnored var restoreFromPictureInPicture: (@MainActor () -> Void)?

    private static let log = TrailLogger(.app, "workspace")

    init(
        device: RemoteDevice,
        connection: RemoteHostConnection,
        environment: Environment,
        sample: SampleSetup? = nil
    ) {
        self.device = device
        self.connection = connection
        isSample = sample != nil
        modelLibrary = environment.modelLibrary
        reportError = environment.reportError
        performSurfaceAction = environment.performSurfaceAction
        surfaceOverride = sample?.surface

        let client = sample == nil ? connection.client : nil
        self.client = client
        let id = device.id.stringValue
        let service: any RotationLockServicing & DeviceFrameServicing & DevicePresenceServicing
        if let client {
            service = RemoteDeviceService(client: client)
        } else {
            service = LocalDeviceService(rotationLock: sample?.rotationLock, scenarioRuns: sample?.scenarioRuns ?? [])
        }
        var session: MirrorStreamSession?
        if let client {
            session = MirrorStreamSession(
                deviceID: device.id.deviceID,
                host: RemoteMirrorStreamHost(client: client),
                requiresVisibleSurface: true
            )
        }
        self.session = session
        rotationLock = RotationLockController(deviceID: id, service: service)
        // The shell resolved is how the Mac first says the device folds; set below, once `self`
        // can be captured.
        let resolved = FrameResolvedRelay()
        let frameLibrary: DeviceFrameLibrary
        if let sample {
            frameLibrary = sample.frames ?? DeviceFrameLibrary()
        } else {
            frameLibrary = environment.frameLibrary
        }
        deviceFrame = DeviceFrameController(
            // The sample shells are filed by the sample device's own id (the capture script).
            deviceID: sample == nil ? id : device.id.deviceID,
            service: service,
            library: frameLibrary,
            onResolved: { resolved.handler?() }
        )
        // A scenario's cable notice stays for the capture; a real one leaves by itself.
        cableNotices = sample?.cable == nil
            ? DeviceCableNoticeController()
            : DeviceCableNoticeController(displayDuration: .seconds(24 * 60 * 60))
        let touches = session?.remoteTouches
        presence = DevicePresenceController(
            deviceID: id,
            service: service,
            appearances: session?.driverAppearances ?? DriverAppearanceRegistry(),
            lastToucher: { touches?.lastAuthor },
            driversChanged: { touches?.presenceChanged($0) }
        )

        let deviceKey = device.id
        let sampleTurnedOn = environment.sampleWifiConnectionTurnedOn
        let wifiService: any WifiConnectionServicing = if let client {
            RemoteDeviceService(client: client)
        } else {
            SampleWifiConnectionService { _ in await MainActor.run { sampleTurnedOn(deviceKey) } }
        }
        wifiConnection = DeviceWifiConnectionController(deviceID: id, service: wifiService)
        let isSampleData = sample != nil
        wifiConnection.turnsOnWirelessWhenPlugged = { [connection] in
            // Sample data has no Mac to say it: the setting reads off.
            isSampleData ? false : connection.turnsOnWirelessWhenPlugged
        }

        resolved.handler = { [weak self] in self?.frameResolved() }
        rotationLock.onFailure = { [weak self] error in self?.reportError(String(localized: TrailErrorWording.message(for: error))) }
        if let cable = sample?.cable {
            cableNotices.report(DeviceCableEvent(deviceID: id, kind: cable))
        }
        // Sample data has no mirror to follow the lock with: it is read at once.
        if sample?.rotationLock != nil { rotationLock.start() }
        configurePictureInPicture()
        // Each stream epoch reads the screen again: its corner radii round a device without a
        // shell, as in Trail Desktop. A foldable's driver reads it its own way.
        session?.onGeometryChange { [weak self] _ in self?.refreshScreenGeometry() }
    }

    var link: MirrorLink { connection.link }

    /// The device's live screen while it can be mirrored (a virtual device that runs, a physical
    /// one in use); nil with sample data or without a Mac.
    var stream: MirrorStreamSession? {
        device.isActive ? session : nil
    }

    private var shouldWatchOtherTrail: Bool {
        guard client != nil, !isSample, device.isHostUp, device.heldByOtherTrail != nil,
              pendingAction != .takeOver
        else { return false }
        if let physical = device.physical {
            return physical.isConnected
        }
        return device.state == .started
    }

    /// The catalog changed the device: a cable event is said, the fold model follows the hardware
    /// model, and the stream follows the device starting or stopping for the views still showing it.
    func update(_ device: RemoteDevice) {
        guard device != self.device else { return }
        let previous = self.device
        if let event = DeviceCableEvent.between(previous: RemoteCableDevice(previous), current: RemoteCableDevice(device)) {
            cableNotices.report(event)
        }
        self.device = device
        if device.hardwareModel != previous.hardwareModel {
            foldInstance?.foldModel = FoldDeviceModel(hardwareModel: device.hardwareModel)
        }
        syncWatch()
        if device.isActive != previous.isActive {
            if device.isActive { resume() } else { end() }
        } else if previous.heldByOtherTrail != nil, device.heldByOtherTrail == nil, device.isActive {
            reopensAfterOtherTrail = true
            resume()
        } else if previous.heldByOtherTrail == nil, device.heldByOtherTrail != nil {
            reopensAfterOtherTrail = false
            end()
        }
    }

    /// The device left the list (or its Mac was paired again): everything it runs stops.
    func close() {
        visibleMirrors.removeAll()
        pictureInPicture?.stop(reason: .deviceStopped)
        geometryTask?.cancel()
        stopWatchStream()
        end()
        cableNotices.dismiss()
        Task { [deviceFrame] in await deviceFrame.stop() }
    }

    // MARK: - Stream

    /// A mounted mirror reports the visibility of its own scene and view hierarchy.
    func updateMirrorVisibility(_ surface: UUID, hidden: MirrorHiddenReason?) {
        if let hidden {
            guard visibleMirrors.remove(surface) != nil else { return }
            session?.updateVisibility(of: surface, hidden: hidden)
            watchStream?.updateVisibility(of: surface, hidden: hidden)
        } else {
            guard visibleMirrors.insert(surface).inserted else { return }
            connection.followPhysicalPreferences()
            syncWatch()
            resume()
            session?.updateVisibility(of: surface, hidden: nil)
            watchStream?.updateVisibility(of: surface, hidden: nil)
        }
        updateFoldActivity()
    }

    private var isShown: Bool {
        !visibleMirrors.isEmpty || (pictureInPicture?.isActive == true && pictureInPicture?.isPaused == false)
    }

    func removeBackgroundedMirrors() {
        for surface in visibleMirrors { updateMirrorVisibility(surface, hidden: .sceneInactive) }
    }

    func finishVisibilityPause() async {
        await session?.finishVisibilityPause()
        await watchStream?.finishVisibilityPause()
    }

    func stopWatchForTakeOver() async {
        let old = detachWatchStream()
        let pending = watchStopTask
        watchStopTask = nil
        await pending?.value
        await old?.stop()
    }

    private func syncWatch() {
        guard shouldWatchOtherTrail, let holder = device.heldByOtherTrail, let client else {
            stopWatchStream()
            return
        }
        guard isShown else { return }
        guard watchedHolder != holder || watchStream == nil else { return }
        stopWatchStream()
        screenGeometry = nil
        let watched = MirrorStreamSession(
            deviceID: device.id.deviceID,
            host: RemoteWatchStreamHost(client: client),
            requiresVisibleSurface: true
        )
        for surface in visibleMirrors {
            watched.updateVisibility(of: surface, hidden: nil)
        }
        watchStream = watched
        watchedHolder = holder
        watched.start()
    }

    @discardableResult
    private func detachWatchStream() -> MirrorStreamSession? {
        let old = watchStream
        watchStream = nil
        watchedHolder = nil
        return old
    }

    private func stopWatchStream() {
        guard let old = detachWatchStream() else { return }
        let previous = watchStopTask
        watchStopTask = Task {
            await previous?.value
            await old.stop()
        }
    }

    // MARK: - Picture in Picture

    /// The device's Picture in Picture window, bound to the stream's video layer; nil with sample
    /// data and without a Mac.
    private var pictureInPicture: MirrorPictureInPicture? { session?.displayBridge.pictureInPicture }

    /// The app setting (Settings › Picture in Picture › Start Automatically).
    func setPictureInPictureStartsAutomatically(_ startsAutomatically: Bool) {
        pictureInPicture?.startsAutomatically = startsAutomatically
    }

    /// The app's scene covers its whole screen: on an iPad the window starts only then.
    func setSceneIsFullScreen(_ isFullScreen: Bool) {
        pictureInPicture?.sceneIsFullScreen = isFullScreen
    }

    private func configurePictureInPicture() {
        guard !isSample, let pip = pictureInPicture else { return }
        pip.pausedText = String(localized: "pip.paused")
        pip.onStarting = { [weak self] in self?.updatePictureInPictureVisibility(playing: true) }
        pip.onFailedToStart = { [weak self] in self?.updatePictureInPictureVisibility(playing: false) }
        pip.onPlayingChanged = { [weak self] playing in self?.updatePictureInPictureVisibility(playing: playing) }
        pip.onStopped = { [weak self] in self?.updatePictureInPictureVisibility(playing: false) }
        pip.onRestore = { [weak self] in
            self?.restoreFromPictureInPicture?()
            return true
        }
        trackPictureInPicture()
    }

    /// Keeps `isLive` current with everything it reads (the Mac link, the device, its shell):
    /// the system decides to start the window as the app resigns active, before any of this
    /// code runs for the background.
    private func trackPictureInPicture() {
        withObservationTracking {
            updatePictureInPicture()
        } onChange: { [weak self] in
            Task { @MainActor in self?.trackPictureInPicture() }
        }
    }

    private func updatePictureInPicture() {
        guard let pip = pictureInPicture else { return }
        let live = MirrorPictureInPictureRules.isLive(
            linkIsLive: link == .live,
            hostIsUp: device.isHostUp,
            deviceIsActive: device.isActive,
            heldByAnotherTrail: device.heldByOtherTrail != nil
        )
        if pip.isActive, !live {
            // The window must not outlive what it shows: no stale frame left up.
            let reason: MirrorPictureInPicture.StopReason =
                if !device.isHostUp || !device.isActive {
                    .deviceStopped
                } else if device.heldByOtherTrail != nil || link != .live {
                    .controlLost
                } else {
                    .streamNoLongerLive
                }
            pip.stop(reason: reason)
        }
        pip.isLive = live
    }

    private func updatePictureInPictureVisibility(playing: Bool) {
        let hidden: MirrorHiddenReason? = playing ? nil : .pictureInPictureEnded
        session?.updateVisibility(of: pictureInPictureSurface, hidden: hidden)
        if playing { resume() }
    }

    private func resume() {
        guard isShown, device.isActive, device.heldByOtherTrail == nil, let session else { return }
        if let stopping {
            Task { [weak self] in
                await stopping.value
                self?.resume()
            }
            return
        }
        // The stream failed with `device_in_use` while the other Trail held the device, and a
        // failed stream ignores `start`: reopen it once the device is back.
        if reopensAfterOtherTrail, case .failed = session.state {
            session.retry()
        } else {
            session.start()
        }
        reopensAfterOtherTrail = false
        followFold()
        followRotationLock()
    }

    private func end() {
        keyboardPump?.cancel()
        keyboardPump = nil
        // The daemon releases every button still down when the stream closes.
        heldHardwareButtons = []
        guard !isSample else { return }
        rotationLock.stop()
        let fold = foldDriver
        foldDriver = nil
        let pending = foldOperation
        foldOperation = nil
        pending?.cancel()
        if fold != nil {
            fold?.mirror.onStaleGeometry = nil
        }
        guard let session, stopping == nil else { return }
        stopping = Task { [weak self] in
            // A cancelled pose change reads the fold again; the driver's stop cancels that read too.
            await pending?.value
            if let fold {
                await fold.stop()
                fold.reset()
            }
            await session.stop()
            self?.stopping = nil
        }
    }

    /// Where the device's mirror stands, as the surface ladder reads it; nil while it shows (or
    /// is still on its first connection, which the screen's own spinner says). With sample data
    /// the scenario's link stands in for the stream.
    var mirrorTrouble: DeviceSurfaceInput.Mirror? {
        guard let session = stream else {
            switch link {
            case .live: return nil
            case .connecting: return .connecting
            case .reconnecting: return .reconnecting(attempt: 0)
            }
        }
        switch session.state {
        case let .reconnecting(attempt): return .reconnecting(attempt: attempt)
        case let .failed(failure):
            let reason = failure.clientError?.details.first { $0.key == "reason" }?.value
            return .failed(DeviceSurfaceFailure(
                token: failure.technicalCode,
                retryable: failure.retryable,
                mediaSessionTaken: reason == "media_session_taken"
            ))
        case .idle, .connecting, .waitingForKeyframe, .ready, .suspended, .closed: return nil
        }
    }

    /// Show Screen: another app took the device's screen (Xcode, Device Hub, another mirror);
    /// the mirror opens again and takes it back.
    func showScreen() {
        stream?.retry()
    }

    // MARK: - Rotation lock

    /// A physical device's mirror is shown: its rotation lock is followed with it.
    private func followRotationLock() {
        guard !isSample, device.isPhysical else { return }
        rotationLock.start()
    }

    // MARK: - Shell

    /// Asks the Mac for the device's shell (it changes with the fold and when the device turns).
    /// Sample data has no Mac to ask: the lookup fails at once (`LocalDeviceService`), which keeps
    /// the sample shell and settles a device without one on its bare screen instead of loading.
    func refreshFrame() {
        deviceFrame.refresh()
    }

    /// A shell arrived (or the art a fold model lacked landed): the shell is how the Mac first says
    /// the device folds, and a model that could not be built before is tried again.
    private func frameResolved() {
        followFold()
        foldDriver?.mirror.retryUnavailableModel()
    }

    /// Whether the device folds, as the Mac reports its screen (a multi-panel display), never
    /// from its name: an Android emulator called "Fold" has one panel and no poses. Sample data
    /// keeps its own families.
    var folds: Bool {
        guard !isSample else { return device.family == .foldable }
        return deviceFrame.frame?.screenGeometry.isFoldable == true
    }

    // MARK: - Fold

    /// A foldable's stream is shown: its 3D mirror starts with it (once the Mac's shell says the
    /// device folds, which can come after the stream).
    private func followFold() {
        guard !isSample, foldDriver == nil, isShown, device.isActive, folds,
              let session, let driver = makeFoldDriver()
        else { return }
        foldDriver = driver
        driver.mirror.onStaleGeometry = { [weak self] in
            guard let self, let driver = foldDriver, !driver.isRefreshingGeometry else { return }
            refreshFoldGeometry()
        }
        updateFoldActivity()
        driver.activateMirror()
        driver.start()
        // The stream may have opened before the fold was followed: its geometry is read now.
        refreshFoldGeometry()
        Self.log.debug("Fold followed device=\(self.device.id.stringValue, privacy: .id)")
    }

    /// The driver of the device's fold, the same state machine as Trail Desktop's: the Mac resolves
    /// and serves the model; this app keeps it by sha256 and only draws.
    private func makeFoldDriver() -> FoldDeviceDriver? {
        if let foldInstance { return foldInstance }
        guard let client, let session else { return nil }
        let driver = FoldDeviceDriver(
            deviceID: device.id.deviceID,
            service: TrailClientFoldService(client: client),
            mirror: FoldMirrorController(
                stream: session,
                modelSource: modelLibrary.modelSource(client: client),
                // Loaded in this display's finish: a change after loading reloads the model. The
                // host view reports this display's appearance before the first frame.
                shell: FoldShellColor(dark: Self.interfaceIsDark)
            ),
            sender: { [session] command in try await session.sendCommand(command) }
        )
        driver.host = self
        // Picked by the hardware model, as on the Mac; one the Mac does not serve stays 2D here.
        driver.foldModel = FoldDeviceModel(hardwareModel: device.hardwareModel)
        foldInstance = driver
        return driver
    }

    /// Shown on screen with the app active: only then is the fold followed.
    private func updateFoldActivity() {
        guard let foldDriver else { return }
        let active = !visibleMirrors.isEmpty
        foldDriver.isActive = active
        // Shown again: a model that failed to arrive (link dropped) is fetched again.
        if active { foldDriver.mirror.retryModel() }
    }

    /// A new stream epoch: the screen geometry (size, corner radii, panels) is read again.
    private func refreshScreenGeometry() {
        if foldDriver != nil {
            refreshFoldGeometry()
            return
        }
        guard let client else { return }
        geometryTask?.cancel()
        geometryTask = Task { [weak self, client, deviceID = device.id.deviceID] in
            do {
                let geometry = MirrorScreenGeometry(try await client.screenInfo(deviceID: deviceID).geometry)
                try Task.checkCancellation()
                self?.screenGeometry = geometry
            } catch is CancellationError {
                Self.log.debug("Screen geometry read cancelled device=\(deviceID, privacy: .id)")
            } catch {
                Self.log.debug("Screen geometry read failed device=\(deviceID, privacy: .id) error=\(error: error)")
            }
        }
    }

    /// A new stream epoch: the screen geometry is read again once the touch in flight has ended.
    private func refreshFoldGeometry() {
        foldDriver?.refreshGeometry(
            prepare: { [weak self] in await self?.pointerPump?.cancelAndWait() },
            apply: { [weak self] geometry in
                self?.screenGeometry = geometry
                self?.foldDriver?.geometryChanged(geometry)
            }
        )
    }

    /// Whether this app shows in dark mode now (its window scene's appearance).
    private static var interfaceIsDark: Bool {
        let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
        return (scene?.traitCollection ?? UITraitCollection.current).userInterfaceStyle == .dark
    }

    /// The poses the pill offers: only the ones the daemon says the device can hold (a Pixel Fold
    /// has no tent); every pose with sample data.
    var offeredPoses: [FoldPoseName] {
        guard let foldDriver else { return isSample ? FoldPoseName.offered : [] }
        return FoldPoseName.offered.filter(foldDriver.supportedPoses.contains)
    }

    /// The pose the device rests in (the poses pill marks it), however it is turned.
    func restsInShape(of pose: FoldPoseName) -> Bool {
        if let foldDriver { return foldDriver.restsInShape(of: pose) }
        return isSample && samplePose == pose
    }

    /// The pose a flat (2D) picture of the device stands for: the fold's own, else the lit panel's
    /// usual one (the cover closed, the inner screen open).
    var flatPose: FoldPoseName {
        if isSample { return samplePose }
        guard let fold = foldDriver?.fold else { return .open }
        if let pose = fold.pose { return pose }
        return fold.panel == .cover ? .closed : .open
    }

    /// Clockwise quarter turns the device is held at: a foldable's from its fold driver (it owns
    /// the orientation), any other device's from this client's Rotate.
    var heldTurns: Int {
        if let foldDriver,
           let orientation = (foldDriver.fold?.physicalOrientation ?? foldDriver.heldOrientation?.rawValue)
               .flatMap(DevicePhysicalOrientation.init(rawValue:))
        {
            return Self.turns(orientation)
        }
        if !askedTurnsPending, !isSample, let reported = reportedTurns { return reported }
        return ownHeldTurns
    }

    /// The device's orientation as its screen geometry reports it, in clockwise quarter turns.
    private var reportedTurns: Int? {
        screenGeometry?.physicalOrientation
            .flatMap(DevicePhysicalOrientation.init(rawValue:))
            .map(Self.turns)
    }

    /// A pose from the pill: the fold driver starts the 3D model toward it at once, as Device Hub
    /// does, and the Mac's reading corrects it. Poses other than the tent and the laptop are taken
    /// the way the device is held now.
    func setPose(_ pose: FoldPoseName) {
        if let foldDriver {
            foldDriver.setPose(pose)
            return
        }
        guard isSample else {
            Self.log.debug("Pose ignored: the device's fold is not known yet device=\(self.device.id.stringValue, privacy: .id)")
            return
        }
        samplePose = pose
    }

    // MARK: - Turns

    /// Rotate: a quarter turn, clockwise unless asked otherwise. The device turns (its interface
    /// redraws) and the mirror turns the shell with it, as the Desktop's rotate. A foldable turns
    /// through its fold driver, which turns the 3D model with it.
    func rotate(clockwise: Bool = true) {
        if let foldDriver {
            foldDriver.rotateDevice(clockwise: clockwise)
            return
        }
        hold(turns: (heldTurns + (clockwise ? 1 : 3)) % 4)
    }

    /// Holds the device `turns` clockwise quarter turns from portrait (Rotate, or Full Screen
    /// following how this iPhone or iPad is held).
    func hold(turns: Int) {
        if let foldDriver {
            guard turns != heldTurns else { return }
            foldDriver.driveOrientation(to: Self.orientation(turns: turns))
            return
        }
        guard turns != heldTurns else { return }
        ownHeldTurns = turns
        guard !isSample, let session else { return }
        askedTurnsPending = true
        let pump = drivePump ?? FoldDrivePump(
            sender: { [weak self, session] command in
                try await session.sendCommand(command)
                if case let .orientation(orientation) = command {
                    await MainActor.run {
                        self?.confirmedHeldTurns = Self.turns(orientation)
                        // The device took the turn: its reported orientation leads again once the
                        // geometry says it (`screenGeometry`'s didSet).
                        self?.refreshScreenGeometry()
                    }
                }
            },
            onIdle: {},
            onFailure: { [weak self] command, error in
                guard let self else { return }
                if case let .orientation(orientation) = command, ownHeldTurns == Self.turns(orientation) {
                    // The device did not turn: the mirror goes back to how it is held.
                    ownHeldTurns = confirmedHeldTurns
                    askedTurnsPending = false
                }
                inputFailed(error)
            }
        )
        drivePump = pump
        pump.orientation(Self.orientation(turns: turns))
    }

    /// Clockwise quarter turns as the device's physical orientation (landscape-right = top
    /// turned right).
    static func orientation(turns: Int) -> DevicePhysicalOrientation {
        switch ((turns % 4) + 4) % 4 {
        case 1: .landscapeRight
        case 2: .portraitUpsideDown
        case 3: .landscapeLeft
        default: .portrait
        }
    }

    /// The inverse of `orientation(turns:)`.
    static func turns(_ orientation: DevicePhysicalOrientation) -> Int {
        switch orientation {
        case .landscapeRight: 1
        case .portraitUpsideDown: 2
        case .landscapeLeft: 3
        default: 0
        }
    }

    // MARK: - Input

    /// One frame of the fingers on the device's screen (`ScreenPointerPump.send(frame:)`): every
    /// finger down, each with its own phase and normalized point in the screen's native
    /// orientation. False when the device cannot take it now.
    @discardableResult
    func pointerFrame(_ contacts: [ScreenPointerContact]) -> Bool {
        guard !isSample, let session = stream, !contacts.isEmpty else { return false }
        let pump = pointerPump ?? ScreenPointerPump()
        pointerPump = pump
        return pump.send(frame: contacts) { [session] event in
            try await session.sendPointer(event)
        } onFailure: { [weak self] error in
            self?.inputFailed(error)
        }
    }

    /// The touch in flight is cancelled on the device (every finger gets `cancelled`).
    func pointerCancelled() {
        pointerPump?.cancel()
    }

    /// Bumped each time a recognized gesture of this client (five fingers held) takes the fingers
    /// that are down: the touch surfaces ignore those fingers until they lift.
    @ObservationIgnored private(set) var pointerEpoch = 0

    /// A client gesture took the fingers: the device gets `cancelled`, and the surfaces ignore the
    /// fingers now down until each lifts.
    func cancelPointerForGesture() {
        pointerPump?.cancel()
        pointerEpoch &+= 1
    }

    /// A key of the canvas was pressed (the haptic's trigger).
    func noteKey() { keyCount += 1 }

    func home() { send(.home) }
    func back() { send(.back) }
    /// The App Switcher (Android: Recents).
    func appSwitcher() { send(.appSwitcher) }
    func shake() {
        send(.shake) { [weak self] in
            // The device wobbles once it took the shake, in 2D and 3D, as on the Desktop.
            self?.shakeCount += 1
            self?.foldDriver?.mirror.shake()
        }
    }

    /// One edge of a hardware button pressed on the shell, sent through the stream channel as the
    /// Desktop does. Edges go out in the order they happened: each waits for the one before it.
    func hardwareButton(_ button: MirrorHardwareButton, phase: HardwareButtonPhase) {
        guard let wire = HardwareButton(rawValue: button.rawValue) else { return }
        switch phase {
        case .down:
            guard !isSample, isReady, stream != nil,
                  !heldHardwareButtons.contains(button)
            else { return }
            heldHardwareButtons.insert(button)
        case .up:
            guard heldHardwareButtons.remove(button) != nil else { return }
        }
        guard let session = stream else {
            Self.log.debug("Hardware button edge dropped: no stream device=\(self.device.id.stringValue, privacy: .id)")
            return
        }
        let previous = hardwareButtonEdges
        hardwareButtonEdges = Task { [weak self, session] in
            await previous?.value
            do {
                try await session.sendCommand(.button(wire, phase))
            } catch {
                self?.inputFailed(error)
            }
        }
    }

    /// A key from the hardware keyboard, typed into the device through its own Mac's client: text
    /// and keys go in order, text typed while one is in flight joins the next (`ScreenTextPump`,
    /// shared with the Desktop). Nothing is sent unless this client controls the device.
    func keyboardInput(_ input: ScreenKeyboardInput) {
        guard !isSample, let session = stream, let client else {
            Self.log.debug("Keyboard input dropped: not controlling or no stream device=\(self.device.id.stringValue, privacy: .id)")
            return
        }
        let pump = keyboardPump ?? ScreenTextPump()
        keyboardPump = pump
        pump.activate()
        let deviceID = device.id.deviceID
        let accepted = pump.enqueue(input) { [session] queued in
            switch queued {
            case let .text(text):
                try await session.sendCommand(.type(text))
            case let .key(key):
                _ = try await client.performInput(deviceID: deviceID, action: .physical(.pressKey(key)))
            }
        } onFailure: { [weak self] error in
            self?.inputFailed(error)
        }
        if !accepted {
            Self.log.debug(
                "Keyboard input rejected device=\(self.device.id.stringValue, privacy: .id) buffered_utf8_bytes=\(pump.bufferedUTF8ByteCount, privacy: .public)"
            )
        }
    }

    private func send(_ command: ScreenStreamCommand, onSent: (@MainActor () -> Void)? = nil) {
        // Sample data sends nothing and shows the effect as if the device took it.
        if isSample { onSent?(); return }
        guard let session = stream else { return }
        Task { [weak self] in
            do {
                try await session.sendCommand(command)
                onSent?()
            } catch {
                self?.inputFailed(error)
            }
        }
    }

    private func inputFailed(_ error: any Error) {
        if presence.handleTouchRejection(error) { return }
        // The stream reconnects by itself; the gesture is simply lost.
        Self.log.error("Input failed device=\(self.device.id.stringValue, privacy: .id) \(error: error)")
        // While the mirror link is not live, the reconnecting notice already says it.
        guard link == .live else { return }
        let now = ContinuousClock.now
        if let last = lastInputFailureReport, now - last < .seconds(5) { return }
        lastInputFailureReport = now
        reportError(String(localized: TrailErrorWording.message(for: error)))
    }
}

// MARK: - Fold host

/// The device takes fold input only while this client controls it live, and a pose change runs one
/// at a time, as on the Desktop.
extension RemoteDeviceWorkspace: FoldDeviceHost {
    var acceptsFoldInput: Bool {
        guard !isSample, link == .live,
              device.isHostUp, device.isActive, device.heldByOtherTrail == nil,
              let session = stream
        else { return false }
        return session.state.acceptsInput
    }

    /// Watching is enough to follow the fold: another client may be the one moving it.
    var canReadFold: Bool {
        !isSample && link == .live && device.isHostUp && device.isActive
            && device.heldByOtherTrail == nil && stream != nil
    }

    var canRotate: Bool { true }

    var isOperationInFlight: Bool { foldOperation != nil }

    func runFoldOperation(
        _ operation: @escaping @Sendable () async throws -> MirrorDeviceFold,
        undo: @escaping @MainActor () -> Void,
        completion: @escaping @MainActor (MirrorDeviceFold) -> Void
    ) -> Bool {
        guard acceptsFoldInput else {
            Self.log.debug("Fold operation ignored: input not accepted device=\(self.device.id.stringValue, privacy: .id)")
            return false
        }
        guard foldOperation == nil else {
            Self.log.debug("Fold operation ignored: another one runs device=\(self.device.id.stringValue, privacy: .id)")
            return false
        }
        guard foldDriver?.isRefreshingGeometry != true else {
            Self.log.debug("Fold operation ignored during geometry refresh device=\(self.device.id.stringValue, privacy: .id)")
            return false
        }
        foldOperation = Task { [weak self] in
            do {
                let fold = try await operation()
                try Task.checkCancellation()
                self?.foldOperation = nil
                completion(fold)
            } catch is CancellationError {
                Self.log.debug("Fold operation cancelled")
                self?.foldOperation = nil
                undo()
            } catch {
                Self.log.error("Fold operation failed \(error: error)")
                self?.foldOperation = nil
                undo()
                self?.reportError(String(localized: TrailErrorWording.message(for: error)))
            }
        }
        return true
    }
}

/// Lets the shell controller, made before the workspace can be captured, call back into it.
@MainActor
private final class FrameResolvedRelay {
    var handler: (@MainActor () -> Void)?
}
