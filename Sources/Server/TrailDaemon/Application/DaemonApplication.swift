import Foundation
import TrailInstallation
import Synchronization
import TrailRuntime
import TrailTools
import TrailVideoTiming
import TrailWorkspace
#if canImport(TrailIOSSimulatorTools)
import TrailIOSSimulatorTools
#endif

/// Transport-neutral daemon admission and lifecycle authority.
actor DaemonApplication {
    /// One monotonic timebase for every stream connection owned by this daemon process.
    /// Tests inject the same clock into Runtime and the wire to keep causal timestamps exact.
    nonisolated static let processScreenStreamClock: any RuntimeClock = ContinuousRuntimeClock()
    private static let shutdownLogger = TrailLogger(.daemon, "shutdown")

    private let runtimeService: DaemonRuntimeService
    nonisolated let screenStreamClock: any RuntimeClock
    nonisolated let networkEventBroker: NetworkEventBroker
    private let networkTrafficController: DaemonNetworkTrafficController
    private let cameraController: DaemonCameraController
    nonisolated let microphoneController: MicrophoneController
    private let microphonePresetStore: DaemonMicrophonePresetStore
    private let microphoneSessions: DaemonMicrophoneSessions
    private let microphoneProvider: (any MicrophoneProvider)?
    private let microphoneDriver: (any DaemonMicrophoneDriverControlling)?
    private let microphoneGrantSignal = ChangeSignal<Int>()
    /// Trail Microphone was installed or removed, or open simulators were restarted after it.
    private let microphoneDriverSignal = ChangeSignal<Int>()
    private static let microphoneDriverLogger = TrailLogger(.daemon, "microphone-driver")
    private let microphoneTimelines = DaemonMicrophoneTimelines()
    private let deviceFrameStore: DaemonDeviceFrameStore
private let deviceModelStore: DaemonDeviceModelStore
    /// The last shell repair asked for each device; the next one waits for it.
    private var shellFrameRepairTails: [DeviceID: Task<Void, Never>] = [:]
    /// Reading and changing how Trail runs Simulators, identically from every surface.
    let simulatorProfile: DaemonSimulatorProfileController
    /// Daemon-wide physical device settings (Wi-Fi on plug), pushed to the adapters.
    let physicalDevicePreferences: PhysicalDevicePreferencesController
    /// What quitting does (`quit-settings.json`), identically from every surface.
    nonisolated let quitSettings: DaemonQuitSettingsStore
    /// Capture settings (device sound) and the gate for the System Audio Recording permission.
    nonisolated let captureSettings: DaemonCaptureSettingsStore
    nonisolated let systemAudio: SystemAudioRecordingIntent
    /// What each platform needs before it has a device, and the daemon-owned job that gets it there.
    nonisolated let platformSetup: PlatformSetupService
    /// Which toolsets are enabled (`toolsets.json`), identically from every surface.
    nonisolated let toolsets: DaemonToolsetsStore
    /// This Mac's network for physical devices on the same Wi-Fi; off until the person turns it on.
    nonisolated let networkSharing: NetworkSharingService
    /// Accessibility settings changed through the daemon (apply, restore), per device.
    private let accessibilitySettingsSignal = ChangeSignal<DeviceID>()
    /// Trail's own biometric enrollment changes, for the `biometricEnrollment` topic.
    private let biometricEnrollmentSignal = ChangeSignal<DeviceID>()
    /// Every change of the Capture gallery the daemon makes (a Capture saved, a video started or
    /// stopped, a manifest rewritten, an import, a delete), for the `captures` topic.
    private let capturesSignal = ChangeSignal<Int>()
    private lazy var captureExports = DaemonCaptureExports(store: captureStore, changes: capturesSignal)
    private var captureExportTasks: [URL: Task<DaemonCaptureExport, any Error>] = [:]
    /// Still-stretch reads running, per Capture (`stillStretches(_:)`).
    var stillStretchReads: [String: Task<[ScreenVideoStretch]?, Never>] = [:]
    /// Captures waiting in the background read (`readMissingStillStretches`), and that read.
    var stillStretchBacklog: Set<String> = []
    var stillStretchBackfill: Task<Void, Never>?
    /// Captures whose files could not be read for their still stretches, for this daemon's life.
    var stillStretchFailures: Set<String> = []
    /// Language, region, time zone and time changed through the daemon, per device, for the
    /// `regional` topic.
    private let regionalSignal = ChangeSignal<DeviceID>()
    /// The screen reader turned on or off, a command or a cursor move made through the daemon,
    /// per device, for the `screenReader` and `screenReaderCursor` topics.
    private let screenReaderSignal = ChangeSignal<DeviceID>()
    /// A network condition applied, cleared or reconciled through the daemon, per traffic id, for
    /// the `networkCondition` topic.
    private let networkConditionSignal = ChangeSignal<String>()
    /// The simulated location set or cleared through the daemon, per device, for the `location`
    /// topic.
    private let locationSignal = ChangeSignal<DeviceID>()
    /// Every change of the saved places made through the daemon, for the
    /// `locationPlaces` topic.
    private let locationPlacesSignal = ChangeSignal<Int>()
    /// Saved Deep Links changed through the daemon, per application id, for the `deepLinks` topic.
    private let deepLinksSignal = ChangeSignal<String>()
    /// The device turned or folded through the daemon (any client), per device, for the
    /// `screenGeometry` topic.
    private let screenGeometrySignal = ChangeSignal<DeviceID>()
    /// Trail's camera grant read differently than before (see `noteHostCameraAuthorization`), for
    /// the `hostCameras` topic.
    private let hostCameraGrantSignal = ChangeSignal<Int>()
    /// A device frame repair finished (a frame advisory of the host readiness may be gone), for the
    /// `hostReadiness` topic.
    private let frameRepairSignal = ChangeSignal<Int>()
    /// Per device: an Android Emulator reads `notApplicable` where an iOS Simulator reads the grant.
    private var lastHostCameraAuthorization: [DeviceID: HostCameraAuthorizationState] = [:]

    /// A signal after each Deep Link saved or deleted through this daemon for `applicationID`.
    nonisolated func deepLinkChanges(applicationID: String) -> AsyncStream<Void> {
        deepLinksSignal.changes(for: applicationID)
    }

    /// The `location` topic's signal: a location set or cleared through this daemon on `deviceID`
    /// (any client) and every status of its trip, which moves the location.
    nonisolated func locationChanges(deviceID: DeviceID) -> AsyncStream<Void> {
        let trip = locationTripStates.changes(for: deviceID)
        let (steps, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let relay = Task {
            for await _ in trip { continuation.yield() }
            continuation.finish()
        }
        continuation.onTermination = { @Sendable _ in relay.cancel() }
        return ChangeSignals.merged([locationSignal.changes(for: deviceID), steps])
    }

    /// The `location` topic's signal: this daemon's own changes and trip steps
    /// (`locationChanges`) plus the device's own fix moving (Android Emulator: the Runner's GPS
    /// push). The iOS Simulator cannot read its location back, so it has no
    /// platform source to open.
    nonisolated func observeLocationChanges(deviceID: DeviceID, owner: SessionOwnerRequest) -> AsyncStream<Void> {
        let own = locationChanges(deviceID: deviceID)
        guard deviceID.namespace == .androidEmulator else { return own }
        return mergedWithPlatformSignal(own: own, deviceID: deviceID, label: "Location") {
            try await self.runtimeService.observeDeviceLocationChanges(deviceID: deviceID, owner: owner)
        }
    }

    /// A signal after each change of the saved places made through this daemon.
    nonisolated func locationPlacesChanges() -> AsyncStream<Void> {
        locationPlacesSignal.changes()
    }

    /// A signal after each network condition change made through this daemon, on any traffic.
    nonisolated func networkConditionChanges() -> AsyncStream<Void> {
        networkConditionSignal.changes()
    }

    /// A signal after each screen reader change made through this daemon on `deviceID` (on/off, a
    /// command, a cursor move), whichever client asked.
    nonisolated func screenReaderChanges(deviceID: DeviceID) -> AsyncStream<Void> {
        screenReaderSignal.changes(for: deviceID)
    }

    /// The `screenReader` topic's signal: this daemon's own changes plus the platform's (iOS
    /// Simulator: the accessibility preference files, where VoiceOver's switch lives; Android
    /// Emulator: the Runner's settings push, where TalkBack's `enabled_accessibility_services`
    /// lives). A device without one is covered by the topic's safety read.
    func observeScreenReaderStateChanges(deviceID: DeviceID) async -> AsyncStream<Void> {
        var streams = [screenReaderChanges(deviceID: deviceID)]
        do {
            streams.append(try await runtimeService.accessibilitySettingsChanges(deviceID: deviceID))
        } catch {
            Self.observationLogger.debug(
                "Screen reader platform signal unavailable; daemon changes and safety interval only",
                ["deviceId": .id(deviceID.rawValue), "error.type": .type(of: error)]
            )
        }
        return withSystemSettingsSignal(streams, deviceID: deviceID)
    }

    /// The speech follower's signal: the platform's "the reader said something" (Runner push,
    /// VoiceOver helper event), ending with its source. Without one (the reader is off, so no
    /// helper runs) the reader's state signal stands in until its first
    /// change and then ends, so the follower opens the speech signal again right after the reader
    /// is turned on instead of after the retry backoff.
    func screenReaderSpeechSignals(deviceID: DeviceID, owner: SessionOwnerRequest) async throws -> AsyncStream<Void> {
        try requireAdmission()
        do {
            return try await runtimeService.observeScreenReaderSpeechChanges(deviceID: deviceID, owner: owner)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.observationLogger.debug(
                "Screen reader speech signal unavailable; following the reader's state until it changes",
                ["deviceId": .id(deviceID.rawValue), "error.type": .type(of: error)]
            )
            return ChangeSignals.endingAfterFirst(await observeScreenReaderStateChanges(deviceID: deviceID))
        }
    }

    /// A signal after each regional change made through this daemon on `deviceID`.
    nonisolated func regionalChanges(deviceID: DeviceID) -> AsyncStream<Void> {
        regionalSignal.changes(for: deviceID)
    }

    /// The `regional` topic's signal: this daemon's own changes plus the platform's (the device's
    /// Settings app, a shell). The own signal is never lost: the platform source is opened, and
    /// opened again when it ends or fails, beside it; a device without one (or one the Runner
    /// cannot signal) is covered by the topic's safety read.
    nonisolated func observeRegionalChanges(deviceID: DeviceID, owner: SessionOwnerRequest) -> AsyncStream<Void> {
        mergedWithPlatformSignal(
            own: regionalChanges(deviceID: deviceID),
            deviceID: deviceID,
            label: "Regional"
        ) { try await self.observePlatformRegionalChanges(deviceID: deviceID, owner: owner) }
    }

    /// `own` plus a platform signal opened by `open`, and opened again when it ends or fails
    /// (beside `own`, which is never lost). A failure is logged and retried after `failureRetry`
    /// (15 s unless the caller says otherwise); a reopened source yields once, to read what changed
    /// while it was gone.
    nonisolated private func mergedWithPlatformSignal(
        own: AsyncStream<Void>,
        deviceID: DeviceID,
        label: StaticString,
        failureRetry: Duration = .seconds(15),
        open: @escaping @Sendable () async throws -> AsyncStream<Void>
    ) -> AsyncStream<Void> {
        let (merged, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let forwardOwn = Task {
            for await _ in own { continuation.yield() }
            continuation.finish()
        }
        let forwardPlatform = Task {
            var reopened = false
            while !Task.isCancelled {
                var retry = Duration.seconds(1)
                do {
                    let platform = try await open()
                    // One read catches what changed while the source was gone.
                    if reopened { continuation.yield() }
                    reopened = true
                    for await _ in platform { continuation.yield() }
                } catch is CancellationError {
                    return
                } catch {
                    // No platform signal now (device busy, Runner down or older, none on this platform).
                    Self.observationLogger.debug(
                        "Platform change signal unavailable",
                        ["source": .public(label), "deviceId": .id(deviceID.rawValue), "error.type": .type(of: error)]
                    )
                    retry = failureRetry
                    reopened = true
                }
                do {
                    try await Task.sleep(for: retry)
                } catch {
                    return
                }
            }
        }
        continuation.onTermination = { _ in
            forwardOwn.cancel()
            forwardPlatform.cancel()
        }
        return merged
    }

    private func observePlatformRegionalChanges(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try requireAdmission()
        return try await runtimeService.observeRegionalSettingsChanges(deviceID: deviceID, owner: owner)
    }

    /// The Android Runner's settings push (Settings app, `settings put`), opened under the
    /// observer's lease. Only the Android Emulator has it; the iOS Simulator is signaled by its
    /// preference files through the Tool provider.
    private func observePlatformSystemSettingsChanges(deviceID: DeviceID) async throws -> AsyncStream<Void> {
        try requireAdmission()
        let owner = try SessionOwnerRequest(
            clientKind: .unknown,
            clientInstanceID: ObservationTopicRegistry.observerClientInstanceID,
            operation: "settings.observe-changes",
            correlationID: "observation-settings"
        )
        return try await runtimeService.observeSystemSettingsChanges(deviceID: deviceID, owner: owner)
    }

    /// `base` merged with the Android Runner's settings push on an Android Emulator; unchanged elsewhere.
    nonisolated private func withSystemSettingsSignal(
        _ base: [AsyncStream<Void>],
        deviceID: DeviceID
    ) -> AsyncStream<Void> {
        // The platform's own settings signal: Android Emulator, and the physical iPhone (Darwin
        // `com.apple.accessibility.cache.app.ax`, ios-tools-plan 2.3; the `ios_device_settings` exception covers gaps).
        guard deviceID.namespace == .androidEmulator || deviceID.namespace == .iOSDevice else {
            return ChangeSignals.merged(base)
        }
        let platform = mergedWithPlatformSignal(
            own: ChangeSignals.merged(base),
            deviceID: deviceID,
            label: "Settings"
        ) { try await self.observePlatformSystemSettingsChanges(deviceID: deviceID) }
        return platform
    }

    /// The `screenGeometry` topic's signal: this daemon's own turns and folds, display settings
    /// applied through it, and the platform's geometry signal (see `ScreenGeometryChangeObserving`:
    /// iOS Simulator, CoreDevice display reports and the fold controller; Android Emulator, the
    /// Runner's screen change push and the fold posture), opened under `owner`'s lease and opened
    /// again when it ends (a new Runner generation) or fails. A device without one is covered by
    /// the topic's safety read.
    ///
    /// On the Android Emulator the push cannot open while the Runner is down (a locked device):
    /// opening it again is a local check, not a device read, so it is tried every 2 s and the
    /// geometry the Runner adds (how the device is held) shows soon after the unlock.
    nonisolated func observeScreenGeometryChanges(deviceID: DeviceID, owner: SessionOwnerRequest) -> AsyncStream<Void> {
        mergedWithPlatformSignal(
            own: ChangeSignals.merged([
                screenGeometrySignal.changes(for: deviceID),
                accessibilitySettingsSignal.changes(for: deviceID),
            ]),
            deviceID: deviceID,
            label: "ScreenGeometry",
            failureRetry: deviceID.namespace == .androidEmulator ? .seconds(2) : .seconds(15)
        ) { try await self.observePlatformScreenGeometryChanges(deviceID: deviceID, owner: owner) }
    }

    private func observePlatformScreenGeometryChanges(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try requireAdmission()
        return try await runtimeService.observeScreenGeometryChanges(deviceID: deviceID, owner: owner)
    }

    /// A signal per change of the Capture gallery made through this daemon.
    nonisolated func captureChanges() -> AsyncStream<Void> {
        capturesSignal.changes()
    }

    /// A signal per Mac camera plugged in or out, and per change of Trail's camera grant that a
    /// fresh host-catalog read found (`noteHostCameraAuthorization`); nil on a host without
    /// AVFoundation (the topic's safety read covers it there).
    nonisolated func hostCameraChanges() -> AsyncStream<Void>? {
        #if canImport(TrailIOSSimulatorTools)
        ChangeSignals.merged([CameraHostCatalog.changes(), hostCameraGrantSignal.changes()])
        #else
        nil
        #endif
    }

    /// macOS posts nothing when the camera grant changes, but every host-catalog read sees it:
    /// when one finds a grant different from the last one seen, the shared `hostCameras` topic
    /// (which would show the old one until its 60 s read) reads again at once. The first read
    /// only records. A client that learned of the change itself (the person answered the prompt,
    /// came back from System Settings) asks for the catalog and the topic follows.
    private func noteHostCameraAuthorization(
        _ authorization: HostCameraAuthorizationState,
        deviceID: DeviceID
    ) {
        let previous = lastHostCameraAuthorization.updateValue(authorization, forKey: deviceID)
        guard let previous, previous != authorization else { return }
        Self.observationLogger.debug(
            "Host camera grant changed; signalling the hostCameras topic",
            [
                "deviceId": .id(deviceID.rawValue),
                "from": .public(previous),
                "to": .public(authorization),
            ]
        )
        hostCameraGrantSignal.notifyAll()
    }

    /// A signal per package added to, removed from or renamed in the gallery folder by anyone
    /// (the Finder, a sync tool); writes inside a package (a video recording) are not one. Nil
    /// where the host has no folder events: the topic's safety read covers it there.
    nonisolated func captureFolderChanges() -> AsyncStream<Void>? {
        FileTreeWatcher.changes(
            of: TrailPaths(dataHome: productDataDirectory).captures,
            depth: .entries,
            label: "captures"
        )
    }
    private static let observationLogger = TrailLogger(.daemon, "observation-signals")
    private let applicationIconStore = DaemonApplicationIconStore()
    private let productDataDirectory: URL
    /// The managed `trail` command link the `commandLink` topic observes, evaluated against this installation.
    nonisolated let commandLink: TrailCommandLink
    private var deepLinkStore: DaemonDeepLinkStore?
    private var locationPlacesStore: LocationPlacesStore?
    private var locationTrips: [DeviceID: DaemonLocationTripController] = [:]
    /// Every status each device's trip takes, published by its player as it takes it:
    /// the source of the `locationTrip` observation topic.
    nonisolated let locationTripStates = DaemonDeviceStateBoard<LocationTripStatus>()
    /// The road of each device's trip, published once per trip: the source of the
    /// `locationTripPath` observation topic.
    nonisolated let locationTripPathStates = DaemonDeviceStateBoard<DaemonLocationTripPathState>()
    /// Road routing, place search and address lookup behind the core contract (MapKit on macOS).
    private let locationGeo: any LocationGeoService
    /// Counts the actions that end or replace a device's trip (teleport, clear, stop, a new trip):
    /// a trip being planned that finds the count moved was superseded and publishes nothing.
    private var locationTripEpochs: [DeviceID: UInt64] = [:]
    private var locationPathRevisions: [DeviceID: UInt64] = [:]
    /// The trip whose first step is being applied on each device (it holds the lease meanwhile).
    private var locationTripOpens: [DeviceID: (epoch: UInt64, task: Task<DaemonLocationTripController?, Error>)] = [:]
    private static let locationLogger = TrailLogger(.daemon, "location")
    /// Every change of each device's latest Scenario Run: the source of the `scenarioRun` topic.
    nonisolated let scenarioRunStates = DaemonDeviceStateBoard<ScenarioRun>()
    /// `<data>/runs/`: one folder per Run (run.json + step evidence).
    nonisolated var scenarioRunStore: ScenarioRunStore {
        ScenarioRunStore(root: productDataDirectory.appendingPathComponent("runs", isDirectory: true))
    }
    private var scenarioRunController: DaemonScenarioRunController?
    private let actionBatches = DaemonActionBatchController()
    /// The video being recorded on each device; at most one per device.
    private var videos: [DeviceID: DaemonVideoCaptureController] = [:] {
        didSet {
            // Shutdown drains the microphone before closing each active video's timeline.
            if phase == .accepting { microphoneTimelines.replace(with: videos.mapValues(\.timeline)) }
        }
    }
    /// One reader of each device's speech journal, shared by the screen reader topics and the
    /// video recordings (which keep what the reader says on their timeline).
    private(set) lazy var screenReaderSpeechFollower = ObservationTopicRegistry.makeScreenReaderSpeechFollower(
        application: self
    )
    private var videoWatchers: [String: Task<Void, Never>] = [:]
    /// The last 3D view a client drew of each foldable device, for its next image.
    private var drawnViews: [DeviceID: DaemonCaptureView] = [:]

    private var phase: DaemonLifecyclePhase = .accepting
    private var pendingConnectionIDs: Set<String> = []
    private var holds: [String: SessionHoldController] = [:]
    private var logFollows: [String: LogFollowController] = [:]
    private var screenStreams: [String: ScreenStreamController] = [:]
    private var applicationContextObservations: [String: DaemonApplicationContextObservation] = [:]
    private var pendingScreenStreamOpens: [String: PendingScreenStreamOpen] = [:]
    private var networkEventStreams: [String: NetworkEventStreamController] = [:]
    private var pendingNetworkEventOpens: [String: PendingNetworkEventOpen] = [:]
    private var shutdownTask: Task<DaemonShutdownResult, Never>?
    /// Bounds each shutdown stage that awaits a close the daemon does not fully control.
    private let shutdownStageTimeout: Duration
    private var shutdownFinishedWaiters: [CheckedContinuation<Void, Never>] = []
    /// Crash capture; nil when no platform watches.
    let crashMonitor: DaemonCrashMonitor?
    private var crashDeviceObservation: DaemonDeviceObservationSubscription?
    /// Passive Session generation companions indexed by device namespace.
    private let sessionCompanions: [DeviceNamespace: [any SessionGenerationCompanion]]
    /// Active companion runner task per started device whose namespace registered companions.
    private var sessionCompanionTasks: [DeviceID: Task<Void, Never>] = [:]
    /// Follows started devices and this daemon's ownership: lets go of devices that stopped and
    /// points crash capture at the started devices this daemon owns.
    private var deviceFollow: Task<Void, Never>?
    /// The shared observations behind `/v0/observations`: one source per topic and device,
    /// whatever the number of subscribers.
    nonisolated let observationHub: ObservationHub
    /// Who uses each device (`deviceDrivers` topic and its REST twin).
    nonisolated let deviceDrivers: DeviceDriverDirectory
    /// Where each device's sound plays on the Mac (`soundOutput` topic).
    nonisolated let soundOutputs: SoundOutputController
    private var soundOutputFollow: Task<Void, Never>?
    private static let crashLogger = TrailLogger(.daemon, "crashes")
    private static let companionLogger = TrailLogger(.daemon, "session-companions")

    init(
        runtimeService: DaemonRuntimeService,
        screenStreamClock: any RuntimeClock = DaemonApplication.processScreenStreamClock,
        networkEventBroker: NetworkEventBroker = NetworkEventBroker(),
        networkTrafficDataDirectory: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-network-traffic", isDirectory: true),
        deviceFrameCacheDirectory: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-device-frames", isDirectory: true),
        deviceModelSource: (any DaemonDeviceModelSource)? = nil,
        productDataDirectory: URL? = nil,
        physicalDevicePreferences: PhysicalDevicePreferencesController? = nil,
        // The default never creates a tap (a probe that learns nothing); the bootstrap passes the real probe.
        systemAudio: SystemAudioRecordingIntent = SystemAudioRecordingIntent(probe: { .notDetermined }),
        microphoneProvider: (any MicrophoneProvider)? = nil,
        microphoneDriver: (any DaemonMicrophoneDriverControlling)? = nil,
        soundOutputs: DaemonSoundOutputs = DaemonSoundOutputs(),
        commandLink: TrailCommandLink = TrailCommandLink(),
        simulatorProfileStore: (any SimulatorProfileConfiguring)? = nil,
        simulatorProfileOperations: (any SimulatorProfileOperating)? = nil,
        platformSetupProviders: [any PlatformSetupProvider] = [],
        platformSetupService: PlatformSetupService? = nil,
        crashEvidenceProviders: [any CrashEvidenceProvider] = [],
        sessionGenerationCompanions: [any SessionGenerationCompanion] = [],
        locationGeo: (any LocationGeoService)? = nil,
        shutdownStageTimeout: Duration = .seconds(10)
    ) {
        self.locationGeo = locationGeo ?? UnavailableLocationGeoService()
        var indexedCompanions: [DeviceNamespace: [any SessionGenerationCompanion]] = [:]
        for companion in sessionGenerationCompanions {
            indexedCompanions[companion.namespace, default: []].append(companion)
        }
        self.sessionCompanions = indexedCompanions
        self.physicalDevicePreferences = physicalDevicePreferences ?? PhysicalDevicePreferencesController(
            store: FilePhysicalDevicePreferencesStore(
                dataDirectory: productDataDirectory ?? FileManager.default.temporaryDirectory
                    .appendingPathComponent("trail-physical-device-preferences", isDirectory: true)
            ),
            wirelessOnPlug: WirelessOnPlugPolicy()
        )
        self.simulatorProfile = DaemonSimulatorProfileController(
            store: simulatorProfileStore ?? StaticSimulatorProfileConfiguration(),
            operations: simulatorProfileOperations
        )
        self.shutdownStageTimeout = shutdownStageTimeout
        self.runtimeService = runtimeService
        self.observationHub = ObservationHub(daemonBootID: runtimeService.daemonBootID)
        let leaseChanges = runtimeService.leaseChanges
        self.deviceDrivers = DeviceDriverDirectory(
            clock: screenStreamClock,
            leaseChanges: { leaseChanges.changes() },
            sessions: { await runtimeService.sessionSnapshots() },
            controlHolder: { deviceID in await runtimeService.deviceControlHolder(for: deviceID) },
            controlChanges: { await runtimeService.deviceControlChanges() }
        )
        self.screenStreamClock = screenStreamClock
        self.networkEventBroker = networkEventBroker
        self.productDataDirectory = (productDataDirectory ?? networkTrafficDataDirectory)
            .standardizedFileURL
        self.quitSettings = DaemonQuitSettingsStore(dataDirectory: self.productDataDirectory)
        self.systemAudio = systemAudio
        self.microphoneProvider = microphoneProvider
        self.microphoneDriver = microphoneDriver
        let presetStore = DaemonMicrophonePresetStore(dataDirectory: self.productDataDirectory)
        self.microphonePresetStore = presetStore
        let timelines = microphoneTimelines
        self.microphoneController = MicrophoneController(
            provider: microphoneProvider,
            clock: screenStreamClock,
            onEvent: { deviceID, event in
                timelines.append(event, deviceID: deviceID, at: screenStreamClock.now())
            },
            onHeard: { selection in
                // What the app heard joins its recent sources.
                let time = Date().timeIntervalSince1970
                Task {
                    do {
                        try await presetStore.recordUse(selection, at: time)
                    } catch {
                        TrailLogger(.daemon, "microphone-presets").debug(
                            "Could not record a recent microphone source", ["error.type": .type(of: error)]
                        )
                    }
                }
            }
        )
        let controller = self.microphoneController
        // The Mac's inputs reach every client as they are plugged in or out.
        Task { await controller.followHostInputs() }
        self.soundOutputs = SoundOutputController(
            provider: soundOutputs.provider,
            host: soundOutputs.host,
            store: DaemonSoundOutputStore(dataDirectory: self.productDataDirectory),
            clock: screenStreamClock
        )
        self.microphoneSessions = DaemonMicrophoneSessions(service: runtimeService, controller: microphoneController)
        self.captureSettings = DaemonCaptureSettingsStore(
            dataDirectory: self.productDataDirectory,
            systemAudio: systemAudio
        )
        self.platformSetup = platformSetupService ?? PlatformSetupService(
            providers: platformSetupProviders,
            store: PlatformSetupJobStore(dataDirectory: self.productDataDirectory)
        )
        self.toolsets = DaemonToolsetsStore(dataDirectory: self.productDataDirectory)
        self.networkSharing = NetworkSharingService(
            directory: self.productDataDirectory
                .appendingPathComponent("runtime", isDirectory: true)
                .appendingPathComponent("network-sharing", isDirectory: true),
            listener: NetworkSharingListener()
        )
        self.commandLink = commandLink
        self.networkTrafficController = DaemonNetworkTrafficController(
            runtimeService: runtimeService,
            broker: networkEventBroker,
            dataDirectory: networkTrafficDataDirectory
        )
        self.deviceFrameStore = DaemonDeviceFrameStore(directory: deviceFrameCacheDirectory)
        self.deviceModelStore = DaemonDeviceModelStore(
            source: deviceModelSource ?? DaemonDeviceModelSources.host(cacheDirectory: deviceFrameCacheDirectory)
        )
        self.crashMonitor = crashEvidenceProviders.isEmpty ? nil : DaemonCrashMonitor(
            store: DaemonCrashStore(
                directory: self.productDataDirectory.appendingPathComponent("crashes", isDirectory: true)
            ),
            providers: crashEvidenceProviders,
            applications: { deviceID in
                await Self.installedApplications(runtimeService: runtimeService, deviceID: deviceID)
            },
            generations: { deviceID in runtimeService.sessionGenerations(deviceID: deviceID) }
        )
        self.cameraController = DaemonCameraController(
            runtimeService: runtimeService,
            backend: .init(
                setSource: { selection, access in
                    try await runtimeService.setCameraSource(selection, using: access)
                },
                clear: { access in
                    try await runtimeService.clearCamera(using: access)
                },
                cleanup: { access in
                    try await runtimeService.clearCameraKeepingSelection(using: access)
                },
                health: { access in
                    try await runtimeService.cameraRuntimeHealth(using: access)
                },
                restartRuntime: { access in
                    try await runtimeService.restartCameraRuntime(using: access)
                },
                releaseRuntime: { access in
                    try await runtimeService.releaseCameraRuntime(using: access)
                },
                confirmActive: { access in
                    try await runtimeService.confirmCameraActive(using: access)
                },
                healthChanges: { access in
                    try await runtimeService.observeCameraHealthChanges(using: access)
                }
            )
        )
    }

    func health() async -> DaemonHealthSnapshot {
        DaemonHealthSnapshot(
            daemonBootID: runtimeService.daemonBootID,
            lifecyclePhase: phase,
            adapters: await runtimeService.adapterHealth()
        )
    }

    func lifecyclePhase() -> DaemonLifecyclePhase {
        phase
    }

    func discoverDevices() async throws -> DeviceDiscoverySnapshot {
        try requireAdmission()
        return await runtimeService.discoverDevices()
    }

    func screenReaderStates() async throws -> [DeviceID: ScreenReaderState] {
        try requireAdmission()
        return await runtimeService.screenReaderStates()
    }

    func hostReadiness() async throws -> HostReadinessReport {
        try requireAdmission()
        return try await runtimeService.hostReadiness(microphonePermission: microphoneProvider?.permission)
    }

    /// A signal each time the host readiness may read differently: a device appeared or went
    /// (the catalog), another Trail took or let go of one, a platform setup detection or job step
    /// (an Xcode or runtime installed or switched), the adb local-network evidence, or a frame
    /// repair finished. Nothing here is a timer.
    nonisolated func hostReadinessChanges() -> AsyncStream<Void> {
        ChangeSignals.merged([
            runtimeService.deviceAvailabilityChanges(),
            platformSetup.structuralChanges(),
            adbLocalNetworkEvidenceChanges(),
            frameRepairSignal.changes(),
            microphoneGrantSignal.changes(),
        ])
    }

    func sessionSnapshots() async throws -> [SessionSnapshot] {
        try requireAdmission()
        return await runtimeService.sessionSnapshots()
    }

    func openSessionObservation() async throws -> DaemonSessionObservationSubscription {
        try requireAdmission()
        return await runtimeService.openSessionObservation()
    }

    func openDeviceObservation() async throws -> DaemonDeviceObservationSubscription {
        try requireAdmission()
        return await runtimeService.openDeviceObservation()
    }

    /// The other Trail holding each device of `snapshot` (the catalog's `holder`).
    nonisolated func deviceHolders(in snapshot: DeviceDiscoverySnapshot) -> [DeviceID: DeviceHolder] {
        runtimeService.deviceHolders(in: snapshot)
    }

    /// The devices this daemon is stopping now (the catalog's `stopping` display state).
    nonisolated func stoppingDeviceIDs() -> Set<DeviceID> {
        runtimeService.stoppingDeviceIDs()
    }

    /// A signal each time a holder or the set of devices being stopped changes: what re-projects
    /// the devices topic without a new discovery.
    nonisolated func deviceProjectionChanges() -> AsyncStream<Void> {
        ChangeSignals.merged([
            runtimeService.holderChanges(),
            runtimeService.stoppingChanges(),
            runtimeService.usageChanges(),
            deviceDrivers.allChanges(),
        ])
    }

    /// The use axis and the clients of every device that has either, for the catalog. Reads memory
    /// only: it never discovers, opens or wakes a device. A device missing from it is free.
    func deviceUsageProjection() async -> [DeviceID: DeviceUsageProjection] {
        let usage = await runtimeService.deviceUsage()
        let drivers = await deviceDrivers.allDrivers()
        var result: [DeviceID: DeviceUsageProjection] = [:]
        for deviceID in Set(usage.keys).union(drivers.keys) {
            result[deviceID] = DeviceUsageProjection(
                usage: usage[deviceID] ?? .free,
                clients: drivers[deviceID] ?? []
            )
        }
        return result
    }

    /// One device's projection, free when nothing is known of it.
    func deviceUsageProjection(of deviceID: DeviceID) async -> DeviceUsageProjection {
        await deviceUsageProjection()[deviceID] ?? DeviceUsageProjection(usage: .free, clients: [])
    }

    /// Asks the daemon to use a connected physical device and keep using it (`device-uses`).
    func useDevice(deviceID: DeviceID) async throws -> DeviceUsageProjection {
        try requireAdmission()
        _ = try await runtimeService.useDevice(deviceID: deviceID)
        return await deviceUsageProjection(of: deviceID)
    }

    /// Stops using a device; false when no request stood.
    func releaseDevice(deviceID: DeviceID) async throws -> Bool {
        try requireAdmission()
        return await runtimeService.releaseDevice(deviceID: deviceID)
    }

    /// A signal each time a device may have become reachable (`DaemonRuntimeService`).
    nonisolated func deviceAvailabilityChanges() -> AsyncStream<Void> {
        runtimeService.deviceAvailabilityChanges()
    }

    /// What one `/v0/observations` connection serves: the daemon's hub and the wave-0 topics.
    nonisolated func observationChannel() -> DaemonObservationChannelContext {
        DaemonObservationChannelContext(
            hub: observationHub,
            registry: .standard(application: self),
            daemonBootID: runtimeService.daemonBootID
        )
    }

    func resolveDeviceSelector(
        _ selector: String,
        scope: DeviceSelectionScope = .started
    ) async throws -> DeviceID {
        try requireAdmission()
        return try await runtimeService.resolveDeviceSelector(selector, scope: scope)
    }

    /// The device a selector names among everything listed, connected or not (forgetting).
    func resolveKnownDeviceSelector(_ selector: String) async throws -> DeviceID {
        try requireAdmission()
        return try await runtimeService.resolveKnownDeviceSelector(selector)
    }

    /// Removes a physical device from what Trail remembers; the catalog topic pushes the new list.
    func forgetDevice(deviceID: DeviceID) async throws {
        try requireAdmission()
        try await runtimeService.forgetDevice(deviceID: deviceID)
    }

    /// Turns a virtual device off when it is on and deletes it. Every owner retained above the
    /// device's Session is closed first, exactly like a stop; the catalog topic pushes the new list.
    func deleteDevice(deviceID: DeviceID) async throws {
        try requireAdmission()
        let runtimeService = runtimeService
        let crashMonitor = crashMonitor
        // Refusals first: a refused delete must not close the device's owners.
        try await runtimeService.requireDeletable(deviceID: deviceID)
        // "Turn off, then delete": a device that is on goes through the same stop as `devices stop`, which
        // ends the screen streams, holds and observers first. Retiring the Session inside the delete itself
        // timed out (`cleanupCode: timeout`) while the Desktop mirrored the device. A stopped device only
        // answers `alreadyStopped`.
        _ = try await stopDevice(deviceID: deviceID)
        try await transitionDevice(deviceID: deviceID, operation: "delete") {
            // Deleting ends every app: none of those exits is a crash.
            try await DaemonCrashMonitor.expectingDeviceExit(crashMonitor, deviceID: deviceID) {
                try await runtimeService.deleteDevice(deviceID: deviceID)
            }
        }
    }

    func startDevice(deviceID: DeviceID, coldBoot: Bool = false) async throws -> DaemonDeviceStartResult {
        try requireAdmission()
        return try await runtimeService.startDevice(deviceID: deviceID, coldBoot: coldBoot)
    }

    func stopDevice(deviceID: DeviceID) async throws -> DaemonDeviceStopResult {
        try requireAdmission()
        let runtimeService = runtimeService
        let crashMonitor = crashMonitor
        return try await transitionDevice(deviceID: deviceID, operation: "stop") {
            // Stopping ends every app: none of those exits is a crash.
            try await DaemonCrashMonitor.expectingDeviceExit(crashMonitor, deviceID: deviceID) {
                try await runtimeService.stopDevice(deviceID: deviceID)
            }
        }
    }

    /// Restarts the device. When its Session restarts inside itself (Android Emulator), the
    /// screen streams and Session holds live through the reboot, so the mirror shows the boot;
    /// what reads the guest (logs, network, video, location, app context) is drained. Otherwise,
    /// exactly like a stop: no stream, hold or observation survives the reboot.
    func restartDevice(deviceID: DeviceID) async throws -> DaemonDeviceRestartResult {
        try requireAdmission()
        let runtimeService = runtimeService
        let keepsSession = await runtimeService.restartKeepsSession(deviceID: deviceID)
        return try await transitionDevice(
            deviceID: deviceID,
            operation: "restart",
            keepingSessionOwners: keepsSession
        ) { [crashMonitor] in
            try await DaemonCrashMonitor.expectingDeviceExit(crashMonitor, deviceID: deviceID) {
                try await runtimeService.restartDevice(deviceID: deviceID)
            }
        }
    }

    /// Takes the device over from the other Trail on this Mac that drives it (the user asked).
    /// This daemon's own owners are untouched: the device was not theirs to lose.
    func takeOverDevice(deviceID: DeviceID) async throws -> DeviceHolder? {
        try requireAdmission()
        return try await runtimeService.takeOverDevice(deviceID: deviceID)
    }

    /// Reads the single agent currently holding exclusive control of `deviceID`, or `nil` when free.
    func deviceControlHolder(for deviceID: DeviceID) async throws -> DeviceControlHolder? {
        try requireAdmission()
        return await runtimeService.deviceControlHolder(for: deviceID)
    }

    /// Immediately clears any active agent's exclusive control reservation on `deviceID` (human Take Over).
    /// Also drops any lingering grace entry in `deviceDrivers` so clients update immediately.
    /// A Scenario running on the device is cancelled first: it would keep the device otherwise.
    func releaseDeviceControl(for deviceID: DeviceID) async throws -> DeviceControlHolder? {
        try requireAdmission()
        await scenarioRunController?.yield(deviceID: deviceID)
        let previous = await runtimeService.releaseDeviceControl(for: deviceID)
        if let previous {
            await deviceDrivers.clearGrace(for: deviceID, instanceID: previous.clientInstanceID)
            await soundOutputs.agentFinished(deviceID: deviceID)
        }
        return previous
    }

    /// A power transition (stop/restart) of one device. Runtime admission is fenced immediately:
    /// the provider cannot run until its removed slot has drained, while the daemon concurrently
    /// closes every owner retained above that slot.
    private func transitionDevice<Result: Sendable>(
        deviceID: DeviceID,
        operation: String,
        keepingSessionOwners: Bool = false,
        runtimeTransition: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        let runtimeStop = Task { try await runtimeTransition() }

        let targetPendingScreen = keepingSessionOwners ? [] : pendingScreenStreamOpens.values.filter {
            $0.deviceID == deviceID
        }
        let targetPendingNetwork = pendingNetworkEventOpens.values.filter {
            $0.deviceID == deviceID
        }
        let targetHolds = keepingSessionOwners ? [] : holds.values.filter { $0.snapshot.deviceID == deviceID }
        let targetScreens = keepingSessionOwners
            ? [] : screenStreams.values.filter { $0.identity.deviceID == deviceID }
        let targetApplicationContextObservationIDs = applicationContextObservations.compactMap {
            id, observation in
            observation.initial.deviceID == deviceID ? id : nil
        }
        // A trip still applying its first step is superseded and awaited, then the road is dropped.
        _ = beginLocationAction(deviceID)
        await awaitLocationTripOpen(deviceID)
        let targetLocationTrip = locationTrips.removeValue(forKey: deviceID)
        locationTripPathStates.publish(.empty, for: deviceID)
        let targetVideo = videos.removeValue(forKey: deviceID)
        if let targetVideo {
            videoWatchers.removeValue(forKey: targetVideo.captureID)?.cancel()
        }
        drawnViews.removeValue(forKey: deviceID)
        var targetLogs: [LogFollowController] = []
        for follow in logFollows.values {
            if await follow.snapshot.deviceID == deviceID {
                targetLogs.append(follow)
            }
        }
        var targetNetworkStreams: [NetworkEventStreamController] = []
        for stream in networkEventStreams.values {
            if await stream.opened.session.deviceID == deviceID {
                targetNetworkStreams.append(stream)
            }
        }

        await withTaskGroup(of: Void.self) { [microphoneSessions] group in
            // The microphone gives the device its own input back alongside the other owners.
            group.addTask { await microphoneSessions.stop(deviceID: deviceID) }
            for pending in targetPendingScreen {
                group.addTask {
                    await pending.requestTermination(.invalidated)
                    await pending.waitUntilComplete()
                }
            }
            for pending in targetPendingNetwork {
                group.addTask {
                    await pending.requestTermination(.invalidated)
                    await pending.waitUntilComplete()
                }
            }
            for hold in targetHolds {
                group.addTask { _ = await hold.close(reason: .invalidated) }
            }
            for follow in targetLogs {
                group.addTask { _ = await follow.close(reason: .invalidated) }
            }
            for stream in targetScreens {
                group.addTask { _ = await stream.close(reason: .invalidated) }
            }
            for observationID in targetApplicationContextObservationIDs {
                group.addTask {
                    await self.closeApplicationContextObservation(observationID)
                }
            }
            for stream in targetNetworkStreams {
                group.addTask { _ = await stream.close(reason: .invalidated) }
            }
            if let targetLocationTrip {
                group.addTask { await targetLocationTrip.close() }
            }
            if !keepingSessionOwners {
                // The daemon's observations hold Session leases through their signals; they end
                // here with every other long owner, or the slot would wait for them to drain.
                let runtimeService = runtimeService
                group.addTask { await runtimeService.closeSessionSignals(deviceID: deviceID) }
            }
            if let targetVideo {
                let capturesSignal = capturesSignal
                group.addTask {
                    _ = await targetVideo.stop()
                    capturesSignal.notifyAll()
                }
            }
        }

        _ = await networkTrafficController.stop(deviceID: deviceID)
        do {
            try await cameraController.prepareForDeviceTransition(deviceID: deviceID)
        } catch {
            runtimeStop.cancel()
            _ = await runtimeStop.result
            throw Self.publicError(error, operation: "quiesce Camera before device \(operation)")
        }
        return try await runtimeStop.value
    }

    func probeSession(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> DaemonSessionProbeResult {
        try requireAdmission()
        return try await runtimeService.probeSession(deviceID: deviceID, owner: owner)
    }

    func presentDevice(deviceID: DeviceID) async throws -> DevicePresentationReceipt {
        try requireAdmission()
        return try await runtimeService.presentDevice(deviceID: deviceID)
    }

    func toolCapabilities(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> ToolCapabilityReport {
        try requireAdmission()
        return try await runtimeService.toolCapabilities(deviceID: deviceID, owner: owner)
    }

    func readLogBackfill(
        deviceID: DeviceID,
        request: LogBackfillRequest,
        owner: SessionOwnerRequest
    ) async throws -> LogBackfillResult {
        try requireAdmission()
        return try await runtimeService.readLogBackfill(
            deviceID: deviceID,
            request: request,
            owner: owner
        )
    }

    func exportLogArchive(
        deviceID: DeviceID,
        request: LogArchiveExportRequest,
        owner: SessionOwnerRequest
    ) async throws -> LogArchiveExportResult {
        try requireAdmission()
        return try await runtimeService.exportLogArchive(deviceID: deviceID, request: request, owner: owner)
    }

    func listApplications(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> ApplicationList {
        try requireAdmission()
        return try await runtimeService.listApplications(deviceID: deviceID, owner: owner)
    }

    /// The device's application inventory change signal; the lease ends with the stream.
    func observeApplicationInventoryChanges(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try requireAdmission()
        return try await runtimeService.observeApplicationInventoryChanges(deviceID: deviceID, owner: owner)
    }

    func applicationContext(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> DaemonApplicationContextResult {
        try requireAdmission()
        return try await runtimeService.applicationContext(deviceID: deviceID, owner: owner)
    }

    func openApplicationContextObservation(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> DaemonApplicationContextObservation {
        try requireAdmission()
        let opened = try await runtimeService.openApplicationContextObservation(
            deviceID: deviceID,
            owner: owner
        )
        let observationID = "application-context-\(UUID().uuidString.lowercased())"
        applicationContextObservations[observationID] = opened
        return DaemonApplicationContextObservation(
            initial: opened.initial,
            updates: opened.updates,
            close: { [weak self] in
                await self?.closeApplicationContextObservation(observationID)
            }
        )
    }

    func applicationIcon(
        deviceID: DeviceID,
        applicationID: String,
        revisionHint: String?,
        owner: SessionOwnerRequest
    ) async throws -> DaemonApplicationIconDescriptorResult {
        try requireAdmission()
        let icon = try await runtimeService.applicationIcon(
            deviceID: deviceID,
            applicationID: applicationID,
            owner: owner
        )
        return try await applicationIconStore.cache(icon, revisionHint: revisionHint)
    }

    func applicationDetails(
        deviceID: DeviceID,
        applicationID: String?,
        includeDataSize: Bool,
        owner: SessionOwnerRequest
    ) async throws -> ApplicationDetails {
        try requireAdmission()
        return try await runtimeService.applicationDetails(
            deviceID: deviceID,
            applicationID: applicationID,
            includeDataSize: includeDataSize,
            owner: owner
        )
    }

    func exportApplication(
        deviceID: DeviceID,
        applicationID: String?,
        destination: URL,
        owner: SessionOwnerRequest
    ) async throws -> ApplicationExport {
        try requireAdmission()
        return try await runtimeService.exportApplication(
            deviceID: deviceID,
            applicationID: applicationID,
            destination: destination,
            owner: owner
        )
    }

    func applicationIconAsset(
        deviceID: DeviceID,
        applicationID: String,
        revision: String,
        sha256: String
    ) async throws -> DaemonApplicationIconAsset {
        try requireAdmission()
        return try await applicationIconStore.asset(
            deviceID: deviceID,
            applicationID: applicationID,
            revision: revision,
            sha256: sha256
        )
    }

    func savedDeepLinks(applicationID: String) async throws -> SavedDeepLinkCollection {
        try requireAdmission()
        do {
            return try await resolvedDeepLinkStore().list(applicationID: applicationID)
        } catch {
            throw Self.publicError(error, operation: "list saved Deep Links")
        }
    }

    func saveDeepLink(
        applicationID: String,
        name: String,
        url: URL
    ) async throws -> SavedDeepLinkCollection {
        try requireAdmission()
        defer { deepLinksSignal.notify(applicationID) }
        do {
            let store = try resolvedDeepLinkStore()
            _ = try await store.save(applicationID: applicationID, url: url, name: name)
            return try await store.list(applicationID: applicationID)
        } catch {
            throw Self.publicError(error, operation: "save Deep Link")
        }
    }

    func deleteSavedDeepLink(
        applicationID: String,
        linkID: String
    ) async throws -> Bool {
        try requireAdmission()
        defer { deepLinksSignal.notify(applicationID) }
        do {
            return try await resolvedDeepLinkStore().delete(
                applicationID: applicationID,
                id: linkID
            )
        } catch {
            throw Self.publicError(error, operation: "delete saved Deep Link")
        }
    }

    func performApplicationOperation(
        deviceID: DeviceID,
        operation: DaemonApplicationOperation,
        owner: SessionOwnerRequest
    ) async throws -> ApplicationOperationReceipt {
        try requireAdmission()
        let runtimeService = runtimeService
        let perform: @Sendable () async throws -> ApplicationOperationReceipt = {
            try await runtimeService.performApplicationOperation(
                deviceID: deviceID,
                operation: operation,
                owner: owner
            )
        }
        guard let crashMonitor else { return try await perform() }
        // An app Trail ends itself never becomes a crash. A nil app is the selected one,
        // which only the Runtime resolves, so the whole device's exits are expected meanwhile.
        switch operation {
        case let .terminate(applicationID), let .reset(applicationID), let .clearData(applicationID):
            return try await crashMonitor.expectingExit(deviceID: deviceID, applicationID: applicationID, operation: perform)
        case let .uninstall(applicationID):
            return try await crashMonitor.expectingExit(deviceID: deviceID, applicationID: applicationID, operation: perform)
        case let .launch(applicationID, options) where options.relaunch:
            return try await crashMonitor.expectingExit(
                deviceID: deviceID,
                applicationID: applicationID,
                operation: perform
            )
        case .install:
            // Installing over an installed app ends it; which app is known only after.
            return try await crashMonitor.expectingExit(deviceID: deviceID, applicationID: nil, operation: perform)
        case let .activate(applicationID):
            return try await crashMonitor.guardAction(
                deviceID: deviceID,
                applicationID: await runtimeService.applicationScope(applicationID, deviceID: deviceID, owner: owner),
                reopensApplication: true,
                operation: perform
            )
        case .select, .launch, .openURL:
            return try await perform()
        }
    }

    /// Installed apps with their bundle path, so the crash watcher names a process by its app.
    /// Best effort: without it a crash still has its process name.
    private static func installedApplications(
        runtimeService: DaemonRuntimeService,
        deviceID: DeviceID
    ) async -> [InstalledApplication] {
        do {
            let owner = try SessionOwnerRequest(
                clientKind: .daemon,
                clientInstanceID: "traild-crash-capture",
                operation: "crash-capture.applications",
                correlationID: UUID().uuidString
            )
            return try await runtimeService.listApplications(deviceID: deviceID, owner: owner).applications
        } catch {
            crashLogger.debug(
                "Crash capture has no application list",
                ["device": .public(deviceID), "error": .error(error)]
            )
            return []
        }
    }

    /// Follows the devices: ownership kept without a Session goes when its device stops, and crash
    /// capture watches the started devices this daemon owns. A device someone else drives, or that
    /// nobody opened here, is never watched: watching opens a Session (the app list), and a Session
    /// takes the device.
    func startDeviceFollow() async {
        guard deviceFollow == nil, crashDeviceObservation == nil, phase == .accepting else { return }
        let observation = await runtimeService.openDeviceObservation()
        // Shutdown may have begun while the observation opened: it found nothing to stop.
        guard phase == .accepting, deviceFollow == nil, crashDeviceObservation == nil else {
            await observation.close()
            return
        }
        crashDeviceObservation = observation
        soundOutputFollow = Task { [weak self] in await self?.followSoundOutputs() }
        let soundOutputs = soundOutputs
        // A device another Trail drives plays where that Trail says.
        let audible = { @Sendable [runtimeService] (started: Set<DeviceID>) in
            started.filter { runtimeService.foreignHolder(of: $0) == nil }
        }
        let owned = runtimeService.ownedDevices()
        let runtimeService = runtimeService
        let crashMonitor = crashMonitor
        let cameraController = cameraController
        let microphoneSessions = microphoneSessions
        syncSessionCompanions(only: DaemonApplication.startedDevices(observation.initial))
        enum Change: Sendable {
            case devices(DeviceDiscoverySnapshot)
            case owned(Set<DeviceID>)
        }
        let (changes, continuation) = AsyncStream.makeStream(of: Change.self)
        let feeders = [
            Task {
                for await snapshot in observation.updates { continuation.yield(.devices(snapshot)) }
                continuation.finish()
            },
            Task {
                for await devices in owned { continuation.yield(.owned(devices)) }
                continuation.finish()
            },
        ]
        deviceFollow = Task { [weak self] in
            defer { feeders.forEach { $0.cancel() } }
            await crashMonitor?.startExpiry()
            var latest = observation.initial
            // Camera: a device that stops or boots again takes its live source with it.
            await cameraController.devicesObserved(latest)
            var started = DaemonApplication.startedDevices(latest)
            await soundOutputs.devicesObserved(started: audible(started))
            var ownedNow: Set<DeviceID> = []
            for await change in changes {
                guard !Task.isCancelled else { return }
                switch change {
                case let .devices(snapshot):
                    latest = snapshot
                    started = DaemonApplication.startedDevices(snapshot)
                    await cameraController.devicesObserved(snapshot)
                    await microphoneSessions.devicesObserved(snapshot)
                    await soundOutputs.devicesObserved(started: audible(started))
                    await self?.syncSessionCompanions(only: started)
                case let .owned(devices):
                    ownedNow = devices
                }
                // Also on an ownership change: a device taken while stopped (an open that failed)
                // yields no new snapshot, and would otherwise stay owned.
                await runtimeService.releaseOwnershipOfStoppedDevices(in: latest)
                await crashMonitor?.watch(only: started.intersection(ownedNow))
            }
        }
    }

    /// Keeps one passive companion runner task per started device whose namespace registered companions.
    private func syncSessionCompanions(only started: Set<DeviceID>) {
        guard phase == .accepting, !sessionCompanions.isEmpty else { return }
        for deviceID in started where sessionCompanionTasks[deviceID] == nil {
            guard let companions = sessionCompanions[deviceID.namespace], !companions.isEmpty else {
                continue
            }
            let runtimeService = self.runtimeService
            Self.companionLogger.debug(
                "Starting session generation companions",
                ["device": .public(deviceID), "count": .public(companions.count)]
            )
            sessionCompanionTasks[deviceID] = Task {
                await withTaskGroup(of: Void.self) { group in
                    for companion in companions {
                        group.addTask {
                            await companion.runCompanion(
                                generations: runtimeService.sessionGenerations(deviceID: deviceID)
                            )
                        }
                    }
                }
            }
        }
        for deviceID in Array(sessionCompanionTasks.keys) where !started.contains(deviceID) {
            Self.companionLogger.debug(
                "Stopping session generation companions",
                ["device": .public(deviceID)]
            )
            sessionCompanionTasks.removeValue(forKey: deviceID)?.cancel()
        }
    }

    private static func startedDevices(_ snapshot: DeviceDiscoverySnapshot) -> Set<DeviceID> {
        Set(snapshot.devices.filter { $0.observedState == .started }.map(\.deviceID))
    }

    func listCrashes(_ filter: DaemonCrashFilter) async throws -> [CrashReport] {
        try requireAdmission()
        guard let crashMonitor else { return [] }
        return await crashMonitor.reports(matching: filter)
    }

    /// The crash and its folder in the collection (a source's `file` is relative to it).
    func readCrash(_ reference: String, wait: Duration?) async throws -> (report: CrashReport, folder: URL) {
        try requireAdmission()
        guard let crashMonitor else {
            throw TrailError(code: .capabilityUnavailable, message: "Crash capture is not available on this host.")
        }
        let report = try await crashMonitor.report(reference, wait: wait)
        return (report, await crashMonitor.folder(report.id))
    }

    func exportCrash(_ reference: String, directory: String) async throws -> DaemonCrashStore.Export {
        try requireAdmission()
        guard let crashMonitor else {
            throw TrailError(code: .capabilityUnavailable, message: "Crash capture is not available on this host.")
        }
        return try await crashMonitor.export(reference, to: directory)
    }

    /// Every crash as it is created or changes, for the device observation stream; nil when no
    /// platform watches crashes on this host.
    func observeCrashes() async -> AsyncStream<CrashAssemblerChange>? {
        await crashMonitor?.observe()
    }

    func deleteCrashes(ids: [String]?, filter: DaemonCrashFilter) async throws -> [String] {
        try requireAdmission()
        guard let crashMonitor else { return [] }
        if let ids {
            return try await crashMonitor.delete(ids)
        }
        return try await crashMonitor.delete(matching: filter)
    }

    func setLocation(
        deviceID: DeviceID,
        coordinates: LocationCoordinates,
        place: LocationPlace?,
        owner: SessionOwnerRequest
    ) async throws -> LocationMutationResult {
        try requireAdmission()
        // A refused change may still have reached the device: tell the observers.
        defer { locationSignal.notify(deviceID) }
        // The last action wins: a running trip ends first (its lease would refuse the change).
        let epoch = beginLocationAction(deviceID)
        await endLocationTrip(deviceID: deviceID, clearingPath: true)
        let described: LocationPlace? = if let place { place } else { try await describedLocationPlace(at: coordinates) }
        // The reverse geocode can take seconds: a newer action may have taken over meanwhile.
        try ensureLocationAction(epoch, deviceID: deviceID)
        let result = try await runtimeService.setLocation(
            deviceID: deviceID,
            coordinates: coordinates,
            place: described,
            owner: owner
        )
        let remembered = try described ?? Self.coordinatePlace(coordinates)
        await rememberLocationPlace(remembered)
        return result
    }

    func clearLocation(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> LocationMutationResult {
        try requireAdmission()
        defer { locationSignal.notify(deviceID) }
        // "Stop simulating" and "Use real location" are one call: the trip ends first.
        _ = beginLocationAction(deviceID)
        await endLocationTrip(deviceID: deviceID, clearingPath: true)
        return try await runtimeService.clearLocation(deviceID: deviceID, owner: owner)
    }

    /// Places that match `query`, ranked by the geo service and biased to the device's position
    /// (the trip's last step, else the applied location) when `deviceID` is given.
    func searchLocationPlaces(
        query: String,
        deviceID: DeviceID?,
        limit: Int,
        owner: SessionOwnerRequest
    ) async throws -> [LocationPlace] {
        try requireAdmission()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "The search query must not be empty.",
                details: [.init(key: "field", value: "query")]
            )
        }
        let bias: LocationCoordinates? = if let deviceID {
            await locationSearchBias(deviceID: deviceID, owner: owner)
        } else {
            nil
        }
        do {
            return try await locationGeo.searchPlaces(trimmed, near: bias, limit: min(max(limit, 1), 10))
        } catch let error as LocationGeoError {
            throw Self.locationGeoFailure(error).error
        }
    }

    func currentLocation(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> LocationReadbackResult {
        try requireAdmission()
        return try await runtimeService.currentLocation(deviceID: deviceID, owner: owner)
    }

    func locationPlaces() async throws -> LocationPlacesSnapshot {
        try requireAdmission()
        return try await resolvedLocationPlacesStore().snapshot()
    }

    func upsertLocationPlace(_ place: SavedLocationPlace) async throws -> LocationPlacesSnapshot {
        try requireAdmission()
        defer { locationPlacesSignal.notify(0) }
        return try await resolvedLocationPlacesStore().upsert(place)
    }

    func deleteLocationPlace(id: UUID) async throws -> LocationPlacesSnapshot {
        try requireAdmission()
        defer { locationPlacesSignal.notify(0) }
        return try await resolvedLocationPlacesStore().removePlace(id: id)
    }

    /// Pins or unpins the stored place: only the pin changes, whatever copy a client holds.
    func setLocationPlacePinned(id: UUID, pinned: Bool) async throws -> LocationPlacesSnapshot {
        try requireAdmission()
        defer { locationPlacesSignal.notify(0) }
        do {
            return try await resolvedLocationPlacesStore().setPinned(id: id, pinned: pinned)
        } catch LocationPlacesError.invalidValue(field: "id", _) {
            throw TrailError(
                code: .invalidArgument,
                message: "No saved place has the ID \(id.uuidString).",
                details: [.init(key: "field", value: "id")]
            )
        }
    }

    /// Starts a trip to `destination`: traces the road from the simulated position (or from the
    /// running trip's position, which this replaces) and plays it in real time. One trip per
    /// device; the last action from any client wins. Publishes `routing` while the road is traced
    /// and `failed` (with a reason) when it cannot be; the device then stays where it is.
    func startLocationTrip(
        deviceID: DeviceID,
        destination: LocationTripDestination,
        mode: LocationTravelMode,
        owner: SessionOwnerRequest
    ) async throws -> LocationTripStatus {
        try requireAdmission()
        let epoch = beginLocationAction(deviceID)
        let existing = locationTrips[deviceID]
        let origin = try await locationTripOrigin(deviceID: deviceID, existing: existing, owner: owner)
        try ensureLocationAction(epoch, deviceID: deviceID)

        var knownDestination: LocationPlace?
        if case let .place(place) = destination { knownDestination = place }
        if let existing {
            await existing.beginRouting(destination: knownDestination, mode: mode, ownerID: owner.clientInstanceID)
        } else {
            locationTripStates.publish(
                LocationTripStatus(
                    phase: .routing,
                    ownerID: owner.clientInstanceID,
                    mode: mode,
                    destination: knownDestination
                ),
                for: deviceID
            )
        }

        let path: LocationTripPath
        do {
            path = try await LocationTripPlanner(geo: locationGeo).plan(from: origin, to: destination, mode: mode)
        } catch is CancellationError {
            // The caller went away: nothing is left routing.
            if isCurrentLocationAction(epoch, deviceID: deviceID) {
                await endLocationTrip(deviceID: deviceID, clearingPath: false)
            }
            throw CancellationError()
        } catch {
            try ensureLocationAction(epoch, deviceID: deviceID)
            let failure = Self.locationTripFailure(error)
            Self.locationLogger.debug(
                "Trip could not be planned",
                ["device": .public(deviceID), "error.type": .type(of: error)]
            )
            await publishLocationTripFailure(
                failure.reason,
                description: String(describing: error),
                deviceID: deviceID
            )
            throw failure.error
        }
        try ensureLocationAction(epoch, deviceID: deviceID)

        // The road goes out before the status that names its revision.
        let revision = (locationPathRevisions[deviceID] ?? 0) &+ 1
        locationPathRevisions[deviceID] = revision
        locationTripPathStates.publish(
            DaemonLocationTripPathState(
                pathRevision: revision,
                points: path.points,
                destination: path.destination
            ),
            for: deviceID
        )
        if let current = locationTrips.removeValue(forKey: deviceID) {
            await current.release()
        }
        try ensureLocationAction(epoch, deviceID: deviceID)

        // The first step takes the device's lease inside `open`. The open runs as a tracked task
        // that also settles its own supersession (closes the controller when the epoch moved), so
        // a teleport, clear or stop that arrives meanwhile awaits it (`awaitLocationTripOpen`)
        // and finds the lease free: the last action wins without a lease conflict.
        let runtimeService = runtimeService
        let states = locationTripStates
        let opening = Task { () async throws -> DaemonLocationTripController? in
            let opened = try await DaemonLocationTripController.open(
                runtimeService: runtimeService,
                deviceID: deviceID,
                owner: owner,
                path: path,
                pathRevision: revision,
                states: states
            )
            guard self.isCurrentLocationAction(epoch, deviceID: deviceID) else {
                // Another client acted while the first step was being applied: it wins.
                await opened.close()
                return nil
            }
            self.locationTrips[deviceID] = opened
            return opened
        }
        locationTripOpens[deviceID] = (epoch, opening)
        let controller: DaemonLocationTripController
        do {
            let opened = try await opening.value
            clearLocationTripOpen(epoch, deviceID: deviceID)
            guard let opened else { throw Self.locationSuperseded(deviceID) }
            controller = opened
        } catch let error as TrailError where error.details.contains(where: { $0.key == "reason" && $0.value == "location_superseded" }) {
            throw error
        } catch {
            clearLocationTripOpen(epoch, deviceID: deviceID)
            Self.locationLogger.debug(
                "Trip could not start on the device",
                ["device": .public(deviceID), "error.type": .type(of: error)]
            )
            guard isCurrentLocationAction(epoch, deviceID: deviceID) else {
                throw Self.locationSuperseded(deviceID)
            }
            if locationTripStates.latest(for: deviceID)?.phase == .routing {
                locationTripStates.publish(
                    LocationTripStatus(
                        phase: .failed,
                        mode: mode,
                        destination: path.destination,
                        failureReason: .device,
                        failureDescription: String(describing: error)
                    ),
                    for: deviceID
                )
            }
            locationTripPathStates.publish(.empty, for: deviceID)
            throw error
        }
        if let destination = path.destination {
            await rememberLocationPlace(destination)
        }
        return await controller.status()
    }

    /// Waits for the device's trip whose first step is being applied (it holds the lease until it
    /// settles), so the caller, which has already moved the epoch, finds the lease free.
    private func awaitLocationTripOpen(_ deviceID: DeviceID) async {
        guard let pending = locationTripOpens[deviceID] else { return }
        let result = await pending.task.result
        if case let .failure(error) = result {
            Self.locationLogger.debug(
                "Trip first step failed while another action replaced it",
                ["device": .public(deviceID), "error.type": .type(of: error)]
            )
        }
        clearLocationTripOpen(pending.epoch, deviceID: deviceID)
    }

    private func clearLocationTripOpen(_ epoch: UInt64, deviceID: DeviceID) {
        if locationTripOpens[deviceID]?.epoch == epoch {
            locationTripOpens.removeValue(forKey: deviceID)
        }
    }

    private func beginLocationAction(_ deviceID: DeviceID) -> UInt64 {
        let next = (locationTripEpochs[deviceID] ?? 0) &+ 1
        locationTripEpochs[deviceID] = next
        return next
    }

    /// Internal observation seam for deterministic tests: the device's latest location action.
    /// Deliberately unavailable outside this module.
    func locationActionEpochForTesting(_ deviceID: DeviceID) -> UInt64 {
        locationTripEpochs[deviceID] ?? 0
    }

    private func isCurrentLocationAction(_ epoch: UInt64, deviceID: DeviceID) -> Bool {
        locationTripEpochs[deviceID] == epoch
    }

    private func ensureLocationAction(_ epoch: UInt64, deviceID: DeviceID) throws {
        guard isCurrentLocationAction(epoch, deviceID: deviceID) else {
            throw Self.locationSuperseded(deviceID)
        }
    }

    private static func locationSuperseded(_ deviceID: DeviceID) -> TrailError {
        TrailError(
            code: .cancelled,
            message: "Another client changed the simulated location first.",
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "reason", value: "location_superseded"),
            ]
        )
    }

    /// Ends the device's trip where it is and releases its lease (also while its road is still
    /// being traced). `clearingPath` empties the road topic: a teleport or a clear leaves no trip
    /// to draw, while a stop keeps the road it stopped on.
    private func endLocationTrip(deviceID: DeviceID, clearingPath: Bool) async {
        await awaitLocationTripOpen(deviceID)
        if let controller = locationTrips.removeValue(forKey: deviceID) {
            await controller.close()
        } else if let latest = locationTripStates.latest(for: deviceID), latest.phase == .routing {
            locationTripStates.publish(
                LocationTripStatus(phase: .stopped, mode: latest.mode, destination: latest.destination),
                for: deviceID
            )
        }
        if clearingPath {
            locationTripPathStates.publish(.empty, for: deviceID)
        }
    }

    /// `failed` for a trip that could not be planned: through the controller that still holds the
    /// lease, else straight to the topic's source.
    private func publishLocationTripFailure(
        _ reason: LocationTripFailureReason,
        description: String?,
        deviceID: DeviceID
    ) async {
        if let controller = locationTrips[deviceID] {
            await controller.fail(reason, description: description)
            locationTrips.removeValue(forKey: deviceID)
        } else {
            let routing = locationTripStates.latest(for: deviceID)
            locationTripStates.publish(
                LocationTripStatus(
                    phase: .failed,
                    mode: routing?.mode,
                    destination: routing?.destination,
                    failureReason: reason,
                    failureDescription: description
                ),
                for: deviceID
            )
        }
    }

    /// Where a trip starts: the running trip's position (a new destination re-traces from where the
    /// device is), else the applied location. No position at all is `location_origin_unknown`.
    private func locationTripOrigin(
        deviceID: DeviceID,
        existing: DaemonLocationTripController?,
        owner: SessionOwnerRequest
    ) async throws -> LocationCoordinates {
        if let existing {
            let status = await existing.status()
            if status.phase == .playing || status.phase == .paused, let position = status.currentCoordinates {
                return position
            }
        }
        do {
            if let coordinates = try await currentLocation(deviceID: deviceID, owner: owner).state.coordinates {
                return coordinates
            }
        } catch let error as TrailError where error.code == .capabilityUnavailable {
            // The device reports no position and Trail applied none in this Session.
            Self.locationLogger.debug(
                "Trip origin unknown",
                ["device": .public(deviceID), "error.type": .type(of: error)]
            )
        }
        throw TrailError(
            code: .invalidArgument,
            message: "Set a location before starting a trip.",
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "reason", value: "location_origin_unknown"),
            ]
        )
    }

    private func locationSearchBias(deviceID: DeviceID, owner: SessionOwnerRequest) async -> LocationCoordinates? {
        if let position = locationTripStates.latest(for: deviceID)?.currentCoordinates {
            return position
        }
        do {
            return try await currentLocation(deviceID: deviceID, owner: owner).state.coordinates
        } catch {
            // No position to bias with (nothing applied, device busy): search without one.
            Self.locationLogger.debug(
                "Search runs without a position bias",
                ["device": .public(deviceID), "error.type": .type(of: error)]
            )
            return nil
        }
    }

    /// The resolver's description of a point a client teleported to without a name, so recents
    /// and the applied state are titled the same for every client. `nil` when it has none.
    private func describedLocationPlace(at coordinates: LocationCoordinates) async throws -> LocationPlace? {
        do {
            return try await locationGeo.describe(coordinates)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.locationLogger.debug(
                "Could not describe the teleport point; keeping its coordinates",
                ["error.type": .type(of: error)]
            )
            return nil
        }
    }

    /// A point with no name: its coordinates are the name (data, not localized text).
    private static func coordinatePlace(_ coordinates: LocationCoordinates) throws -> LocationPlace {
        try LocationPlace(
            name: String(format: "%.5f, %.5f", coordinates.latitude, coordinates.longitude),
            coordinates: coordinates
        )
    }

    /// Records the place as a recent; a places file that cannot be written never fails the teleport or trip.
    private func rememberLocationPlace(_ place: LocationPlace) async {
        do {
            _ = try await resolvedLocationPlacesStore().remember(place)
            locationPlacesSignal.notify(0)
        } catch {
            Self.locationLogger.debug(
                "Could not remember the place as a recent",
                ["error.type": .type(of: error)]
            )
        }
    }

    private static func locationGeoFailure(
        _ error: LocationGeoError
    ) -> (reason: LocationTripFailureReason, error: TrailError) {
        switch error {
        case .noRoute:
            (.noRoute, TrailError(
                code: .invalidArgument,
                message: "No road connects the simulated position to the destination.",
                details: [.init(key: "reason", value: "location_no_route")]
            ))
        case .placeNotFound:
            (.placeNotFound, TrailError(
                code: .invalidArgument,
                message: "The destination place was not found.",
                details: [.init(key: "reason", value: "location_place_not_found")]
            ))
        case .throttled:
            (.geoUnavailable, TrailError(
                code: .capabilityUnavailable,
                message: "The map service is throttling requests; try again in a moment.",
                retryable: true,
                details: [.init(key: "reason", value: "location_geo_throttled")]
            ))
        case .unavailable:
            (.geoUnavailable, TrailError(
                code: .capabilityUnavailable,
                message: "The map service is unavailable.",
                retryable: true,
                details: [.init(key: "reason", value: "location_geo_unavailable")]
            ))
        }
    }

    private static func locationTripFailure(
        _ error: any Error
    ) -> (reason: LocationTripFailureReason, error: TrailError) {
        if let geo = error as? LocationGeoError {
            return locationGeoFailure(geo)
        }
        if let trail = error as? TrailError {
            return (.geoUnavailable, trail)
        }
        return (.geoUnavailable, TrailError(
            code: .internal,
            message: "The daemon could not plan the trip.",
            causes: [.internal]
        ))
    }

    var captureStore: DaemonCaptureStore {
        DaemonCaptureStore(
            directory: TrailPaths(dataHome: productDataDirectory).captures,
            exportsDirectory: productDataDirectory.appendingPathComponent("capture-exports", isDirectory: true)
        )
    }

    /// Captures the device into the gallery: an image is taken and saved at once; a video starts
    /// recording until it is stopped. Its preview and the app's name and version are filled in
    /// after it returns.
    /// `applicationID`: the app the client says the Capture is of; else the focused one.
    func startCapture(
        deviceID: DeviceID,
        kind: DaemonCaptureKind,
        applicationID: String? = nil,
        deviceSound: Bool? = nil,
        owner: SessionOwnerRequest
    ) async throws -> DaemonCaptureStatus {
        try requireAdmission()
        defer { capturesSignal.notifyAll() }
        switch kind {
        case .image: return try await captureImage(deviceID: deviceID, applicationID: applicationID, owner: owner)
        case .video:
            return try await startVideo(
                deviceID: deviceID,
                applicationID: applicationID,
                deviceSound: deviceSound,
                owner: owner
            )
        }
    }

    private func newManifest(
        id: String,
        kind: DaemonCaptureKind,
        createdAt: Date,
        deviceID: DeviceID,
        foldable: Bool,
        applicationID: String?,
        screen: ScreenGeometry?
    ) async -> DaemonCaptureManifest {
        let known = await runtimeService.knownDevice(deviceID)
        let platform = deviceID.namespace.platform.rawValue
        let kindName = deviceID.namespace.environment.rawValue
        return DaemonCaptureManifest(
            formatVersion: DaemonCaptureFormat.current,
            writer: .current,
            id: id,
            kind: kind,
            title: nil,
            createdAt: createdAt,
            device: .init(
                id: deviceID.rawValue,
                platform: platform,
                kind: kindName,
                name: known?.name,
                os: known.map { Self.operatingSystem($0.runtime) },
                foldable: foldable,
                hardwareModel: known?.hardwareModel
            ),
            app: applicationID.map { .init(id: $0, name: nil, version: nil, build: nil) },
            screen: screen,
            image: nil,
            video: nil,
            fold: nil,
            view: nil,
            frame: nil,
            preview: nil
        )
    }

    /// The device's system as people read it: CoreSimulator's
    /// `com.apple.CoreSimulator.SimRuntime.iOS-27-2` becomes `iOS 27.2`; other names stay.
    static func operatingSystem(_ runtime: String) -> String {
        let prefix = "com.apple.CoreSimulator.SimRuntime."
        guard runtime.hasPrefix(prefix) else { return runtime }
        // `iOS-27-2-iPhone19-4`: the system, then its version up to the first non-number.
        let parts = runtime.dropFirst(prefix.count).split(separator: "-")
        guard let name = parts.first else { return runtime }
        let version = parts.dropFirst().prefix { $0.allSatisfy(\.isNumber) }
        return version.isEmpty ? String(name) : "\(name) \(version.joined(separator: "."))"
    }

    private func captureImage(
        deviceID: DeviceID,
        applicationID requested: String?,
        owner: SessionOwnerRequest
    ) async throws -> DaemonCaptureStatus {
        // The focused app is read beside the capture (it is what was in front when the shot was taken).
        async let focused = captureApplicationID(requested, deviceID: deviceID, owner: owner)
        let screen = try await runtimeService.captureScreenshot(deviceID: deviceID, owner: owner)
        let createdAt = Date()
        let foldable = screen.geometry.display?.isFoldable == true
        let applicationID = await focused
        let hinge = foldable ? await hingeAngle(deviceID: deviceID, owner: owner) : nil
        let frame = foldable ? nil : await captureFrame(deviceID: deviceID, owner: owner)
        let store = captureStore
        let (captureID, folder) = try store.makePackage(createdAt: createdAt)
        var manifest = await newManifest(
            id: captureID,
            kind: .image,
            createdAt: createdAt,
            deviceID: deviceID,
            foldable: foldable,
            applicationID: applicationID,
            screen: screen.geometry
        )
        manifest.image = .init(file: DaemonCaptureManifest.Image.filename)
        if foldable {
            manifest.fold = .init(hingeAngleDegrees: hinge)
            manifest.view = drawnViews[deviceID]
        }
        do {
            try screen.png.write(to: folder.appendingPathComponent(DaemonCaptureManifest.Image.filename), options: .atomic)
            if let frame { manifest.frame = try store.write(frame, captureID: captureID) }
            try store.write(manifest)
        } catch {
            Self.captureLogger.debug(
                "Image not saved; removing its package",
                ["capture": .id(captureID), "error.type": .type(of: error)]
            )
            removeFolder(folder)
            throw error
        }
        finishCapture(manifest, deviceID: deviceID, owner: owner)
        return DaemonCaptureStatus(manifest: manifest, phase: .ready, directory: folder)
    }

    private func startVideo(
        deviceID: DeviceID,
        applicationID requested: String?,
        deviceSound: Bool?,
        owner: SessionOwnerRequest
    ) async throws -> DaemonCaptureStatus {
        if let existing = videos[deviceID] {
            throw TrailError(
                code: .claimConflict,
                message: "A video is already being recorded on the selected device.",
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "captureId", value: existing.captureID),
                ]
            )
        }
        let geometry = try await runtimeService.getScreenInfo(deviceID: deviceID, owner: owner).geometry
        let foldable = geometry.display?.isFoldable == true
        let applicationID = if let requested { requested } else { await focusedApplicationID(deviceID: deviceID, owner: owner) }
        let frame = foldable ? nil : await captureFrame(deviceID: deviceID, owner: owner)
        let store = captureStore
        let createdAt = Date()
        let (captureID, folder) = try store.makePackage(createdAt: createdAt)
        do {
            var manifest = await newManifest(
                id: captureID,
                kind: .video,
                createdAt: createdAt,
                deviceID: deviceID,
                foldable: foldable,
                applicationID: applicationID,
                screen: geometry
            )
            if let frame { manifest.frame = try store.write(frame, captureID: captureID) }
            let controller = try await DaemonVideoCaptureController.open(
                runtimeService: runtimeService,
                store: store,
                owner: owner,
                deviceID: deviceID,
                manifest: manifest,
                // One rule for every surface: the per-recording override, else the setting.
                sound: await captureSettings.effectiveSound(override: deviceSound)
            )
            videos[deviceID] = controller
            watchUnexpectedTermination(controller, deviceID: deviceID)
            await recordScreenReaderSpeech(controller, deviceID: deviceID)
            let status = await controller.status()
            fillApplication(status.manifest, deviceID: deviceID, owner: owner, video: controller)
            return status
        } catch {
            Self.captureLogger.debug(
                "Video not started; removing its package",
                ["capture": .id(captureID), "error.type": .type(of: error)]
            )
            removeFolder(folder)
            throw error
        }
    }

    /// Every video keeps what the device's screen reader says on its timeline, whenever the reader
    /// is on: the follower reads the reader's journal only on its signals, and a reader that is off
    /// says nothing.
    private func recordScreenReaderSpeech(_ controller: DaemonVideoCaptureController, deviceID: DeviceID) async {
        let batches = await screenReaderSpeechFollower.utterances(deviceID: deviceID)
        await controller.recordSpeech(batches) { [weak self] mark in
            guard let self else { throw CancellationError() }
            return try await self.screenReaderSpeech(
                deviceID: deviceID,
                since: mark,
                owner: try ObservationTopicRegistry.screenReaderObserverOwner(operation: "tools.screenReader.speech.read")
            )
        }
    }

    private func removeFolder(_ folder: URL) {
        do {
            try FileManager.default.removeItem(at: folder)
        } catch {
            Self.captureLogger.debug(
                "Unfinished Capture package left",
                ["capture.package": .private(folder.lastPathComponent), "error.type": .type(of: error)]
            )
        }
    }

    /// Stops the video `captureID`; one already stopped, or that ended before anybody stopped it, is returned as
    /// it is: its phase and `interruptions` say what happened.
    func stopCapture(captureID: String) async throws -> DaemonCaptureStatus {
        try requireAdmission()
        defer { capturesSignal.notifyAll() }
        videoWatchers.removeValue(forKey: captureID)?.cancel()
        if let (deviceID, controller) = videos.first(where: { $0.value.captureID == captureID }) {
            videos.removeValue(forKey: deviceID)
            let status = await controller.stop()
            drawPreview(status.manifest)
            return status
        }
        return try captureStatus(captureID)
    }

    /// Follows the video through every Session it needs: it goes on in the next one where it can, and is
    /// interrupted where it cannot.
    private func watchUnexpectedTermination(_ controller: DaemonVideoCaptureController, deviceID: DeviceID) {
        let captureID = controller.captureID
        videoWatchers[captureID] = Task { [weak self] in
            while !Task.isCancelled, let termination = await controller.termination() {
                if await controller.resume(after: termination) {
                    await self?.videoChanged()
                    continue
                }
                await self?.handleUnexpectedVideoTermination(
                    deviceID: deviceID,
                    captureID: captureID,
                    controller: controller
                )
                return
            }
        }
    }

    /// Clients see what a video still recording lost as soon as it goes on.
    private func videoChanged() {
        capturesSignal.notifyAll()
    }

    private func handleUnexpectedVideoTermination(
        deviceID: DeviceID,
        captureID: String,
        controller: DaemonVideoCaptureController
    ) async {
        videoWatchers.removeValue(forKey: captureID)
        guard videos[deviceID] === controller else { return }
        videos.removeValue(forKey: deviceID)
        let status = await controller.stop(interrupted: true)
        if !(status.manifest.video?.segments.isEmpty ?? true) {
            drawPreview(status.manifest)
        }
        capturesSignal.notifyAll()
    }

    /// Keeps a client's last 3D view of the device for its next image, and puts the views on
    /// the timeline of a video recording on it.
    func appendCaptureViews(deviceID: DeviceID, views: [DaemonTimedCaptureView]) async throws -> Int {
        try requireAdmission()
        guard let last = views.min(by: { $0.ageNanoseconds < $1.ageNanoseconds }) else { return 0 }
        drawnViews[deviceID] = last.view
        if let controller = videos[deviceID] {
            _ = await controller.append(views)
        }
        return views.count
    }

    /// One Capture: from the gallery by id, or a package anywhere on this host by path (a package
    /// in the gallery reads as the gallery's, recording or not).
    func readCapture(_ reference: DaemonCaptureReference) async throws -> DaemonCaptureStatus {
        try requireAdmission()
        let status = try captureStatus(reference)
        if let controller = videos.values.first(where: { $0.captureID == status.manifest.id }),
           status.directory.standardizedFileURL == captureStore.folder(status.manifest.id).standardizedFileURL {
            return await controller.status()
        }
        return captureExports.includingExports(status)
    }

    /// Copies a package into the gallery, keeping its id; one the gallery already holds is not
    /// copied (`imported` false).
    func importCapture(path: URL) async throws -> (status: DaemonCaptureStatus, imported: Bool) {
        defer { capturesSignal.notifyAll() }
        try requireAdmission()
        let source = try captureStatus(.path(path))
        let store = captureStore
        let id = source.manifest.id
        if let existing = try store.manifest(id) {
            return (DaemonCaptureStatus(resting: existing, directory: store.folder(id)), false)
        }
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source.directory, to: store.folder(id))
        return (DaemonCaptureStatus(resting: source.manifest, directory: store.folder(id)), true)
    }

    /// Exports a Capture beside the gallery (never into its package), named after it: an image as
    /// PNG, a video as MP4.
    func exportCapture(
        _ reference: DaemonCaptureReference,
        options: DaemonCaptureExportOptions,
        exportID: String? = nil
    ) async throws -> DaemonCaptureExport {
        try requireAdmission()
        let status = try captureStatus(reference)
        let manifest = status.manifest
        let captureID = manifest.id
        if videos.values.contains(where: { $0.captureID == captureID }) {
            throw TrailError(
                code: .invalidArgument,
                message: "The video is still recording; stop it before exporting.",
                details: [.init(key: "captureId", value: captureID)]
            )
        }
        try Task.checkCancellation()
        let job = try captureExports.begin(status, exportID: exportID)
        // The daemon owns an admitted render. Losing the HTTP response never cancels it.
        let task = Task<DaemonCaptureExport, any Error> {
            defer { self.captureExportTasks[job.folder] = nil }
            var result: DaemonCaptureExport
            do {
                try Task.checkCancellation()
                let timeMap: VideoTimeMap? = if let video = manifest.video, options.pauses != .keep {
                    DaemonStillStretches.timeMap(
                        video, stretches: await self.stillStretches(status), handling: options.pauses
                    )
                } else {
                    nil
                }
                try Task.checkCancellation()
                result = try await Self.renderCapture(status, options: options, timeMap: timeMap, job: job)
                try Task.checkCancellation()
                result.exportID = job.exportID
            } catch {
                do {
                    try self.captureExports.finish(
                        job, result: nil, interrupted: Task.isCancelled || error is CancellationError
                    )
                } catch {
                    Self.captureLogger.debug(
                        "Export failure could not be recorded", ["capture": .id(captureID), "error.type": .type(of: error)]
                    )
                }
                throw error
            }
            try self.captureExports.finish(job, result: result)
            return result
        }
        captureExportTasks[job.folder] = task
        return try await task.value
    }

    private static func renderCapture(
        _ status: DaemonCaptureStatus,
        options: DaemonCaptureExportOptions,
        timeMap: VideoTimeMap?,
        job: DaemonCaptureExportJob
    ) async throws -> DaemonCaptureExport {
        let manifest = status.manifest
        let captureID = manifest.id
        let file = job.folder
            .appendingPathComponent("\(manifest.displayName).\(manifest.kind == .image ? "png" : "mp4")")
        if manifest.kind == .video, !options.framed {
            guard let video = manifest.video else {
                throw TrailError(code: .invalidArgument, message: "The video has no recorded frames to export.")
            }
            // What the screen reader said, drawn and as a subtitle track, when the export asks for it.
            let captions = options.captions ? video.captions ?? [] : []
            let export = try await DaemonVideoPlainExporter.export(
                captureID: captureID,
                video: video,
                directory: status.directory,
                codec: options.codec,
                rotateByHeldOrientation: manifest.device.platform == "ios" && manifest.device.kind == "physical",
                captions: DaemonVideoCaptions.media(captions),
                timeMap: timeMap,
                to: file,
                progress: job.report
            )
            return DaemonCaptureExport(
                captureID: captureID,
                kind: .video,
                file: export.file,
                width: export.width,
                height: export.height,
                byteCount: export.byteCount,
                codec: export.codec,
                durationNanoseconds: export.durationNanoseconds,
                frames: export.frames,
                captions: !captions.isEmpty
            )
        }
        #if canImport(TrailMedia)
        return try await DaemonCaptureMedia.export(
            manifest, folder: status.directory, options: options, timeMap: timeMap, to: file, progress: job.report
        )
        #else
        throw TrailError(code: .capabilityUnavailable, message: "Framed exports need macOS.")
        #endif
    }

    /// Deletes Captures, their packages and exports; a video still recording is stopped first.
    func deleteCaptures(_ captureIDs: [String]) async throws -> [String] {
        defer { capturesSignal.notifyAll() }
        try requireAdmission()
        let store = captureStore
        var deleted: [String] = []
        for captureID in captureIDs {
            videoWatchers.removeValue(forKey: captureID)?.cancel()
            if let (deviceID, controller) = videos.first(where: { $0.value.captureID == captureID }) {
                videos.removeValue(forKey: deviceID)
                _ = await controller.stop()
            }
            guard !captureExports.isExporting(captureID) else {
                Self.captureLogger.debug("Capture still exporting", ["capture": .id(captureID)])
                continue
            }
            do {
                try store.delete(captureID)
                deleted.append(captureID)
            } catch {
                Self.captureLogger.debug(
                    "Capture not deleted",
                    ["capture": .id(captureID), "error.type": .type(of: error)]
                )
            }
        }
        return deleted
    }

    /// Every Capture in the gallery, newest first, optionally one device's or one kind.
    func listCaptures(deviceID: DeviceID?, kind: DaemonCaptureKind?) async throws -> [DaemonCaptureStatus] {
        try requireAdmission()
        var active: [String: DaemonCaptureStatus] = [:]
        for controller in videos.values {
            let status = await controller.status()
            active[status.manifest.id] = status
        }
        let store = captureStore
        let statuses = store.manifests()
            .map { active[$0.id] ?? DaemonCaptureStatus(resting: $0, directory: store.folder($0.id)) }
        readMissingStillStretches(statuses)
        return statuses
            .filter {
                (deviceID == nil || $0.manifest.device.id == deviceID?.rawValue) && (kind == nil || $0.manifest.kind == kind)
            }
            .map { captureExports.includingExports($0) }
    }

    private func captureStatus(_ reference: DaemonCaptureReference) throws -> DaemonCaptureStatus {
        switch reference {
        case let .id(captureID):
            return try captureStatus(captureID)
        case let .path(path):
            let package = path.standardizedFileURL
            let gallery = captureStore.directory.standardizedFileURL
            if package.pathExtension == DaemonCaptureFormat.packageExtension,
               package.deletingLastPathComponent() == gallery {
                return try captureStatus(package.deletingPathExtension().lastPathComponent)
            }
            var isDirectory: ObjCBool = false
            guard package.pathExtension == DaemonCaptureFormat.packageExtension,
                  FileManager.default.fileExists(atPath: package.path, isDirectory: &isDirectory),
                  isDirectory.boolValue
            else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Not a .trailcapture package.",
                    details: [.init(key: "path", value: package.path)]
                )
            }
            return DaemonCaptureStatus(resting: try DaemonCaptureStore.read(package), directory: package)
        }
    }

    private func captureStatus(_ captureID: String) throws -> DaemonCaptureStatus {
        let store = captureStore
        guard let manifest = try store.manifest(captureID) else {
            throw TrailError(
                code: .invalidArgument,
                message: "The Capture does not exist.",
                details: [.init(key: "captureId", value: captureID)]
            )
        }
        return DaemonCaptureStatus(resting: manifest, directory: store.folder(captureID))
    }

    /// After an image returns: the app's name and version, then its preview.
    private func finishCapture(_ manifest: DaemonCaptureManifest, deviceID: DeviceID, owner: SessionOwnerRequest) {
        Task {
            let application = await self.describeApplication(manifest.app, deviceID: deviceID, owner: owner)
            let current = self.updateCapture(manifest.id) { $0.app = application ?? $0.app }
            self.drawPreview(current ?? manifest)
        }
    }

    /// While a video records: its app's name and version, kept for the manifest it will write.
    private func fillApplication(
        _ manifest: DaemonCaptureManifest,
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        video: DaemonVideoCaptureController
    ) {
        Task {
            guard let application = await self.describeApplication(manifest.app, deviceID: deviceID, owner: owner) else { return }
            await video.update { $0.app = application }
            self.updateCapture(manifest.id) { $0.app = application }
        }
    }

    /// Rewrites a Capture's manifest at rest with `change`; the manifest as written.
    @discardableResult
    func updateCapture(_ captureID: String, _ change: (inout DaemonCaptureManifest) -> Void) -> DaemonCaptureManifest? {
        let store = captureStore
        do {
            guard var manifest = try store.manifest(captureID) else { return nil }
            change(&manifest)
            try store.write(manifest)
            capturesSignal.notifyAll()
            return manifest
        } catch {
            Self.captureLogger.debug(
                "Capture manifest not updated",
                ["capture": .id(captureID), "error.type": .type(of: error)]
            )
            return nil
        }
    }

    /// The app's name, and its version when its bundle says, as the device lists it.
    private func describeApplication(
        _ application: DaemonCaptureManifest.Application?,
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async -> DaemonCaptureManifest.Application? {
        guard let application else { return nil }
        let installed: InstalledApplication?
        do {
            installed = try await runtimeService.listApplications(deviceID: deviceID, owner: owner)
                .applications.first { $0.applicationID == application.id }
        } catch {
            Self.captureLogger.debug(
                "Capture keeps no application name",
                ["device": .public(deviceID), "error.type": .type(of: error)]
            )
            return nil
        }
        guard let installed else { return nil }
        let info = installed.bundlePath.flatMap { NSDictionary(contentsOf: URL(fileURLWithPath: $0).appendingPathComponent("Info.plist")) }
        return .init(
            id: application.id,
            name: installed.name,
            version: info?["CFBundleShortVersionString"] as? String,
            build: info?["CFBundleVersion"] as? String
        )
    }

    /// Draws the Capture's preview and thumbnail after it returns and keeps them in its manifest.
    private func drawPreview(_ manifest: DaemonCaptureManifest) {
        #if canImport(TrailMedia)
        let folder = captureStore.folder(manifest.id)
        Task { await self.redrawPreview(manifest, folder: folder) }
        #endif
    }

    #if canImport(TrailMedia)
    /// The preview, its thumbnail and, for a video, the card Quick Look shows.
    private func redrawPreview(_ manifest: DaemonCaptureManifest, folder: URL) async {
        guard let preview = await DaemonCaptureMedia.drawPreview(manifest, folder: folder) else { return }
        updateCapture(manifest.id) { $0.preview = preview }
    }
    #endif

    /// Draws again, one at a time, the previews an older daemon drew: a new look reaches every
    /// Capture already in the gallery. Videos still recording are left alone.
    func refreshStalePreviews() async {
        #if canImport(TrailMedia)
        let store = captureStore
        let recording = Set(videos.values.map(\.captureID))
        for manifest in store.manifests() where !recording.contains(manifest.id)
            && (manifest.preview?.revision ?? 0) < DaemonCaptureFormat.previewRevision
            && (manifest.kind == .image || manifest.video?.endedAt != nil) {
            await redrawPreview(manifest, folder: store.folder(manifest.id))
        }
        #endif
    }

    /// The app a capture names: the one the caller passed, else the one in front.
    private func captureApplicationID(_ requested: String?, deviceID: DeviceID, owner: SessionOwnerRequest) async -> String? {
        if let requested { return requested }
        return await focusedApplicationID(deviceID: deviceID, owner: owner)
    }

    /// The application focused on screen, when the device can tell at once.
    private func focusedApplicationID(deviceID: DeviceID, owner: SessionOwnerRequest) async -> String? {
        do {
            let context = try await runtimeService.applicationContext(deviceID: deviceID, owner: owner)
            return context.snapshot.visibleApplicationIDs.first ?? context.snapshot.selectedApplicationID
        } catch {
            Self.captureLogger.debug(
                "Capture keeps no application",
                ["device": .public(deviceID), "error.type": .type(of: error)]
            )
            return nil
        }
    }

    private func hingeAngle(deviceID: DeviceID, owner: SessionOwnerRequest) async -> Double? {
        do {
            return try await runtimeService.getDeviceFold(deviceID: deviceID, owner: owner).state.hingeAngleDegrees
        } catch {
            Self.captureLogger.debug(
                "Capture keeps no hinge reading",
                ["device": .public(deviceID), "error.type": .type(of: error)]
            )
            return nil
        }
    }

    /// The device's frame artwork as resolved now, with its images, to keep with a Capture.
    private func captureFrame(deviceID: DeviceID, owner: SessionOwnerRequest) async -> DaemonCaptureFrameArt? {
        do {
            let resolution = try await runtimeService.resolveDeviceFrame(
                deviceID: deviceID,
                owner: owner,
                cache: deviceFrameStore
            )
            let manifest = resolution.manifest
            var layers: [DaemonCaptureFrameArt.Layer] = []
            for layer in manifest.layers {
                let asset = try await deviceFrameStore.readAsset(
                    deviceID: deviceID,
                    revision: manifest.revision,
                    sha256: layer.sha256
                )
                layers.append(.init(
                    role: layer.role,
                    maskPolarity: layer.maskPolarity,
                    sourceRect: layer.sourceRect,
                    destinationRect: layer.destinationRect,
                    png: asset.data
                ))
            }
            return DaemonCaptureFrameArt(
                frameSize: manifest.frameSize,
                displayRect: manifest.displayRect,
                cornerRadii: manifest.cornerRadii,
                contentRotation: manifest.screenGeometry.display?.contentRotation ?? 0,
                layers: layers
            )
        } catch {
            Self.captureLogger.debug(
                "Capture keeps no device frame",
                ["device": .public(deviceID), "error.type": .type(of: error)]
            )
            return nil
        }
    }

    private static let captureLogger = TrailLogger(.daemon, "captures")

    func locationTrip(deviceID: DeviceID) async throws -> LocationTripStatus {
        try requireAdmission()
        guard let controller = locationTrips[deviceID] else {
            // Same source as the `locationTrip` topic: the last status the trip player
            // published (a start that failed leaves no controller but does leave `failed` here).
            return locationTripStates.latest(for: deviceID) ?? LocationTripStatus(phase: .idle)
        }
        let status = await controller.status()
        if status.phase == .completed || status.phase == .failed || status.phase == .stopped {
            await controller.close()
            locationTrips.removeValue(forKey: deviceID)
        }
        return status
    }

    func controlLocationTrip(
        deviceID: DeviceID,
        control: DaemonLocationTripControl
    ) async throws -> LocationTripStatus {
        try requireAdmission()
        if case .stop = control {
            // Ends a trip still being planned too: its planner finds the count moved and stops.
            _ = beginLocationAction(deviceID)
            await awaitLocationTripOpen(deviceID)
        }
        guard let controller = locationTrips[deviceID] else {
            if case .stop = control, let latest = locationTripStates.latest(for: deviceID), latest.phase == .routing {
                let stopped = LocationTripStatus(
                    phase: .stopped,
                    mode: latest.mode,
                    destination: latest.destination
                )
                locationTripStates.publish(stopped, for: deviceID)
                return stopped
            }
            throw TrailError(
                code: .invalidArgument,
                message: "Location trip is not active for the selected device.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        if case .stop = control {
            // Stop on a trip that already ended is a no-op: report where it stands and reap it.
            let current = await controller.status()
            if current.phase == .completed || current.phase == .failed || current.phase == .stopped {
                await controller.close()
                locationTrips.removeValue(forKey: deviceID)
                return current
            }
        }
        let status = try await controller.control(control)
        if status.phase == .completed || status.phase == .failed || status.phase == .stopped {
            locationTrips.removeValue(forKey: deviceID)
        }
        return status
    }

    func listAppPermissions(
        deviceID: DeviceID,
        bundleID: String,
        owner: SessionOwnerRequest
    ) async throws -> AppPermissionsResult {
        try requireAdmission()
        return try await runtimeService.listAppPermissions(
            deviceID: deviceID,
            bundleID: bundleID,
            owner: owner
        )
    }

    /// How often the `permissions` topic re-reads without a signal, per the device's provider.
    func permissionsSafetyInterval(deviceID: DeviceID) -> Duration {
        runtimeService.permissionsSafetyInterval(deviceID: deviceID)
    }

    /// The platform's permission change signal for one application (see
    /// `DaemonRuntimeService.observePermissionChanges`); the lease ends with the stream.
    func observePermissionChanges(
        deviceID: DeviceID,
        bundleID: String,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try requireAdmission()
        return try await runtimeService.observePermissionChanges(
            deviceID: deviceID,
            bundleID: bundleID,
            owner: owner
        )
    }

    /// The App Data topics' signal for one application: the files of its data folder (iOS
    /// Simulator, FSEvents) and the device's application inventory. An install, update or removal
    /// also ends the stream: the iOS container moves on a reinstall, so the observation opens the
    /// watcher again on the new one. On the Android Emulator the files are `inotifyd` run as the
    /// app; its stream ends when a source folder comes or goes, and so does this one.
    func observeAppDataChanges(
        deviceID: DeviceID,
        applicationID: String,
        sourceID: String? = nil,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try requireAdmission()
        let inventory = try await runtimeService.observeApplicationInventoryChanges(deviceID: deviceID, owner: owner)
        let files: AsyncStream<Void>
        do {
            files = try await runtimeService.observeAppDataChanges(
                deviceID: deviceID,
                applicationID: applicationID,
                sourceID: sourceID,
                owner: owner
            )
        } catch {
            Self.observationLogger.debug(
                "App Data file signal unavailable; inventory and safety read only",
                ["deviceId": .id(deviceID.rawValue), "error.type": .type(of: error)]
            )
            files = AsyncStream { _ in }
        }
        let (merged, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let relays = [
            Task {
                for await _ in files { continuation.yield() }
                // The file signal ended (Android: a source folder came or went, so the folders to
                // watch changed): end the merge too, so the observation opens both again.
                continuation.finish()
            },
            Task {
                for await _ in inventory {
                    continuation.yield()
                    continuation.finish()
                    return
                }
                continuation.finish()
            },
        ]
        continuation.onTermination = { @Sendable _ in
            for relay in relays { relay.cancel() }
        }
        return merged
    }

    func setAppPermission(
        deviceID: DeviceID,
        bundleID: String,
        kind: PermissionKind,
        status: PermissionStatus,
        owner: SessionOwnerRequest
    ) async throws -> PermissionMutationResult {
        try requireAdmission()
        let runtimeService = runtimeService
        let perform: @Sendable () async throws -> PermissionMutationResult = {
            try await runtimeService.setAppPermission(
                deviceID: deviceID,
                bundleID: bundleID,
                kind: kind,
                status: status,
                owner: owner
            )
        }
        // `simctl privacy` ends the app it changes that exit is Trail's, not a crash.
        guard let crashMonitor else { return try await perform() }
        return try await crashMonitor.expectingExit(deviceID: deviceID, applicationID: bundleID, operation: perform)
    }

    func resetAppPermissions(
        deviceID: DeviceID,
        bundleID: String,
        owner: SessionOwnerRequest
    ) async throws -> PermissionMutationResult {
        try requireAdmission()
        let runtimeService = runtimeService
        let perform: @Sendable () async throws -> PermissionMutationResult = {
            try await runtimeService.resetAppPermissions(deviceID: deviceID, bundleID: bundleID, owner: owner)
        }
        guard let crashMonitor else { return try await perform() }
        return try await crashMonitor.expectingExit(deviceID: deviceID, applicationID: bundleID, operation: perform)
    }

    func detectBiometricPrompt(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> BiometricPromptResult {
        try requireAdmission()
        return try await runtimeService.detectBiometricPrompt(deviceID: deviceID, owner: owner)
    }

    func regionalSettings(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> RegionalSettingsResult {
        try requireAdmission()
        return try await runtimeService.regionalSettings(deviceID: deviceID, owner: owner)
    }

    func previewRegionalChanges(
        _ changes: RegionalChanges,
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> RegionalPreviewResult {
        try requireAdmission()
        return try await runtimeService.previewRegionalChanges(changes, deviceID: deviceID, owner: owner)
    }

    func applyRegionalChanges(
        _ changes: RegionalChanges,
        relaunchArguments: [String],
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> RegionalMutationResult {
        try requireAdmission()
        // Also on a failure: a partial apply still moved the device, and an unchanged re-read is dropped.
        defer { regionalSignal.notify(deviceID) }
        return try await runtimeService.applyRegionalChanges(
            changes,
            relaunchArguments: relaunchArguments,
            deviceID: deviceID,
            owner: owner
        )
    }

    func getBiometricEnrollment(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> BiometricEnrollmentResult {
        try requireAdmission()
        return try await runtimeService.getBiometricEnrollment(deviceID: deviceID, owner: owner)
    }

    /// "The biometric enrollment may have changed": Trail's own changes, the platform's
    /// enrollment signal where it has one, and on the Android Emulator (enrolled from Settings)
    /// the screen change signal, whose lease `owner` lives with the stream. A source that cannot
    /// open is left out (logged); the topic's safety interval covers it.
    func observeBiometricEnrollmentChanges(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async -> AsyncStream<Void> {
        var streams = [biometricEnrollmentSignal.changes(for: deviceID)]
        do {
            streams.append(try await runtimeService.biometricEnrollmentChanges(deviceID: deviceID))
        } catch {
            Self.observationLogger.debug(
                "Biometric enrollment platform signal unavailable",
                ["deviceId": .id(deviceID.rawValue), "error.type": .type(of: error)]
            )
        }
        if deviceID.namespace == .androidEmulator {
            do {
                streams.append(try await observeScreenContentChanges(deviceID: deviceID, owner: owner))
            } catch {
                Self.observationLogger.debug(
                    "Biometric enrollment screen signal unavailable",
                    ["deviceId": .id(deviceID.rawValue), "error.type": .type(of: error)]
                )
            }
        }
        return ChangeSignals.merged(streams)
    }

    func setBiometricEnrollment(
        deviceID: DeviceID,
        enrolled: Bool,
        owner: SessionOwnerRequest
    ) async throws -> BiometricEnrollmentResult {
        try requireAdmission()
        defer { biometricEnrollmentSignal.notify(deviceID) }
        return try await runtimeService.setBiometricEnrollment(
            deviceID: deviceID,
            enrolled: enrolled,
            owner: owner
        )
    }

    func respondToBiometricPrompt(
        deviceID: DeviceID,
        outcome: BiometricMatchOutcome,
        owner: SessionOwnerRequest
    ) async throws -> BiometricMatchResult {
        try requireAdmission()
        return try await runtimeService.respondToBiometricPrompt(
            deviceID: deviceID,
            outcome: outcome,
            owner: owner
        )
    }

    func readClipboard(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> ClipboardReadResult {
        try requireAdmission()
        return try await runtimeService.readClipboard(deviceID: deviceID, owner: owner)
    }

    func writeClipboard(
        deviceID: DeviceID,
        text: String,
        owner: SessionOwnerRequest
    ) async throws -> ClipboardWriteResult {
        try requireAdmission()
        return try await runtimeService.writeClipboard(
            deviceID: deviceID,
            text: text,
            owner: owner
        )
    }

    func screenReaderState(
        deviceID: DeviceID,
        enabled: Bool?,
        speechRate: Double? = nil,
        captionPanel: Bool? = nil,
        owner: SessionOwnerRequest
    ) async throws -> ScreenReaderStateResult {
        try requireAdmission()
        let changes = [enabled != nil, speechRate != nil, captionPanel != nil].filter { $0 }.count
        if changes > 1 {
            throw TrailError(
                code: .invalidArgument,
                message: "Turn the screen reader on or off, set its speech rate or its caption panel: one change per request.",
                details: [.init(key: "field", value: captionPanel != nil ? "captionPanel" : "speechRate")]
            )
        }
        // A refused or unconfirmed change may still have moved the reader: tell the observers.
        defer { if changes > 0 { screenReaderSignal.notify(deviceID) } }
        return try await runtimeService.screenReaderState(
            deviceID: deviceID,
            enabled: enabled,
            speechRate: speechRate,
            captionPanel: captionPanel,
            owner: owner
        )
    }

    func screenReaderCommand(
        deviceID: DeviceID,
        command: ScreenReaderCommand?,
        moveTo: ScreenReaderCursorTarget?,
        owner: SessionOwnerRequest
    ) async throws -> ScreenReaderCommandResult {
        try requireAdmission()
        // A failed command may still have moved the cursor: tell the observers.
        defer { screenReaderSignal.notify(deviceID) }
        return try await runtimeService.screenReaderCommand(
            deviceID: deviceID,
            command: command,
            moveTo: moveTo,
            owner: owner
        )
    }

    func screenReaderRead(
        deviceID: DeviceID,
        read: String,
        since: ScreenReaderSpeechMark?,
        owner: SessionOwnerRequest
    ) async throws -> DaemonRuntimeService.ScreenReaderReadResult {
        try requireAdmission()
        return try await runtimeService.screenReaderRead(deviceID: deviceID, read: read, since: since, owner: owner)
    }

    /// The reader's speech after `since`, as `screenReaderRead(read: "speech")` gives it.
    func screenReaderSpeech(
        deviceID: DeviceID,
        since: ScreenReaderSpeechMark?,
        owner: SessionOwnerRequest
    ) async throws -> ScreenReaderSpeechResult {
        let result = try await screenReaderRead(deviceID: deviceID, read: "speech", since: since, owner: owner)
        guard case let .speech(speech) = result else {
            throw TrailError(code: .internal, message: "A speech read answered another read.")
        }
        return speech
    }

    func samplePerformance(
        deviceID: DeviceID,
        request: PerformanceSampleRequest,
        owner: SessionOwnerRequest
    ) async throws -> PerformanceSample {
        try requireAdmission()
        return try await runtimeService.samplePerformance(
            deviceID: deviceID,
            request: request,
            owner: owner
        )
    }

    func captureAccessibilityTree(
        deviceID: DeviceID,
        options: AccessibilityTreeOptions = .standard,
        owner: SessionOwnerRequest
    ) async throws -> AccessibilityTreeResult {
        try requireAdmission()
        return try await runtimeService.captureAccessibilityTree(
            deviceID: deviceID,
            options: options,
            owner: owner
        )
    }

    func accessibilityHitTest(
        deviceID: DeviceID,
        point: NormalizedPoint,
        owner: SessionOwnerRequest
    ) async throws -> AccessibilityHitTestResult {
        try requireAdmission()
        return try await runtimeService.accessibilityHitTest(
            deviceID: deviceID,
            point: point,
            owner: owner
        )
    }

    /// What tells the `accessibilitySettings` topic to read again: a change made through the
    /// daemon, and the platform's own signal when it has one (iOS Simulator: its preference
    /// files; Android Emulator: the Runner's settings push). A platform without one
    /// is read on the topic's safety interval alone.
    func observeAccessibilitySettingChanges(deviceID: DeviceID) async -> AsyncStream<Void> {
        var streams = [accessibilitySettingsSignal.changes(for: deviceID)]
        do {
            streams.append(try await runtimeService.accessibilitySettingsChanges(deviceID: deviceID))
        } catch {
            Self.observationLogger.debug(
                "Accessibility settings platform signal unavailable; daemon changes and safety interval only",
                [
                    "deviceId": .id(deviceID.rawValue),
                    "error.type": .type(of: error),
                ]
            )
        }
        return withSystemSettingsSignal(streams, deviceID: deviceID)
    }

    func readAccessibilitySettings(
        deviceID: DeviceID,
        mode: AccessibilitySettingsReadMode,
        owner: SessionOwnerRequest
    ) async throws -> AccessibilitySettingsResult {
        try requireAdmission()
        return try await runtimeService.readAccessibilitySettings(
            deviceID: deviceID,
            mode: mode,
            owner: owner
        )
    }

    func applyAccessibilitySetting(
        deviceID: DeviceID,
        key: AccessibilitySettingKey,
        value: String,
        owner: SessionOwnerRequest
    ) async throws -> AccessibilitySettingMutationResult {
        try requireAdmission()
        // A refused or half-applied change may still have moved a setting: tell the observers.
        defer { accessibilitySettingsSignal.notify(deviceID) }
        return try await runtimeService.applyAccessibilitySetting(
            deviceID: deviceID,
            key: key,
            value: value,
            owner: owner
        )
    }

    func restartAccessibilityService(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> AccessibilityServiceRestartResult {
        try requireAdmission()
        return try await runtimeService.restartAccessibilityService(deviceID: deviceID, owner: owner)
    }

    func restoreAccessibilitySettings(
        deviceID: DeviceID,
        settings: [AccessibilitySettingState],
        owner: SessionOwnerRequest
    ) async throws -> AccessibilitySettingsResult {
        try requireAdmission()
        defer { accessibilitySettingsSignal.notify(deviceID) }
        return try await runtimeService.restoreAccessibilitySettings(
            deviceID: deviceID,
            settings: settings,
            owner: owner
        )
    }

    func listAppDataSources(
        deviceID: DeviceID,
        request: AppDataListSourcesRequest,
        owner: SessionOwnerRequest
    ) async throws -> AppDataSourceListResult {
        try requireAdmission()
        return try await runtimeService.listAppDataSources(
            deviceID: deviceID, request: request, owner: owner
        )
    }

    func readAppDataContent(
        deviceID: DeviceID,
        request: AppDataReadContentRequest,
        owner: SessionOwnerRequest
    ) async throws -> AppDataContentResult {
        try requireAdmission()
        return try await runtimeService.readAppDataContent(
            deviceID: deviceID, request: request, owner: owner
        )
    }

    func readAppDataTable(
        deviceID: DeviceID,
        request: AppDataReadTableRequest,
        owner: SessionOwnerRequest
    ) async throws -> AppDataTableResult {
        try requireAdmission()
        return try await runtimeService.readAppDataTable(
            deviceID: deviceID, request: request, owner: owner
        )
    }

    func configureNetworkProxy(
        deviceID: DeviceID,
        request: NetworkProxyConfiguration,
        owner: SessionOwnerRequest
    ) async throws -> NetworkProxyConfigurationResult {
        try requireAdmission()
        return try await runtimeService.configureNetworkProxy(
            deviceID: deviceID,
            request: request,
            owner: owner
        )
    }

    func clearNetworkProxy(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> NetworkProxyClearResult {
        try requireAdmission()
        return try await runtimeService.clearNetworkProxy(deviceID: deviceID, owner: owner)
    }

    func probeNetworkProxy(
        deviceID: DeviceID,
        request: TrailTools.NetworkProxyProbeRequest,
        owner: SessionOwnerRequest
    ) async throws -> NetworkProxyProbeResult {
        try requireAdmission()
        return try await runtimeService.probeNetworkProxy(
            deviceID: deviceID,
            request: request,
            owner: owner
        )
    }

    func startNetworkTraffic(
        deviceID: DeviceID,
        request: NetworkTrafficStartRequest,
        owner: SessionOwnerRequest
    ) async throws -> NetworkTrafficState {
        try requireAdmission()
        return try await networkTrafficController.start(
            deviceID: deviceID,
            request: request,
            owner: owner
        )
    }

    /// Signals when the device's Network traffic state changes (see
    /// `DaemonNetworkTrafficController.changes(for:)`).
    nonisolated func networkTrafficChanges(deviceID: DeviceID) -> AsyncStream<Void> {
        networkTrafficController.changes(for: deviceID)
    }

    /// Signals when the React Native inspection status may have changed: the traffic's inspector
    /// attaching or losing its socket, or an app displaced by another debugger or reconnected.
    /// Metro stopping is an event: the process that answered the last read is watched and its
    /// exit signals (`metroExits`). Metro starting, or listing another target, has no signal
    /// (safety interval).
    nonisolated func reactNativeChanges(deviceID: DeviceID, applicationID: String) -> AsyncStream<Void> {
        ChangeSignals.merged([
            networkTrafficController.changes(for: deviceID),
            runtimeService.inspectorSessions.displacementChanges(),
            metroExits.watcher(deviceID: deviceID, applicationID: applicationID).changes(),
        ])
    }

    /// Exit of the dev-server process(es) behind the Metro the last status read of each
    /// (device, application) found: one watcher per key, so a read for another app does not drop
    /// this one's pids. Bounded by the (device, application) pairs ever read; an absent Metro
    /// leaves an empty watcher (no sources armed).
    private let metroExits = MetroProcessExits()

    private final class MetroProcessExits: Sendable {
        private struct Key: Hashable {
            let deviceID: DeviceID
            let applicationID: String
        }

        private let watchers = Mutex<[Key: ProcessExitWatcher]>([:])

        func watcher(deviceID: DeviceID, applicationID: String) -> ProcessExitWatcher {
            let key = Key(deviceID: deviceID, applicationID: applicationID)
            return watchers.withLock { watchers in
                if let existing = watchers[key] { return existing }
                let created = ProcessExitWatcher(label: "metro.\(deviceID.nativeIdentifier).\(applicationID)")
                watchers[key] = created
                return created
            }
        }
    }

    func networkTrafficState(deviceID: DeviceID) async throws -> NetworkTrafficState {
        try requireAdmission()
        return try await networkTrafficController.state(deviceID: deviceID)
    }

    private static let reactNativeLogger = TrailLogger(.daemon, "react-native")

    /// React Native inspection state for the app; the version comes from a live JavaScript
    /// traffic on the same target when there is one (detection itself never attaches).
    func reconnectReactNative(
        deviceID: DeviceID,
        applicationID: String,
        owner: SessionOwnerRequest
    ) async throws -> ReactNativeStatus {
        try requireAdmission()
        return try await runtimeService.reconnectReactNative(
            deviceID: deviceID, applicationID: applicationID, owner: owner
        )
    }

    func reactNativeStatus(
        deviceID: DeviceID,
        applicationID: String,
        owner: SessionOwnerRequest
    ) async throws -> ReactNativeStatus {
        try requireAdmission()
        let status = try await runtimeService.reactNativeStatus(
            deviceID: deviceID, applicationID: applicationID, owner: owner
        )
        // The watched processes follow the last read: Metro found is watched, Metro absent drops.
        metroExits.watcher(deviceID: deviceID, applicationID: applicationID)
            .watch(status.metro.map { HostMetroPorts.listeningProcessIDs(port: $0.port) } ?? [])
        let traffic: NetworkTrafficState?
        do {
            traffic = try await networkTrafficController.state(deviceID: deviceID)
        } catch {
            // The version is a nicety; the status stands without it.
            Self.reactNativeLogger.debug(
                "React Native status read without traffic state",
                ["error.type": .type(of: error)]
            )
            traffic = nil
        }
        guard let target = status.target,
              let traffic,
              traffic.applicationID == applicationID,
              let inspector = traffic.inspector,
              inspector.targetID == target.id
        else { return status }
        return ReactNativeStatus(
            state: status.state,
            metro: status.metro,
            target: ReactNativeStatusTarget(
                id: target.id, deviceName: target.deviceName,
                capabilities: target.capabilities, reactNativeVersion: inspector.reactNativeVersion
            )
        )
    }

    func stopNetworkTraffic(deviceID: DeviceID) async throws -> NetworkTrafficState {
        try requireAdmission()
        return await networkTrafficController.stop(deviceID: deviceID)
    }

    func readNetworkBody(
        trafficID: String,
        reference: NetworkBodyReference
    ) async throws -> Data {
        try requireAdmission()
        return try await networkTrafficController.readBody(
            trafficID: trafficID,
            reference: reference
        )
    }

    func exportNetworkHAR(trafficID: String) async throws -> Data {
        try requireAdmission()
        return try await networkTrafficController.exportHAR(trafficID: trafficID)
    }

    func readNetworkEventBackfill(trafficID: String, limit: Int) async throws -> [NetworkEvent] {
        try requireAdmission()
        return try await networkTrafficController.backfill(trafficID: trafficID, limit: limit)
    }

    func applyNetworkCondition(
        trafficID: String,
        condition: NetworkCondition
    ) async throws -> NetworkConditionState {
        try requireAdmission()
        // A refused change may still have reached the proxy: tell the observers.
        defer { networkConditionSignal.notify(trafficID) }
        return try await networkTrafficController.applyCondition(
            trafficID: trafficID,
            condition: condition
        )
    }

    func clearNetworkCondition(trafficID: String) async throws -> NetworkConditionState {
        try requireAdmission()
        defer { networkConditionSignal.notify(trafficID) }
        return try await networkTrafficController.clearCondition(trafficID: trafficID)
    }

    func networkConditionState(trafficID: String) async throws -> NetworkConditionState {
        try requireAdmission()
        return try await networkTrafficController.conditionState(trafficID: trafficID)
    }

    func reconcileNetworkCondition(trafficID: String) async throws -> NetworkConditionState {
        try requireAdmission()
        defer { networkConditionSignal.notify(trafficID) }
        return try await networkTrafficController.reconcileCondition(trafficID: trafficID)
    }

    /// Opens one of the Mac's inputs only to measure it; nil when this host has none.
    nonisolated func monitorHostMicrophone(
        _ input: String?,
        onLevel: @escaping @Sendable (Double) -> Void,
        onFailure: @escaping @Sendable () -> Void
    ) throws -> (any HostMicrophoneRecording)? {
        try microphoneProvider?.monitorHostInput(input, onLevel: onLevel, onFailure: onFailure)
    }

    /// Signals each change of the Mac's microphone access or of its inputs.
    nonisolated func hostMicrophoneChanges() -> AsyncStream<Void> {
        let grants = microphoneGrantSignal.changes()
        let inputs = microphoneProvider?.hostInputChanges() ?? AsyncStream { $0.finish() }
        let (stream, sink) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let tasks = [
            Task { for await _ in grants { sink.yield() } },
            Task { for await _ in inputs { sink.yield() } },
        ]
        sink.onTermination = { _ in tasks.forEach { $0.cancel() } }
        return stream
    }

    nonisolated func microphonePresetChanges(applicationID: String) -> AsyncStream<Void> {
        microphonePresetStore.changes(applicationID: applicationID)
    }

    func microphonePresets(applicationID: String) async throws -> DaemonMicrophonePresetStore.Library {
        try requireAdmission()
        return try await microphonePresetStore.list(applicationID: applicationID)
    }

    func saveMicrophonePreset(
        id: String,
        name: String,
        selection: MicrophoneSelection,
        pinned: Bool = true
    ) async throws -> DaemonMicrophonePresetStore.Library {
        try requireAdmission()
        return try await microphonePresetStore.save(id: id, name: name, selection: selection, pinned: pinned)
    }

    func deleteMicrophonePreset(applicationID: String, id: String) async throws -> DaemonMicrophonePresetStore.Library {
        try requireAdmission()
        return try await microphonePresetStore.delete(applicationID: applicationID, id: id)
    }

    func microphoneDriverStatus() async throws -> DaemonMicrophoneDriverReport {
        try requireAdmission()
        let driver = try requireMicrophoneDriver()
        return await microphoneDriverReport(driver, status: await driver.status())
    }

    /// Installing or removing the driver restarts Core Audio, which leaves every open simulator without
    /// sound. With `restartSimulators`, the ones that lost it are restarted afterwards; a restart that
    /// fails leaves that simulator listed without sound.
    func changeMicrophoneDriver(
        _ action: DaemonMicrophoneDriverAction,
        restartSimulators: Bool = false,
        confirmedSimulatorIDs: [String]? = nil
    ) async throws -> DaemonMicrophoneDriverReport {
        try requireAdmission()
        let driver = try requireMicrophoneDriver()
        defer { microphoneDriverSignal.notifyAll() }
        // The confirmation, authorization prompt and restart can be minutes apart. A fresh
        // report may narrow the restart list, but must never add a simulator to it.
        let open = await runtimeService.openSimulators()
        let initialIDs = Set(open.map(\.deviceID))
        if let confirmedSimulatorIDs, !Set(initialIDs.map(\.rawValue)).isSubset(of: confirmedSimulatorIDs) {
            throw TrailError(
                code: .confirmationRequired,
                message: "Another simulator opened. Review the open simulators and confirm the driver change again.",
                retryable: false
            )
        }
        if initialIDs.contains(where: { runtimeService.foreignHolder(of: $0) != nil }) {
            throw TrailError(
                code: .deviceInUse,
                message: "Another Trail is using a simulator. Changing the driver would interrupt its audio.",
                retryable: false
            )
        }
        let clock = ContinuousClock()
        var phaseStart = clock.now
        // Each phase can wait on the system (the password, Core Audio, CoreSimulator), so its duration is logged.
        func logPhase(_ phase: StaticString) {
            let elapsed = clock.now - phaseStart
            phaseStart = clock.now
            Self.microphoneDriverLogger.debug(
                "Trail Microphone change phase finished",
                ["phase": .public(phase), "duration.ms": .public(Int(elapsed / .milliseconds(1)))]
            )
        }
        // Observers learn which sources simulators offer now, whether the change worked or not.
        let status: DaemonMicrophoneDriverStatus
        do {
            status = switch action {
            case .install: try await driver.install()
            case .remove: try await driver.remove()
            }
        } catch {
            await microphoneController.republish()
            throw error
        }
        logPhase("driver")
        if restartSimulators {
            let silenced = await microphoneDriverReport(driver, status: status).simulatorsWithoutSound
                .filter { initialIDs.contains($0.deviceID) }
            logPhase("discovery")
            // One at a time: two simulators restarting together took longer than in sequence and starved the
            // daemon's other requests.
            for (index, simulator) in silenced.enumerated() {
                guard runtimeService.foreignHolder(of: simulator.deviceID) == nil else {
                    Self.microphoneDriverLogger.debug(
                        "Skipped simulator held by another Trail", ["device": .private(simulator.deviceID.rawValue)]
                    )
                    continue
                }
                Self.microphoneDriverLogger.debug(
                    "Restarting a simulator without sound",
                    ["index": .public(index + 1), "count": .public(silenced.count),
                     "device": .private(simulator.deviceID.rawValue)]
                )
                // A failed restart can spend the entire boot timeout. Charge it to this simulator.
                defer { logPhase("restart") }
                do {
                    _ = try await restartDevice(deviceID: simulator.deviceID)
                } catch {
                    Self.microphoneDriverLogger.debug(
                        "Could not restart a simulator without sound",
                        ["device": .private(simulator.deviceID.rawValue), "error.type": .type(of: error)]
                    )
                }
            }
        }
        await microphoneController.republish()
        await soundOutputs.hostChanged()
        let report = await microphoneDriverReport(driver, status: status)
        logPhase("report")
        return report
    }

    /// Signals a driver change, a device that started or stopped, or a change of the Mac's audio devices
    /// (Core Audio restarting included).
    nonisolated func microphoneDriverChanges() -> AsyncStream<Void> {
        ChangeSignals.merged([
            microphoneDriverSignal.changes(),
            runtimeService.deviceAvailabilityChanges(),
            hostMicrophoneChanges(),
        ])
    }

    private func microphoneDriverReport(
        _ driver: any DaemonMicrophoneDriverControlling,
        status: DaemonMicrophoneDriverStatus
    ) async -> DaemonMicrophoneDriverReport {
        let open = await runtimeService.openSimulators()
            .map { DaemonMicrophoneDriverSimulator(deviceID: $0.deviceID, name: $0.name) }
        let silenced = driver.simulatorsWithoutSound(udids: Set(open.map { $0.deviceID.nativeIdentifier }))
        return DaemonMicrophoneDriverReport(
            status: status,
            openSimulators: open,
            simulatorsWithoutSound: open.filter { silenced.contains($0.deviceID.nativeIdentifier) }
        )
    }

    private func requireMicrophoneDriver() throws -> any DaemonMicrophoneDriverControlling {
        guard let microphoneDriver else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Trail Microphone is not available on this host."
            )
        }
        return microphoneDriver
    }

    func soundOutput(deviceID: DeviceID) async throws -> SoundOutputState {
        try requireAdmission()
        return await soundOutputs.state(deviceID: deviceID)
    }

    /// Exactly one change. The output and what agents are heard are the person's: an agent only mutes or
    /// unmutes, for as long as it uses the device.
    func changeSoundOutput(
        deviceID: DeviceID, output: String?, muted: Bool?, muteForAgents: Bool? = nil, requester: SoundOutputRequester
    ) async throws -> SoundOutputState {
        try requireAdmission()
        guard runtimeService.foreignHolder(of: deviceID) == nil else {
            throw TrailError(
                code: .deviceInUse, message: "Another Trail is using this device. Change its sound there.", retryable: false
            )
        }
        if output != nil || muteForAgents != nil, requester != .person {
            throw TrailError(
                code: .forbidden, message: "Only the person chooses where and when a device plays.",
                details: [.init(key: "reason", value: "chosen_by_person")]
            )
        }
        switch (output, muted, muteForAgents) {
        case let (output?, nil, nil):
            return try await soundOutputs.setOutput(output, deviceID: deviceID)
        case let (nil, nil, mute?):
            return try await soundOutputs.setMuteForAgents(mute, deviceID: deviceID)
        case let (nil, muted?, nil):
            return try await soundOutputs.setMuted(muted, by: requester, deviceID: deviceID)
        default:
            throw TrailError(code: .invalidArgument, message: "Change one thing: the output, whether it is muted or whether agents mute it.")
        }
    }

    /// Follows which devices agents use, the Mac's outputs and the audio driver, until cancelled.
    private func followSoundOutputs() async {
        await withTaskGroup(of: Void.self) { [soundOutputs, runtimeService] group in
            group.addTask {
                for await devices in await runtimeService.deviceControlChanges() {
                    for deviceID in devices {
                        let holder = await runtimeService.deviceControlHolder(for: deviceID)
                        await soundOutputs.agentChanged(holder?.soundAgent, name: holder?.displayLabel, deviceID: deviceID)
                    }
                }
            }
            group.addTask { await soundOutputs.followHost() }
        }
    }

    func microphone(deviceID: DeviceID, owner: SessionOwnerRequest) async throws -> MicrophoneState {
        try requireAdmission()
        let state = await microphoneController.state(deviceID: deviceID)
        guard state.unsupportedReason == nil else { return state }
        return try await runtimeService.withMicrophoneSession(deviceID: deviceID, owner: owner) { [microphoneController] _ in
            await microphoneController.state(deviceID: deviceID)
        }
    }

    func setMicrophone(
        deviceID: DeviceID,
        selection: MicrophoneSelection,
        owner: SessionOwnerRequest
    ) async throws -> MicrophoneState {
        try requireAdmission()
        let state = await microphoneController.state(deviceID: deviceID)
        try state.requireSupport()
        defer {
            if state.permission != microphoneProvider?.permission(for: deviceID) { microphoneGrantSignal.notifyAll() }
        }
        return try await runtimeService.withMicrophoneSession(deviceID: deviceID, owner: owner) { [microphoneSessions] access in
            try await microphoneSessions.set(selection, using: access)
        }
    }

    func describeCamera(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> CameraDescriptionResult {
        try requireAdmission()
        return try await runtimeService.describeCamera(deviceID: deviceID, owner: owner)
    }

    func listHostCameras(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> DaemonHostCameraCatalogResult {
        try requireAdmission()
        let result = try await runtimeService.listHostCameras(deviceID: deviceID, owner: owner)
        noteHostCameraAuthorization(result.catalog.authorization, deviceID: deviceID)
        return result
    }

    func setCameraSource(
        deviceID: DeviceID,
        selection: CameraSourceSelection,
        owner: SessionOwnerRequest
    ) async throws -> CameraMutationResult {
        try requireAdmission()
        return try await cameraController.setSource(
            deviceID: deviceID,
            selection: selection,
            owner: owner
        )
    }

    func confirmCameraActive(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> CameraActivationConfirmationResult {
        try requireAdmission()
        return try await cameraController.confirmActive(deviceID: deviceID, owner: owner)
    }

    func clearCamera(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> CameraMutationResult {
        try requireAdmission()
        return try await cameraController.clear(deviceID: deviceID, owner: owner)
    }

    func cameraRuntimeHealth(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> CameraRuntimeHealthResult {
        try requireAdmission()
        return try await cameraController.runtimeHealth(deviceID: deviceID, owner: owner)
    }

    /// Every Camera state the Camera controller leaves each device in (the `camera` topic).
    nonisolated var cameraStates: DaemonDeviceStateBoard<DaemonCameraState> {
        cameraController.states
    }

    /// The Camera state of a device for a new `camera` observer: the last published one, or one
    /// health read that never conflicts with a lifecycle request (see
    /// `DaemonCameraController.observedState`).
    func observedCameraState(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> DaemonCameraState {
        try requireAdmission()
        return try await cameraController.observedState(deviceID: deviceID, owner: owner)
    }

    func restartCameraRuntime(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> CameraMutationResult {
        try requireAdmission()
        return try await cameraController.restartRuntime(deviceID: deviceID, owner: owner)
    }

    func releaseCameraRuntime(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> CameraMutationResult {
        try requireAdmission()
        return try await cameraController.releaseRuntime(deviceID: deviceID, owner: owner)
    }

    func captureCameraPreview(
        deviceID: DeviceID,
        request: CameraPreviewRequest,
        owner: SessionOwnerRequest
    ) async throws -> CameraPreviewResult {
        try requireAdmission()
        return try await runtimeService.captureCameraPreview(
            deviceID: deviceID,
            request: request,
            owner: owner
        )
    }

    func readCameraCodes(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> CameraCodesResult {
        try requireAdmission()
        return try await runtimeService.readCameraCodes(deviceID: deviceID, owner: owner)
    }

    func getDeviceFold(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> DeviceFoldObservation {
        try requireAdmission()
        return try await runtimeService.getDeviceFold(deviceID: deviceID, owner: owner)
    }

    func getDeviceRotationLock(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> DeviceRotationLockObservation {
        try requireAdmission()
        return try await runtimeService.getDeviceRotationLock(deviceID: deviceID, owner: owner)
    }

    func setDeviceRotationLock(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        automatic: Bool
    ) async throws -> DeviceRotationLockObservation {
        try requireAdmission()
        return try await runtimeService.setDeviceRotationLock(deviceID: deviceID, owner: owner, automatic: automatic)
    }

    /// The device's rotation lock change signal (see
    /// `DaemonRuntimeService.observeDeviceRotationLockChanges`); the lease ends with the stream.
    func observeDeviceRotationLockChanges(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try requireAdmission()
        return try await runtimeService.observeDeviceRotationLockChanges(deviceID: deviceID, owner: owner)
    }

    // MARK: Physical device pairing and Wi‑Fi connection (host-level: no Session, no lease)

    func startPhysicalDevicePairing(
        _ request: PhysicalDevicePairingRequest
    ) async throws -> PhysicalDevicePairingTicket {
        try requireAdmission()
        return try await runtimeService.startPhysicalDevicePairing(request)
    }

    func physicalDevicePairingTicket(id: String) async throws -> PhysicalDevicePairingTicket {
        try requireAdmission()
        return try await runtimeService.physicalDevicePairingTicket(id: id)
    }

    func cancelPhysicalDevicePairing(id: String) async throws -> PhysicalDevicePairing {
        try requireAdmission()
        return try await runtimeService.cancelPhysicalDevicePairing(id: id)
    }

    func physicalDevicePairings() async -> [PhysicalDevicePairing] {
        await runtimeService.physicalDevicePairings()
    }

    /// A signal at once and after every change of a pairing attempt.
    nonisolated func physicalDevicePairingChanges() -> AsyncStream<Void> {
        runtimeService.physicalDevicePairingChanges()
    }

    func isADBLocalNetworkBlocked() async -> Bool {
        await runtimeService.isADBLocalNetworkBlocked()
    }

    func isADBServerRestartOffered() async -> Bool {
        await runtimeService.isADBServerRestartOffered()
    }

    nonisolated func adbLocalNetworkEvidenceChanges() -> AsyncStream<Void> {
        runtimeService.adbLocalNetworkEvidenceChanges()
    }

    func connectPhysicalDevice(platform: DevicePlatform, address: String) async throws -> DeviceID? {
        try requireAdmission()
        return try await runtimeService.connectPhysicalDevice(platform: platform, address: address)
    }

    func disconnectPhysicalDevice(platform: DevicePlatform, address: String) async throws {
        try requireAdmission()
        try await runtimeService.disconnectPhysicalDevice(platform: platform, address: address)
    }

    func disconnectDeviceWireless(deviceID: DeviceID) async throws {
        try requireAdmission()
        try await runtimeService.disconnectDeviceWireless(deviceID: deviceID)
    }

    func useDeviceOverWifi(deviceID: DeviceID) async throws {
        try requireAdmission()
        try await runtimeService.useDeviceOverWifi(deviceID: deviceID)
    }

    /// Restarts the adb server; see `DaemonRuntimeService.restartADBServer`.
    func restartADBServer() async throws {
        try requireAdmission()
        try await runtimeService.restartADBServer()
    }

    /// The device's fold change signal (see `DaemonRuntimeService.observeFoldChanges`); the
    /// lease ends with the stream.
    func observeFoldChanges(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try requireAdmission()
        return try await runtimeService.observeFoldChanges(deviceID: deviceID, owner: owner)
    }

    /// The device's screen content change signal (see
    /// `DaemonRuntimeService.observeScreenContentChanges`); the lease ends with the stream.
    func observeScreenContentChanges(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try requireAdmission()
        return try await runtimeService.observeScreenContentChanges(deviceID: deviceID, owner: owner)
    }

    /// The device's lock change signal (see `DaemonRuntimeService.observeDeviceLockChanges`); the
    /// lease ends with the stream.
    func observeDeviceLockChanges(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try requireAdmission()
        return try await runtimeService.observeDeviceLockChanges(deviceID: deviceID, owner: owner)
    }

    func getProtectedScreen(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> ProtectedScreenObservation {
        try requireAdmission()
        return try await runtimeService.getProtectedScreen(deviceID: deviceID, owner: owner)
    }

    func changeDeviceFold(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        request: DeviceFoldChangeRequest
    ) async throws -> DeviceFoldReceipt {
        try requireAdmission()
        defer { screenGeometrySignal.notify(deviceID) }
        return try await runtimeService.changeDeviceFold(
            deviceID: deviceID,
            owner: owner,
            request: request
        )
    }

    func changeDeviceOrientation(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        orientation: DevicePhysicalOrientation
    ) async throws -> DeviceOrientationChange {
        try requireAdmission()
        defer { screenGeometrySignal.notify(deviceID) }
        return try await runtimeService.changeDeviceOrientation(
            deviceID: deviceID,
            owner: owner,
            orientation: orientation
        )
    }

    func getScreenInfo(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> ScreenInfo {
        try requireAdmission()
        return try await runtimeService.getScreenInfo(deviceID: deviceID, owner: owner)
    }

    func captureScreenshot(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> ScreenCapture {
        try requireAdmission()
        return try await runtimeService.captureScreenshot(deviceID: deviceID, owner: owner)
    }

    func resolveDeviceFrame(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> DaemonDeviceFrameResolution {
        try requireAdmission()
        return try await runtimeService.resolveDeviceFrame(
            deviceID: deviceID,
            owner: owner,
            cache: deviceFrameStore
        )
    }

    /// The `deviceArt` topic's value: hardware profiles whose shell art is downloaded, sorted.
    func downloadedDeviceArt() async -> [String] {
        await runtimeService.downloadedShellArt()
    }

    /// Yields after each shell art download lands. A frame that failed for lack of art was never
    /// cached (`DaemonDeviceFrameStore` keeps successes only), so the client's next request finds it.
    nonisolated func deviceArtChanges() -> AsyncStream<Void> {
        runtimeService.shellArtChanges()
    }

    func diagnoseDeviceFrame(deviceID: DeviceID) async throws -> DeviceShellFrameDiagnosis {
        try requireAdmission()
        return try await runtimeService.diagnoseDeviceFrame(deviceID: deviceID)
    }

    /// Repairs serialize per device: two confirmed repairs of one AVD never interleave.
    func repairDeviceFrame(
        deviceID: DeviceID,
        confirmed: Bool
    ) async throws -> DeviceShellFrameRepairResult {
        try requireAdmission()
        defer { frameRepairSignal.notifyAll() }
        let previous = shellFrameRepairTails[deviceID]
        let repair = Task { [runtimeService, deviceFrameStore] in
            await previous?.value
            return try await runtimeService.repairDeviceFrame(
                deviceID: deviceID,
                confirmed: confirmed,
                cache: deviceFrameStore
            )
        }
        // The tail only orders the next repair; this request's outcome reaches its caller below.
        let tail = Task { _ = await repair.result }
        shellFrameRepairTails[deviceID] = tail
        defer {
            // The last repair asked for this device leaves no entry behind.
            if shellFrameRepairTails[deviceID] == tail { shellFrameRepairTails[deviceID] = nil }
        }
        return try await repair.value
    }

    /// This is intentionally cache-only: it does not resolve a selector or touch the Runtime.
    func readDeviceFrameAsset(
        deviceID: DeviceID,
        revision: String,
        sha256: String
    ) async throws -> DaemonDeviceFrameAsset {
        try requireAdmission()
        return try await deviceFrameStore.readAsset(
            deviceID: deviceID,
            revision: revision,
            sha256: sha256
        )
    }

    /// Describes the device's 3D model through one finite Session (its fold capability decides
    /// whether it has one).
    func resolveDeviceModel(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> DaemonDeviceModelResolution {
        try requireAdmission()
        return try await runtimeService.resolveDeviceModel(
            deviceID: deviceID,
            owner: owner,
            store: deviceModelStore
        )
    }

    /// Cache-only like the frame assets: reads the file the store resolved, never the Runtime.
    func readDeviceModelChunk(
        deviceID: DeviceID,
        sha256: String,
        offset: Int,
        length: Int
    ) async throws -> DaemonDeviceModelChunk {
        try requireAdmission()
        return try await deviceModelStore.readChunk(
            deviceID: deviceID,
            sha256: sha256,
            offset: offset,
            length: length
        )
    }

    func capturePerceptionSnapshot(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        request: PerceptionRequest?
    ) async throws -> PerceptionSnapshot {
        try requireAdmission()
        return try await runtimeService.capturePerceptionSnapshot(
            deviceID: deviceID,
            owner: owner,
            request: request
        )
    }

    func scroll(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        request: ScrollRequest
    ) async throws -> ScrollResult {
        try requireAdmission()
        let runtimeService = runtimeService
        let perform: @Sendable () async throws -> ScrollResult = {
            try await runtimeService.scroll(deviceID: deviceID, owner: owner, request: request)
        }
        // A swipe can crash the app like a tap: the crash is the scroll's answer.
        guard let crashMonitor else { return try await perform() }
        return try await crashMonitor.guardAction(
            deviceID: deviceID,
            applicationID: await runtimeService.applicationScope(request.applicationID, deviceID: deviceID, owner: owner),
            operation: perform
        )
    }

    func performInput(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        request: InputActionRequest
    ) async throws -> ActionReceipt {
        try requireAdmission()
        let runtimeService = runtimeService
        let perform: @Sendable () async throws -> ActionReceipt = {
            try await runtimeService.performInput(deviceID: deviceID, owner: owner, request: request)
        }
        guard let crashMonitor else { return try await perform() }
        return try await crashMonitor.guardAction(
            deviceID: deviceID,
            applicationID: await runtimeService.applicationScope(Self.targetApplication(of: request), deviceID: deviceID, owner: owner),
            operation: perform
        )
    }

    /// The app an input names (its element's app, or the one its completion watches); nil when it
    /// acts on whatever is in front, so the runtime supplies the client's selection.
    static func targetApplication(of request: InputActionRequest) -> String? {
        if case let .element(action) = request.action, case let .identifier(applicationID) = action.application {
            return applicationID
        }
        return request.completion.applicationID
    }

    func waitForSynchronization(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        request: SynchronizationWaitRequest
    ) async throws -> SynchronizationResult {
        try requireAdmission()
        let runtimeService = runtimeService
        let perform: @Sendable () async throws -> SynchronizationResult = {
            try await runtimeService.waitForSynchronization(deviceID: deviceID, owner: owner, request: request)
        }
        guard let crashMonitor else { return try await perform() }
        return try await crashMonitor.guardAction(
            deviceID: deviceID,
            applicationID: await runtimeService.applicationScope(request.applicationID, deviceID: deviceID, owner: owner),
            operation: perform
        )
    }

    func openSessionHold(
        connectionID: String,
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> SessionHoldController {
        try requireAdmission()
        guard !connectionID.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "Session hold connection ID must not be empty."
            )
        }
        guard holds[connectionID] == nil,
              logFollows[connectionID] == nil,
              screenStreams[connectionID] == nil,
              pendingConnectionIDs.insert(connectionID).inserted
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "A Session hold is already bound to this connection.",
                details: [.init(key: "connectionId", value: connectionID)]
            )
        }

        let openedSession: DaemonRuntimeService.OpenedSession
        do {
            let opened = try await runtimeService.openSession(
                deviceID: deviceID,
                owner: owner
            )
            do {
                try Task.checkCancellation()
            } catch {
                await opened.handle.close()
                throw error
            }
            openedSession = opened
        } catch {
            pendingConnectionIDs.remove(connectionID)
            throw Self.publicError(error, operation: "open Session hold")
        }

        guard phase == .accepting,
              pendingConnectionIDs.remove(connectionID) != nil
        else {
            await openedSession.handle.close()
            throw TrailError(
                code: .daemonUnavailable,
                message: "The daemon stopped admission while opening the Session hold.",
                retryable: true
            )
        }

        let hold = SessionHoldController(
            connectionID: connectionID,
            openedSession: openedSession,
            onClose: { [weak self] closedConnectionID in
                await self?.sessionHoldDidClose(connectionID: closedConnectionID)
            }
        )
        holds[connectionID] = hold
        return hold
    }

    func openLogFollow(
        connectionID: String,
        deviceID: DeviceID,
        request: LogFollowRequest,
        owner: SessionOwnerRequest
    ) async throws -> LogFollowController {
        try requireAdmission()
        guard !connectionID.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "Log follow connection ID must not be empty."
            )
        }
        guard holds[connectionID] == nil,
              logFollows[connectionID] == nil,
              screenStreams[connectionID] == nil,
              pendingConnectionIDs.insert(connectionID).inserted
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "A daemon connection is already bound to this identifier.",
                details: [.init(key: "connectionId", value: connectionID)]
            )
        }

        let opened: DaemonRuntimeService.OpenedLogFollow
        do {
            opened = try await runtimeService.openLogFollow(
                deviceID: deviceID,
                request: request,
                owner: owner
            )
        } catch {
            pendingConnectionIDs.remove(connectionID)
            throw Self.publicError(error, operation: "open log follow")
        }

        guard phase == .accepting,
              pendingConnectionIDs.remove(connectionID) != nil
        else {
            await opened.subscription.close()
            await opened.session.handle.close()
            throw TrailError(
                code: .daemonUnavailable,
                message: "The daemon stopped admission while opening log follow.",
                retryable: true
            )
        }

        let controller = LogFollowController(
            connectionID: connectionID,
            opened: opened,
            onClose: { [weak self] closedConnectionID in
                await self?.logFollowDidClose(connectionID: closedConnectionID)
            }
        )
        logFollows[connectionID] = controller
        return controller
    }

    /// Opens the connection's screen stream. `watch` shows the screen of a Session this daemon
    /// already has without changing anything on it (`RuntimeCoordinator.watchScreenStream`): it
    /// waits for one, takes no lease and no input, and `owner` only names who asked.
    func openScreenStream(
        connectionID: String,
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        watch: Bool = false
    ) async throws -> ScreenStreamController {
        try requireAdmission()
        guard !connectionID.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "Screen stream connection ID must not be empty."
            )
        }
        guard holds[connectionID] == nil,
              logFollows[connectionID] == nil,
              screenStreams[connectionID] == nil,
              pendingConnectionIDs.insert(connectionID).inserted
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "A daemon connection is already bound to this identifier.",
                details: [.init(key: "connectionId", value: connectionID)]
            )
        }
        let pendingOpen = PendingScreenStreamOpen(
            connectionID: connectionID,
            deviceID: deviceID
        )
        pendingScreenStreamOpens[connectionID] = pendingOpen

        let openedSession: DaemonRuntimeService.OpenedSession?
        let stream: ScreenStream
        do {
            if watch {
                openedSession = nil
                stream = try await watchScreenStream(deviceID: deviceID, pendingOpen: pendingOpen)
            } else {
                let opened = try await openScreenStreamWithUSBReconfigurationRetry(
                    deviceID: deviceID,
                    owner: owner
                )
                (openedSession, stream) = (opened.0, opened.1)
            }
        } catch {
            finishPendingScreenStreamOpen(connectionID: connectionID, operation: pendingOpen)
            await pendingOpen.complete()
            throw Self.publicError(error, operation: "open screen stream")
        }

        let requestedTermination = await pendingOpen.terminationReason()
        guard requestedTermination == nil,
              phase == .accepting,
              pendingScreenStreamOpens[connectionID] === pendingOpen,
              pendingConnectionIDs.remove(connectionID) != nil
        else {
            await stream.close()
            await openedSession?.handle.close()
            finishPendingScreenStreamOpen(connectionID: connectionID, operation: pendingOpen)
            await pendingOpen.complete()
            throw TrailError(
                code: .daemonUnavailable,
                message: "The daemon stopped admission while opening the screen stream.",
                retryable: true
            )
        }

        let onClose: ScreenStreamController.CloseObserver = { [weak self] closedConnectionID in
            await self?.screenStreamDidClose(connectionID: closedConnectionID)
        }
        let controller = if let openedSession {
            ScreenStreamController(
                connectionID: connectionID,
                openedSession: openedSession,
                stream: stream,
                onClose: onClose
            )
        } else {
            ScreenStreamController(connectionID: connectionID, watching: stream, onClose: onClose)
        }
        screenStreams[connectionID] = controller
        pendingScreenStreamOpens.removeValue(forKey: connectionID)
        await pendingOpen.complete()
        return controller
    }

    private static let streamLogger = TrailLogger(.daemon, "screen-stream")

    /// Watches the screen of a Session of `deviceID` and keeps following the device
    /// (`FollowingWatchStream`): when another Trail on this Mac holds it, relays a watch-only
    /// stream from that daemon (so Trail Desktop and Trail Remote both work through their own
    /// daemon); otherwise watches this daemon's own Session passively. The wait has no deadline of
    /// its own: closing the connection or stopping the daemon ends it.
    private func watchScreenStream(
        deviceID: DeviceID,
        pendingOpen: PendingScreenStreamOpen
    ) async throws -> ScreenStream {
        let runtimeService = runtimeService
        let watching = Task {
            let first = try await Self.openWatchStretch(deviceID: deviceID, runtimeService: runtimeService)
            return FollowingWatchStream.make(first: first) {
                try await Self.openWatchStretch(deviceID: deviceID, runtimeService: runtimeService)
            }
        }
        await pendingOpen.cancelOnTermination { watching.cancel() }
        return try await withTaskCancellationHandler {
            try await watching.value
        } onCancel: {
            watching.cancel()
        }
    }

    /// One stretch of a watch: relayed from the other Trail on this Mac that holds `deviceID`, or
    /// this daemon's own Session. While it waits for a Session of its own, another Trail taking
    /// the device switches it to the relay. A holder that published no data folder cannot be
    /// relayed and fails at once.
    private static func openWatchStretch(
        deviceID: DeviceID,
        runtimeService: DaemonRuntimeService
    ) async throws -> ScreenStream {
        while true {
            try Task.checkCancellation()
            // Subscribed before the check, so a holder arriving in between is still seen.
            let holderChanges = runtimeService.holderChanges()
            if let holder = runtimeService.foreignHolder(of: deviceID) {
                guard !holder.dataHome.isEmpty else {
                    throw TrailError(
                        code: .deviceInUse,
                        message: "Another Trail on this Mac holds the device and cannot be watched.",
                        retryable: false,
                        details: [.init(key: "reason", value: "holder_not_watchable")]
                    )
                }
                return try await ForeignWatchStreamRelay.open(holder: holder, deviceID: deviceID)
            }
            if let own = try await watchOwnSession(
                deviceID: deviceID,
                runtimeService: runtimeService,
                holderChanges: holderChanges
            ) {
                return own
            }
        }
    }

    /// This daemon's own Session of `deviceID`, or nil once another Trail holds the device.
    private static func watchOwnSession(
        deviceID: DeviceID,
        runtimeService: DaemonRuntimeService,
        holderChanges: AsyncStream<Void>
    ) async throws -> ScreenStream? {
        try await withThrowingTaskGroup(of: ScreenStream?.self) { group in
            group.addTask { try await runtimeService.watchScreenStream(deviceID: deviceID) }
            group.addTask {
                for await _ in holderChanges where runtimeService.foreignHolder(of: deviceID) != nil {
                    return nil
                }
                try Task.checkCancellation()
                throw TrailError(
                    code: .daemonUnavailable,
                    message: "Trail closed while waiting for a Session to watch.",
                    retryable: true
                )
            }
            // The first to finish decides; a stream the other one still opened is closed.
            var outcome: Result<ScreenStream?, any Error>?
            while let result = await group.nextResult() {
                if outcome == nil {
                    outcome = result
                    group.cancelAll()
                } else if case let .success(late?) = result {
                    await late.close()
                }
            }
            return try outcome?.get() ?? nil
        }
    }

    /// Opens a Session and its screen stream, transparently retrying once when a cold iOS 26 CMIO
    /// start triggers macOS's expected USB configuration switch (Config 4 -> 5) before the first
    /// frame arrives. Because this settles before `stream.opened` is sent, neither Desktop nor CLI
    /// sees a disconnect or `invalidated`.
    private func openScreenStreamWithUSBReconfigurationRetry(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> (DaemonRuntimeService.OpenedSession, ScreenStream) {
        let openedSession = try await runtimeService.openSession(deviceID: deviceID, owner: owner)
        do {
            let stream = try await openedSession.handle.access.openScreenStream()
            try Task.checkCancellation()
            return (openedSession, stream)
        } catch {
            await openedSession.handle.close()
            guard Self.isCMIOUSBReconfigurationError(error, deviceID: deviceID) else {
                throw error
            }
            Self.streamLogger.debug(
                "Screen stream open interrupted by expected USB reconfiguration; reopening transparently",
                ["device": .public(deviceID), "error": .error(error)]
            )
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            var lastError: any Error = error
            while ContinuousClock.now < deadline {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(250))
                do {
                    let retriedSession = try await runtimeService.openSession(deviceID: deviceID, owner: owner)
                    do {
                        let retriedStream = try await retriedSession.handle.access.openScreenStream()
                        try Task.checkCancellation()
                        return (retriedSession, retriedStream)
                    } catch {
                        await retriedSession.handle.close()
                        throw error
                    }
                } catch let retryError {
                    lastError = retryError
                    if let trailError = retryError as? TrailError, !trailError.retryable {
                        throw retryError
                    }
                    Self.streamLogger.debug(
                        "Screen stream reopen after USB reconfiguration still settling",
                        ["device": .public(deviceID), "error": .error(retryError)]
                    )
                }
            }
            throw lastError
        }
    }

    private static func isCMIOUSBReconfigurationError(_ error: any Error, deviceID: DeviceID) -> Bool {
        guard deviceID.namespace == .iOSDevice, let trailError = error as? TrailError else {
            return false
        }
        if trailError.details.contains(where: { $0.key == "reason" && $0.value == "cmio_usb_reconfiguration" }) {
            return true
        }
        return trailError.code == .sessionStale
    }

    func openNetworkEventStream(
        connectionID: String,
        deviceID: DeviceID,
        trafficID: String,
        owner: SessionOwnerRequest
    ) async throws -> NetworkEventStreamController {
        try requireAdmission()
        guard !connectionID.isEmpty, !trafficID.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "Network event stream identity must not be empty."
            )
        }
        guard holds[connectionID] == nil,
              screenStreams[connectionID] == nil,
              networkEventStreams[connectionID] == nil,
              pendingConnectionIDs.insert(connectionID).inserted
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "A daemon connection is already bound to this identifier.",
                details: [.init(key: "connectionId", value: connectionID)]
            )
        }
        let pendingOpen = PendingNetworkEventOpen(
            connectionID: connectionID,
            deviceID: deviceID
        )
        pendingNetworkEventOpens[connectionID] = pendingOpen

        var openedSession: DaemonRuntimeService.OpenedSession?
        var subscription: NetworkEventBroker.Subscription?
        do {
            let session = try await runtimeService.openSession(deviceID: deviceID, owner: owner)
            openedSession = session
            subscription = try await networkEventBroker.subscribe(
                deviceID: deviceID,
                trafficID: trafficID
            )
            try Task.checkCancellation()
        } catch {
            if let subscription {
                await networkEventBroker.unsubscribe(subscription, reason: .invalidated)
            }
            if let openedSession { await openedSession.handle.close() }
            finishPendingNetworkEventOpen(connectionID: connectionID, operation: pendingOpen)
            await pendingOpen.complete()
            throw Self.publicError(error, operation: "open Network event stream")
        }

        let requestedTermination = await pendingOpen.terminationReason()
        guard requestedTermination == nil,
              phase == .accepting,
              pendingNetworkEventOpens[connectionID] === pendingOpen,
              pendingConnectionIDs.remove(connectionID) != nil,
              let openedSession,
              let subscription
        else {
            if let subscription {
                await networkEventBroker.unsubscribe(
                    subscription,
                    reason: requestedTermination ?? .daemonShutdown
                )
            }
            if let openedSession { await openedSession.handle.close() }
            finishPendingNetworkEventOpen(connectionID: connectionID, operation: pendingOpen)
            await pendingOpen.complete()
            throw TrailError(
                code: .daemonUnavailable,
                message: "The daemon stopped admission while opening Network events.",
                retryable: true
            )
        }

        let controller = NetworkEventStreamController(
            connectionID: connectionID,
            streamID: "network-stream-\(UUID().uuidString.lowercased())",
            trafficID: trafficID,
            openedSession: openedSession,
            broker: networkEventBroker,
            subscription: subscription,
            onClose: { [weak self] closedConnectionID in
                await self?.networkEventStreamDidClose(connectionID: closedConnectionID)
            }
        )
        networkEventStreams[connectionID] = controller
        pendingNetworkEventOpens.removeValue(forKey: connectionID)
        await pendingOpen.complete()
        return controller
    }

    @discardableResult
    func terminatePendingNetworkEventOpen(
        connectionID: String,
        reason: NetworkEventStreamCloseReason
    ) async -> Bool {
        guard let operation = pendingNetworkEventOpens[connectionID] else { return false }
        await operation.requestTermination(reason)
        return true
    }

    /// Fences a bootstrap even when the provider does not observe Swift task cancellation.
    @discardableResult
    func terminatePendingScreenStreamOpen(
        connectionID: String,
        reason: SessionHoldReleaseReason
    ) async -> Bool {
        guard let operation = pendingScreenStreamOpens[connectionID] else { return false }
        await operation.requestTermination(reason)
        return true
    }

    /// Stops admission synchronously on the actor and returns the one supervised shutdown task.
    ///
    /// The HTTP boundary can therefore acknowledge `202 Accepted` without keeping the response
    /// open until listeners and adapters have fully drained.
    // MARK: Scenario

    /// Where Runs are written: `<data>/runs/<runId>/`.
    private var scenarioRuns: DaemonScenarioRunController {
        if let scenarioRunController { return scenarioRunController }
        let controller = DaemonScenarioRunController(
            runtimeService: runtimeService,
            store: scenarioRunStore,
            states: scenarioRunStates
        )
        scenarioRunController = controller
        return controller
    }

    nonisolated func validateScenario(source: String) -> Result<Scenario, ScenarioValidationFailure> {
        ScenarioParser.parse(source)
    }

    /// Validates and starts a Run. An invalid file starts nothing and returns its diagnostics.
    func startScenarioRun(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        source: String,
        fileName: String,
        environment: [String: String],
        client: DaemonActionBatchWire.Client
    ) async throws -> Result<ScenarioRun, ScenarioValidationFailure> {
        try requireAdmission()
        switch ScenarioParser.parse(source) {
        case let .failure(failure):
            return .failure(failure)
        case let .success(scenario):
            return try await .success(scenarioRuns.start(
                scenario: scenario,
                source: source,
                fileName: fileName,
                provided: environment,
                deviceID: deviceID,
                owner: owner,
                client: client
            ))
        }
    }

    func readScenarioRun(_ selector: ScenarioRunSelector) async throws -> ScenarioRun {
        switch selector {
        case let .run(runID): try await scenarioRuns.read(runID: runID)
        case let .device(deviceID): try await scenarioRuns.read(deviceID: deviceID)
        }
    }

    func cancelScenarioRun(_ selector: ScenarioRunSelector) async throws -> ScenarioRun {
        switch selector {
        case let .run(runID): try await scenarioRuns.cancel(runID: runID)
        case let .device(deviceID): try await scenarioRuns.cancel(deviceID: deviceID)
        }
    }

    func scenarioRunDirectory(runID: String) -> URL {
        scenarioRuns.runDirectory(runID)
    }

    // MARK: Action batches

    /// Runs a checked batch, each step through this daemon's path for that call. On a physical
    /// device, erasing app data needs this call's confirmation, checked before the first step.
    func runActionBatch(
        batchID: String,
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        validated: DaemonActionBatchWire.Validated
    ) async throws -> ActionPlanResult {
        try requireAdmission()
        // Fail closed: without the device's descriptor Trail cannot tell a physical device apart.
        guard let device = await runtimeService.knownDevice(deviceID) else {
            throw TrailError(code: .deviceNotFound, message: "The device is not known to Trail.")
        }
        try validated.plan.requireErasureConfirmation(on: device, subject: "batch")
        return try await actionBatches.run(
            batchID: batchID,
            deviceID: deviceID,
            validated: validated,
            performer: DaemonActionBatchPerformer(application: self, deviceID: deviceID, owner: owner)
        )
    }

    func readActionBatch(batchID: String) async throws -> DaemonActionBatchController.Entry {
        try await actionBatches.read(batchID: batchID)
    }

    func cancelActionBatch(batchID: String) async throws -> DaemonActionBatchController.Entry {
        try await actionBatches.cancel(batchID: batchID)
    }

    func beginShutdown() -> Task<DaemonShutdownResult, Never> {
        if let shutdownTask {
            return shutdownTask
        }

        phase = .draining
        let activeHolds = Array(holds.values)
        let activeLogFollows = Array(logFollows.values)
        let activeScreenStreams = Array(screenStreams.values)
        let activeApplicationContextObservations = Array(applicationContextObservations.values)
        applicationContextObservations.removeAll()
        let pendingScreenStreamOpens = Array(pendingScreenStreamOpens.values)
        let activeNetworkEventStreams = Array(networkEventStreams.values)
        let pendingNetworkEventOpens = Array(pendingNetworkEventOpens.values)
        let activeLocationTrips = Array(locationTrips.values)
        locationTrips.removeAll()
        let activeVideos = Array(videos.values)
        videos.removeAll()
        let activeCaptureExports = Array(captureExportTasks.values)
        for task in activeCaptureExports { task.cancel() }
        for watcher in videoWatchers.values { watcher.cancel() }
        videoWatchers.removeAll()
        let scenarioRuns = scenarioRunController
        let actionBatches = self.actionBatches
        let crashMonitor = self.crashMonitor
        let observationHub = self.observationHub
        let deviceDrivers = self.deviceDrivers
        let crashDeviceObservation = self.crashDeviceObservation
        self.crashDeviceObservation = nil
        deviceFollow?.cancel()
        deviceFollow = nil
        soundOutputFollow?.cancel()
        soundOutputFollow = nil
        let soundOutputs = self.soundOutputs
        let activeSessionCompanions = Array(sessionCompanionTasks.values)
        sessionCompanionTasks.removeAll()
        for companionTask in activeSessionCompanions {
            companionTask.cancel()
        }
        let networkEventBroker = self.networkEventBroker
        let networkTrafficController = self.networkTrafficController
        let cameraController = self.cameraController
        let microphoneSessions = self.microphoneSessions
        let microphoneTimelines = self.microphoneTimelines
        let platformSetup = self.platformSetup
        let runtimeService = self.runtimeService
        let daemonBootID = runtimeService.daemonBootID
        let stageTimeout = shutdownStageTimeout
        let logger = Self.shutdownLogger
        let task = Task { [weak self] in
            logger.info("Daemon shutdown started")
            // Finish microphone events before closing videos. Closing connections releases
            // the leases the Runtime then tears down.
            // Each stage is bounded, so one close that never resumes cannot keep the process
            // alive with its listener already gone.
            _ = await DaemonShutdownStage.run(
                "microphone", timeout: stageTimeout, logger: logger
            ) { await microphoneSessions.shutdown() }
            microphoneTimelines.replace(with: [:])
            // A simulator keeps its route after the daemon: one silent for an agent gets its sound back.
            _ = await DaemonShutdownStage.run(
                "sound-output", timeout: stageTimeout, logger: logger
            ) { await soundOutputs.shutdown() }
            _ = await DaemonShutdownStage.run(
                "connections", timeout: stageTimeout, logger: logger
            ) {
                await withTaskGroup(of: Void.self) { group in
                    for pendingOpen in pendingScreenStreamOpens {
                        group.addTask {
                            await pendingOpen.requestTermination(.daemonShutdown)
                            await pendingOpen.waitUntilComplete()
                        }
                    }
                    for pendingOpen in pendingNetworkEventOpens {
                        group.addTask {
                            await pendingOpen.requestTermination(.daemonShutdown)
                            await pendingOpen.waitUntilComplete()
                        }
                    }
                    for hold in activeHolds {
                        group.addTask {
                            _ = await hold.close(reason: .daemonShutdown)
                        }
                    }
                    for follow in activeLogFollows {
                        group.addTask {
                            _ = await follow.close(reason: .daemonShutdown)
                        }
                    }
                    for stream in activeScreenStreams {
                        group.addTask {
                            _ = await stream.close(reason: .daemonShutdown)
                        }
                    }
                    for observation in activeApplicationContextObservations {
                        group.addTask { await observation.close() }
                    }
                    for stream in activeNetworkEventStreams {
                        group.addTask {
                            _ = await stream.close(reason: .daemonShutdown)
                        }
                    }
                    for trip in activeLocationTrips {
                        group.addTask { await trip.close() }
                    }
                    // A cancelled Run still writes its verdict before its Session closes.
                    group.addTask { await actionBatches.shutdown() }
                    if let scenarioRuns {
                        group.addTask { await scenarioRuns.shutdown() }
                    }
                    // A video stopped at shutdown keeps its files whole.
                    for video in activeVideos {
                        group.addTask { _ = await video.stop() }
                    }
                    // Give admitted exports the same bounded window to close their writers
                    // and persist the interruption before shutdown releases the gallery.
                    for export in activeCaptureExports {
                        group.addTask { _ = await export.result }
                    }
                    group.addTask {
                        await crashDeviceObservation?.close()
                        await crashMonitor?.shutdown()
                    }
                    for companionTask in activeSessionCompanions {
                        group.addTask { await companionTask.value }
                    }
                    // Stops every shared observation feed (and the Sessions they read through).
                    group.addTask { await observationHub.shutdown() }
                    group.addTask { await deviceDrivers.stop() }
                }
            }
            // Quit Trail Completely: a live setup job stops (outcome `interrupted`); the tool's own
            // cancel ladder (SIGINT, SIGTERM, SIGKILL) needs more than one stage.
            _ = await DaemonShutdownStage.run(
                "platform-setup", timeout: stageTimeout * 2, logger: logger
            ) { await platformSetup.cancelAllForShutdown() }
            _ = await DaemonShutdownStage.run(
                "network-traffic", timeout: stageTimeout, logger: logger
            ) { await networkTrafficController.shutdown() }
            _ = await DaemonShutdownStage.run(
                "network-events", timeout: stageTimeout, logger: logger
            ) { await networkEventBroker.shutdown() }
            _ = await DaemonShutdownStage.run(
                "camera", timeout: stageTimeout, logger: logger
            ) { await cameraController.shutdown() }
            // The Runtime bounds each Session and adapter teardown itself; this outer bound only
            // covers the sum, so it allows several stages' worth.
            let report = await DaemonShutdownStage.run(
                "runtime", timeout: stageTimeout * 3, logger: logger
            ) { await runtimeService.shutdown() } ?? RuntimeShutdownReport(cleanupFailures: [
                CleanupFailure(
                    resource: "runtime",
                    code: .timeout,
                    message: "Runtime shutdown exceeded the daemon's deadline."
                ),
            ])
            logger.info("Daemon shutdown finished", [
                "cleanup.failures": .public(report.cleanupFailures.count),
            ])
            let result = DaemonShutdownResult(
                daemonBootID: daemonBootID,
                runtimeReport: report
            )
            await self?.didFinishShutdown()
            return result
        }
        shutdownTask = task
        return task
    }

    private func resolvedDeepLinkStore() throws -> DaemonDeepLinkStore {
        if let deepLinkStore { return deepLinkStore }
        let store = try DaemonDeepLinkStore(dataDirectory: productDataDirectory)
        deepLinkStore = store
        return store
    }

    private func resolvedLocationPlacesStore() throws -> LocationPlacesStore {
        if let locationPlacesStore { return locationPlacesStore }
        let store = try LocationPlacesStore(
            fileURL: productDataDirectory
                .appendingPathComponent("location", isDirectory: true)
                .appendingPathComponent("places-v1.json", isDirectory: false)
        )
        locationPlacesStore = store
        return store
    }

    private func requireAdmission() throws {
        guard phase == .accepting else {
            throw TrailError(
                code: .daemonUnavailable,
                message: "The daemon is draining or stopped.",
                retryable: true
            )
        }
    }

    private func sessionHoldDidClose(connectionID: String) {
        holds.removeValue(forKey: connectionID)
    }

    private func logFollowDidClose(connectionID: String) {
        logFollows.removeValue(forKey: connectionID)
    }

    private func screenStreamDidClose(connectionID: String) {
        screenStreams.removeValue(forKey: connectionID)
    }

    private func closeApplicationContextObservation(_ observationID: String) async {
        guard let observation = applicationContextObservations.removeValue(
            forKey: observationID
        ) else { return }
        await observation.close()
    }

    private func networkEventStreamDidClose(connectionID: String) {
        networkEventStreams.removeValue(forKey: connectionID)
    }

    private func finishPendingScreenStreamOpen(
        connectionID: String,
        operation: PendingScreenStreamOpen
    ) {
        if pendingScreenStreamOpens[connectionID] === operation {
            pendingScreenStreamOpens.removeValue(forKey: connectionID)
        }
        pendingConnectionIDs.remove(connectionID)
    }

    private func finishPendingNetworkEventOpen(
        connectionID: String,
        operation: PendingNetworkEventOpen
    ) {
        if pendingNetworkEventOpens[connectionID] === operation {
            pendingNetworkEventOpens.removeValue(forKey: connectionID)
        }
        pendingConnectionIDs.remove(connectionID)
    }

    private func didFinishShutdown() {
        holds.removeAll()
        logFollows.removeAll()
        screenStreams.removeAll()
        applicationContextObservations.removeAll()
        pendingScreenStreamOpens.removeAll()
        networkEventStreams.removeAll()
        pendingNetworkEventOpens.removeAll()
        phase = .stopped
        let waiters = shutdownFinishedWaiters
        shutdownFinishedWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    /// Returns once an accepted shutdown has drained the Runtime (whoever requested it).
    func waitUntilShutdownFinished() async {
        guard phase != .stopped else { return }
        await withCheckedContinuation { shutdownFinishedWaiters.append($0) }
    }

    private static func publicError(_ error: any Error, operation: String) -> TrailError {
        if let error = error as? TrailError {
            return error
        }
        if error is CancellationError {
            return TrailError(
                code: .cancelled,
                message: "The daemon operation was cancelled.",
                details: [.init(key: "operation", value: operation)]
            )
        }
        return TrailError(
            code: .internal,
            message: "The daemon could not \(operation).",
            causes: [.internal]
        )
    }
}

/// What the catalog shows of a device's use: the daemon's use axis and the clients using it.
struct DeviceUsageProjection: Sendable, Hashable {
    let usage: DeviceUsage
    let clients: [DeviceDriverPresence.Driver]
}

/// The geo service of a host with no map resolver (no MapKit): every call answers
/// `LocationGeoError.unavailable`, which the daemon reports as `location_geo_unavailable`.
private struct UnavailableLocationGeoService: LocationGeoService {
    private static let reason = "No map resolver is available on this host."

    func searchPlaces(_ query: String, near: LocationCoordinates?, limit: Int) async throws -> [LocationPlace] {
        throw LocationGeoError.unavailable(reason: Self.reason)
    }

    func describe(_ coordinates: LocationCoordinates) async throws -> LocationPlace? {
        throw LocationGeoError.unavailable(reason: Self.reason)
    }

    func resolve(placeID: String) async throws -> LocationPlace {
        throw LocationGeoError.unavailable(reason: Self.reason)
    }

    func roadPath(
        from origin: LocationCoordinates,
        to destination: LocationPlace,
        transport: LocationRoadTransport
    ) async throws -> LocationRoadPath {
        throw LocationGeoError.unavailable(reason: Self.reason)
    }
}
