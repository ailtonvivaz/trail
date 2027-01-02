import AppKit
import Foundation
import TrailClient
import TrailInstallation
import Observation
import TrailLogging
import TrailMirror

@MainActor
@Observable
final class DesktopAppState {
    private(set) var daemonState: DaemonPresentationState = .idle
    private(set) var catalogState: DeviceCatalogState = .idle
    private(set) var devices: [DesktopDevice] = []
    private(set) var workspace: DeviceWorkspaceController?
    private(set) var preferredDeviceID: String?
    /// Losing a temporary target must not attach the window to an unrelated running device.
    private var waitingForSelection = false
    /// The app is quitting. Nothing reconnects or applies a new catalog while clients detach.
    private(set) var isQuittingTrail = false
    /// While Quit Trail runs: the started devices are shutting down (the menu bar says so).
    private(set) var isShuttingDownDevicesToQuit = false
    /// The names of the devices Quit Trail is waiting for, while it shuts them down.
    private(set) var devicesShuttingDownToQuit: [String] = []
    let operability: DesktopRuntimeOperabilityController
    /// The daemon's gallery: every image and video, across devices.
    let captures: CaptureLibrary
    /// Settings › Remote Access; nil for services without it (test doubles).
    let remoteAccess: RemoteAccessController?
    let networkSharing: NetworkSharingController?
    let pairing: DevicePairingController
    let diagnostics: DesktopDiagnosticsExporter
    let settings: DesktopSettingsController
    /// What each platform needs before it has a device, and its setup job (`platformSetup` topic).
    let platformSetup: PlatformSetupController
    /// Settings › Platforms › Trail Microphone (`microphoneDriver` topic).
    let microphoneDriver: MicrophoneDriverController
    /// Where each active device plays on this Mac (`soundOutput` topic).
    let soundOutputs: SoundOutputDirectory
    /// Silencing a simulator needs the audio driver: the main window asks to install it.
    var soundDriverChange: MicrophoneDriverChange?
    /// The sidebar's search and platform filter; next/previous device walks what it shows.
    let sidebarFilter = DeviceSidebarFilter()
    var selectedDeviceID: String?
    /// The New iPhone Simulator / New Android Emulator sheet, presented over the sidebar.
    var newDevice: NewDeviceRequest?
    /// The Gallery is the sidebar's destination: the main window's detail and inspector show the
    /// captures. The selected device and its workspace stay as they are (the mirror pauses by
    /// itself when its view leaves); picking a device again, from anywhere, ends it.
    private(set) var showsGallery = false
    private(set) var showsInstances = false
    let instanceBoard = InstanceBoard()
    let builds = InstanceBuildLibrary()
    private var instanceWorkspaces: [String: DeviceWorkspaceController] = [:]
    /// Whether the main window's inspector column is open. Persisted across launches, as the
    /// split's autosave was; ⌥⌘I and the toolbar button toggle it.
    var isInspectorShown: Bool = UserDefaults.standard.object(forKey: DesktopAppState.inspectorShownKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(isInspectorShown, forKey: Self.inspectorShownKey) }
    }
    private static let inspectorShownKey = "mainWindowInspectorShown"
    /// The Captures inspector's own open state (preview and facts, not the device's tools): opens
    /// first time, then as it was left. Persisted like the device's.
    var isCapturesInspectorShown: Bool = UserDefaults.standard.object(forKey: DesktopAppState.capturesInspectorShownKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(isCapturesInspectorShown, forKey: Self.capturesInspectorShownKey) }
    }
    private static let capturesInspectorShownKey = "mainWindowCapturesInspectorShown"
    var presentedError: PresentationError?
    @ObservationIgnored private var readsSoundDriver = false
    /// A Forget waiting for the person's confirmation; the surface that asked presents the dialog.
    private(set) var forgetRequest: DeviceForgetRequest?
    /// A Delete Device waiting for the person's confirmation (the sidebar's menu).
    private(set) var deleteRequest: DeviceDeleteRequest?
    /// Devices being deleted: their row shows progress until the catalog push takes them off the list
    /// (or the delete fails).
    private(set) var deletingDeviceIDs: Set<String> = []
    /// A Stop Using waiting for the person's confirmation (an agent or the CLI also uses the device).
    private(set) var stopUsingRequest: DeviceStopUsingRequest?
    /// Devices shown in their own window (`DetachedDeviceWindows`), in the order they left, and
    /// each one's workspace. One workspace per device, ever: the selected workspace is the
    /// detached one when the selected device is detached, so the inspector acts on the same
    /// Session and stream the window shows.
    private(set) var detachedDeviceIDs: [String] = []
    private(set) var detachedWorkspaces: [String: DeviceWorkspaceController] = [:]
    /// The detached window in front (key), if any: the Device menu acts on its device.
    var focusedDetachedDeviceID: String?
    /// What the Device menu and its shortcuts act on: the device of the detached window in front,
    /// else the main window's selected one — none while the main window shows the Gallery (the
    /// device kept selected underneath is not on screen, so nothing acts on it unseen).
    var commandWorkspace: DeviceWorkspaceController? {
        if let id = focusedDetachedDeviceID, let detached = detachedWorkspaces[id] { return detached }
        if showsGallery { return nil }
        if showsInstances, workspace?.device.id != instanceBoard.single?.deviceID { return nil }
        return workspace
    }
    /// Set by the app delegate: opens or brings forward a device's window, and closes it.
    @ObservationIgnored var showDetachedWindow: (String) -> Void = { _ in }
    @ObservationIgnored var closeDetachedWindow: (String) -> Void = { _ in }
    /// Set by the app delegate: brings the pairing approval window forward.
    @ObservationIgnored var showRemoteApproval: (String) -> Void = { _ in }
    /// Set by the app delegate: a Scenario file's window (with the device it was dropped on) and a Run's.
    @ObservationIgnored var openScenarioFile: (URL, String?) -> Void = { _, _ in }
    @ObservationIgnored var openScenarioRun: (TrailScenarioRun) -> Void = { _ in }
    /// Set by the app delegate: selects the screen reader's tool in the main window's inspector.
    @ObservationIgnored var selectScreenReaderTool: () -> Void = {}

    let service: any DesktopServicing
    private let frameLibrary: DeviceFrameLibrary
    private var bootstrapTask: Task<Void, Never>?
    /// Keeps the Desktop the pairing approver while the app runs (`RemoteAccessController.approve`).
    private var approverTask: Task<Void, Never>?
    private var remoteAccessObservationTask: Task<Void, Never>?
    /// The adb Local Network and server-restart topics, and the return from System Settings: app
    /// lifetime, not the main window's (a closed window must not stop them).
    private var pairingObservationTasks: [Task<Void, Never>] = []
    private var becomeActiveObserver: NSObjectProtocol?
    private var refreshTask: Task<Void, Never>?
    private var selectionTask: Task<Void, Never>?
    /// Follows the daemon's device catalog, so a device started or stopped by the CLI, the MCP,
    /// `simctl` or Xcode shows its real state here without a refresh.
    private var catalogObservationTask: Task<Void, Never>?
    private let instanceService: (any DesktopAppInstanceServicing)?
    private var instanceObservationTask: Task<Void, Never>?
    private var instanceObservationGeneration: UInt64 = 0
    struct OpeningAppBuild: Identifiable {
        let id = UUID()
        let file: URL
        var loopbackPort: UInt16?
        var deviceSound: Bool?
        var metro = false
        var foldable = false
        /// `nil` leaves the choice to the daemon.
        var offline: Bool?
    }

    private var instanceOpenTasks: [UUID: Task<Void, Never>] = [:]
    private var selectionOnOpen: UUID?
    private(set) var openingAppBuilds: [OpeningAppBuild] = []
    var instanceOpenError: PresentationError?
    private var appInstances: [AppInstance] = []
    private var deviceCatalog = DesktopDeviceCatalog.empty
    /// Follows every crash of a watched device, delivered to the workspace showing it.
    private var crashObservationTask: Task<Void, Never>?
    /// While a newer Trail owns the daemon: waits for its registry to change (it quit or was
    /// replaced) and then connects again, so the gate clears without a button or a timer.
    private var newerTrailWatchTask: Task<Void, Never>?
    /// Tie each observation task to the start that made it, so one that ends late never clears
    /// its successor. One per task: a start of the other observation never moves this one's.
    private var catalogObservationGeneration: UInt64 = 0
    private var crashObservationGeneration: UInt64 = 0
    private var catalogRevision: UInt64 = 0
    private var workspaceRevision: UInt64 = 0
    /// What each device's mirror last showed, so switching back starts there.
    @ObservationIgnored private var presentations: [String: DeviceWorkspacePresentation] = [:]
    private var catalogDiagnostics: [DesktopRuntimeDiagnostic] = []
    /// What the last catalog-driven host probe saw (`reprobeIfCatalogChanged`).
    @ObservationIgnored private var lastProbedCatalog: ProbedCatalog?
    private var connectedDaemonBootID: String?
    private var recoveringDaemonBootID: String?
    /// Set when the daemon came back under a new boot: the presented workspace belongs to the old
    /// one and is replaced in place by the next catalog load (same device included).
    private var workspaceNeedsRebuild = false
    private var isBootstrapping = false
    private let bootstrapRetryPolicy: DesktopBootstrapRetryPolicy
    /// Automatic retries since the last successful bootstrap; paces the backoff.
    private var bootstrapRetryCount = 0
    /// A cancelled bootstrap may finish after its replacement started; only the latest one
    /// clears `isBootstrapping`.
    private var bootstrapGeneration: UInt64 = 0

    init(
        service: any DesktopServicing = TrailDesktopService(),
        instanceService: (any DesktopAppInstanceServicing)? = nil,
        bootstrapRetryPolicy: DesktopBootstrapRetryPolicy = .standard,
        frameLibrary: DeviceFrameLibrary = DeviceFrameLibrary(),
        remoteNotifier: (any RemotePairingNotifying)? = nil
    ) {
        self.service = service
        self.instanceService = instanceService ?? (service as? any DesktopAppInstanceServicing)
        self.bootstrapRetryPolicy = bootstrapRetryPolicy
        self.frameLibrary = frameLibrary
        captures = CaptureLibrary(service: service as? any DesktopCaptureServicing)
        remoteAccess = (service as? any DesktopRemoteAccessServicing).map {
            RemoteAccessController(service: $0, notifier: remoteNotifier)
        }
        networkSharing = (service as? any DesktopNetworkSharingServicing).map { NetworkSharingController(service: $0) }
        pairing = DevicePairingController(service: service as? any DesktopDevicePairingServicing)
        diagnostics = DesktopDiagnosticsExporter(service: service as? any DesktopDiagnosticsServicing)
        settings = DesktopSettingsController(
            simulatorProfileService: service as? any DesktopGlobalSimulatorProfileServicing,
            frameRepairService: service as? any DesktopDeviceFrameRepairServicing,
            physicalPreferencesService: service as? any DesktopPhysicalDevicePreferencesServicing,
            quitSettingsService: service as? any DesktopQuitSettingsServicing,
            captureSettingsService: service as? any DesktopCaptureSettingsServicing,
            toolsetsService: service as? any DesktopToolsetsServicing,
            commandLinkService: service as? any DesktopCommandLinkServicing
        )
        platformSetup = PlatformSetupController(service: service as? any DesktopPlatformSetupServicing)
        microphoneDriver = MicrophoneDriverController(
            service: service,
            restartSimulator: { _ = try await service.restartDevice(deviceID: $0) }
        )
        soundOutputs = SoundOutputDirectory(service: service)
        operability = DesktopRuntimeOperabilityController(service: service)
        operability.onDaemonConnectionLost = { [weak self] in
            self?.reconnectDaemon()
        }
        soundOutputs.onNeedsDriver = { [weak self] in self?.offerSoundDriver() }
        soundOutputs.onFailure = { [weak self] error in self?.presentedError = PresentationError.map(error) }
        captures.currentView = { [weak self] deviceID in
            self?.liveWorkspace(for: deviceID)?.foldMirror.drawnPose
        }
        captures.confirmSound = { [weak self] deviceID in
            if AppInstance.platform(forDeviceID: deviceID) != nil { return true }
            return await self?.confirmRecordingSound(deviceID: deviceID) ?? true
        }
        captures.deviceName = { [weak self] deviceID in
            guard let self else { return nil }
            if let card = instanceBoard.card(deviceID: deviceID) { return builds.title(for: card) }
            return devices.first { $0.id == deviceID }?.name
        }
        pairing.deviceName = { [weak self] deviceID in
            self?.devices.first { $0.id == deviceID }?.name
        }
        captures.presentInMainWindow = { [weak self] in
            MainWindowBridge.shared.show()
            self?.selectDestination(.gallery)
        }
        captures.selectedApplication = { [weak self] deviceID in
            guard let workspace = self?.liveWorkspace(for: deviceID) else { return nil }
            if let instance = workspace.device.appInstance { return instance.applicationID }
            workspace.applications.inventory.map { self?.captures.rememberApplications($0.applications) }
            if let id = workspace.applications.selectedApplicationID,
               let icon = workspace.applications.selectedApplicationIcon {
                self?.captures.rememberIcon(icon, for: id)
            }
            return workspace.applications.selectedApplicationID
        }
    }

    /// The system's screenshot sound, as macOS plays it.
    private static let captureSound = NSSound(
        contentsOfFile: "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Screen Capture.aif",
        byReference: true
    )

    func start() {
        startApproving()
        guard bootstrapTask == nil else { return }
        bootstrapTask = Task { [weak self] in
            await self?.bootstrap()
        }
    }

    /// Started by the app delegate next to `start()` (tests of the bootstrap run without it).
    func startObservingPairing() {
        guard pairingObservationTasks.isEmpty else { return }
        pairingObservationTasks = [
            Task { [pairing] in await pairing.observeADBLocalNetwork() },
            Task { [pairing] in await pairing.observeADBServerRestartOffered() },
        ]
        // Back from System Settings after granting Local Network access: the pairing resumes.
        becomeActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let pairing = self.pairing
                Task { await pairing.resumePairingAfterSettings() }
                // Xcode or the SDK may have changed while the app was away.
                self.platformSetup.detect()
            }
        }
    }

    /// Renew the pairing approver's presence for as long as the app and daemon are running.
    private func startApproving() {
        guard approverTask == nil, let remoteAccess else { return }
        approverTask = Task { [weak self] in
            await remoteAccess.approve {
                guard let self, !self.isQuittingTrail else { return false }
                if case .running = self.daemonState { return true }
                return false
            }
        }
    }

    func retryBootstrap() {
        bootstrapTask?.cancel()
        bootstrapTask = Task { [weak self] in
            await self?.bootstrap()
        }
    }

    /// A lost daemon connection is reconnected, not reported: `bootstrap` restarts or adopts the
    /// daemon and only its failure surfaces. Repeated losses during one reconnect are ignored.
    private func reconnectDaemon() {
        guard !isBootstrapping, !isQuittingTrail else { return }
        DesktopLog.runtime.info("Daemon connection lost; reconnecting")
        retryBootstrap()
    }

    func reprobeRuntime() {
        if case .running = daemonState {
            operability.reprobe(selectedDeviceID: selectedCatalogDeviceID)
        } else {
            retryBootstrap()
        }
    }

    func performOperabilityAction(_ action: DesktopRuntimeRecoveryAction) {
        switch action {
        case .retryBootstrap:
            retryBootstrap()
        case .reprobe:
            reprobeRuntime()
        }
    }

    /// The device's last known shell, for framing a capture of it.
    func deviceFrame(for deviceID: String) -> MirrorDeviceFrame? {
        frameLibrary.frame(for: deviceID)
    }

    /// The running workspace of a device, selected or in its own window.
    func liveWorkspace(for deviceID: String) -> DeviceWorkspaceController? {
        if let workspace, workspace.device.id == deviceID { return workspace }
        return instanceWorkspaces[deviceID] ?? detachedWorkspaces[deviceID]
    }

    func isDetached(_ deviceID: String) -> Bool {
        detachedWorkspaces[deviceID] != nil
    }

    /// The device's canvas moves to its own window. The selected device keeps its running
    /// workspace (no new Session, the shell and picture stay); another one starts its own.
    func detachDevice(_ id: String) {
        guard detachedWorkspaces[id] == nil else {
            showDetachedWindow(id)
            return
        }
        guard let device = devices.first(where: { $0.id == id }), !device.isInstance else { return }
        let detached: DeviceWorkspaceController
        if let workspace, workspace.device.id == id {
            detached = workspace
        } else {
            detached = makeWorkspace(for: device, revision: nil)
            detached.restore(presentations[id])
            detached.start()
        }
        detachedWorkspaces[id] = detached
        detachedDeviceIDs.append(id)
        DesktopLog.runtime.info("Device detached device=\(id, privacy: .private)")
        showDetachedWindow(id)
    }

    /// Back to the main window (its window closed or Voltar). A workspace the main window does not
    /// show stops; the selected one keeps running there.
    func attachDevice(_ id: String) {
        guard let detached = detachedWorkspaces.removeValue(forKey: id) else { return }
        detachedDeviceIDs.removeAll { $0 == id }
        if focusedDetachedDeviceID == id { focusedDetachedDeviceID = nil }
        DesktopLog.runtime.info("Device attached device=\(id, privacy: .private)")
        closeDetachedWindow(id)
        guard detached !== workspace else { return }
        presentations[id] = detached.presentation
        Task { await detached.stop() }
    }

    /// Back to the main window, shown there.
    func attachAndSelectDevice(_ id: String) {
        selectDevice(id)
        attachDevice(id)
    }

    /// A new daemon boot: each detached workspace belongs to the old one and is replaced in place,
    /// the old one stopping before the new one starts on the same device.
    private func rebuildDetachedWorkspaces() {
        for id in detachedDeviceIDs {
            guard let old = detachedWorkspaces[id],
                  let device = devices.first(where: { $0.id == id }) else { continue }
            let next = makeWorkspace(for: device, revision: nil)
            next.restore(old.presentation)
            detachedWorkspaces[id] = next
            Task {
                await old.stop()
                next.start()
            }
        }
    }

    /// App instances share a destination. Individual copies are selected inside the grid.
    var destination: SidebarDestination? {
        if showsGallery { return .gallery }
        if showsInstances { return .instances }
        return selectedDeviceID.map(SidebarDestination.device)
    }

    var inspectorWorkspace: DeviceWorkspaceController? {
        if showsInstances { return instanceBoard.single?.deviceID.flatMap { instanceWorkspaces[$0] } }
        return workspace
    }

    var supportsInstances: Bool { instanceService != nil }
    var catalogDevices: [DesktopDevice] { devices.filter { !$0.isInstance } }

    func selectDestination(_ destination: SidebarDestination?) {
        switch destination {
        case .gallery:
            selectionOnOpen = nil
            showsGallery = true
            showsInstances = false
        case .instances:
            guard supportsInstances, !showsInstances else { return }
            showsGallery = false
            showsInstances = true
            syncInstanceSelection()
        case let .device(id):
            selectDevice(id)
        case nil:
            // A search or collapse can hide the selected sidebar row.
            guard !showsGallery, !showsInstances else { return }
            selectDevice(nil)
        }
    }

    func selectDevice(_ id: String?) {
        selectionOnOpen = nil
        if let id {
            showsGallery = false
            showsInstances = AppInstance.platform(forDeviceID: id) != nil
            if showsInstances {
                instanceBoard.reveal(id)
            } else {
                instanceBoard.showGrid()
            }
        }
        preferredDeviceID = id
        applyPreferredSelection()
    }

    /// The inspector and keyboard commands target a single visible selection only.
    func syncInstanceSelection() {
        guard showsInstances else { return }
        selectionOnOpen = nil
        preferredDeviceID = instanceBoard.single?.deviceID
        waitingForSelection = preferredDeviceID == nil
        applyPreferredSelection()
    }

    /// Create one session per visible copy. The selected workspace borrows this session,
    /// including its display bridge, input owner and presence subscription.
    @discardableResult
    func showInstance(_ id: String) -> DeviceWorkspaceController? {
        guard !isQuittingTrail, let device = devices.first(where: { $0.id == id && $0.isInstance })
        else { return nil }
        if let current = instanceWorkspaces[id] { return current }
        let next = makeWorkspace(for: device, revision: nil)
        instanceWorkspaces[id] = next
        next.presence.setFollowing(true)
        next.start()
        return next
    }

    private func reconcileInstanceWorkspaces() {
        let refreshed = Dictionary(uniqueKeysWithValues: appInstances.map { ($0.id, DesktopDevice.temporary($0)) })
        for (id, owner) in instanceWorkspaces {
            if let device = refreshed[id] {
                if owner !== workspace { owner.updateDevice(device) }
            } else {
                instanceWorkspaces.removeValue(forKey: id)
                owner.presence.setFollowing(false)
                // A selected owner is stopped as part of the selection change.
                if owner !== workspace { Task { await owner.stop() } }
            }
        }
    }

    /// The device the launch arguments name: an intent that waits for discovery to confirm the
    /// device, and is never saved.
    func applyLaunchDeviceSelection(_ id: String?) {
        guard preferredDeviceID == nil, let id else { return }
        guard (try? DesktopDeviceLink(deviceID: id)) != nil else {
            DesktopLog.runtime.debug("Ignoring invalid launch device selection id=\(id, privacy: .id)")
            return
        }
        selectDevice(id)
    }

    func openDeviceLink(_ url: URL) {
        // `trail://pair` is Trail Mobile's pairing link (same scheme, other app): not an invalid device link.
        if url.scheme == DesktopDeviceLink.scheme, url.host == "pair" {
            DesktopLog.runtime.debug("Ignored a Trail Mobile pairing link: it belongs to the iPhone and iPad app")
            return
        }
        do {
            switch try DesktopLink(url: url) {
            case .device(let link):
                selectDevice(link.deviceID)
            case .pairing(let id):
                // Wi-Fi pairing without a cable is a future front (TrailClientFeatures); the link is ignored.
                guard TrailClientFeatures.androidWirelessPairing else {
                    DesktopLog.runtime.debug("Ignored Trail Desktop pairing link: Wi-Fi pairing is not enabled")
                    return
                }
                Task { await pairing.openPairing(id: id) }
            case .update(let token):
                // Any web page can open this link: only the CLI's one-time token starts an install.
                guard TrailUpdateRequestToken.live().consume(token) else {
                    DesktopLog.runtime.debug("Ignored Trail Desktop update link: the token is missing, stale or wrong")
                    return
                }
                AppUpdater.shared.requestInstall()
            }
        } catch {
            DesktopLog.runtime.debug(
                "Rejected Trail Desktop device link type=\(error: error)"
            )
            presentedError = PresentationError(
                kind: .invalidRequest,
                localizationKey: "error.invalid_device_link",
                technicalCode: "invalid_device_link",
                retryable: false
            )
        }
    }

    func selectPreviousDevice() {
        selectAdjacentDevice(offset: -1)
    }

    func selectNextDevice() {
        selectAdjacentDevice(offset: 1)
    }

    /// Asks to forget a physical device the Mac does not reach; nothing is erased before the
    /// person confirms (`confirmForgetDevice`).
    func requestForgetDevice(_ id: String, from origin: DeviceForgetRequest.Origin) {
        guard let device = devices.first(where: { $0.id == id }), device.canForget else {
            DesktopLog.runtime.debug("Ignoring a forget request for a device that cannot be forgotten id=\(id, privacy: .id)")
            return
        }
        forgetRequest = DeviceForgetRequest(deviceID: id, origin: origin)
    }

    /// Asks Trail to use a physical device (Use). Clicking it is the consent: no confirmation.
    func useDevice(_ id: String) {
        guard let device = devices.first(where: { $0.id == id }), device.canUse else {
            DesktopLog.runtime.debug("Ignoring a use request for a device that cannot be used id=\(id, privacy: .id)")
            return
        }
        if let workspace = liveWorkspace(for: id) {
            workspace.useDevice()
            return
        }
        Task { [weak self, service] in
            do {
                try await service.useDevice(deviceID: id)
            } catch {
                DesktopLog.runtime.error("Use device failed code=\(error: error)")
                self?.presentedError = PresentationError.map(error)
            }
        }
    }

    /// Asks to stop using a physical device. It confirms only when an agent or the CLI also uses
    /// the device (stopping ends their Session with an error); otherwise the click is the consent.
    /// `origin` is the surface that presents the dialog.
    func requestStopUsing(_ id: String, from origin: DeviceStopUsingRequest.Origin) {
        guard let device = devices.first(where: { $0.id == id }), device.canStopUsing else {
            DesktopLog.runtime.debug("Ignoring a stop request for a device not in use id=\(id, privacy: .id)")
            return
        }
        if device.hasAgentOrCLIClient {
            stopUsingRequest = DeviceStopUsingRequest(deviceID: id, origin: origin)
        } else {
            stopUsing(id)
        }
    }

    func cancelStopUsing() {
        stopUsingRequest = nil
    }

    func confirmStopUsing(_ request: DeviceStopUsingRequest) {
        stopUsingRequest = nil
        stopUsing(request.deviceID)
    }

    private func stopUsing(_ id: String) {
        if let workspace = liveWorkspace(for: id) {
            workspace.stopUsing()
            return
        }
        Task { [weak self, service] in
            do {
                try await service.releaseDevice(deviceID: id)
            } catch {
                DesktopLog.runtime.error("Stop using failed code=\(error: error)")
                self?.presentedError = PresentationError.map(error)
            }
        }
    }

    /// Takes a physical device from the other Trail that holds it (the sidebar's menu); the
    /// devices topic pushes the result.
    func takeOverDevice(_ id: String) {
        Task { [weak self, service] in
            do {
                try await service.takeOverDevice(deviceID: id)
            } catch {
                DesktopLog.runtime.error("Take over failed code=\(error: error)")
                self?.presentedError = PresentationError.map(error)
            }
        }
    }

    /// Starts a virtual device from the sidebar's menu; the devices topic pushes the result. The device's
    /// own workspace, when it has one, runs the start so the mirror opens by itself.
    /// Turns a device on for a caller that shows the outcome itself (the Scenario window): nil once it
    /// is on, or why it is not. A device with a workspace starts through it, as the Device menu does.
    func powerOn(_ id: String) async -> PresentationError? {
        guard let device = devices.first(where: { $0.id == id }), device.canPowerOn else {
            DesktopLog.runtime.debug("Ignoring a power-on request for a device that cannot start id=\(id, privacy: .id)")
            return nil
        }
        if let workspace = liveWorkspace(for: id) {
            return await workspace.startDeviceAndWait()
        }
        do {
            _ = try await service.startDevice(deviceID: device.id)
            return nil
        } catch {
            DesktopLog.runtime.error("Start device failed code=\(error: error)")
            return PresentationError.map(error)
        }
    }

    func startDevice(_ id: String) {
        guard let device = devices.first(where: { $0.id == id }), device.canPowerOn else {
            DesktopLog.runtime.debug("Ignoring a start request for a device that cannot start id=\(id, privacy: .id)")
            return
        }
        if let workspace = liveWorkspace(for: id) {
            workspace.startDevice()
            return
        }
        Task { [weak self, service] in
            do {
                _ = try await service.startDevice(deviceID: id)
            } catch {
                DesktopLog.runtime.error("Start device failed code=\(error: error)")
                self?.presentedError = PresentationError.map(error)
            }
        }
    }

    /// Shuts a virtual device down from the sidebar's menu. A device with a workspace asks first, as the
    /// Device menu does; one without it is shut down at once.
    func shutDownDevice(_ id: String) {
        guard let device = devices.first(where: { $0.id == id }), device.canPowerOff else {
            DesktopLog.runtime.debug("Ignoring a shut down request for a device that is not on id=\(id, privacy: .id)")
            return
        }
        if let workspace = liveWorkspace(for: id) {
            workspace.requestDeviceStopConfirmation()
            return
        }
        Task { [weak self, service] in
            do {
                _ = try await service.stopDevice(deviceID: id)
            } catch {
                DesktopLog.runtime.error("Shut down device failed code=\(error: error)")
                self?.presentedError = PresentationError.map(error)
            }
        }
    }

    /// Asks to delete a virtual device or discard an app instance. Both require confirmation.
    func requestDeleteDevice(_ id: String) {
        guard let device = devices.first(where: { $0.id == id }), device.canDelete,
              !deletingDeviceIDs.contains(id), !device.isInstance || canDiscardInstance(id) else {
            DesktopLog.runtime.debug("Ignoring a delete request for a device that cannot be deleted id=\(id, privacy: .id)")
            return
        }
        deleteRequest = DeviceDeleteRequest(
            deviceID: id, isOn: device.displayState != .off, isInstance: device.isInstance
        )
    }

    func cancelDeleteDevice() {
        deleteRequest = nil
    }

    /// Each target stays in the list until its own feed reports the removal.
    func confirmDeleteDevice(_ request: DeviceDeleteRequest) {
        deleteRequest = nil
        guard !request.isInstance || canDiscardInstance(request.deviceID) else { return }
        deletingDeviceIDs.insert(request.deviceID)
        Task { [weak self, service, instanceService] in
            // The window that shows the device lets go of it first, as Shut Down does.
            let workspace = self?.liveWorkspace(for: request.deviceID)
            await workspace?.prepareForDelete()
            do {
                if request.isInstance {
                    guard let instances = instanceService else {
                        throw TrailClientError(code: .capabilityUnavailable, message: "App instances are unavailable.")
                    }
                    try await TrailCallConfirmation.$isConfirmed.withValue(true) {
                        try await instances.discardAppInstance(deviceID: request.deviceID)
                    }
                } else {
                    try await service.deleteDevice(deviceID: request.deviceID)
                }
                DesktopLog.runtime.info("Deleted device id=\(request.deviceID, privacy: .id)")
            } catch {
                DesktopLog.runtime.error("Delete device failed code=\(error: error)")
                // Gone from the list means done: only a failure takes the progress off the row.
                self?.deletingDeviceIDs.remove(request.deviceID)
                workspace?.resumeAfterFailedDelete()
                self?.presentedError = PresentationError.map(error)
            }
        }
    }

    func cancelForgetDevice() {
        forgetRequest = nil
    }

    /// Forgets the requested device; the catalog push takes it off the list.
    func confirmForgetDevice(_ request: DeviceForgetRequest) {
        forgetRequest = nil
        Task { [weak self, service] in
            do {
                try await service.forgetDevice(deviceID: request.deviceID)
                DesktopLog.runtime.info("Forgot device id=\(request.deviceID, privacy: .id)")
            } catch {
                DesktopLog.runtime.error("Forget device failed code=\(error: error)")
                self?.presentedError = PresentationError.map(error)
            }
        }
    }

    /// Closing setup ends Desktop. Only the daemon can decide whether it is safe to stop too.
    func quitDuringOnboarding() async {
        isQuittingTrail = true
        let bootID = connectedDaemonBootID
        // ⌘Q can arrive before the setup window releases its settings observations.
        settings.deactivate(owner: .onboarding)
        await stop(finishingObservations: true).value
        guard let bootID else {
            DesktopLog.runtime.debug("Setup closed before Desktop connected to a daemon")
            return
        }
        do {
            let accepted = try await service.retireDaemonIfIdle(bootID: bootID)
            if !accepted { DesktopLog.runtime.debug("Setup closed after the connected daemon left") }
        } catch let error as TrailClientError
            where error.details.contains(where: { $0.key == "reason" && $0.value == "daemon_busy" }) {
            DesktopLog.runtime.debug("Setup closed while the shared daemon was busy. It remains running.")
        } catch {
            DesktopLog.runtime.debug("Setup closed without retiring the shared daemon code=\(error: error)")
        }
    }

    /// Quit Trail (menu bar): the workspaces let their Sessions go, then this build's daemon stops
    /// (the CLI's `trail daemon stop`; with `shuttingDownDevices` its started devices first,
    /// `--shutdown-devices`), and the caller quits the app. The CLI and the MCP lose the daemon too.
    /// A failed shutdown throws with the app still running and reconnecting: the daemon is still up.
    func quitTrail(shuttingDownDevices: Bool) async throws {
        isQuittingTrail = true
        DesktopLog.runtime.info("Quitting Trail (asked by the person) shutdownDevices=\(shuttingDownDevices, privacy: .public)")
        await stop().value
        isShuttingDownDevicesToQuit = shuttingDownDevices
        defer {
            isShuttingDownDevicesToQuit = false
            devicesShuttingDownToQuit = []
        }
        do {
            try await service.shutdownDaemon(shuttingDownDevices: shuttingDownDevices) { [weak self] names in
                Task { @MainActor in
                    // A late update must not outlive the shutdown that sent it.
                    guard let self, self.isShuttingDownDevicesToQuit else { return }
                    self.devicesShuttingDownToQuit = names
                }
            }
        } catch {
            let mapped = PresentationError.map(error)
            DesktopLog.runtime.error("Daemon shutdown failed code=\(error: error)")
            isQuittingTrail = false
            // The stopped workspaces (detached ones included) are rebuilt on the same daemon.
            workspaceNeedsRebuild = true
            retryBootstrap()
            throw error
        }
    }

    /// Runs `action` on the device's workspace: the one already running (selected or detached),
    /// else the device is selected and the action waits for its workspace. A catalog push can
    /// replace the selection task meanwhile; the action follows the latest one while the device
    /// stays selected, and is dropped once another device is.
    func performOnDevice(_ id: String, _ action: @escaping @MainActor (DeviceWorkspaceController) -> Void) {
        if let live = liveWorkspace(for: id) {
            action(live)
            return
        }
        // Selecting again while the selection settles would rebuild the workspace being made.
        if selectedDeviceID != id { selectDevice(id) }
        Task { [weak self] in
            var awaited: Task<Void, Never>?
            while let self, self.selectedDeviceID == id, self.workspace?.device.id != id,
                  let pending = self.selectionTask, pending != awaited {
                awaited = pending
                await pending.value
            }
            guard let self, let workspace = self.workspace, workspace.device.id == id else {
                DesktopLog.runtime.debug("Device action dropped: device=\(id, privacy: .private) is no longer selected")
                return
            }
            action(workspace)
        }
    }

    @discardableResult
    func stop(finishingObservations: Bool = false) -> Task<Void, Never> {
        var pending: [Task<Void, Never>] = []
        if finishingObservations {
            pending = [
                pairing.detachForExit(), bootstrapTask, refreshTask, selectionTask, catalogObservationTask,
                crashObservationTask, approverTask, remoteAccessObservationTask, newerTrailWatchTask,
                instanceObservationTask,
            ].compactMap { $0 } + pairingObservationTasks + Array(instanceOpenTasks.values)
        }
        bootstrapTask?.cancel()
        approverTask?.cancel()
        approverTask = nil
        remoteAccessObservationTask?.cancel()
        remoteAccessObservationTask = nil
        pairingObservationTasks.forEach { $0.cancel() }
        pairingObservationTasks = []
        if let becomeActiveObserver { NotificationCenter.default.removeObserver(becomeActiveObserver) }
        becomeActiveObserver = nil
        refreshTask?.cancel()
        selectionTask?.cancel()
        catalogObservationTask?.cancel()
        instanceObservationGeneration &+= 1
        instanceObservationTask?.cancel()
        instanceObservationTask = nil
        instanceOpenTasks.values.forEach { $0.cancel() }
        instanceOpenTasks = [:]
        instanceBoard.dismissOpening()
        builds.stop()
        selectionOnOpen = nil
        openingAppBuilds = []
        crashObservationTask?.cancel()
        stopWatchingForNewerTrail()
        bootstrapTask = nil
        selectionTask = nil
        catalogObservationTask = nil
        crashObservationTask = nil
        catalogObservationGeneration &+= 1
        crashObservationGeneration &+= 1
        recoveringDaemonBootID = nil
        if let stopped = operability.stop(), finishingObservations { pending.append(stopped) }
        catalogRevision &+= 1
        workspaceRevision &+= 1
        let oldWorkspace = workspace
        workspace = nil
        let remaining = (Array(detachedWorkspaces.values) + Array(instanceWorkspaces.values)).filter { $0 !== oldWorkspace }
        for owner in instanceWorkspaces.values { owner.presence.setFollowing(false) }
        instanceWorkspaces.removeAll()
        return Task { [pending] in
            if finishingObservations {
                // The gallery and settings follow for the life of the app. A reconnect after
                // retirement would start a new daemon while Desktop was exiting.
                await service.finishObservationsForExit()
            } else {
                await pairing.cancel()
            }
            await oldWorkspace?.stop()
            for workspace in remaining { await workspace.stop() }
            for task in pending { await task.value }
        }
    }

    /// Bootstraps until it connects, retrying a daemon that did not answer on a visible schedule
    /// (`DesktopRuntimeOperabilityPhase.retrying`). Any other failure waits for the person.
    private func bootstrap() async {
        bootstrapGeneration &+= 1
        let generation = bootstrapGeneration
        isBootstrapping = true
        defer {
            if generation == bootstrapGeneration { isBootstrapping = false }
        }
        while let retry = await bootstrapOnce() {
            operability.recordRetry(retry)
            DesktopLog.runtime.info(
                "Daemon bootstrap failed code=\(retry.error.technicalCode, privacy: .private); retry \(retry.attempt, privacy: .public) scheduled"
            )
            do {
                try await Task.sleep(for: bootstrapRetryPolicy.delay(beforeRetry: retry.attempt))
            } catch {
                DesktopLog.runtime.debug("Scheduled daemon bootstrap retry cancelled")
                return
            }
        }
    }

    /// One bootstrap attempt; returns the retry to schedule, or nil when there is nothing to retry.
    private func bootstrapOnce() async -> DesktopBootstrapRetry? {
        stopWatchingForNewerTrail()
        operability.beginBootstrap()
        daemonState = .starting
        catalogState = .idle
        do {
            let daemon = try await service.ensureDaemon()
            try Task.checkCancellation()
            if let connectedDaemonBootID,
               connectedDaemonBootID != daemon.bootID
            {
                // Keep the old workspace (and its device shell) on screen; the catalog load below
                // replaces it the same way a device switch does, never through an empty canvas.
                selectionTask?.cancel()
                workspaceNeedsRebuild = true
            }
            connectedDaemonBootID = daemon.bootID
            recoveringDaemonBootID = nil
            daemonState = .running(daemon)
            DesktopLog.runtime.info("Connected to daemon boot=\(daemon.bootID, privacy: .id) pid=\(daemon.processID, privacy: .id)")
            operability.reprobe(selectedDeviceID: selectedCatalogDeviceID)
            // The gallery follows the daemon: a video the CLI or MCP left recording shows as
            // recording here, and every later change from any client too.
            captures.startFollowing()
            captures.startFollowingDeviceArt()
            if let remoteAccess, remoteAccessObservationTask == nil {
                remoteAccessObservationTask = Task { [weak self] in
                    await remoteAccess.observe()
                    if !Task.isCancelled { self?.remoteAccessObservationTask = nil }
                }
            }
            // ⌘Q reads what quitting does without asking the daemon: followed for the app's life.
            settings.startFollowingQuitSettings()
            settings.startFollowingCaptureSettings()
            platformSetup.startFollowing()
            settings.toolsets.startFollowing()
            networkSharing?.startFollowing()
            settings.startFollowingPhysicalPreferences()
            catalogRevision &+= 1
            // A daemon that answers health but times out listing devices is as stuck as one
            // that never answers: the bootstrap retries it rather than reporting it.
            if let failure = await loadDevices(
                revision: catalogRevision,
                deferringRetryableFailure: true
            ) {
                catalogState = .idle
                return scheduledRetry(after: failure)
            }
            // A cancelled listing returns no failure: a Quit Trail meanwhile must not observe.
            try Task.checkCancellation()
            bootstrapRetryCount = 0
            observeCatalog()
            return nil
        } catch is CancellationError {
            DesktopLog.runtime.debug("Daemon bootstrap cancelled")
            return nil
        } catch {
            recoveringDaemonBootID = nil
            let mapped = PresentationError.map(error)
            daemonState = .failed(mapped)
            if bootstrapRetryPolicy.retries(mapped) {
                // The sidebar keeps discovering; the retry itself is shown by the runtime gate.
                catalogState = .idle
                return scheduledRetry(after: mapped)
            }
            catalogState = .failed(mapped)
            operability.recordFailure(mapped)
            if mapped.newerTrail != nil {
                // The gate and the menu bar say it: no alert, and the app waits for the registry.
                startWatchingForNewerTrail()
            } else {
                presentedError = mapped
            }
            DesktopLog.runtime.error("Daemon bootstrap failed code=\(error: error)")
            return nil
        }
    }

    private func startWatchingForNewerTrail() {
        guard newerTrailWatchTask == nil,
              let watching = service as? any DesktopDaemonRegistryWatching
        else { return }
        newerTrailWatchTask = Task { [weak self] in
            for await _ in watching.daemonRegistryChanges() {
                guard let self, !Task.isCancelled else { return }
                DesktopLog.runtime.info("Daemon registry changed while a newer Trail runs; connecting again")
                self.retryBootstrap()
                return
            }
        }
    }

    private func stopWatchingForNewerTrail() {
        newerTrailWatchTask?.cancel()
        newerTrailWatchTask = nil
    }

    private func scheduledRetry(after error: PresentationError) -> DesktopBootstrapRetry {
        bootstrapRetryCount += 1
        let delay = bootstrapRetryPolicy.delay(beforeRetry: bootstrapRetryCount)
        return DesktopBootstrapRetry(
            error: error,
            attempt: bootstrapRetryCount,
            retryAt: Date.now.addingTimeInterval(Self.seconds(delay))
        )
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let components = duration.components
        return TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1e18
    }

    /// Loads the catalog. With `deferringRetryableFailure`, a failure the bootstrap retry
    /// policy covers is returned to the caller instead of being reported.
    @discardableResult
    private func loadDevices(
        revision: UInt64,
        deferringRetryableFailure: Bool = false
    ) async -> PresentationError? {
        guard case .running = daemonState else { return nil }
        catalogState = .loading
        do {
            let catalog = try await service.deviceCatalog()
            let nextDevices = catalog.devices
            try Task.checkCancellation()
            guard revision == catalogRevision else {
                DesktopLog.runtime.debug("Discarding stale device discovery revision=\(revision, privacy: .public)")
                return nil
            }
            applyCatalog(catalog)
            return nil
        } catch is CancellationError {
            DesktopLog.runtime.debug("Device discovery cancelled")
            return nil
        } catch {
            guard revision == catalogRevision else {
                DesktopLog.runtime.debug("Discarding stale device discovery failure revision=\(revision, privacy: .public)")
                return nil
            }
            let mapped = PresentationError.map(error)
            if deferringRetryableFailure, bootstrapRetryPolicy.retries(mapped) {
                DesktopLog.runtime.info(
                    "Device discovery failed during bootstrap code=\(error: error); retrying"
                )
                return mapped
            }
            catalogState = .failed(mapped)
            operability.recordDiscoveryFailure(mapped)
            presentedError = mapped
            DesktopLog.runtime.error("Device discovery failed code=\(error: error)")
            return nil
        }
    }

    /// A drop on a device still belongs to its installer. A drop on the grid or sidebar
    /// launches one independent copy of each file, including repeated paths.
    @discardableResult
    func openAppBuild(
        _ files: [URL], loopbackPort: UInt16? = nil, deviceSound: Bool? = nil,
        metro: Bool = false, foldable: Bool = false, offline: Bool? = nil
    ) -> Bool {
        startAppBuilds(files.map { file in
            OpeningAppBuild(file: file, loopbackPort: loopbackPort, deviceSound: deviceSound, metro: metro, foldable: foldable, offline: offline)
        })
    }

    /// A copy keeps the display profile and the offline mode. A local port needs a separate grant for each launch.
    @discardableResult
    func openAppCopies(_ cards: [InstanceCard]) -> Bool {
        let requests = cards.compactMap { card in
            builds.file(for: card).map { OpeningAppBuild(file: $0, foldable: card.usesFoldable, offline: card.isOffline) }
        }
        return requests.count == cards.count && startAppBuilds(requests)
    }

    private func startAppBuilds(_ requests: [OpeningAppBuild]) -> Bool {
        guard let instances = instanceService, !isQuittingTrail, !requests.isEmpty,
              requests.allSatisfy({ request in
                  request.loopbackPort != 0 && InstanceBuild.accepts(request.file)
                      && (!request.metro || (request.loopbackPort != nil && request.file.pathExtension == "app"))
                      && (!request.foldable || request.file.pathExtension == "apk")
              }) else { return false }
        selectDestination(.instances)
        instanceBoard.begin(requests)
        openingAppBuilds.append(contentsOf: requests)
        selectionOnOpen = requests.last?.id
        instanceOpenError = nil
        for request in requests {
            instanceOpenTasks[request.id] = Task { [weak self] in
                defer {
                    self?.instanceOpenTasks[request.id] = nil
                    self?.openingAppBuilds.removeAll { $0.id == request.id }
                    if self?.selectionOnOpen == request.id { self?.selectionOnOpen = nil }
                }
                do {
                    try Task.checkCancellation()
                    let opened = try await instances.openAppInstance(
                        build: request.file, loopbackPort: request.loopbackPort, deviceSound: request.deviceSound,
                        metro: request.metro, foldable: request.foldable, offline: request.offline
                    )
                    try Task.checkCancellation()
                    guard let self, let card = instanceBoard.card(request.id) else { return }
                    guard instanceBoard.received(opened, for: request.id) else { return }
                    builds.remember(file: request.file, instance: opened)
                    if card.cancelling {
                        await discardCancelledLaunch(card, deviceID: opened.id, service: instances)
                    } else if selectionOnOpen == request.id {
                        selectDevice(opened.id)
                    }
                } catch is CancellationError {
                    DesktopLog.runtime.debug("Opening an app instance was cancelled")
                } catch {
                    DesktopLog.runtime.error("Opening an app instance failed code=\(error: error)")
                    guard !Task.isCancelled, let self, let card = instanceBoard.card(request.id) else { return }
                    if card.cancelling {
                        instanceBoard.dismiss(card)
                    } else {
                        let failure = PresentationError.map(error)
                        card.error = failure
                        instanceOpenError = failure
                    }
                }
            }
        }
        return true
    }

    /// Keep the request alive until its receipt identifies exactly which target to discard.
    /// Closing the HTTP request after admission could strand a running copy.
    func cancelOpening(_ card: InstanceCard) {
        guard card.isOpening, !card.cancelling else { return }
        if selectionOnOpen == card.id { selectionOnOpen = nil }
        card.cancelling = true
        if let id = card.expectedID, let instances = instanceService {
            Task { await discardCancelledLaunch(card, deviceID: id, service: instances) }
        }
    }

    private func discardCancelledLaunch(
        _ card: InstanceCard, deviceID: String, service: any DesktopAppInstanceServicing
    ) async {
        do {
            try await TrailCallConfirmation.$isConfirmed.withValue(true) {
                try await service.discardAppInstance(deviceID: deviceID)
            }
            instanceBoard.dismiss(card)
        } catch {
            DesktopLog.runtime.error("Cancelling an app launch failed code=\(error: error)")
            card.cancelling = false
            presentedError = PresentationError.map(error)
        }
    }

    func canDiscardInstance(_ id: String) -> Bool {
        guard let item = instanceBoard.card(deviceID: id), !item.isDiscarding,
              !deletingDeviceIDs.contains(id) else { return false }
        return liveWorkspace(for: id)?.presence.isLocked != true
    }

    func confirmInstanceDiscards(_ ids: [String]) {
        instanceBoard.pendingDiscard.removeAll()
        for id in Set(ids) where canDiscardInstance(id) {
            confirmDeleteDevice(DeviceDeleteRequest(deviceID: id, isOn: true, isInstance: true))
        }
    }

    /// The local build feed is independent of discovery and does not enumerate or wake devices.
    func startObservingAppInstances() {
        guard instanceObservationTask == nil, let instances = instanceService else { return }
        instanceObservationGeneration &+= 1
        let generation = instanceObservationGeneration
        instanceObservationTask = Task { [weak self] in
            do {
                for try await update in await instances.observeAppInstances() {
                    guard let self, !Task.isCancelled, !isQuittingTrail else { break }
                    switch update {
                    case let .value(next):
                        let removed = Set(appInstances.map(\.id)).subtracting(next.map(\.id))
                        if let preferredDeviceID, removed.contains(preferredDeviceID) {
                            self.preferredDeviceID = nil
                            waitingForSelection = true
                        }
                        deletingDeviceIDs.subtract(removed)
                        if let deleteRequest, removed.contains(deleteRequest.deviceID) { self.deleteRequest = nil }
                        appInstances = next
                        instanceBoard.reconcile(next)
                        if let preferredDeviceID, showsInstances,
                           instanceBoard.single?.deviceID != preferredDeviceID,
                           next.contains(where: { $0.id == preferredDeviceID }) {
                            instanceBoard.reveal(preferredDeviceID)
                        }
                        builds.follow(next, service: service, captures: captures)
                        reconcileInstanceWorkspaces()
                        if case .idle = catalogState { catalogState = .loaded }
                        reconcileDeviceRows()
                    case let .stale(error):
                        DesktopLog.runtime.debug("App instance observation stale code=\(error: error)")
                    case .current, .gap:
                        DesktopLog.runtime.debug("App instance observation resumed")
                    }
                }
            } catch {
                DesktopLog.runtime.debug("App instance observation ended code=\(error: error)")
            }
            guard let self, self.instanceObservationGeneration == generation else { return }
            self.instanceObservationTask = nil
        }
    }

    private func applyCatalog(_ catalog: DesktopDeviceCatalog) {
        guard !isQuittingTrail else {
            DesktopLog.runtime.debug("Ignoring a device catalog while Trail quits")
            return
        }
        deviceCatalog = catalog
        catalogDiagnostics = catalog.diagnostics
        operability.updateDeviceCatalog(catalog)
        catalogState = .loaded
        reconcileDeviceRows()
        reprobeIfCatalogChanged(catalog)
    }

    private var reconciledDeviceID: String? {
        guard !waitingForSelection else { return nil }
        return DeviceSelectionIntentPolicy.reconcile(
            preferredID: preferredDeviceID, currentID: selectedDeviceID, devices: devices
        )
    }

    private func reconcileDeviceRows() {
        devices = deviceCatalog.devices + appInstances.map(DesktopDevice.temporary)
        soundOutputs.update(devices)
        // A detached device that left the catalog goes back with its window; the others follow it.
        for id in detachedDeviceIDs {
            if let refreshed = devices.first(where: { $0.id == id }) {
                if detachedWorkspaces[id] !== workspace { detachedWorkspaces[id]?.updateDevice(refreshed) }
            } else {
                attachDevice(id)
            }
        }
        if workspaceNeedsRebuild { rebuildDetachedWorkspaces() }
        let reconciled = reconciledDeviceID
        if workspaceNeedsRebuild || reconciled != selectedDeviceID || workspace?.device.id != reconciled {
            workspaceNeedsRebuild = false
            selectedDeviceID = reconciled
            scheduleWorkspaceReplacement(with: reconciled)
        } else if let selectedDeviceID,
                  let refreshed = devices.first(where: { $0.id == selectedDeviceID }) {
            workspace?.updateDevice(refreshed)
        }
    }

    /// The catalog and crash observations, one each for as long as the Desktop runs: the client
    /// below reconnects and resubscribes by itself (also to a restarted daemon), so a bootstrap
    /// that follows a lost connection never reopens them. Only one that ended for good (or
    /// `stop()`) leaves room for the next bootstrap to open another.
    private func observeCatalog() {
        startObservingAppInstances()
        if catalogObservationTask == nil {
            catalogObservationGeneration &+= 1
            let generation = catalogObservationGeneration
            catalogObservationTask = Task { [weak self, service] in
                let observations = await service.observeDeviceCatalog()
                do {
                    for try await observed in observations {
                        guard let self, !Task.isCancelled else { break }
                        switch observed {
                        case let .value(catalog):
                            // A pushed catalog supersedes any listing still in flight.
                            self.catalogRevision &+= 1
                            self.applyCatalog(catalog)
                        case let .stale(error):
                            // The last catalog stands; the next value after reconnecting is current.
                            DesktopLog.runtime.debug(
                                "Device catalog observation stale code=\(error: error)"
                            )
                        case .current:
                            DesktopLog.runtime.debug("Device catalog observation current after reconnect")
                        case .gap:
                            DesktopLog.runtime.debug(
                                "Device catalog observation reported a gap; the next value replaces it"
                            )
                        }
                    }
                } catch {
                    DesktopLog.runtime.debug(
                        "Device catalog observation ended code=\(error: error)"
                    )
                }
                guard let self, self.catalogObservationGeneration == generation else { return }
                self.catalogObservationTask = nil
            }
        }
        if crashObservationTask == nil {
            crashObservationGeneration &+= 1
            let generation = crashObservationGeneration
            crashObservationTask = Task { [weak self, service] in
                let observations = await service.observeCrashes()
                do {
                    for try await observed in observations {
                        guard let self, !Task.isCancelled else { break }
                        switch observed {
                        case let .value(change):
                            // Each crash goes to its device's workspace.
                            self.deliverCrash(change)
                        case .gap:
                            // Some crashes were lost (a slow reader, or history the daemon no
                            // longer has): the shown lists reload from the collection.
                            self.reloadCrashLists()
                        case let .stale(error):
                            DesktopLog.runtime.debug(
                                "Crash observation stale code=\(error: error)"
                            )
                        case .current:
                            DesktopLog.runtime.debug("Crash observation current after reconnect")
                        }
                    }
                } catch {
                    DesktopLog.runtime.debug(
                        "Crash observation ended code=\(error: error)"
                    )
                }
                guard let self, self.crashObservationGeneration == generation else { return }
                self.crashObservationTask = nil
            }
        }
    }

    private func reloadCrashLists() {
        workspace?.crashes.reload()
        for detached in detachedWorkspaces.values where detached !== workspace {
            detached.crashes.reload()
        }
    }

    /// A crash created or changed: the workspace showing its device (main or detached) takes it.
    private func deliverCrash(_ change: CrashChange) {
        let deviceID = change.crash.deviceID
        if let workspace, workspace.device.id == deviceID { workspace.crashes.receive(change) }
        if let detached = detachedWorkspaces[deviceID], detached !== workspace { detached.crashes.receive(change) }
    }

    private func scheduleWorkspaceReplacement(with id: String?) {
        selectionTask?.cancel()
        workspaceRevision &+= 1
        let revision = workspaceRevision
        selectionTask = Task { [weak self] in
            await self?.replaceWorkspace(with: id, revision: revision)
        }
    }

    /// Host readiness probes belong to the device catalog. A build reports its operations
    /// on the instances topic and never participates in device setup.
    private var selectedCatalogDeviceID: String? {
        guard let id = selectedDeviceID, AppInstance.platform(forDeviceID: id) == nil else { return nil }
        return id
    }

    private func applyPreferredSelection() {
        if preferredDeviceID != nil { waitingForSelection = false }
        let resolved = preferredDeviceID.flatMap { preferredID in
            devices.contains(where: { $0.id == preferredID }) ? preferredID : nil
        }
        guard selectedDeviceID != resolved || workspace?.device.id != resolved else { return }
        selectedDeviceID = resolved
        scheduleWorkspaceReplacement(with: resolved)
        if case .running = daemonState {
            operability.reprobe(selectedDeviceID: selectedCatalogDeviceID)
        }
    }

    private func selectAdjacentDevice(offset: Int) {
        guard let id = sidebarFilter.filter.adjacentDeviceID(
            to: selectedDeviceID,
            offset: offset,
            in: catalogDevices
        ) else { return }
        selectDevice(id)
    }

    /// The next workspace is presented before the previous one finishes tearing down: its shell
    /// comes from the frame library synchronously, so a switch never shows an empty canvas or an
    /// empty inspector. Only `start()` (Session, stream, Runner) waits for the previous owners.
    private func replaceWorkspace(with id: String?, revision: UInt64) async {
        guard revision == workspaceRevision, selectedDeviceID == id else { return }
        let previous = workspace
        // A detached device's workspace keeps running in its window when the selection moves on.
        let previousStays = previous.map {
            detachedWorkspaces[$0.device.id] === $0 || instanceWorkspaces[$0.device.id] === $0
        } ?? false
        guard let id, let device = devices.first(where: { $0.id == id }) else {
            workspace = nil
            if !previousStays { await previous?.stop() }
            return
        }
        if let existing = device.isInstance ? showInstance(id) : detachedWorkspaces[id] {
            // The inspector borrows the running workspace of a card or a detached device.
            guard existing !== previous else { return }
            if let previous, !previousStays, !previous.device.isInstance { presentations[previous.device.id] = previous.presentation }
            workspace = existing
            if !previousStays { await previous?.stop() }
            return
        }
        let next = makeWorkspace(for: device, revision: revision)
        if let previous, !previousStays, !previous.device.isInstance { presentations[previous.device.id] = previous.presentation }
        next.restore(presentations[id])
        workspace = next
        if !previousStays { await previous?.stop(switchingTo: id) }
        guard !Task.isCancelled,
              revision == workspaceRevision,
              selectedDeviceID == id
        else {
            // A newer selection already took `next` as its previous workspace and stops it.
            DesktopLog.runtime.debug("Discarding stale workspace replacement revision=\(revision, privacy: .public)")
            return
        }
        next.start()
    }

    /// The reader was turned on with the inspector closed: it opens on the reader's tool, for what the
    /// reader says. An open inspector stays on the tool the person chose, and a device in its own window
    /// has no inspector.
    private func revealScreenReaderTool(for deviceID: String) {
        guard !isInspectorShown, !showsGallery, selectedDeviceID == deviceID, !isDetached(deviceID) else { return }
        selectScreenReaderTool()
        isInspectorShown = true
    }

    /// Asks to install the audio driver, naming the simulators that lose their sound with it.
    func offerSoundDriver() {
        guard !readsSoundDriver, !microphoneDriver.isWorking else { return }
        readsSoundDriver = true
        Task { [weak self] in
            defer { self?.readsSoundDriver = false }
            do {
                self?.soundDriverChange = try await self?.microphoneDriver.readInstall()
            } catch is CancellationError {
                DesktopLog.application.debug("Audio driver read cancelled")
            } catch {
                DesktopLog.application.error("Audio driver read failed code=\(error: error)")
                self?.presentedError = PresentationError.map(error)
            }
        }
    }

    /// A device's workspace. `revision` ties its callbacks to the selection that made it; nil is a
    /// detached device's own, which follows the device whatever is selected.
    private func makeWorkspace(for device: DesktopDevice, revision: UInt64?) -> DeviceWorkspaceController {
        let id = device.id
        let next = DeviceWorkspaceController(
            device: device,
            service: service,
            requiresVisibleMirror: true,
            frameLibrary: frameLibrary,
            onDeviceUpdate: { [weak self] updated in
                self?.applyWorkspaceDeviceUpdate(updated, revision: revision)
            },
            onDeviceCatalogReconciliation: { [weak self] catalog in
                self?.applyWorkspaceCatalogReconciliation(catalog, revision: revision)
            },
            onDaemonIdentityObserved: { [weak self] daemon in
                // A build belongs to one daemon boot. Its feed removes it on restart.
                guard !device.isInstance else { return }
                self?.recoverRuntimeIfNeeded(
                    for: daemon,
                    deviceID: id,
                    workspaceRevision: revision
                )
            }
        )
        next.soundOutputs = soundOutputs
        next.onRequestStopUsing = { [weak self] deviceID in
            self?.requestStopUsing(deviceID, from: .canvas)
        }
        next.onScreenReaderShortcutTurnsOn = { [weak self] in self?.revealScreenReaderTool(for: id) }
        next.wifiConnection.turnsOnWirelessWhenPlugged = { [weak self] in
            self?.settings.turnsOnWirelessWhenPlugged
        }
        // The daemon keeps the 3D views as drawn: the last for the device's next image, all of
        // them on a video recording it.
        next.foldMirror.onDrawn = { [weak self] pose in
            self?.captures.recordView(deviceID: id, pose: pose)
        }
        next.prepareImageCapture = { [weak self] in
            await self?.captures.prepareImage(deviceID: id)
        }
        next.openScenarioFile = { [weak self] url in self?.openScenarioFile(url, id) }
        next.openScenarioRun = { [weak self] run in self?.openScenarioRun(run) }
        next.captureLibrary = captures
        next.captureToast = { [weak self] in self?.captures.canvasToast(deviceID: id) }
        next.onScreenshotStarted = { [weak self] preview in
            guard let self else { return }
            // The shutter sounds at the click, with the preview; the capture that follows does not sound again.
            Self.captureSound?.play()
            captures.imageStarted(deviceID: id, preview: preview)
        }
        next.onScreenshotAbandoned = { [weak self] in
            self?.captures.imageAbandoned(deviceID: id)
        }
        next.onScreenshotCaptured = { [weak self, weak next] screenshot in
            guard let self, let next else { return }
            guard let capture = screenshot.capture else {
                captures.imageAbandoned(deviceID: id)
                return
            }
            if !captures.hasPendingImage(deviceID: id) { Self.captureSound?.play() }
            captures.rememberApplications(next.applications.inventory?.applications ?? [])
            captures.added(capture, png: screenshot.png)
        }
        return next
    }

    func recoverRuntimeIfNeeded(
        for daemon: DesktopDaemonIdentity,
        deviceID: String,
        workspaceRevision observedRevision: UInt64? = nil
    ) {
        if let observedRevision, observedRevision != workspaceRevision { return }
        // The selected workspace, or a detached one (its window shows the same daemon's device).
        guard (selectedDeviceID == deviceID && workspace?.device.id == deviceID) || isDetached(deviceID)
        else { return }
        guard connectedDaemonBootID != daemon.bootID else { return }
        guard recoveringDaemonBootID != daemon.bootID else { return }

        recoveringDaemonBootID = daemon.bootID
        DesktopLog.runtime.info(
            "Recovering workspace for daemon boot change old=\(self.connectedDaemonBootID ?? "none", privacy: .private) new=\(daemon.bootID, privacy: .id)"
        )
        retryBootstrap()
    }

    private func applyWorkspaceDeviceUpdate(_ updated: DesktopDevice, revision: UInt64?) {
        let current = revision.map { $0 == workspaceRevision && selectedDeviceID == updated.id }
            ?? (isDetached(updated.id) || instanceWorkspaces[updated.id] != nil)
        guard current,
              let index = devices.firstIndex(where: { $0.id == updated.id })
        else { return }
        devices[index] = updated
        deviceCatalog = DesktopDeviceCatalog(devices: devices.filter { !$0.isInstance }, diagnostics: catalogDiagnostics)
        operability.updateDeviceCatalog(deviceCatalog)
    }

    /// Probes the host again only when the pushed catalog changed in something the probe reads
    /// (`DesktopDeviceCatalog.probeRelevant`) or the selection did: a push that only moved a
    /// device's count of running operations is the probe's own echo.
    private func reprobeIfCatalogChanged(_ catalog: DesktopDeviceCatalog) {
        let probed = ProbedCatalog(catalog: catalog.probeRelevant, selectedDeviceID: selectedCatalogDeviceID)
        guard probed != lastProbedCatalog else { return }
        lastProbedCatalog = probed
        operability.reprobe(selectedDeviceID: selectedCatalogDeviceID)
    }

    private struct ProbedCatalog: Hashable {
        let catalog: DesktopDeviceCatalog
        let selectedDeviceID: String?
    }

    private func applyWorkspaceCatalogReconciliation(
        _ catalog: DesktopDeviceCatalog,
        revision: UInt64?
    ) {
        if let revision, revision != workspaceRevision { return }
        deviceCatalog = catalog
        devices = catalog.devices + appInstances.map(DesktopDevice.temporary)
        soundOutputs.update(devices)
        catalogDiagnostics = catalog.diagnostics
        catalogState = .loaded
        operability.updateDeviceCatalog(catalog)
        let reconciled = reconciledDeviceID
        if reconciled != selectedDeviceID || workspace?.device.id != reconciled {
            selectedDeviceID = reconciled
            scheduleWorkspaceReplacement(with: reconciled)
        } else if let reconciled,
                  let refreshed = devices.first(where: { $0.id == reconciled }) {
            workspace?.updateDevice(refreshed)
        }
        operability.reprobe(selectedDeviceID: selectedCatalogDeviceID)
    }
}

/// A row of the main window's sidebar.
enum SidebarDestination: Hashable {
    case gallery
    case instances
    case device(String)
}
