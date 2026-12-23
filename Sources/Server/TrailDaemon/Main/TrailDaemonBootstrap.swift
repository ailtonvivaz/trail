import Foundation
import TrailAndroidDevice
import TrailAndroidEmulator
import TrailAndroidDeviceTools
import TrailAndroidEmulatorTools
import TrailAndroidShared
import TrailLogging
import TrailRuntime
import TrailTools

#if os(macOS)
import TrailIOSDevice
import TrailIOSDeviceTools
import TrailIOSSimulator
import TrailIOSSimulatorTools
import TrailInstallation
import TrailLocationMapKit
import TrailMedia
import TrailMicrophoneAudio
#if canImport(TrailIOSDeviceIDevice)
import TrailIOSDeviceIDevice
#endif
#endif

#if !os(Windows)
import UnixSignals
#endif

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif

/// The daemon process entry; `Executables/Sources/traild` lives in another package and calls it.
public enum TrailDaemonBootstrap {
    private static let logger = TrailLogger(.daemon, "bootstrap")

    private static func makeLocationGeoService() -> (any LocationGeoService)? {
        #if os(macOS)
        return MapKitLocationGeoService()
        #else
        return nil
        #endif
    }

    public static func runProcess(
        arguments: [String],
        environment: [String: String]
    ) async {
        // Before anything can log: a daemon that fails to read its configuration still says why.
        TrailProcessLogging.installPlatformLog()
        do {
            try await run(arguments: arguments, environment: environment)
        } catch {
            let publicError = normalize(error)
            logger.error(
                "Daemon stopped with an error",
                ["error.code": .public(publicError.code), "message": .private(publicError.message)]
            )
            writeStandardError(
                "traild: \(publicError.code.rawValue): \(publicError.message)\n"
            )
            terminateProcess(with: 1)
        }
    }

    static func run(
        arguments: [String],
        environment: [String: String]
    ) async throws {
        #if os(Windows)
        // There is no production HTTP/WebSocket listener on Windows. Fail before resolving state,
        // acquiring POSIX locks, creating a token, or publishing a registry.
        _ = arguments
        _ = environment
        throw TrailError(
            code: .hostTransportUnavailable,
            message: "The Trail daemon host transport is unavailable on Windows in R1."
        )
        #else
        let configuration = try TrailDaemonConfiguration.resolve(
            arguments: arguments,
            environment: environment
        )
        TrailProcessLogging.addLogFile(
            process: .daemon,
            dataDirectory: configuration.dataDirectory,
            logsDirectory: TrailPaths(dataHome: configuration.dataDirectory).logs
        )
        #if os(macOS)
        // Captures of a Pixel Fold export in 3D from the art this daemon downloads for the mirror.
        AndroidFoldArt.register(dataDirectory: configuration.dataDirectory)
        #endif
        // The first line of every daemon: which build, where its data is, who started it.
        logger.notice("Daemon starting", [
            "pid": .public(ProcessInfo.processInfo.processIdentifier),
            "build": .private(TrailBuildIdentity.current ?? "unknown"),
            "home": .private(configuration.dataDirectory.path),
            "traild": .private(Bundle.main.executableURL?.path ?? "unknown"),
            "managed": .public(configuration.managedLaunch),
            "os": .private(ProcessInfo.processInfo.operatingSystemVersionString),
        ])
        guard configuration.bindHost == "127.0.0.1" else {
            throw TrailError(
                code: .forbidden,
                message: "The daemon must bind to the IPv4 loopback interface."
            )
        }
        try DaemonProcessDetachment.detachIfManaged(configuration.managedLaunch)

        let resources = try DaemonBootResources.prepare(configuration: configuration)
        defer { reportCleanup(resources.cleanup()) }

        // What Trail changed on a device and must put back, one file per device (0600). It
        // outlives the daemon: the next Session on the device undoes what a dead daemon left.
        let restoreLedger = FileDeviceRestoreLedger(
            directory: configuration.dataDirectory
                .appendingPathComponent("runtime", isDirectory: true)
                .appendingPathComponent("device-restore", isDirectory: true)
        )
        // Plugging a device turns its Wi-Fi on only when the user asked (default off): one policy,
        // shared by the iOS and Android adapters, fed from `devices/preferences.json`.
        let wirelessOnPlug = WirelessOnPlugPolicy()
        // Local Network is asked only after the user's Wi-Fi gesture (or the remote access they turn on):
        // the Bonjour browses and the adb server's mDNS wait for this intent, which a past gesture restores.
        let localNetwork = LocalNetworkIntent()
        ADBLocalNetworkEnvironment.bind(localNetwork)
        let physicalDevicePreferences = PhysicalDevicePreferencesController(
            store: FilePhysicalDevicePreferencesStore(dataDirectory: configuration.dataDirectory),
            wirelessOnPlug: wirelessOnPlug,
            localNetwork: localNetwork
        )
        await physicalDevicePreferences.load()
        // System Audio Recording (the device's sound in a video) is asked only by the gesture that turns the
        // setting on; tap-creating providers ask this gate first.
        let systemAudio = SystemAudioRecordingIntent(probe: SystemAudioTapProbe.run)
        SystemAudioRecordingEnvironment.bind(systemAudio)
        // Every Trail on this Mac sees the same devices; one drives a device at a time.
        let ownershipRegistry = FileDeviceOwnershipRegistry(
            directory: TrailDeviceOwnersDirectory.resolve(environment: environment),
            dataHome: configuration.dataDirectory
        )
        let platform = makePlatform(
            configuration: configuration,
            wirelessOnPlug: wirelessOnPlug,
            localNetwork: localNetwork,
            ownershipRegistry: ownershipRegistry,
            adbInUseByAnotherTrail: { [ownershipRegistry] in
                ownershipRegistry.anotherTrailHoldsDevice(in: [.androidDevice, .androidEmulator])
            }
        )
        // Nothing Trail writes into a Simulator may outlive Trail: a slim boot whose undo never
        // ran is undone here, before any device is touched.
        await platform.recoverPendingWork()
        let runtimeService = try DaemonRuntimeService(
            daemonBootID: resources.daemonBootID,
            adapters: platform.adapters,
            toolProviders: platform.toolProviders,
            lifecycleSink: RuntimeLifecycleLogSink(),
            ownership: ownershipRegistry,
            restoreLedger: restoreLedger,
            deviceCatalogChanges: platform.deviceCatalogChanges,
            // The physical devices the user plugged in once stay listed while unplugged.
            knownDevices: SharedListRecordingKnownDeviceStore(
                base: FileKnownDeviceStore(dataDirectory: configuration.dataDirectory),
                shared: SharedIOSDeviceList.current
            ),
            // Next to the location library: the last location applied to an iOS device, which cannot be read back.
            persistedLocationFile: configuration.dataDirectory
                .appendingPathComponent("location", isDirectory: true)
                .appendingPathComponent("applied-v1.json", isDirectory: false),
            localNetwork: localNetwork
        )
        // A daemon changes only a device it uses: the Wi-Fi-on-plug policy (and the Android input
        // probe) follow the devices with a use request here, never a short command's ownership,
        // so a plug of a device in use elsewhere, or not in use, is left alone.
        let usedFollow = Task {
            let changes = runtimeService.usageChanges()
            func publish() async {
                let used = await runtimeService.deviceUsage().filter { $0.value.requested }.keys
                wirelessOnPlug.setOwned(Set(used))
            }
            await publish()
            for await _ in changes { await publish() }
        }
        defer { usedFollow.cancel() }
        let application = DaemonApplication(
            runtimeService: runtimeService,
            networkTrafficDataDirectory: configuration.dataDirectory,
            deviceFrameCacheDirectory: TrailPaths(dataHome: configuration.dataDirectory).cache
                .appendingPathComponent("device-frames", isDirectory: true),
            productDataDirectory: configuration.dataDirectory,
            physicalDevicePreferences: physicalDevicePreferences,
            systemAudio: systemAudio,
            microphoneProvider: platform.microphoneProvider,
            microphoneDriver: platform.microphoneDriver,
            soundOutputs: platform.soundOutputs,
            simulatorProfileStore: platform.simulatorProfileStore,
            simulatorProfileOperations: platform.simulatorProfileOperations,
            platformSetupProviders: platform.platformSetupProviders,
            // Every Tool provider that can watch its platform for crashes does (crash capture).
            crashEvidenceProviders: platform.toolProviders.compactMap { $0 as? any CrashEvidenceProvider },
            // Every Tool provider with a passive Session generation companion runs per started device.
            sessionGenerationCompanions: platform.toolProviders.compactMap { $0 as? any SessionGenerationCompanion },
            // Road routing, place search and address lookup: MapKit on macOS (the daemon serves the
            // main queue, so it works without a UI); elsewhere the application reports the
            // capability unavailable until another resolver conforms to `LocationGeoService`.
            locationGeo: Self.makeLocationGeoService()
        )
        await application.startDeviceFollow()
        // A simulator created, or a runtime installed, outside Trail re-detects the setup state.
        await application.platformSetup.startObservingProviders()
        // Previews drawn by an older daemon are drawn again, in the background.
        let previews = Task(priority: .utility) { await application.refreshStalePreviews() }
        defer { previews.cancel() }
        // Off unless `TRAIL_SPAWN_LEDGER=1`: then one window of host spawns per minute goes to
        // the data directory.
        let spawnLedger = Task(priority: .utility) {
            await SpawnLedgerReporter(directory: configuration.dataDirectory).run()
        }
        defer { spawnLedger.cancel() }

        let terminationRequests = await relayTerminationSignals(resources: resources)
        defer { terminationRequests.relay.cancel() }
        let exitWatchdog = watchListenerTeardown(of: application, resources: resources)
        defer { exitWatchdog.cancel() }

        // Trail Remote (iPhone and iPad): off by default; a separate TLS listener with its own
        // policy when the user turns it on. The loopback listener above is unaffected.
        let remoteListener = RemoteHostTransport(
            application: application,
            maximumWebSocketMessageBytes: DaemonHostTransport.defaultMaximumWebSocketMessageBytes,
            logger: TrailLogger(.daemon, "remote-access")
        )
        let remoteAccess = RemoteAccessService(
            directory: configuration.dataDirectory
                .appendingPathComponent("runtime", isDirectory: true)
                .appendingPathComponent("remote-access", isDirectory: true),
            listener: remoteListener
        )
        await remoteListener.attach(remoteAccess)

        try await DaemonHostTransport.run(
            application: application,
            token: resources.bearerToken,
            port: configuration.bindPort,
            logger: logger,
            terminationRequests: terminationRequests.stream,
            onListening: { port in
                _ = try resources.publishReady(port: port)
                logger.notice("Daemon listening", ["port": .public(port), "boot": .id(resources.daemonBootID)])
                // Remote access left on comes back once this daemon is ready.
                Task { await remoteAccess.restore() }
                Task { await application.networkSharing.restore() }
            },
            onShutdownRequested: {
                // DaemonHostTransport invokes this only after Runtime and listener teardown.
                await remoteListener.stop()
                await application.networkSharing.stopListening()
                reportCleanup(resources.cleanup())
                logger.notice("Daemon stopped")
            },
            remoteAccess: remoteAccess
        )
        #endif
    }

    #if !os(Windows)
    /// SIGTERM/SIGINT ask the transport for an orderly shutdown. A second signal means the
    /// orderly path is stuck: clean this boot's registry and exit instead of ignoring it.
    private static func relayTerminationSignals(
        resources: DaemonBootResources
    ) async -> (stream: AsyncStream<DaemonTerminationRequest>, relay: Task<Void, Never>) {
        let signals = await UnixSignalsSequence(trapping: .sigterm, .sigint)
        let (stream, continuation) = AsyncStream<DaemonTerminationRequest>.makeStream()
        let relay = Task {
            var forwarded = false
            for await signal in signals {
                guard forwarded else {
                    forwarded = true
                    continuation.yield(DaemonTerminationRequest(signal: signal.description))
                    continue
                }
                logger.warning(
                    "Second termination signal during shutdown; exiting without draining",
                    ["signal": .private(signal.description)]
                )
                reportCleanup(resources.cleanup())
                terminateProcess(with: 128 + signal.rawValue)
            }
            continuation.finish()
        }
        return (stream, relay)
    }

    /// Once the Runtime has drained, the listener only has to stop before the process exits.
    /// A connection that ignores cancellation could hold that forever with the daemon already
    /// unusable; past the grace period this boot's registry is cleaned and the process exits.
    private static func watchListenerTeardown(
        of application: DaemonApplication,
        resources: DaemonBootResources
    ) -> Task<Void, Never> {
        Task {
            await application.waitUntilShutdownFinished()
            do {
                try await Task.sleep(for: listenerTeardownGrace)
            } catch {
                return
            }
            logger.error(
                "Listener did not stop after shutdown; exiting",
                ["grace": .public(listenerTeardownGrace)]
            )
            reportCleanup(resources.cleanup())
            terminateProcess(with: 1)
        }
    }

    private static let listenerTeardownGrace: Duration = .seconds(10)

    #if os(macOS)
    /// The iOS Simulator's and the Android Emulator's microphones. Both play the Mac's input
    /// through the same capture, so either answers the Mac's authorization.
    private static func microphoneProviders() -> MicrophoneProviders {
        // Trail Microphone is the simulators' input: playing it would send the device back to itself.
        let mac = HostMicrophone.mac(excluding: [TrailMicrophoneDriver.deviceUID, TrailMicrophoneDriver.feedUID])
        let ios = IOSSimulatorMicrophoneProvider(host: mac)
        return MicrophoneProviders(
            [
                .iOSSimulator: ios,
                .androidEmulator: AndroidEmulatorMicrophoneProvider(prepare: MicrophoneAudio.prepare, host: mac),
            ],
            host: ios
        )
    }
    #endif

    private struct PlatformComposition {
        let adapters: [any SessionAdapter]
        let toolProviders: [any ToolProvider]
        var microphoneProvider: (any MicrophoneProvider)?
        var microphoneDriver: (any DaemonMicrophoneDriverControlling)?
        var soundOutputs = DaemonSoundOutputs()
        /// Work a previous daemon left unfinished on a device, undone before this one serves.
        var recoverPendingWork: @Sendable () async -> Void = {}
        /// How Trail runs Simulators: the config everyone shares, and the platform that applies it.
        var simulatorProfileStore: (any SimulatorProfileConfiguring)?
        var simulatorProfileOperations: (any SimulatorProfileOperating)?
        /// What each platform needs before it has a device (iOS runtime and simulator, later Android).
        var platformSetupProviders: [any PlatformSetupProvider] = []
        /// The host's signals that a device appeared, left, or changed state.
        var deviceCatalogChanges: DaemonDeviceCatalogChanges = .noHostSignals
    }

    private static let deviceCatalogLogger = TrailLogger(.daemon, "device-catalog")

    /// adb's own device tracking (`host:track-devices-l`): no `adb devices` poll.
    private static let androidDeviceChanges = DaemonDeviceCatalogChanges {
        AndroidAdbDeviceTracker(log: { message in
            TrailDaemonBootstrap.deviceCatalogLogger.debug("\(message, privacy: .private)")
        }).changes()
    }

    /// Nil when no adb executable is found: physical devices are still listed, without Sessions.
    private static func androidDeviceRunnerSetup(
        artifactInputs configuration: AndroidEmulatorConfiguration
    ) -> AndroidDeviceRunnerSetup? {
        do {
            let tools = try AndroidHostToolResolver().resolve(
                overrides: AndroidHostToolOverrides(),
                environment: .process
            )
            return AndroidDeviceRunnerSetup(
                adbPath: tools.adb.executablePath,
                artifactInputs: configuration.artifactInputs,
                guestPort: configuration.guestPort,
                unlockPollIntervalNanoseconds: configuration.unlockPollIntervalNanoseconds,
                scrcpyCacheDirectory: configuration.dataDirectory
                    .appendingPathComponent("cache", isDirectory: true)
                    .appendingPathComponent("scrcpy", isDirectory: true),
                rotationJournalDirectory: configuration.dataDirectory
                    .appendingPathComponent("android-rotation", isDirectory: true),
                dataDirectory: configuration.dataDirectory
            )
        } catch {
            deviceCatalogLogger.debug("android device Sessions unavailable: adb not resolved", ["error": .error(error)])
            return nil
        }
    }

    private static func makePlatform(
        configuration: TrailDaemonConfiguration,
        wirelessOnPlug: WirelessOnPlugPolicy,
        localNetwork: LocalNetworkIntent,
        ownershipRegistry: FileDeviceOwnershipRegistry,
        adbInUseByAnotherTrail: @escaping @Sendable () async -> Bool
    ) -> PlatformComposition {
        let androidRoot = configuration.runnerAndroidSourceDirectory
        // Trail plays the sound of the emulators it starts, where the person chose; only this daemon's own.
        #if os(macOS)
        let soundOwner = configuration.dataDirectory.standardizedFileURL.path
        let emulatorLauncher: (any AndroidEmulatorLaunching)? = LocalAndroidEmulatorLauncher(soundOwner: soundOwner)
        #else
        let emulatorLauncher: (any AndroidEmulatorLaunching)? = nil
        #endif
        let androidAdapter = AndroidEmulatorAdapter(
            configuration: AndroidEmulatorConfiguration(
                dataDirectory: configuration.dataDirectory,
                developmentArtifactDirectory: configuration.runnerAndroidDevelopmentArtifactDirectory,
                packagedArtifactDirectory: androidRoot
                    .appendingPathComponent("Artifacts", isDirectory: true)
            ),
            emulatorLauncher: emulatorLauncher,
            // The same adb tracking that feeds the device catalog: start and restart waits follow
            // the device list instead of reading it on a beat.
            deviceChanges: {
                AndroidAdbDeviceTracker(log: { message in
                    TrailDaemonBootstrap.deviceCatalogLogger.debug("\(message, privacy: .private)")
                }).changes()
            }
        )
        // Physical Android devices: presence pushed by the adb server, never polled;
        // Sessions install the emulator's Runner APK with the same adb.
        let androidDeviceAdapter = AndroidDeviceAdapter(runnerSetup: Self.androidDeviceRunnerSetup(
            artifactInputs: AndroidEmulatorConfiguration(
                dataDirectory: configuration.dataDirectory,
                developmentArtifactDirectory: configuration.runnerAndroidDevelopmentArtifactDirectory,
                packagedArtifactDirectory: androidRoot
                    .appendingPathComponent("Artifacts", isDirectory: true)
            )
        ), adbServerRecord: TrailADBServerRecordFile.resolve(), wirelessOnPlug: wirelessOnPlug,
        localNetwork: localNetwork, adbInUseByAnotherTrail: adbInUseByAnotherTrail)
        let androidToolsProvider = AndroidEmulatorToolsProvider(
            configuration: AndroidEmulatorConfiguration(
                dataDirectory: configuration.dataDirectory,
                developmentArtifactDirectory: configuration.runnerAndroidDevelopmentArtifactDirectory,
                packagedArtifactDirectory: androidRoot
                    .appendingPathComponent("Artifacts", isDirectory: true)
            ),
            hostCameraInventory: Self.hostCameraInventory
        )
        let androidDeviceToolsProvider = AndroidDeviceToolsProvider(
            adapter: androidDeviceAdapter,
            dataDirectory: configuration.dataDirectory,
            deviceChanges: AndroidEmulatorToolsProvider.adbDeviceChanges
        )
        #if os(macOS)
        let adapterConfiguration = IOSSimulatorConfiguration(
            dataDirectory: configuration.dataDirectory
        )
        // One owner for the Simulator profile; the environment only seeds a Trail that has never
        // been told anything.
        let profileStore = DaemonSimulatorProfileStore(
            dataDirectory: configuration.dataDirectory,
            seed: SimulatorSlimEnvironment.seedConfig()
        )
        let commandExecutor = SubprocessCommandExecutor()
        // The hooks are built on their own from the iOS sources' TrailHooks folder.
        let hooksLibrary = IOSHooksLibraryBuilder(
            sourceDirectory: configuration.iosSourceDirectory
                .appendingPathComponent("TrailHooks", isDirectory: true),
            cacheDirectory: TrailPaths(dataHome: configuration.dataDirectory).cache
                .appendingPathComponent("ios-hooks", isDirectory: true),
            xcrunPath: adapterConfiguration.xcrunPath,
            commandExecutor: commandExecutor
        )
        let hooksCoordinator = IOSSimulatorHooksCoordinator(
            configuration: adapterConfiguration,
            commandExecutor: commandExecutor,
            resolveDylib: { try await hooksLibrary.library() },
            dylibAvailability: { hooksLibrary.canProvide() }
        )
        if hooksLibrary.canProvide() {
            Task(priority: .utility) {
                do {
                    _ = try await hooksLibrary.library()
                } catch {
                    logger.debug(
                        "iOS hooks warm-up build failed",
                        ["error.type": .type(of: error), "error": .error(error)]
                    )
                }
            }
        }
        let iosAdapter = IOSSimulatorAdapter(
            configuration: adapterConfiguration,
            commandExecutor: commandExecutor,
            profileConfiguration: profileStore
        )
        // Perception and element targeting read the host accessibility tree. The reader lives in
        // TrailIOSSimulatorTools, which depends on the adapter's module, so this is where the two
        // meet. Without it iOS Perception and element input are unavailable.
        iosAdapter.useAccessibilitySurface(IOSAccessibilitySurfaceAdapter())
        var adapters: [any SessionAdapter] = [iosAdapter, androidAdapter, androidDeviceAdapter]
        var deviceChangeSources = [
            // CoreSimulator's device set files: no `simctl list` poll.
            DaemonDeviceCatalogChanges { IOSSimulatorDeviceSetWatcher.changes() },
            androidDeviceChanges,
            DaemonDeviceCatalogChanges { androidDeviceAdapter.catalogChanges() },
        ]
        #if canImport(TrailIOSDeviceIDevice)
        // Physical iPhones: usbmuxd Listen is the presence signal, the Rust library reads
        // lockdown and opens Session generations (tunnel + RSD). Absent when the Rust library was
        // not built (scripts/build-trail-idevice.sh).
        // iPhones on Wi-Fi come from the direct path, not usbmuxd: Bonjour + pair record + heartbeat. Its candidates
        // are the iPhones Trail remembers plus the ones usbmuxd lists.
        let knownDevices = FileKnownDeviceStore(dataDirectory: configuration.dataDirectory)
        // An advert has no UDID, so more candidates are what finds an iPhone in a fresh data folder:
        // this folder's known devices, the list every Trail on the Mac shares (not read with TRAIL_HOME
        // set), and, only when an advertisement matched nobody, CoreDevice's paired devices (`devicectl`, Xcode
        // only, at most once a minute and bounded by a few seconds because the discovery actor awaits it).
        let sharedIOSDevices = SharedIOSDeviceList.current
        let devicectlDevices = IOSDevicectlDeviceSource(lister: XcrunDevicectlLister())
        let networkDiscovery = IOSNetworkDiscovery(
            transport: IDeviceDirectNetworkTransport(),
            pairRecords: USBMuxdClient(),
            knownUDIDs: {
                var udids = await knownDevices.load()
                    .filter { $0.deviceID.namespace == .iOSDevice }
                    .map(\.deviceID.nativeIdentifier)
                udids += await sharedIOSDevices.udids()
                return Array(Set(udids))
            },
            pairedUDIDs: { await devicectlDevices.pairedUDIDs() },
            heartbeatLease: FileIOSNetworkHeartbeatLease(registry: ownershipRegistry)
        )
        let physicalIOSAdapter = IOSDeviceAdapter(
            lockdown: IDeviceLockdownReader(),
            generations: IDeviceGenerationOpener(),
            wireless: IDeviceLockdownReader(),
            ddiStatus: IDeviceLockdownReader(),
            libraryABI: {
                IOSLibraryABI(
                    linked: TrailIDeviceLibrary.linkedABIVersion(),
                    expected: TrailIDeviceLibrary.expectedABIVersion
                )
            },
            wirelessOnPlug: wirelessOnPlug,
            presence: IOSDevicePresenceMonitor(discovery: networkDiscovery, localNetwork: localNetwork),
            mediaMarkerDirectory: configuration.dataDirectory.appendingPathComponent("ios-device-media", isDirectory: true),
            hostInstaller: XcrunDevicectlInstaller(executor: commandExecutor)
        )
        adapters.append(physicalIOSAdapter)
        deviceChangeSources.append(DaemonDeviceCatalogChanges { physicalIOSAdapter.catalogChanges() })
        #endif
        return PlatformComposition(
            adapters: adapters,
            toolProviders: [
                IOSSimulatorToolsProvider(
                    configuration: adapterConfiguration,
                    commandExecutor: commandExecutor,
                    hooksCoordinator: hooksCoordinator,
                    profileConfiguration: profileStore,
                    statusBarClock: iosAdapter.statusBarClock
                ),
                IOSDeviceToolsProvider(
                    crashes: IOSDeviceCrashConfiguration(
                        reportsDirectory: configuration.dataDirectory
                            .appendingPathComponent("ios-device-crashes", isDirectory: true)
                    )
                ),
                androidToolsProvider,
                androidDeviceToolsProvider,
            ],
            microphoneProvider: Self.microphoneProviders(),
            microphoneDriver: MicrophoneDriverAdapter(driver: TrailMicrophoneDriver(
                sourceDirectory: configuration.iosSourceDirectory
                    .appendingPathComponent("TrailMicrophone", isDirectory: true),
                prebuiltBundle: configuration.microphoneDriverBundle,
                cacheDirectory: TrailPaths(dataHome: configuration.dataDirectory).cache
                    .appendingPathComponent("microphone-driver", isDirectory: true),
                commandExecutor: commandExecutor
            )),
            soundOutputs: DaemonSoundOutputs(
                provider: SoundOutputProviders(providers: [
                    .iOSSimulator: IOSSimulatorSoundOutputProvider(),
                    .androidEmulator: AndroidEmulatorSoundOutputProvider(
                        owner: soundOwner, player: { HostSoundPlayer(output: $0) }
                    ),
                ]),
                host: .mac(excluding: [
                    TrailMicrophoneDriver.deviceUID, TrailMicrophoneDriver.feedUID, TrailMicrophoneDriver.silentUID,
                ])
            ),
            recoverPendingWork: { await iosAdapter.recoverPendingSlimBoots() },
            simulatorProfileStore: profileStore,
            simulatorProfileOperations: iosAdapter,
            platformSetupProviders: [
                // The same Xcode discovery the adapter uses (DEVELOPER_DIR, then xcode-select).
                IOSPlatformSetupProvider(
                    resolver: IOSSimulatorToolchainResolver(),
                    index: SimulatorDownloadIndex(
                        cacheFile: TrailPaths(dataHome: configuration.dataDirectory).cache
                            .appendingPathComponent("simulator-index.plist", isDirectory: false)
                    )
                ),
                // Android tools, system image and AVD without Android Studio; an update of the
                // emulator waits while one runs (deviceInUse).
                AndroidPlatformSetupProvider(
                    cacheDirectory: TrailPaths(dataHome: configuration.dataDirectory).cache
                        .appendingPathComponent("android-repository", isDirectory: true),
                    runningEmulator: {
                        do {
                            return try await androidAdapter.discoverDevices()
                                .first { $0.observedState == .started || $0.observedState == .transitioning }?
                                .deviceID.rawValue
                        } catch {
                            TrailDaemonBootstrap.deviceCatalogLogger.debug(
                                "Platform setup could not read the running emulators: \(error: error)"
                            )
                            return nil
                        }
                    }
                ),
            ],
            deviceCatalogChanges: .merging(deviceChangeSources)
        )
        #else
        return PlatformComposition(
            adapters: [androidAdapter, androidDeviceAdapter],
            toolProviders: [androidToolsProvider, androidDeviceToolsProvider],
            deviceCatalogChanges: .merging([
                androidDeviceChanges,
                DaemonDeviceCatalogChanges { androidDeviceAdapter.catalogChanges() },
            ])
        )
        #endif
    }
    #endif

    private static func normalize(_ error: any Error) -> TrailError {
        if let error = error as? TrailError { return error }
        if error is CancellationError {
            return TrailError(
                code: .cancelled,
                message: "The Trail daemon was cancelled."
            )
        }
        return TrailError(
            code: .daemonUnavailable,
            message: "The Trail daemon could not start or shut down cleanly.",
            causes: [.internal]
        )
    }

    private static func reportCleanup(_ failures: [String]) {
        guard !failures.isEmpty else { return }
        logger.error(
            "Daemon boot resource cleanup completed with failures",
            ["failures": .public(failures.count)]
        )
    }

    private static func writeStandardError(_ text: String) {
        do {
            try FileHandle.standardError.write(contentsOf: Data(text.utf8))
        } catch {
            logger.debug(
                "Failed to write the daemon terminal error",
                [
                    "error.type": .type(of: error),
                ]
            )
        }
    }

    private static func terminateProcess(with code: Int32) -> Never {
        #if canImport(Darwin)
        Darwin.exit(code)
        #elseif canImport(Glibc)
        Glibc.exit(code)
        #elseif canImport(WinSDK)
        ExitProcess(UInt32(bitPattern: code))
        #else
        fatalError("traild terminated with exit code \(code)")
        #endif
    }
}

extension TrailDaemonBootstrap {
    /// The Mac's camera grant and inventory, shared by every platform's Camera provider.
    static var hostCameraInventory: (any HostCameraInventory)? {
        #if os(macOS)
        SystemHostCameraInventory()
        #else
        nil
        #endif
    }
}

#if os(macOS)
/// Serves the daemon's driver operations from the Core Audio driver.
private struct MicrophoneDriverAdapter: DaemonMicrophoneDriverControlling {
    let driver: TrailMicrophoneDriver

    func status() async -> DaemonMicrophoneDriverStatus {
        Self.map(await driver.status())
    }

    func install() async throws -> DaemonMicrophoneDriverStatus {
        Self.map(try await driver.install())
    }

    func remove() async throws -> DaemonMicrophoneDriverStatus {
        Self.map(try await driver.remove())
    }

    func simulatorsWithoutSound(udids: Set<String>) -> Set<String> {
        IOSSimulatorSound.simulatorsWithoutSound(udids: udids)
    }

    private static func map(_ status: TrailMicrophoneDriver.Status) -> DaemonMicrophoneDriverStatus {
        switch status {
        case .installed: .installed
        case .missing: .missing
        case .outdated: .outdated
        case .notLoaded: .notLoaded
        }
    }
}
#endif

#if os(macOS) && canImport(TrailIOSDeviceIDevice)
/// Bridges `FileDeviceOwnershipRegistry`'s heartbeat lock into `TrailIOSDevice.IOSNetworkDiscovery`.
private final class FileIOSNetworkHeartbeatLease: IOSNetworkHeartbeatLease {
    private let registry: FileDeviceOwnershipRegistry

    init(registry: FileDeviceOwnershipRegistry) {
        self.registry = registry
    }

    func acquire(udid: String) -> (any IOSNetworkHeartbeatHold)? {
        guard let deviceID = try? DeviceID(namespace: .iOSDevice, nativeIdentifier: udid),
              let ownership = registry.acquireHeartbeat(deviceID)
        else { return nil }
        return Hold(ownership: ownership)
    }

    func changes() -> AsyncStream<Void> {
        registry.holderChanges()
    }

    func watchReleaseRequests(_ release: @escaping @Sendable (_ udid: String) async -> Void) {
        registry.watchHeartbeatReleaseRequests { deviceID in
            guard deviceID.namespace == .iOSDevice else { return }
            await release(deviceID.nativeIdentifier)
        }
    }

    private final class Hold: IOSNetworkHeartbeatHold {
        private let ownership: any DeviceOwnership

        init(ownership: any DeviceOwnership) {
            self.ownership = ownership
        }

        func release() {
            ownership.release()
        }
    }
}
#endif
