import TrailIOSAccessibility
import Foundation
import TrailIOSDeviceFrame
import TrailRuntime

private actor PhysicalInputDispatchState {
    private(set) var started = false

    func markStarted() {
        started = true
    }
}

/// Session connection for exactly one iOS Simulator generation.
///
/// Every capability is a host path: SimulatorKit stream and screenshot, HID pointer and keyboard,
/// the host accessibility tree for perception and element input, device frame, simctl
/// applications. On a multi-panel device (iPhone Duo) the host is also the lit-panel authority
/// (`IOSHostFoldController`): CoreDevice reports which panel is lit and how it is rotated, so
/// geometry, screenshot, input targeting and the stream's panel are read from it.
actor IOSSimulatorSessionConnection: ScreenOutputConnection, PerceptionOutputConnection,
    InputConnection, ScreenStreamOutputConnection, VisualOutputConnection,
    ApplicationContextConnection, ApplicationConnection, DeviceFrameOutputConnection,
    DeviceFoldConnection, DeviceOrientationConnection, ScreenVideoConnection
{
    /// Reads the accessibility tree for element targeting. `nil` only in tests and in a
    /// composition that did not wire one; perception and element input are then unavailable.
    let accessibilitySurface: (any IOSAccessibilitySurfaceReading)?
    private let hid: any IOSSimulatorInputTransport
    private let guestNotifier: IOSSimulatorGuestNotifier
    private let streamHub: any IOSSimulatorStreamHubbing
    private let responseTimeoutNanoseconds: UInt64
    /// Releases the adapter's generation reservation once nothing of this Session remains.
    private let releaseReservation: @Sendable () async -> Void
    private let hostScreenGeometry: any IOSSimulatorHostScreenGeometryResolving
    private let applicationContextProvider: IOSSimulatorApplicationContextProvider
    private let applicationProvider: IOSSimulatorApplicationProvider
    private let deviceFrameResolver: any IOSDeviceFrameResolving
    private let screenshotProvider: any IOSSimulatorScreenshotCapturing
    let deviceID: DeviceID
    private let xcrunPath: String
    private let commandExecutor: any SimulatorCommandExecuting
    private let foldHardware: @Sendable () throws -> any IOSFoldHardware
    private let guestServices = IOSSimulatorGuestServices()
    /// The Session's VoiceOver; `nil` in a composition that wired none.
    let voiceOver: IOSSimulatorVoiceOver?
    /// VoiceOver was already on when this Session opened its HID connection: VoiceOver drops
    /// touches from a connection that came after it, so the first touch turns it off and on again.
    var voiceOverPredatesTouch = false

    private var shutdownTask: Task<SessionTeardownReport, Never>?
    private var screenshotGeometrySeed: ScreenGeometry?
    private var hostGeometrySeed: ScreenGeometry?
    /// Integrated panels of the `SimDeviceType`, read once per generation.
    private var resolvedPanelCount: Int?
    private var litPanelObserverAttached = false
    /// The lit-panel and fold authority of a multi-panel device, created on first use.
    private var hostFold: IOSHostFoldController?
    /// The CoreDevice display reports of a single-display device, while its stream is open.
    private var singleDisplayHardware: (any IOSFoldHardware)?
    private var singleDisplayObserver: Task<Void, Never>?
    /// The single display's reported interface rotation and the orientation Trail held it in.
    private var singleDisplayTurn = IOSSingleDisplayTurn()
    /// Subscribers of `screenGeometryChanges()` on a single-display device, told on each turn.
    private var geometryChangeSubscribers: [UInt64: AsyncStream<Void>.Continuation] = [:]
    private var nextGeometryChangeSubscriberID: UInt64 = 0

    init(
        deviceID: DeviceID,
        sessionGeneration: UInt64 = 1,
        responseTimeoutNanoseconds: UInt64,
        releaseReservation: @escaping @Sendable () async -> Void,
        xcrunPath: String = "/usr/bin/xcrun",
        commandExecutor: any SimulatorCommandExecuting = SubprocessCommandExecutor(),
        streamHub: (any IOSSimulatorStreamHubbing)? = nil,
        deviceFrameResolver: (any IOSDeviceFrameResolving)? = nil,
        screenshotProvider: (any IOSSimulatorScreenshotCapturing)? = nil,
        guestNotifier: IOSSimulatorGuestNotifier? = nil,
        hostScreenGeometry: (any IOSSimulatorHostScreenGeometryResolving)? = nil,
        foldHardware: (@Sendable () throws -> any IOSFoldHardware)? = nil,
        featureGate: SimulatorFeatureGate? = nil,
        accessibilitySurface: (any IOSAccessibilitySurfaceReading)? = nil,
        voiceOver: IOSSimulatorVoiceOver? = nil
    ) {
        self.voiceOver = voiceOver
        self.accessibilitySurface = accessibilitySurface
        self.releaseReservation = releaseReservation
        self.hostScreenGeometry = hostScreenGeometry ?? IOSSimulatorHostScreenGeometry(
            udid: deviceID.nativeIdentifier
        )
        self.deviceID = deviceID
        self.foldHardware = foldHardware ?? { [udid = deviceID.nativeIdentifier] in
            try IOSCoreDeviceFoldHardware.live(udid: udid)
        }
        self.xcrunPath = xcrunPath
        self.commandExecutor = commandExecutor
        hid = IOSSimulatorInputTransportFactory.make(udid: deviceID.nativeIdentifier)
        self.guestNotifier = guestNotifier ?? IOSSimulatorGuestNotifier(
            udid: deviceID.nativeIdentifier
        )
        self.streamHub = streamHub ?? IOSSimulatorStreamHub(
            deviceUDID: deviceID.nativeIdentifier
        )
        self.responseTimeoutNanoseconds = responseTimeoutNanoseconds
        self.applicationContextProvider = IOSSimulatorApplicationContextProvider(
            udid: deviceID.nativeIdentifier,
            generation: sessionGeneration
        )
        applicationProvider = IOSSimulatorApplicationProvider(
            deviceID: deviceID,
            xcrunPath: xcrunPath,
            commandExecutor: commandExecutor,
            featureGate: featureGate
        )
        self.deviceFrameResolver = deviceFrameResolver ?? IOSDeviceFrameResolver(
            deviceUDID: deviceID.nativeIdentifier,
            xcrunPath: xcrunPath,
            commandExecutor: commandExecutor
        )
        self.screenshotProvider = screenshotProvider ?? IOSSimulatorScreenshotProvider(
            deviceUDID: deviceID.nativeIdentifier
        )
    }

    func listInstalledApplications() async throws -> [InstalledApplication] {
        try requireAvailable()
        return try await applicationProvider.listInstalledApplications()
    }

    func isApplicationInstalled(_ applicationID: String) async throws -> Bool {
        try requireAvailable()
        return try await applicationProvider.isApplicationInstalled(applicationID)
    }

    func prepareInteractiveInput() async throws {
        try requireAvailable()
        try await hid.prepare(multiPanel: try await isMultiPanel())
    }

    func applicationIcon(_ applicationID: String) async throws -> ApplicationIcon {
        try requireAvailable()
        return try await applicationProvider.applicationIcon(applicationID)
    }

    func installApplication(at bundleURL: URL) async throws -> String? {
        try requireAvailable()
        return try await applicationProvider.installApplication(at: bundleURL)
    }

    func uninstallApplication(_ applicationID: String) async throws {
        try requireAvailable()
        try await applicationProvider.uninstallApplication(applicationID)
    }

    func launchApplication(
        _ applicationID: String,
        options: ApplicationLaunchOptions
    ) async throws {
        try requireAvailable()
        try await applicationProvider.launchApplication(applicationID, options: options)
    }

    /// Brings a running application forward from the host.
    func activateApplication(_ applicationID: String) async throws {
        try requireAvailable()
        try await applicationProvider.activateApplication(applicationID)
    }

    func terminateApplication(_ applicationID: String) async throws {
        try requireAvailable()
        try await applicationProvider.terminateApplication(applicationID)
    }

    func resetApplication(_ applicationID: String) async throws {
        try requireAvailable()
        try await applicationProvider.resetApplication(applicationID)
    }

    func applicationDetails(_ applicationID: String, includeDataSize: Bool) async throws -> ApplicationDetails {
        try requireAvailable()
        return try await applicationProvider.applicationDetails(applicationID, includeDataSize: includeDataSize)
    }

    func clearApplicationData(_ applicationID: String) async throws {
        try requireAvailable()
        try await applicationProvider.clearApplicationData(applicationID)
    }

    func exportApplication(_ applicationID: String, to directory: URL) async throws -> [URL] {
        try requireAvailable()
        return try await applicationProvider.exportApplication(applicationID, to: directory)
    }

    func openApplicationURL(_ url: URL) async throws {
        try requireAvailable()
        try await applicationProvider.openURL(url)
    }

    /// Functional round-trip of this platform's substrate. Perception and element input read the
    /// host accessibility tree, so the substrate is the host: CoreSimulator still reports the
    /// device booted with its geometry.
    func ping() async throws {
        try requireAvailable()
        let resolved = try await hostScreenGeometry.resolve()
        try requireAvailable()
        hostGeometrySeed = resolved
    }

    /// Lease readiness is the same host fence as the functional ping.
    func confirmLeaseReadiness() async throws {
        try await ping()
    }

    /// Prepares the host substrate before the generation is published: HID services, the
    /// presented-screenshot source and the host geometry seed. Only the geometry is required; a
    /// multi-panel device also resolves its lit panel, so geometry, stream and input never guess.
    func prepareHostSubstrate() async throws {
        try requireAvailable()
        _ = try await hostGeometry()
        if try await isMultiPanel() {
            try await attachLitPanelObserver()
            _ = try await screenGeometry()
        }
        if let voiceOver, await voiceOver.observedEnabled() { voiceOverPredatesTouch = true }
        // A transport pays a one-time cost before its first event — `dtuhidd` launches on demand
        // and creates its HID services per peer; Indigo loads SimulatorKit and builds its client.
        // Move that into Session readiness so the user's first pointer phase is not delayed.
        do {
            try await hid.prepare(multiPanel: try await isMultiPanel())
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Interactive input prewarm was unavailable; the first input will retry; causeType=\(error: error)"
            )
        }
        do {
            try await screenshotProvider.prepare()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TrailError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            IOSSimulatorLog.runtime.debug(
                "SimulatorKit screenshot prewarm failed; the first capture will retry; error=\(error: error)"
            )
        }
        try Task.checkCancellation()
    }

    /// A multi-panel device: the lit panel's host geometry. A single-panel device: the host's
    /// geometry with the turn Trail sent or CoreDevice reported (`singleDisplayTurn`).
    func screenGeometry() async throws -> ScreenGeometry {
        try requireAvailable()
        if try await isMultiPanel() {
            let geometry = try await foldController().screenGeometry()
            try requireAvailable()
            return geometry
        }
        return try singleDisplayTurn.applied(to: try await hostSeedGeometry())
    }

    /// Resolve physical shell artwork from the same authenticated geometry snapshot that fences
    /// screen output. DeviceKit I/O/rasterization lives in the resolver's own queue, never in
    /// the stream hub's media queue.
    func resolveDeviceFrame() async throws -> PlatformDeviceFrame? {
        try requireAvailable()
        let geometry = try await screenGeometry()
        try requireAvailable()
        return try await deviceFrameResolver.resolve(screenGeometry: geometry)
    }

    /// Fold reads and changes run on the host CoreDevice client (`IOSHostFoldController`).
    func foldState() async throws -> DeviceFoldState {
        try requireAvailable()
        let state = try await foldController().state()
        try requireAvailable()
        return state
    }

    func changeFold(_ request: DeviceFoldChangeRequest) async throws -> DeviceFoldState {
        try requireAvailable()
        let controller = try await foldController()
        // The hinge may have moved even when the change fails: the stream re-resolves the lit
        // panel either way (the geometry observer also pushes every settled change).
        defer { streamHub.invalidateActiveDisplay() }
        let state = try await controller.change(request)
        try requireAvailable()
        return state
    }

    func driveFold(_ drive: DeviceFoldDrive) async throws {
        try requireAvailable()
        try await foldController().drive(drive)
        try requireAvailable()
    }

    /// Holds the device in `orientation`; the guest reports it back in the screen geometry. A
    /// foldable (a virtual-machine device) turns through its fold's orientation control, which
    /// keeps the turn with the hinge readings; a classic simulator takes Simulator.app's
    /// orientation event.
    func setDeviceOrientation(_ orientation: DevicePhysicalOrientation) async throws {
        try requireAvailable()
        if try await isMultiPanel() {
            try await foldController().setOrientation(orientation)
        } else {
            let frameworks = try IOSSimulatorPrivateFrameworks.loadActive(includingSimulatorKit: false)
            let device = try IOSSimulatorCoreSimulatorDevice.resolve(
                udid: deviceID.nativeIdentifier,
                toolchain: frameworks.toolchain,
                requireBooted: true,
                unavailableCode: .capabilityUnavailable
            )
            try IOSSimulatorPurpleOrientation.send(orientation, to: device)
            singleDisplayTurn.held = orientation
            IOSSimulatorLog.runtime.debug("Device orientation sent orientation=\(orientation, privacy: .public)")
            // The display observer reports a turn the interface takes; one it refuses (portrait
            // only apps, upside down on an iPhone) changes only the physical orientation.
            streamHub.invalidateActiveDisplay()
        }
        try requireAvailable()
    }

    private func foldController() async throws -> IOSHostFoldController {
        guard try await isMultiPanel() else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This device has a single display and no hinge.",
                details: [.init(key: "capability", value: "fold")]
            )
        }
        try requireAvailable()
        if let hostFold { return hostFold }
        // The hinge is driven through CoreDevice, and Xcode 26's CoreSimulator puts no CoreDevice
        // service in the guest at all. Say that, rather than failing opaquely when the first XPC
        // connection finds nothing to connect to.
        guard guestServices.hasCoreDeviceServices else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "iPhone Duo needs Xcode 27: this CoreSimulator installs no CoreDevice service in the simulator, so the hinge cannot be driven.",
                details: [
                    .init(key: "capability", value: "fold"),
                    .init(
                        key: "coreSimulatorVersion",
                        value: guestServices.coreSimulatorVersionText ?? "unknown"
                    ),
                ]
            )
        }
        let controller = IOSHostFoldController(hardware: try foldHardware())
        hostFold = controller
        return controller
    }

    func captureScreenshot() async throws -> PlatformScreenshot {
        try requireAvailable()
        if try await isMultiPanel() {
            // The presented surface of the lit panel, upright.
            let geometry = try await screenGeometry()
            let screenshot = try await screenshotProvider.capture(geometrySeed: geometry)
            try Task.checkCancellation()
            try requireAvailable()
            return screenshot
        }
        let geometrySeed: ScreenGeometry
        if let screenshotGeometrySeed {
            geometrySeed = screenshotGeometrySeed
        } else {
            geometrySeed = try await screenGeometry()
        }

        let screenshot = try await screenshotProvider.capture(geometrySeed: geometrySeed)
        try Task.checkCancellation()
        try requireAvailable()
        screenshotGeometrySeed = screenshot.geometry
        return screenshot
    }

    func openScreenStream() async throws -> any PlatformScreenStreamSubscription {
        try requireAvailable()
        if try await isMultiPanel() {
            try await attachLitPanelObserver()
        } else {
            attachSingleDisplayObserver()
        }
        let geometry = try await screenGeometry()
        try requireAvailable()
        return try streamHub.openScreenStream(geometry: geometry)
    }

    func startScreenVideo(_ request: ScreenVideoRequest) async throws -> any PlatformScreenVideoRecording {
        try requireAvailable()
        let multiPanel = try await isMultiPanel()
        if multiPanel {
            try await attachLitPanelObserver()
        } else {
            attachSingleDisplayObserver()
        }
        let geometry = try await screenGeometry()
        try requireAvailable()
        let recording = try streamHub.openClip(
            geometry: geometry,
            directory: request.directory,
            soundOfUDID: request.sound ? deviceID.nativeIdentifier : nil
        )
        if multiPanel {
            // The hinge goes on the timeline, starting with its reading now, so the 3D export
            // folds the device as it was folded.
            let streamHub = self.streamHub
            do {
                try await foldController().observeHinge { degrees in streamHub.recordHinge(degrees: degrees) }
            } catch {
                // The clip is open and its sound tap is running: close both before the failure goes up.
                IOSSimulatorLog.runtime.debug("Screen video start failed after the clip opened; stopping it; cause=\(error: error)")
                _ = await recording.stop()
                throw error
            }
        }
        return recording
    }

    func openVisualObservation() async throws -> any PlatformVisualObservationSubscription {
        try requireAvailable()
        if try await isMultiPanel() { try await attachLitPanelObserver() }
        let geometry = try await screenGeometry()
        try requireAvailable()
        return try streamHub.openVisualObservation(geometry: geometry)
    }

    /// "What is on screen may have changed": a signal per framebuffer frame, which SimulatorKit
    /// delivers only when the display was redrawn. A still screen sends nothing; an animation sends
    /// every frame, so the observer spaces its reads.
    func screenContentChanges() async throws -> AsyncStream<Void> {
        try requireAvailable()
        if try await isMultiPanel() { try await attachLitPanelObserver() }
        let geometry = try await screenGeometry()
        try requireAvailable()
        return try streamHub.openFrameChanges(geometry: geometry)
    }

    /// Element input is grounded by the Runtime in the Perception snapshot, which on iOS is the
    /// same host accessibility tree the tap acts on.
    nonisolated var elementGrounding: ElementGrounding { .runtime }

    /// Perception is the host accessibility tree of the frontmost application: the tree the tap
    /// acts on.
    ///
    /// The tree is the frontmost app's; the Runtime checks it against the application context.
    func capturePerception(
        _ request: PerceptionRequest
    ) async throws -> PlatformPerceptionObservation {
        try requireAvailable()
        let reader = try perceptionReader()
        let started = DispatchTime.now().uptimeNanoseconds
        let geometry = try await screenGeometry()
        let geometryDone = DispatchTime.now().uptimeNanoseconds
        let tree = try await reader.perceptionTree(deviceID: deviceID.nativeIdentifier, geometry: geometry).attributed()
        let readDone = DispatchTime.now().uptimeNanoseconds
        try requireAvailable()
        let observation = try IOSAccessibilityPerceptionMapper.observation(tree, applicationID: request.applicationID)
        // Where a Perception read spends its time, beside the bridge's own "AX tree read" line
        // (mapping takes ~0.1 ms).
        IOSSimulatorLog.runtime.debug(
            "perception capture: nodes=\(tree.nodes.count, privacy: .public) geometryUs=\((geometryDone - started) / 1_000, privacy: .public) readUs=\((readDone - geometryDone) / 1_000, privacy: .public)"
        )
        return observation
    }

    nonisolated var perceptionScope: PerceptionScope { .foregroundSurface }

    private func perceptionReader() throws -> any IOSAccessibilitySurfaceReading {
        guard let accessibilitySurface else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This Trail has no accessibility reader wired, so iOS Perception is unavailable.",
                details: [.init(key: "capability", value: "perception")]
            )
        }
        return accessibilitySurface
    }

    func performInput(_ request: PlatformInputActionRequest) async throws -> PlatformActionResult {
        try requireAvailable()
        switch request.action {
        case let .element(action):
            guard let grounding = request.grounding else {
                // The Runtime grounds every element action for this platform; an ungrounded one
                // would have to be resolved again here, on a read nobody showed the caller.
                throw TrailError(
                    code: .internal,
                    message: "iOS element input arrived without the element the Runtime grounded.",
                    details: [.init(key: "actionId", value: request.actionID)]
                )
            }
            return try await performAccessibilityElementAction(
                action,
                actionID: request.actionID,
                grounding: grounding,
                reader: try perceptionReader()
            )
        case let .physical(action):
            return try await performPhysicalAction(action, actionID: request.actionID)
        }
    }

    /// Human pointer phases go straight to the session HID client: the touch-down's display comes from the host
    /// (`IOSSimulatorInputPlan.interactivePointerDisplay`), and ordering with finite input is
    /// already owned by the Session mutation queue.
    func performInteractivePointer(_ event: InteractivePointerEvent) async throws {
        try requireAvailable()
        do {
            try await dispatchInteractivePointer(event)
        } catch let error as TrailError where error.code == .timeout {
            // A slow phase says nothing about the Session, and the HID client reconnects on its
            // own. Reported as a transport failure, it fails this gesture without retiring the
            // Session (a timeout retired it, killing the mirror's stream).
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS Simulator pointer phase was not dispatched in time.",
                retryable: true,
                details: error.details + [.init(key: "cause", value: "timeout")]
            )
        }
    }

    /// A hardware button a person holds live: one edge per call, straight to the host HID with
    /// the usage the device's DeviceKit chrome declares.
    func performHardwareButton(_ button: HardwareButton, phase: HardwareButtonPhase) async throws {
        try requireAvailable()
        let usage = try await hardwareButtonUsage(button)
        try await withTrailTimeout(
            nanoseconds: responseTimeoutNanoseconds,
            operation: "ios-simulator-hardware-button",
            details: [
                .init(key: "button", value: button.rawValue),
                .init(key: "phase", value: phase.rawValue),
            ]
        ) { [hid] in
            try await hid.sendHardwareButton(usage, phase: phase)
        }
    }

    private func dispatchInteractivePointer(_ event: InteractivePointerEvent) async throws {
        let panel: ScreenDisplay?
        if event.phase == .began {
            try await rebindVoiceOverToTouchIfNeeded()
            // A single panel reads the stream's live geometry or the host's
            // witness of the turn, both in memory.
            let multiPanelDisplay = try await isMultiPanel() ? try await screenGeometry().display : nil
            let live = streamHub.currentGeometry()
            // The host witness is read only when neither answers.
            let witness = multiPanelDisplay == nil && live == nil
                ? try singleDisplayTurn.applied(to: try await hostSeedGeometry())
                : nil
            panel = IOSSimulatorInputPlan.interactivePointerDisplay(
                multiPanelDisplay: multiPanelDisplay,
                liveGeometry: live,
                hostWitness: witness
            )
        } else {
            // Later phases stay on the display the gesture began on (held by the HID client).
            panel = nil
        }
        let hid = self.hid
        let started = DispatchTime.now().uptimeNanoseconds
        defer {
            IOSSimulatorLog.runtime.debug(
                "interactive pointer phase=\(event.phase, privacy: .public) dispatchUs=\((DispatchTime.now().uptimeNanoseconds - started) / 1_000, privacy: .public)"
            )
        }
        do {
            try await withTrailTimeout(
                nanoseconds: responseTimeoutNanoseconds,
                operation: "ios-simulator-interactive-pointer",
                details: [
                    .init(key: "gestureId", value: event.gestureID),
                    .init(key: "phase", value: event.phase.rawValue),
                ]
            ) {
                try await hid.performInteractivePointer(event, panel: panel)
            }
        } catch let error as TrailError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS Simulator pointer phase could not be dispatched.",
                retryable: true,
                details: [
                    .init(key: "phase", value: event.phase.rawValue),
                    .init(key: "cause", value: String(describing: error)),
                ]
            )
        }
    }

    func observeApplicationContext() async throws -> ApplicationContextObservationStream {
        try await applicationContextProvider.observe()
    }

    func reconcileApplicationContext() async throws -> ApplicationContextObservation {
        try await applicationContextProvider.reconcile()
    }

    func shutdown() async -> SessionTeardownReport {
        if let shutdownTask {
            return await shutdownTask.value
        }

        streamHub.shutdown()
        let hostFold = self.hostFold
        singleDisplayObserver?.cancel()
        finishGeometryChangeSubscribers()
        let singleDisplayHardware = self.singleDisplayHardware
        let hid = self.hid
        let screenshotProvider = self.screenshotProvider
        let releaseReservation = self.releaseReservation
        let voiceOver = self.voiceOver
        let task = Task {
            // VoiceOver stays as it is (only the daemon stopping puts it back); its helper ends.
            await voiceOver?.close()
            await screenshotProvider.shutdown()
            await hostFold?.close()
            singleDisplayHardware?.close()
            await hid.close()
            let report = SessionTeardownReport(resourceAbsenceProven: true)
            await releaseReservation()
            return report
        }
        shutdownTask = task
        return await task.value
    }

    /// Live framebuffer geometry while the stream source runs, else the `SimDeviceType` seed.
    private func hostGeometry() async throws -> ScreenGeometry {
        if let live = streamHub.currentGeometry() { return live }
        return try await hostSeedGeometry()
    }

    /// The `SimDeviceType`'s portrait geometry, read once per generation.
    private func hostSeedGeometry() async throws -> ScreenGeometry {
        if let hostGeometrySeed { return hostGeometrySeed }
        let resolved = try await hostScreenGeometry.resolve()
        try requireAvailable()
        hostGeometrySeed = resolved
        return resolved
    }

    /// Several integrated panels in the `SimDeviceType` (iPhone Duo); read once per generation.
    private func isMultiPanel() async throws -> Bool {
        if let resolvedPanelCount { return resolvedPanelCount > 1 }
        let count = try await hostScreenGeometry.integratedPanelCount()
        try requireAvailable()
        resolvedPanelCount = count
        return count > 1
    }

    /// The host lit-panel authority drives the stream: every settled change of panel or rotation
    /// re-resolves the stream's panel (a new geometry epoch), and so does damage on an unselected
    /// panel. A single-panel stream follows its rotation instead (`attachSingleDisplayObserver`).
    private func attachLitPanelObserver() async throws {
        guard !litPanelObserverAttached else { return }
        let controller = try await foldController()
        litPanelObserverAttached = true
        let streamHub = self.streamHub
        streamHub.setDisplayResolver { [weak self] in
            guard let self else {
                throw TrailError(code: .cancelled, message: "The iOS Simulator Session is closed.")
            }
            return try await self.screenGeometry()
        }
        streamHub.setUnselectedPanelDrawObserver { [weak controller] size in
            guard let controller else { return }
            // Stamped when the panel drew, not when the controller gets to it: the hinge samples
            // are stamped at their reading too, and a late stamp let a frame from before a new
            // motion confirm it.
            let drawnAt = ProcessInfo.processInfo.systemUptime
            Task { await controller.observePanelDrawn(nativePixelSize: size, at: drawnAt) }
        }
        do {
            try await controller.observeGeometry { geometry in
                IOSSimulatorLog.runtime.debug(
                    "Lit panel changed; display=\(geometry.display?.identifier ?? -1, privacy: .public) rotation=\(geometry.display?.contentRotation ?? -1, privacy: .public)"
                )
                streamHub.invalidateActiveDisplay()
            }
        } catch {
            litPanelObserverAttached = false
            streamHub.setUnselectedPanelDrawObserver(nil)
            throw error
        }
    }

    /// A single display's framebuffer keeps its native shape when the device turns, so the
    /// stream sees no change of its own. CoreDevice reports each display's rotation (Xcode 27
    /// lists every iPhone's displays, as `devicectl device info displays` does): on a change the
    /// stream resolves the turned geometry (the interface's own rotation), streams upright and
    /// every client learns the turn, whoever turned the device (Trail, Device Hub, the guest).
    private func attachSingleDisplayObserver() {
        guard singleDisplayObserver == nil, !litPanelObserverAttached else { return }
        let hardware: any IOSFoldHardware
        do {
            hardware = try foldHardware()
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Display rotation observer unavailable: \(error: error)"
            )
            return
        }
        let streamHub = self.streamHub
        streamHub.setDisplayResolver { [weak self] in
            guard let self else {
                throw TrailError(code: .cancelled, message: "The iOS Simulator Session is closed.")
            }
            return try await self.screenGeometry()
        }
        singleDisplayHardware = hardware
        singleDisplayObserver = Task { [weak self] in
            var last: IOSCoreDeviceDisplayRotation?
            do {
                for try await report in hardware.displayReports() {
                    guard let rotation = report.integrated.first?.rotation, rotation != last else { continue }
                    let first = last == nil
                    last = rotation
                    IOSSimulatorLog.runtime.debug(
                        "Display rotation changed rotation=\(String(describing: rotation), privacy: .private) first=\(first, privacy: .public)"
                    )
                    // The first report too: a stream opened on a turned device starts native.
                    await self?.singleDisplayRotated(rotation, screenID: report.integrated.first?.screenID)
                }
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "Display rotation observer ended: \(error: error)"
                )
            }
            await self?.singleDisplayObserverEnded()
        }
    }

    private func singleDisplayRotated(_ rotation: IOSCoreDeviceDisplayRotation, screenID: Int?) {
        singleDisplayTurn.reported(interfaceTurns: IOSSingleDisplayTurn.interfaceTurns(rotation), screenID: screenID)
        streamHub.invalidateActiveDisplay()
        for subscriber in geometryChangeSubscribers.values { subscriber.yield() }
    }

    /// The display reports ended (CoreDevice went away; not a cancel at shutdown, which finishes
    /// the subscribers itself): the geometry signal ends so its observer opens it again, which
    /// attaches a new observer.
    private func singleDisplayObserverEnded() {
        guard shutdownTask == nil else { return }
        singleDisplayObserver = nil
        singleDisplayHardware?.close()
        singleDisplayHardware = nil
        finishGeometryChangeSubscribers()
    }

    private func finishGeometryChangeSubscribers() {
        let subscribers = geometryChangeSubscribers.values
        geometryChangeSubscribers.removeAll()
        for subscriber in subscribers { subscriber.finish() }
    }

    private func removeGeometryChangeSubscriber(_ id: UInt64) {
        geometryChangeSubscribers.removeValue(forKey: id)
    }

    /// "The screen geometry may have changed". A multi-panel device: the fold controller's signal
    /// (hinge, display reports, physical orientation, this Session's own changes). A single
    /// display: each rotation the CoreDevice display reports push (Device Hub, the guest, Trail),
    /// through the same observer the stream uses, which also keeps the reported turn the host
    /// geometry read applies.
    func screenGeometryChanges() async throws -> AsyncStream<Void> {
        try requireAvailable()
        if try await isMultiPanel() {
            return try await foldController().changes()
        }
        attachSingleDisplayObserver()
        guard singleDisplayObserver != nil else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This Simulator does not report its display rotation.",
                details: [.init(key: "capability", value: "screenGeometryChanges")]
            )
        }
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        nextGeometryChangeSubscriberID &+= 1
        let id = nextGeometryChangeSubscriberID
        geometryChangeSubscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeGeometryChangeSubscriber(id) }
        }
        return stream
    }

    func requireAvailable() throws {
        guard shutdownTask == nil else {
            throw TrailError(
                code: .runnerUnavailable,
                message: "The iOS Simulator Session is shutting down."
            )
        }
    }

    /// An element action on the element the Runtime grounded in the Perception snapshot: check
    /// that nothing covers its activation point, then dispatch an ordinary touch there.
    ///
    /// The tree is not read again: the snapshot the caller sees is the tree the tap acts on.
    private func performAccessibilityElementAction(
        _ action: PlatformElementInputAction,
        actionID: String,
        grounding: GroundedElement,
        reader: any IOSAccessibilitySurfaceReading
    ) async throws -> PlatformActionResult {
        let resolutionStarted = DispatchTime.now().uptimeNanoseconds
        let udid = deviceID.nativeIdentifier
        let geometry = try await screenGeometry()
        guard let point = IOSAccessibilityElementTargeting.normalizedActivationPoint(
            of: grounding,
            in: geometry
        ) else {
            if let position = IOSAccessibilityElementTargeting.normalizedActivationPosition(
                of: grounding,
                in: geometry
            ) {
                // The point UIKit would tap lies outside the screen (or the frame does not meet
                // it): the element is partly or wholly off screen.
                throw TapHitTest.notHittableError(
                    cause: "offscreen",
                    message: String(
                        format: "The element's activation point is off screen (x=%.3f, y=%.3f); scroll it into view and ask again.",
                        position.x,
                        position.y
                    ),
                    elementID: grounding.elementID,
                    actionID: actionID,
                    extra: [
                        .init(key: "x", value: String(format: "%.3f", position.x)),
                        .init(key: "y", value: String(format: "%.3f", position.y)),
                    ]
                )
            }
            throw TapHitTest.notHittableError(
                cause: grounding.signature.frameInScreenPoints.isEmpty ? "zero_size" : "no_activation_point",
                message: """
                The element exposes no activation point, so there is nowhere honest to tap.
                """,
                elementID: grounding.elementID,
                actionID: actionID
            )
        }
        let candidate = IOSAccessibilityElementTargeting.candidate(of: grounding)
        try await requireUncovered(
            grounding,
            at: point,
            reader: reader,
            geometry: geometry,
            actionID: actionID
        )
        let resolved = (point: point, candidate: candidate)

        let resolutionNanoseconds = DispatchTime.now().uptimeNanoseconds - resolutionStarted
        let resolution = InputResolution(
            method: .liveResolvedPoint,
            target: action.target,
            point: resolved.point,
            frameInScreenPoints: resolved.candidate.frameInScreenPoints,
            geometry: geometry
        )

        let dispatched: [PhysicalInputAction]
        switch action {
        case .tap: dispatched = [.tap(point: resolved.point)]
        case .doubleTap: dispatched = [.doubleTap(point: resolved.point)]
        case let .longPress(_, _, duration):
            dispatched = [.longPress(point: resolved.point, duration: duration)]
        case let .type(_, _, text):
            // Refuse text the keyboard cannot type before touching anything.
            _ = try IOSSimulatorInputPlan.keyboardPlan(for: text)
            var dispatchNanoseconds: UInt64 = 0
            // Typing needs the field focused first; the tap is part of the action, not a
            // separate one the caller has to remember. A field that already has focus is not
            // tapped again (the tap would open the edit menu and eat the first key).
            // Focus counts only with the keyboard on screen: a web text area reports AXFocused
            // before any tap, and keys typed then reach the app, not the field.
            // The snapshot the field was grounded in already says whether the keyboard is up
            // (measured: the second read was ~120-250 ms of every `type`). The
            // screen is read again only when that snapshot shows no keyboard or a limit cut it.
            let keyboardShown: Bool
            if grounding.keyboardShown == true {
                keyboardShown = true
            } else {
                do {
                    // An editing field is focus too: with VoiceOver on no keyboard is on screen,
                    // so a grounded "no keyboard" is read again for the editing trait.
                    keyboardShown = IOSAccessibilityFocus.focusEvident(
                        in: try await reader.perceptionTree(deviceID: deviceID.nativeIdentifier, geometry: geometry)
                    )
                } catch {
                    IOSSimulatorLog.runtime.debug(
                        "Keyboard read before typing failed; tapping the field first. error=\(error: error)"
                    )
                    keyboardShown = false
                }
            }
            var touches = PerformedTouchLog(startedAtNanoseconds: DispatchTime.now().uptimeNanoseconds)
            if IOSAccessibilityFocus.needsTap(resolved.candidate, keyboardShown: keyboardShown) {
                let focusStarted = DispatchTime.now().uptimeNanoseconds
                let focus = try await focusTextField(at: resolved.point, actionID: actionID)
                dispatchNanoseconds += focus.dispatchNanoseconds
                touches.add(focus.touches, stepStartedAtNanoseconds: focusStarted)
                try await awaitTextFocus(
                    requiredFor: resolved.candidate,
                    reader: reader,
                    geometry: geometry,
                    actionID: actionID
                )
            }
            dispatchNanoseconds += try await performPhysicalAction(
                .typeFocused(text: text),
                actionID: actionID
            ).dispatchNanoseconds
            return PlatformActionResult(
                resolution: resolution,
                resolutionNanoseconds: resolutionNanoseconds,
                dispatchNanoseconds: dispatchNanoseconds,
                touches: touches.touches
            )
        case let .fill(_, target, text):
            let filled = try await performAccessibilityFill(
                target: target,
                text: text,
                resolved: resolved,
                reader: reader,
                geometry: geometry,
                actionID: actionID
            )
            return PlatformActionResult(
                resolution: resolution,
                resolutionNanoseconds: resolutionNanoseconds,
                dispatchNanoseconds: filled.dispatchNanoseconds,
                touches: filled.touches
            )
        }

        var dispatchNanoseconds: UInt64 = 0
        var touches = PerformedTouchLog(startedAtNanoseconds: DispatchTime.now().uptimeNanoseconds)
        for step in dispatched {
            let stepStarted = DispatchTime.now().uptimeNanoseconds
            let result = try await performPhysicalAction(step, actionID: actionID)
            dispatchNanoseconds += result.dispatchNanoseconds
            touches.add(result.touches, stepStartedAtNanoseconds: stepStarted)
        }
        return PlatformActionResult(
            resolution: resolution,
            resolutionNanoseconds: resolutionNanoseconds,
            dispatchNanoseconds: dispatchNanoseconds,
            touches: touches.touches
        )
    }

    /// The accessibility tree has no `isHittable`: a button under the tab bar reports a valid
    /// activation point, and without this the tap lands on the tab bar while the caller is told
    /// it succeeded. A hit-test that fails is a refusal, never a tap in
    /// the dark; a point where nothing accessible answers does not refute the target (a drawn
    /// control), so that one goes ahead and says so in the log.
    private func requireUncovered(
        _ grounding: GroundedElement,
        at point: NormalizedPoint,
        reader: any IOSAccessibilitySurfaceReading,
        geometry: ScreenGeometry,
        actionID: String
    ) async throws {
        let occupant: IOSAccessibilityCandidate?
        do {
            occupant = try await reader.elementAtPoint(
                deviceID: deviceID.nativeIdentifier,
                point: point,
                geometry: geometry
            )
        } catch {
            throw TrailError(
                code: .capabilityUnavailable,
                message: """
                The element's activation point could not be hit-tested, so nothing was tapped. \
                Ask again.
                """,
                retryable: true,
                details: [
                    .init(key: "actionId", value: actionID),
                    .init(key: "reason", value: "hit_test_failed"),
                    .init(key: "cause", value: Self.safeActionCause(error)),
                ]
            )
        }
        guard let occupant else {
            IOSSimulatorLog.runtime.debug(
                "Hit-test found nothing accessible at the activation point; tapping anyway. actionId=\(actionID, privacy: .id)"
            )
            return
        }
        guard let signature = IOSAccessibilityElementTargeting.signature(of: occupant),
              let touch = TapHitTest.touchPoint(of: grounding)
        else {
            IOSSimulatorLog.runtime.debug(
                "Hit-test occupant or touch point not comparable; tapping anyway. actionId=\(actionID, privacy: .id)"
            )
            return
        }
        let cover = occupant.label ?? occupant.identifier ?? occupant.role ?? "an unnamed element"
        switch TapHitTest.judge(grounding, occupant: signature, name: cover, at: touch) {
        case .clear:
            return
        case let .unrelatedOccupant(frame):
            IOSSimulatorLog.runtime.debug(
                "Hit-test answered an element that does not hold the touch point; tapping anyway. actionId=\(actionID, privacy: .id) occupant=\(cover, privacy: .private) frame=\(String(describing: frame), privacy: .private)"
            )
        case let .moved(current):
            throw TapHitTest.movedError(
                from: grounding.signature.frameInScreenPoints,
                to: current,
                elementID: grounding.elementID,
                actionID: actionID
            )
        case let .covered(cause):
            throw TapHitTest.coveredError(cause: cause, elementID: grounding.elementID, actionID: actionID)
        }
    }

    /// Waits for the tap to give a text field keyboard focus. Nothing has been typed yet, so a
    /// field that never takes focus is a refusal the caller can retry, not an unknown outcome.
    /// A target that is not itself a text field (a wrapper that forwards focus, a web view that
    /// reports no focus) proceeds after the wait: keys go to whatever has focus.
    private func awaitTextFocus(
        requiredFor target: IOSAccessibilityCandidate,
        reader: any IOSAccessibilitySurfaceReading,
        geometry: ScreenGeometry,
        actionID: String
    ) async throws {
        let udid = deviceID.nativeIdentifier
        let started = DispatchTime.now().uptimeNanoseconds
        while true {
            do {
                // A poll nobody else sees: it only looks for the field that holds focus.
                let tree = try await reader.perceptionTree(deviceID: udid, geometry: geometry)
                if IOSAccessibilityFocus.textFocusHolder(in: tree) != nil {
                    let waited = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
                    IOSSimulatorLog.runtime.debug(
                        "Text focus acquired after \(waited, privacy: .public) ms."
                    )
                    return
                }
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "Focus read-back failed; retrying. error=\(error: error)"
                )
            }
            if DispatchTime.now().uptimeNanoseconds - started >= IOSAccessibilityFocus.deadlineNanoseconds {
                break
            }
            try await Task.sleep(nanoseconds: IOSAccessibilityFocus.pollNanoseconds)
        }
        guard IOSAccessibilityFill.isTextEntry(target) else {
            IOSSimulatorLog.runtime.debug(
                "No text field reported focus after the tap; the target is not one, typing anyway."
            )
            return
        }
        throw TrailError(
            code: .targetNotActionable,
            message: """
            The field was tapped but did not take keyboard focus within \
            \(IOSAccessibilityFocus.deadlineNanoseconds / 1_000_000_000) s, so nothing was typed. \
            Check that it is enabled and not covered, then ask again.
            """,
            details: [
                .init(key: "actionId", value: actionID),
                .init(key: "reason", value: "focus_not_acquired"),
            ]
        )
    }

    /// `fill` on the accessibility path: caret to the real end, delete what the field holds,
    /// read it back and delete again (at most twice more), then type. The Runtime verifies the
    /// final value; this only has to leave the field empty before typing, or not type at all.
    private func performAccessibilityFill(
        target: ElementTarget,
        text: String,
        resolved: (point: NormalizedPoint, candidate: IOSAccessibilityCandidate),
        reader: any IOSAccessibilitySurfaceReading,
        geometry: ScreenGeometry,
        actionID: String
    ) async throws -> (dispatchNanoseconds: UInt64, touches: [PerformedTouch]) {
        guard IOSAccessibilityFill.isTextEntry(resolved.candidate) else {
            throw TrailError(
                code: .targetNotActionable,
                message: "The matched element is not a text field, so there is no value to fill.",
                details: [.init(key: "actionId", value: actionID)]
            )
        }
        // Refuse text the HID keyboard cannot type before touching the field: finding out after
        // the clear would leave the caller an empty field and an error.
        if !text.isEmpty {
            _ = try IOSSimulatorInputPlan.keyboardPlan(for: text)
        }
        let udid = deviceID.nativeIdentifier
        var caret = resolved.point
        for point in IOSAccessibilityFill.caretPoints(
            for: resolved.candidate,
            activationPoint: resolved.point,
            geometry: geometry
        ) {
            let occupant: IOSAccessibilityCandidate?
            do {
                occupant = try await reader.elementAtPoint(deviceID: udid, point: point, geometry: geometry)
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "Fill caret hit-test failed; trying the next point. error=\(error: error)"
                )
                continue
            }
            if let occupant,
               let signature = IOSAccessibilityElementTargeting.signature(of: occupant),
               GroundedElement.sameIdentity(
                   IOSAccessibilityElementTargeting.signature(of: resolved.candidate) ?? signature,
                   signature
               )
            {
                caret = point
                break
            }
        }

        // The caret tap is the fill's only touch (two with VoiceOver on): the deletes and the
        // text are keys.
        let caretTap = try await focusTextField(at: caret, actionID: actionID)
        var dispatchNanoseconds = caretTap.dispatchNanoseconds
        let touches = caretTap.touches
        // `fill` always taps (the caret goes to the end), then waits for focus keys reach: a
        // field that already held it, keyboard on screen, answers at the first read; `AXFocused`
        // alone (a web text area before any tap) does not count.
        try await awaitTextFocus(
            requiredFor: resolved.candidate,
            reader: reader,
            geometry: geometry,
            actionID: actionID
        )
        // From here the field may already have changed: whatever fails is an unknown outcome,
        // never a refusal the caller could safely retry.
        do {
            var field = resolved.candidate
            var pass = 0
            while true {
                let deletes = IOSAccessibilityFill.deleteCount(for: field, firstPass: pass == 0)
                if deletes == 0 { break }
                for _ in 0 ..< deletes {
                    dispatchNanoseconds += try await performPhysicalAction(
                        .pressKey(.deleteBackward),
                        actionID: actionID
                    ).dispatchNanoseconds
                }
                // A secure field cannot be read back; its single pass is all there is.
                if field.secure { break }
                guard pass < IOSAccessibilityFill.maximumExtraPasses else {
                    let surface = try await reader.surface(deviceID: udid, geometry: geometry)
                    if let after = IOSAccessibilityFill.locate(
                        target,
                        near: resolved.candidate.frameInScreenPoints,
                        in: surface
                    ), IOSAccessibilityFill.deleteCount(for: after, firstPass: false) > 0 {
                        // Typing now would append to what is left. Leave the field as it is;
                        // the Runtime's read-back reports the leftover.
                        IOSSimulatorLog.runtime.debug(
                            "Fill could not empty the field after \(pass + 1, privacy: .public) passes; not typing."
                        )
                        return (dispatchNanoseconds, touches)
                    }
                    break
                }
                pass += 1
                let surface = try await reader.surface(deviceID: udid, geometry: geometry)
                guard let after = IOSAccessibilityFill.locate(
                    target,
                    near: resolved.candidate.frameInScreenPoints,
                    in: surface
                ) else {
                    IOSSimulatorLog.runtime.debug(
                        "Fill read-back lost the field between passes; typing into the focused field."
                    )
                    break
                }
                field = after
            }
            if !text.isEmpty {
                dispatchNanoseconds += try await performPhysicalAction(
                    .typeFocused(text: text),
                    actionID: actionID
                ).dispatchNanoseconds
            }
            return (dispatchNanoseconds, touches)
        } catch {
            throw IOSSimulatorInputPlan.unknownOutcome(error)
        }
    }

    /// Gives a text field the keyboard: a tap, as a person does. With VoiceOver on a tap only
    /// moves its cursor, so the person double-taps after it: the same here, on the
    /// same point (the simulator activates only when the double tap lands on the element).
    /// The tap that puts a text field in edit, with the touches it drew. With VoiceOver on, a tap
    /// only focuses the field: a double tap after it starts editing.
    private func focusTextField(at point: NormalizedPoint, actionID: String) async throws -> PlatformActionResult {
        var log = PerformedTouchLog(startedAtNanoseconds: DispatchTime.now().uptimeNanoseconds)
        let tapStarted = DispatchTime.now().uptimeNanoseconds
        let tap = try await performPhysicalAction(.tap(point: point), actionID: actionID)
        log.add(tap.touches, stepStartedAtNanoseconds: tapStarted)
        var nanoseconds = tap.dispatchNanoseconds
        if let voiceOver, await voiceOver.observedEnabled() {
            // Apart from the tap, or VoiceOver reads the three as one triple tap.
            try await Task.sleep(for: .milliseconds(400))
            let doubleTapStarted = DispatchTime.now().uptimeNanoseconds
            let doubleTap = try await performPhysicalAction(.doubleTap(point: point), actionID: actionID)
            log.add(doubleTap.touches, stepStartedAtNanoseconds: doubleTapStarted)
            nanoseconds += doubleTap.dispatchNanoseconds
        }
        return PlatformActionResult(
            resolution: nil,
            resolutionNanoseconds: 0,
            dispatchNanoseconds: nanoseconds,
            touches: log.touches
        )
    }

    private func performPhysicalAction(
        _ action: PhysicalInputAction,
        actionID: String
    ) async throws -> PlatformActionResult {
        if Self.isTouch(action) { try await rebindVoiceOverToTouchIfNeeded() }
        if case .back(bestEffort: false) = action {
            throw TrailError(
                code: .inputUnsupported,
                message: "System Back is unavailable on iOS Simulator."
            )
        }
        let dispatchedAction: PhysicalInputAction
        if case .back(bestEffort: true) = action {
            dispatchedAction = .swipe(
                from: try NormalizedPoint(x: 0.02, y: 0.5),
                to: try NormalizedPoint(x: 0.80, y: 0.5),
                duration: try InputDuration(milliseconds: 300)
            )
        } else {
            dispatchedAction = action
        }
        if dispatchedAction == .shake {
            return try await performHostPhysicalAction(dispatchedAction, actionID: actionID) { _ in
                let started = DispatchTime.now().uptimeNanoseconds
                try await self.guestNotifier.post(IOSSimulatorGuestNotifier.shake)
                return PlatformActionResult(
                    resolution: nil,
                    resolutionNanoseconds: 0,
                    dispatchNanoseconds: DispatchTime.now().uptimeNanoseconds - started
                )
            }
        }
        if case let .pressButton(button, hold) = dispatchedAction {
            let usage = try await hardwareButtonUsage(button)
            let hid = self.hid
            return try await performHostPhysicalAction(dispatchedAction, actionID: actionID) { markStarted in
                await markStarted()
                let started = DispatchTime.now().uptimeNanoseconds
                try await hid.sendHardwareButton(usage, phase: .down)
                do {
                    try await IOSSimulatorInputPlan.sleep(milliseconds: hold.milliseconds, outcomeKnown: false)
                    try await hid.sendHardwareButton(usage, phase: .up)
                } catch {
                    // Never leave the button held: the release is attempted even when the hold
                    // was interrupted, and the outcome is reported unknown either way.
                    do {
                        try await hid.sendHardwareButton(usage, phase: .up)
                    } catch {
                        IOSSimulatorLog.runtime.debug(
                            "iOS hardware button release after an interrupted hold failed; error=\(error: error)"
                        )
                    }
                    throw IOSSimulatorInputPlan.unknownOutcome(error)
                }
                return PlatformActionResult(
                    resolution: nil,
                    resolutionNanoseconds: 0,
                    dispatchNanoseconds: DispatchTime.now().uptimeNanoseconds - started
                )
            }
        }
        // The input transport carries every event. Buttons
        // and keys need no panel; a touch on a multi-panel device lands on the host's lit panel.
        let hid = self.hid
        let litPanelTouch = try await isMultiPanel() && Self.needsLitPanel(dispatchedAction)
        let geometry = litPanelTouch ? try await screenGeometry() : try await hostGeometry()
        return try await performHostPhysicalAction(dispatchedAction, actionID: actionID) { markStarted in
            try await hid.perform(dispatchedAction, geometry: geometry, onDispatchStart: markStarted)
        }
    }

    /// Finite input: ordering with other input is owned by the Session mutation queue, as for
    /// interactive pointer phases.
    private func performHostPhysicalAction(
        _ action: PhysicalInputAction,
        actionID: String,
        dispatch: @escaping @Sendable (_ markStarted: @escaping @Sendable () async -> Void) async throws -> PlatformActionResult
    ) async throws -> PlatformActionResult {
        let dispatchState = PhysicalInputDispatchState()
        do {
            return try await withTrailTimeout(
                nanoseconds: Self.physicalActionDeadline(action, base: responseTimeoutNanoseconds),
                operation: "ios-simulator-physical-input",
                details: [.init(key: "actionId", value: actionID)]
            ) {
                try await dispatch { await dispatchState.markStarted() }
            }
        } catch {
            if let trailError = error as? TrailError {
                switch trailError.code {
                case .inputUnsupported, .deviceNotFound, .deviceNotReady, .invalidArgument:
                    if await !dispatchState.started { throw trailError }
                case .actionOutcomeUnknown:
                    throw Self.unknownActionError(actionID: actionID, cause: trailError)
                default:
                    break
                }
            }
            if error is CancellationError, await !dispatchState.started {
                throw CancellationError()
            }
            if await dispatchState.started {
                throw Self.unknownActionError(actionID: actionID, cause: error)
            }
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS Simulator input could not be dispatched.",
                retryable: true,
                details: [
                    .init(key: "actionId", value: actionID),
                    .init(key: "cause", value: (error as? TrailError)?.code.rawValue ?? String(describing: type(of: error))),
                ]
            )
        }
    }

    /// The HID usage of a button this device has; a button its chrome does not declare is a
    /// typed refusal, never a silent no-op.
    func hardwareButtonUsage(_ button: HardwareButton) async throws -> IOSHardwareButtonUsage {
        // The way the device is held decides which button does what on an iPad. Without a
        // geometry the upright jobs apply, as the frame drawn before one arrives shows them.
        var geometry: ScreenGeometry?
        do {
            // The stream's live geometry when a mirror runs; otherwise the Session's, which knows
            // the turn (the host seed alone is upright and would press the wrong volume button).
            geometry = if let live = streamHub.currentGeometry() { live } else { try await screenGeometry() }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            IOSSimulatorLog.runtime.debug(
                "iOS hardware button \(button.rawValue, privacy: .private) pressed by its upright job; no screen geometry: \(error: error)"
            )
        }
        guard let usage = try await deviceFrameResolver.hardwareButtons(screenGeometry: geometry)[button] else {
            throw TrailError(
                code: .inputUnsupported,
                message: "This device has no such hardware button.",
                details: [.init(key: "button", value: button.rawValue)]
            )
        }
        return usage
    }

    /// Touches land on a panel; buttons and keys belong to the whole device.
    static func needsLitPanel(_ action: PhysicalInputAction) -> Bool {
        switch action {
        case .tap, .doubleTap, .longPress, .swipe, .drag, .multiTouch: true
        case .typeFocused, .pressKey, .home, .back, .appSwitcher, .shake, .pressButton: false
        }
    }

    private static func physicalActionDeadline(
        _ action: PhysicalInputAction,
        base: UInt64
    ) -> UInt64 {
        let actionMilliseconds: UInt64
        switch action {
        case .tap, .pressKey, .home, .back, .appSwitcher, .shake:
            actionMilliseconds = 2_000
        case .doubleTap:
            actionMilliseconds = 3_000
        case let .longPress(_, duration), let .swipe(_, _, duration):
            actionMilliseconds = duration.milliseconds + 2_000
        case let .drag(_, _, hold, move):
            actionMilliseconds = hold.milliseconds + move.milliseconds + 2_000
        case let .pressButton(_, hold):
            actionMilliseconds = hold.milliseconds + 2_000
        case let .multiTouch(gesture):
            actionMilliseconds = (gesture.duration?.milliseconds ?? MultiTouchGesture.tapHoldMilliseconds) + 2_000
        case let .typeFocused(text):
            let count = UInt64(text.unicodeScalars.count)
            actionMilliseconds = min(UInt64.max / 1_000_000, count * 250 + 5_000)
        }
        let actionNanoseconds = actionMilliseconds * 1_000_000
        let sum = base.addingReportingOverflow(actionNanoseconds)
        return sum.overflow ? UInt64.max : sum.partialValue
    }

    private static func safeActionCause(_ error: any Error) -> String {
        if let trailError = error as? TrailError {
            return trailError.code.rawValue
        }
        if error is CancellationError {
            return TrailErrorCode.cancelled.rawValue
        }
        return TrailErrorCode.internal.rawValue
    }

    private static func unknownActionError(
        actionID: String,
        cause: any Error
    ) -> TrailError {
        TrailError(
            code: .actionOutcomeUnknown,
            message: "The physical action began, but its terminal dispatch could not be proven.",
            details: [
                .init(key: "actionId", value: actionID),
                .init(key: "cause", value: safeActionCause(cause)),
            ]
        )
    }
}

extension IOSSimulatorSessionConnection: DeviceFoldChangeObserving {
    /// The host fold controller's change signal (CoreDevice hinge, display and motion readings,
    /// and this Session's own changes); it ends when the controller closes with the Session.
    func foldChanges() async throws -> AsyncStream<Void> {
        try requireAvailable()
        return try await foldController().changes()
    }
}

extension IOSSimulatorSessionConnection: ScreenContentChangeObserving {}

extension IOSSimulatorSessionConnection: ScreenGeometryChangeObserving {}

extension IOSSimulatorSessionConnection: RegionalSettingsChangeObserving {
    /// The Simulator's global preferences changing (Settings), watched on the host.
    nonisolated func regionalSettingsChanges() async throws -> AsyncStream<Void> {
        IOSSimulatorRegionalWatcher.changes(udid: deviceID.nativeIdentifier)
    }
}

extension IOSSimulatorSessionConnection: ApplicationInventoryChangeObserving {
    /// The Simulator's bundle folder changing (an app installed or removed, by Trail, `simctl` or
    /// Xcode), watched on the host.
    nonisolated func applicationInventoryChanges() async throws -> AsyncStream<Void> {
        IOSSimulatorApplicationInventoryWatcher.changes(udid: deviceID.nativeIdentifier)
    }
}
