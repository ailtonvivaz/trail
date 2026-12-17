import Foundation
import Synchronization
import TrailAndroidADB
import TrailAndroidShared
import TrailRuntime

/// How Sessions on physical Android devices get their Runner: the same APK and adb the
/// emulator uses, resolved by the daemon.
public struct AndroidDeviceRunnerSetup: Sendable {
    public let adbPath: String
    public let artifactInputs: AndroidRunnerArtifactInputs
    public let guestPort: UInt16
    /// How often a Session waiting for the first unlock after a boot reads the user's storage
    /// (the Runner cannot start before it; no signal reports it).
    public let unlockPollIntervalNanoseconds: UInt64
    /// Where the pinned scrcpy server jar is kept once downloaded and checked (SHA-256); nil
    /// leaves the Session without a mirror and without input before the Runner.
    public let scrcpyCacheDirectory: URL?
    public let rotationJournalDirectory: URL?
    /// Where Trail stores TalkBack restore records for physical Android devices.
    public let dataDirectory: URL?
    /// How long `restartDevice` waits for a rebooted physical device to return with a new `boot_id`
    /// and complete booting (`sys.boot_completed == 1`).
    public let rebootTimeoutNanoseconds: UInt64
    /// How often `restartDevice` checks `sys.boot_completed` once the new boot appears over adb.
    public let bootCompletedPollIntervalNanoseconds: UInt64

    public init(
        adbPath: String,
        artifactInputs: AndroidRunnerArtifactInputs,
        guestPort: UInt16,
        unlockPollIntervalNanoseconds: UInt64 = 1_000_000_000,
        scrcpyCacheDirectory: URL? = nil,
        rotationJournalDirectory: URL? = nil,
        dataDirectory: URL? = nil,
        rebootTimeoutNanoseconds: UInt64 = 120_000_000_000,
        bootCompletedPollIntervalNanoseconds: UInt64 = 500_000_000
    ) {
        self.adbPath = adbPath
        self.artifactInputs = artifactInputs
        self.guestPort = guestPort
        self.unlockPollIntervalNanoseconds = unlockPollIntervalNanoseconds
        self.scrcpyCacheDirectory = scrcpyCacheDirectory
        self.rotationJournalDirectory = rotationJournalDirectory
        self.dataDirectory = dataDirectory
        self.rebootTimeoutNanoseconds = rebootTimeoutNanoseconds
        self.bootCompletedPollIntervalNanoseconds = bootCompletedPollIntervalNanoseconds
    }
}

/// Session adapter of physical Android devices (`android-device:<ro.serialno>`).
///
/// Presence comes pushed from the adb server (`track-devices-l`), identity is read once per
/// transport, and nothing is polled. A Session is one Runner generation on one adb route
/// (`AndroidDeviceSessionConnection`). Trail never powers a physical device on or off:
/// `startDevice` and `stopDevice` keep the protocol defaults, which only succeed as a no-op on a
/// device already in that state and otherwise throw `capabilityUnavailable`.
public final class AndroidDeviceAdapter: SessionAdapter, Sendable {
    public let adapterID = "android-device"
    public let namespace = DeviceNamespace.androidDevice

    /// How long the first discovery waits for adb's first answer and the identity reads it starts.
    /// Measured on the moto g54: the whole inventory settles in ~210 ms over USB.
    static let discoverySettleNanoseconds: UInt64 = 1_500_000_000

    private static let logger = TrailLogger(.android, "device.discovery")

    private let presence: AndroidPhysicalDevicePresence
    /// One store for every generation: the jar is checked and written once per process.
    private let scrcpyArtifactStore = AndroidScrcpyServerArtifactStore()
    private let clock: any RuntimeClock
    /// The adb route each live generation rides on (bound at `createSession`). A
    /// generation is tied to one transport id: a replug or a Wi‑Fi reconnect is a new transport.
    private let liveRoutes = Mutex<[DeviceID: AndroidPhysicalRoute]>([:])
    /// Nil: Sessions are unavailable (no adb executable or Runner configured).
    private let runnerSetup: AndroidDeviceRunnerSetup?
    private let commandExecutor: any AndroidCommandExecuting
    private let artifactMaterializer: any AndroidRunnerArtifactMaterializing
    private let installer: any AndroidRunnerInstalling
    private let processSupervisor: AndroidRunnerProcessSupervisor

    /// Devices that were out of this daemon's hands since their last generation
    /// (`SessionAdapter.deviceReturned`): their next Session checks the Runner install again.
    private let returnedDevices = Mutex<Set<DeviceID>>([])

    public func deviceReturned(_ deviceID: DeviceID) async {
        returnedDevices.withLock { _ = $0.insert(deviceID) }
    }

    /// Forgets the healthy install remembered for `serial` when the device came back from another
    /// Trail or a disconnection: that Trail may have put its own Runner there.
    private func forgetInstallIfReturned(_ deviceID: DeviceID, serial: String) async {
        guard returnedDevices.withLock({ $0.remove(deviceID) != nil }) else { return }
        AndroidLog.runner.debug(
            "android_runner_install_record_forgotten device=\(deviceID, privacy: .public) why=device_returned"
        )
        await installer.invalidate(serial: serial)
    }
    private let sessionOpener: any AndroidRunnerSessionOpening
    private let state = AndroidRunnerGenerationState(deviceKind: "Android device")
    private let serverVersionReader: any ADBServerVersionReading
    private let deviceShell: any AndroidDeviceShellRunning
    /// Set once the adapter used its single `adb start-server`.
    private let serverStartClaimed = Mutex(false)
    /// Pairing, Wi‑Fi connection and reconnect (`PhysicalDevicePairingAdapter`).
    let wireless: AndroidWirelessPairing
    /// Knows who started the adb server and restarts it; nil without a record file (no steward).
    let adbServerSteward: AndroidADBServerSteward?
    /// Carries which devices this daemon owns: only those get the input probe of the readiness check.
    let wirelessOnPlug: WirelessOnPlugPolicy
    /// Restarts a server a quit Trail left, by itself, when Local Network access is denied.
    let localNetworkRecovery: AndroidLocalNetworkRecovery?
    /// The user's Wi-Fi gesture (see `LocalNetworkIntent`).
    let localNetwork: LocalNetworkIntent

    public convenience init(
        runnerSetup: AndroidDeviceRunnerSetup? = nil,
        presence: AndroidPhysicalDevicePresence = AndroidPhysicalDevicePresence(),
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        adbServerRecord: URL? = nil,
        wirelessOnPlug: WirelessOnPlugPolicy = WirelessOnPlugPolicy(),
        localNetwork: LocalNetworkIntent = LocalNetworkIntent(),
        adbInUseByAnotherTrail: @escaping @Sendable () async -> Bool = { false }
    ) {
        let executor = AndroidSubprocessCommandExecutor()
        self.init(
            runnerSetup: runnerSetup,
            presence: presence,
            clock: clock,
            commandExecutor: executor,
            artifactMaterializer: AndroidRunnerArtifactMaterializer(),
            installer: AndroidRunnerInstaller(commandExecutor: executor),
            processSupervisor: AndroidRunnerProcessSupervisor(commandExecutor: executor),
            sessionOpener: AndroidRunnerSessionOpener(clock: clock),
            wirelessServiceBrowser: defaultADBServiceBrowser(),
            adbServerRecord: adbServerRecord,
            wirelessOnPlug: wirelessOnPlug,
            localNetwork: localNetwork,
            adbInUseByAnotherTrail: adbInUseByAnotherTrail
        )
    }

    package init(
        runnerSetup: AndroidDeviceRunnerSetup?,
        presence: AndroidPhysicalDevicePresence,
        clock: any RuntimeClock,
        commandExecutor: any AndroidCommandExecuting,
        artifactMaterializer: any AndroidRunnerArtifactMaterializing,
        installer: any AndroidRunnerInstalling,
        processSupervisor: AndroidRunnerProcessSupervisor,
        sessionOpener: any AndroidRunnerSessionOpening,
        serverVersionReader: any ADBServerVersionReading = ADBServerClient(),
        deviceShell: any AndroidDeviceShellRunning = ADBServerClient(),
        pairingControl: any ADBPairingControlling = ADBServerClient(),
        // The daemon browses Bonjour for real; tests default to none so they never ask
        // macOS for Local Network.
        wirelessServiceBrowser: any AndroidWirelessServiceBrowsing = AndroidNoWirelessServiceBrowser(),
        adbServerRecord: URL? = nil,
        // Opt-in: the daemon turns a phone's Wi‑Fi on through the cable on each plug only when its setting is on.
        wirelessOnPlug: WirelessOnPlugPolicy = WirelessOnPlugPolicy(),
        // The user's Wi-Fi gesture: Bonjour browse and the adb server's mDNS wait for it.
        localNetwork: LocalNetworkIntent = LocalNetworkIntent(),
        // Whether another Trail drives an Android device through the shared adb server: the
        // automatic server restart leaves it alone while one does.
        adbInUseByAnotherTrail: @escaping @Sendable () async -> Bool = { false }
    ) {
        self.localNetwork = localNetwork
        self.serverVersionReader = serverVersionReader
        self.deviceShell = deviceShell
        self.wirelessOnPlug = wirelessOnPlug
        wireless = AndroidWirelessPairing(
            adb: pairingControl, presence: presence, shell: deviceShell, serviceBrowser: wirelessServiceBrowser,
            wirelessOnPlug: wirelessOnPlug, localNetwork: localNetwork
        )
        self.runnerSetup = runnerSetup
        self.presence = presence
        self.clock = clock
        self.commandExecutor = commandExecutor
        self.artifactMaterializer = artifactMaterializer
        self.installer = installer
        self.processSupervisor = processSupervisor
        self.sessionOpener = sessionOpener
        if let adbServerRecord {
            let steward = AndroidADBServerSteward(
                adbPath: runnerSetup?.adbPath,
                executor: commandExecutor,
                store: AndroidADBServerRecordStore(file: adbServerRecord),
                processes: SystemProcessInspector(executor: commandExecutor),
                anotherTrailUsesADB: adbInUseByAnotherTrail
            )
            adbServerSteward = steward
            localNetworkRecovery = AndroidLocalNetworkRecovery(steward: steward, evidence: wireless, localNetwork: localNetwork)
        } else {
            adbServerSteward = nil
            localNetworkRecovery = nil
        }
    }

    deinit { localNetworkRecovery?.stop() }

    /// Fires when a physical device appears, disappears, changes route or finishes identifying.
    /// Opening it starts the presence, so the daemon's catalog watch keeps adb tracking alive.
    public func catalogChanges() -> AsyncStream<Void> {
        let presence = presence
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let wireless = wireless
        let recovery = localNetworkRecovery
        let relay = Task {
            await presence.start()
            await wireless.startReconnectWatch()
            recovery?.start()
            for await _ in await presence.updates() { continuation.yield() }
            continuation.finish()
        }
        continuation.onTermination = { @Sendable _ in relay.cancel() }
        return stream
    }

    public func discoverDevices() async throws -> [DeviceDescriptor] {
        await presence.start()
        let snapshot = await presence.settled(timeoutNanoseconds: Self.discoverySettleNanoseconds)
        let observedAt = clock.now()
        var descriptors: [DeviceDescriptor] = []
        for observation in snapshot.devices {
            do {
                descriptors.append(
                    try AndroidDeviceDescriptorMapper.descriptor(
                        observation: observation,
                        sessionRoute: liveRoutes.withLock { $0[observation.deviceID] },
                        observedMonotonicNanoseconds: observedAt
                    )
                )
            } catch {
                Self.logger.debug(
                    "physical device skipped: its descriptor is invalid",
                    ["device": .id(observation.serialNumber), "error.type": .type(of: error), "error": .error(error)]
                )
            }
        }
        return descriptors.sorted(by: { $0.deviceID < $1.deviceID })
    }

    /// The adb of the SDK, as it reports itself (`android_sdk`), nil without a configured adb.
    public func hostToolchainEvidence() async -> HostToolchainEvidence? {
        await hostReadinessChecks().toolchainEvidence()
    }

    /// The Doctor's host checks, then the device inventory. A silent adb server makes the probe
    /// `unavailable`; the adapter starts the SDK's server once if nothing listens
    /// and never kills or restarts one.
    public func probeHostReadiness() async throws -> HostReadinessProbe {
        let outcome = try await hostReadinessChecks().run()
        // Without a resolved adb the Android toolchain is absent (the emulator adapter reports that
        // as not configured): a silent server then only means no device, never an unavailable
        // platform that would degrade a Mac running iOS alone.
        guard outcome.serverReachable || runnerSetup == nil else {
            return try HostReadinessProbe.unavailable(
                adapterID: adapterID,
                namespace: namespace,
                diagnostic: outcome.serverDiagnostic ?? SafeDiagnostic(
                    code: "adb_server_unavailable",
                    message: "The adb server is not running on port 5037."
                ),
                toolchain: outcome.toolchain,
                hostChecks: outcome.hostChecks
            )
        }
        var devices: [DeviceDescriptor] = []
        var physicalDevices: [PhysicalDeviceReadiness] = []
        if outcome.serverReachable {
            devices = try await discoverDevices()
            // `discoverDevices` just settled the presence: this is the inventory it mapped.
            let observations = await presence.current().devices
            physicalDevices = try await AndroidDeviceReadinessChecks(
                shell: deviceShell,
                mayProbeInput: { [wirelessOnPlug] in wirelessOnPlug.mayChange($0) }
            )
                .run(observations: observations)
        }
        return try HostReadinessProbe.discovery(
            adapterID: adapterID,
            namespace: namespace,
            devices: devices,
            toolchain: outcome.toolchain,
            hostChecks: outcome.hostChecks,
            physicalDevices: physicalDevices
        )
    }

    private func hostReadinessChecks() -> AndroidHostReadinessChecks {
        var recordServerStart: (@Sendable (Date) async -> Void)?
        var adbServerStarter: (@Sendable () async -> AndroidADBServerStarter)?
        if let steward = adbServerSteward {
            recordServerStart = { since in await steward.recordStartedServer(since: since) }
            adbServerStarter = { await steward.starter() }
        }
        return AndroidHostReadinessChecks(
            adbPath: runnerSetup?.adbPath,
            serverReader: serverVersionReader,
            executor: commandExecutor,
            claimServerStart: { [self] in claimServerStart() },
            // Until the user's Wi-Fi gesture the server starts without mDNS on purpose: not a fault to report.
            mdns: localNetwork.isGranted ? wireless.adb : nil,
            localNetwork: { [wireless] in await wireless.localNetworkEvidence() },
            recordServerStart: recordServerStart,
            adbServerStarter: adbServerStarter
        )
    }

    /// True exactly once per adapter: the single `adb start-server` it is allowed.
    private func claimServerStart() -> Bool {
        serverStartClaimed.withLock { claimed in
            if claimed { return false }
            claimed = true
            return true
        }
    }

    public func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID.namespace == namespace,
              let device = try await discoverDevices().first(where: { $0.deviceID == deviceID })
        else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The physical device was not found.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        return device
    }

    /// From the in-memory presence, never a device round trip.
    public func livePowerState(of deviceID: DeviceID) async -> DeviceObservedState? {
        guard deviceID.namespace == namespace else { return nil }
        let devices = await presence.current().devices
        let liveRoute = liveRoutes.withLock { $0[deviceID] }
        return Self.powerState(
            of: devices.first { $0.deviceID == deviceID },
            liveRoute: liveRoute
        )
    }

    /// From memory: the live generation rides Wi-Fi while a usable USB route of the same boot is
    /// present (always cable priority).
    public func livePreferredRouteAvailable(of deviceID: DeviceID) async -> Bool {
        guard deviceID.namespace == namespace,
              let liveRoute = liveRoutes.withLock({ $0[deviceID] }),
              let token = await state.token(for: deviceID)
        else { return false }
        let devices = await presence.current().devices
        return Self.preferredRouteAvailable(
            of: devices.first { $0.deviceID == deviceID },
            liveRoute: liveRoute,
            bootIdentity: token.bootIdentity
        )
    }

    /// True iff `liveRoute` is a network route and the observation, identity read on `bootIdentity`,
    /// has a usable USB route.
    static func preferredRouteAvailable(
        of observation: AndroidPhysicalDeviceObservation?,
        liveRoute: AndroidPhysicalRoute?,
        bootIdentity: String
    ) -> Bool {
        guard let observation, let liveRoute, liveRoute.transport == .network,
              AndroidDeviceDescriptorMapper.unusableDiagnostic(observation) == nil,
              observation.identity?.bootID == bootIdentity
        else { return false }
        return observation.routes.contains { $0.transport == .usb && $0.state == .device }
    }

    /// Why the device reads `.unavailable` (`powerState`): nil when it is disconnected (its
    /// generation's transport is gone), else what keeps the connected device from being used.
    public func liveUnavailability(of deviceID: DeviceID) async -> SafeDiagnostic? {
        guard deviceID.namespace == namespace else { return nil }
        let devices = await presence.current().devices
        let liveRoute = liveRoutes.withLock { $0[deviceID] }
        return Self.unavailability(of: devices.first { $0.deviceID == deviceID }, liveRoute: liveRoute)
    }

    static func unavailability(
        of observation: AndroidPhysicalDeviceObservation?,
        liveRoute: AndroidPhysicalRoute?
    ) -> SafeDiagnostic? {
        guard let observation else { return nil }
        guard let liveRoute else { return AndroidDeviceDescriptorMapper.unusableDiagnostic(observation) }
        // The generation's own transport, still listed but not usable (authorization revoked).
        guard let listed = observation.routes.first(where: {
            $0.adbSerial == liveRoute.adbSerial && $0.transportID == liveRoute.transportID
        }), listed.state != .device else { return nil }
        let field = [DiagnosticField(key: "adbState", value: AndroidPhysicalDeviceObservation.describe(listed.state))]
        switch listed.state {
        case .unauthorized, .authorizing, .noPermissions:
            return PhysicalDeviceDiagnostic.deviceUntrusted.diagnostic(fields: field)
        default:
            return nil
        }
    }

    /// With a live generation, the answer is for its route: that transport gone or no longer
    /// usable is `.unavailable`, so the Runtime's power watch ends the Session even when another
    /// route (the cable plugged in under a Wi‑Fi Session) is up; the next lease opens a new
    /// generation on what remains. Without one, the descriptor's rule decides (a usable route and a
    /// supported Android is `.started`).
    static func powerState(
        of observation: AndroidPhysicalDeviceObservation?,
        liveRoute: AndroidPhysicalRoute?
    ) -> DeviceObservedState {
        guard let observation else { return .unavailable }
        if let liveRoute {
            let stillUsable = observation.routes.contains {
                $0.adbSerial == liveRoute.adbSerial
                    && $0.transportID == liveRoute.transportID
                    && $0.state == .device
            }
            return stillUsable ? .started : .unavailable
        }
        return AndroidDeviceDescriptorMapper.unusableDiagnostic(observation) == nil ? .started : .unavailable
    }

    /// How long an operation that failed waits for adb's push before deciding its route is still
    /// there: the Runner's socket closes with the cable, the device list follows a moment later.
    static let routeLossSettleNanoseconds: UInt64 = 500_000_000

    /// Whether `route` (a generation's) is gone from the presence, waiting briefly for adb's push.
    func generationRouteLost(_ deviceID: DeviceID, route: AndroidPhysicalRoute) async -> Bool {
        func lost(_ snapshot: AndroidPhysicalPresenceSnapshot) -> Bool {
            Self.powerState(of: snapshot.devices.first { $0.deviceID == deviceID }, liveRoute: route) != .started
        }
        if lost(await presence.current()) { return true }
        let updates = await presence.updates()
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await snapshot in updates where lost(snapshot) { return true }
                return false
            }
            group.addTask {
                do {
                    try await Task.sleep(nanoseconds: Self.routeLossSettleNanoseconds)
                } catch {
                    // adb's push answered first: the other task's result wins.
                    AndroidLog.device.debug("android_device_route_loss_wait_ended error=\(error: error)")
                }
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// The route a new generation rides on; the Session's teardown unbinds it.
    package func bindGeneration(_ deviceID: DeviceID, route: AndroidPhysicalRoute) {
        liveRoutes.withLock { $0[deviceID] = route }
    }

    package func unbindGeneration(_ deviceID: DeviceID) {
        _ = liveRoutes.withLock { $0.removeValue(forKey: deviceID) }
    }

    /// Resolved adb path when configured, for sibling physical Android targets (Tools, Wi-Fi).
    package var resolvedADBPath: String? { runnerSetup?.adbPath }

    /// Resolves the live adb route and boot identity for a physical Android device from in-memory
    /// presence (used by out-of-Session consumers such as CrashEvidenceProvider and recovery).
    package func resolveActiveInstance(
        for deviceID: DeviceID,
        expectedBootIdentity: String? = nil
    ) async throws -> AndroidRunningInstance {
        guard deviceID.namespace == namespace else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The device does not belong to the physical Android adapter.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        await presence.start()
        let snapshot = await presence.settled(timeoutNanoseconds: Self.discoverySettleNanoseconds)
        guard let observation = snapshot.devices.first(where: { $0.deviceID == deviceID }) else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The physical Android device was not found.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        guard AndroidDeviceDescriptorMapper.unusableDiagnostic(observation) == nil,
              let route = observation.activeRoute,
              let bootID = observation.identity?.bootID,
              !bootID.isEmpty
        else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The physical Android device is not ready for adb commands.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        if let expectedBootIdentity, bootID.lowercased() != expectedBootIdentity.lowercased() {
            throw TrailError(
                code: .deviceChanged,
                message: "The physical Android device boot identity changed.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "expectedBootIdentity", value: expectedBootIdentity.lowercased()),
                    .init(key: "actualBootIdentity", value: bootID.lowercased()),
                ]
            )
        }
        return AndroidRunningInstance(deviceID: deviceID, serial: route.adbSerial, bootIdentity: bootID)
    }

    /// All currently usable physical Android instances from in-memory presence, for startup/shutdown
    /// restoration of physical device state.
    package func activeInstances() async -> [AndroidRunningInstance] {
        await presence.start()
        let snapshot = await presence.settled(timeoutNanoseconds: Self.discoverySettleNanoseconds)
        return snapshot.devices.compactMap { observation in
            guard AndroidDeviceDescriptorMapper.unusableDiagnostic(observation) == nil,
                  let route = observation.activeRoute,
                  let bootID = observation.identity?.bootID,
                  !bootID.isEmpty
            else { return nil }
            return AndroidRunningInstance(
                deviceID: observation.deviceID,
                serial: route.adbSerial,
                bootIdentity: bootID
            )
        }
    }

    /// Reboots a physical Android device (`adb reboot`) after the Runtime has cleanly retired any
    /// active Session generation. Waits for a new `boot_id` over `presence` and for
    /// `sys.boot_completed == 1`. Trail never unlocks a physical device: after reboot it comes back
    /// locked (BFU) and the next Session starts in the locked phase until the user unlocks it.
    public func restartDevice(_ deviceID: DeviceID) async throws -> DeviceRestartResult {
        guard deviceID.namespace == namespace else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The physical device was not found.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        guard let runnerSetup else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Restarting a physical Android device requires adb.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        await presence.start()
        let snapshot = await presence.settled(timeoutNanoseconds: Self.discoverySettleNanoseconds)
        guard let observation = snapshot.devices.first(where: { $0.deviceID == deviceID }) else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The physical device was not found.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        guard AndroidDeviceDescriptorMapper.unusableDiagnostic(observation) == nil,
              let route = observation.activeRoute,
              let previousBoot = observation.identity?.bootID,
              !previousBoot.isEmpty
        else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The physical Android device is not ready to restart.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }

        // Subscribe before sending reboot so a fast reconnect is never missed.
        let updates = await presence.updates()
        let rebootCommand = try await commandExecutor.run(
            AndroidCommand(
                executable: runnerSetup.adbPath,
                arguments: ["-s", route.adbSerial, "reboot"],
                outputLimitBytes: 16 * 1_024
            ),
            timeoutNanoseconds: min(runnerSetup.rebootTimeoutNanoseconds, 15_000_000_000)
        )
        guard rebootCommand.termination.succeeded else {
            Self.logger.debug(
                "physical device reboot command failed",
                [
                    "device": .id(deviceID.rawValue),
                    "serial": .private(route.adbSerial),
                    "termination": .private(String(describing: rebootCommand.termination)),
                ]
            )
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android device reboot command failed.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "serial", value: route.adbSerial),
                ]
            )
        }

        let (deadline, overflow) = clock.now().addingReportingOverflow(runnerSetup.rebootTimeoutNanoseconds)
        let deadlineNanoseconds = overflow ? UInt64.max : deadline
        let previousBootLower = previousBoot.lowercased()

        let returned = try await waitForNewBoot(
            deviceID: deviceID,
            previousBootLower: previousBootLower,
            previousTransport: route.transport,
            updates: updates,
            deadlineNanoseconds: deadlineNanoseconds
        )
        guard let returnedRoute = returned.activeRoute else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The Android device lost its adb route right after rebooting.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        try await waitForBootCompleted(
            adbPath: runnerSetup.adbPath,
            serial: returnedRoute.adbSerial,
            deviceID: deviceID,
            pollIntervalNanoseconds: runnerSetup.bootCompletedPollIntervalNanoseconds,
            deadlineNanoseconds: deadlineNanoseconds
        )
        let descriptor = try AndroidDeviceDescriptorMapper.descriptor(
            observation: returned,
            observedMonotonicNanoseconds: clock.now()
        )
        return DeviceRestartResult(device: descriptor, wasStopped: false)
    }

    private func waitForNewBoot(
        deviceID: DeviceID,
        previousBootLower: String,
        previousTransport: DeviceTransport,
        updates: AsyncStream<AndroidPhysicalPresenceSnapshot>,
        deadlineNanoseconds: UInt64
    ) async throws -> AndroidPhysicalDeviceObservation {
        let clock = self.clock
        func matchingNewBoot(_ snapshot: AndroidPhysicalPresenceSnapshot) -> AndroidPhysicalDeviceObservation? {
            guard let candidate = snapshot.devices.first(where: { $0.deviceID == deviceID }),
                  AndroidDeviceDescriptorMapper.unusableDiagnostic(candidate) == nil,
                  candidate.activeRoute != nil,
                  let bootID = candidate.identity?.bootID,
                  !bootID.isEmpty,
                  bootID.lowercased() != previousBootLower
            else { return nil }
            return candidate
        }

        if let immediate = matchingNewBoot(await presence.current()) { return immediate }

        let found: AndroidPhysicalDeviceObservation? = try await withThrowingTaskGroup(
            of: AndroidPhysicalDeviceObservation?.self
        ) { group in
            group.addTask {
                for await snapshot in updates {
                    if let candidate = matchingNewBoot(snapshot) { return candidate }
                }
                return nil
            }
            group.addTask {
                do {
                    try await clock.sleep(untilMonotonicNanoseconds: deadlineNanoseconds)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    Self.logger.debug("android_device_reboot_deadline_wait_ended error=\(error: error)")
                }
                return nil
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }

        if let found { return found }
        try Task.checkCancellation()
        // Some devices keep adb off after a reboot until the first unlock (USB data, and wireless
        // debugging that must be turned on again); Trail never unlocks.
        let hint = previousTransport == .network
            ? " Wireless debugging may remain off until the device is unlocked and it is re-enabled on the device."
            : " Some devices keep USB debugging off until the first unlock after a reboot: unlock the device."
        throw TrailError(
            code: .timeout,
            message: "The Android device did not finish rebooting before the deadline.\(hint)",
            retryable: true,
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "transport", value: previousTransport.rawValue),
            ]
        )
    }

    private func waitForBootCompleted(
        adbPath: String,
        serial: String,
        deviceID: DeviceID,
        pollIntervalNanoseconds: UInt64,
        deadlineNanoseconds: UInt64
    ) async throws {
        while true {
            try Task.checkCancellation()
            let now = clock.now()
            guard now < deadlineNanoseconds else {
                throw TrailError(
                    code: .timeout,
                    message: "The Android device reconnected over adb, but did not finish booting before the deadline.",
                    retryable: true,
                    details: [
                        .init(key: "deviceId", value: deviceID.rawValue),
                        .init(key: "serial", value: serial),
                    ]
                )
            }
            let remaining = deadlineNanoseconds - now
            do {
                let result = try await commandExecutor.run(
                    AndroidCommand(
                        executable: adbPath,
                        arguments: ["-s", serial, "shell", "getprop", "sys.boot_completed"],
                        outputLimitBytes: 4 * 1_024
                    ),
                    timeoutNanoseconds: min(remaining, 5_000_000_000)
                )
                if result.termination.succeeded,
                   result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
                {
                    return
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Self.logger.debug(
                    "android_device_boot_completed_probe_failed",
                    ["device": .id(deviceID.rawValue), "error": .error(error)]
                )
            }
            let (next, overflow) = clock.now().addingReportingOverflow(pollIntervalNanoseconds)
            let wakeAt = min(deadlineNanoseconds, overflow ? UInt64.max : next)
            try await clock.sleep(untilMonotonicNanoseconds: wakeAt)
        }
    }

    public func createSession(
        for device: DeviceDescriptor,
        token: GenerationToken,
        policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        guard let runnerSetup else {
            throw SessionSetupFailure(
                error: TrailError(
                    code: .capabilityUnavailable,
                    message: "Sessions on a physical Android device need adb and the Trail Helper.",
                    details: [.init(key: "deviceId", value: device.deviceID.rawValue)]
                ),
                resourceAbsenceProven: true
            )
        }
        guard device.deviceID == token.deviceID, token.deviceID.namespace == namespace else {
            throw SessionSetupFailure(
                error: TrailError(
                    code: .invalidArgument,
                    message: "The Session token does not match the Android device."
                ),
                resourceAbsenceProven: true
            )
        }
        guard device.observedState == .started,
              device.bootIdentity == token.bootIdentity,
              let route = await usableRoute(of: device.deviceID, bootIdentity: token.bootIdentity)
        else {
            throw SessionSetupFailure(
                error: TrailError(
                    code: .deviceNotReady,
                    message: "The Android device is not ready for a Session.",
                    retryable: true,
                    details: [.init(key: "deviceId", value: device.deviceID.rawValue)]
                ),
                resourceAbsenceProven: true
            )
        }

        var cleanup: AndroidRunnerSessionCleanup?
        var reserved = false
        var bound = false
        do {
            try Task.checkCancellation()
            try await state.reserve(token, recoveringOverSerial: route.adbSerial)
            reserved = true
            let adbPath = runnerSetup.adbPath
            let serial = route.adbSerial
            await forgetInstallIfReturned(device.deviceID, serial: serial)
            let rotation: AndroidInterfaceRotation?
            if let directory = runnerSetup.rotationJournalDirectory, let transportID = route.transportID {
                let filename = device.deviceID.rawValue.utf8.map { String(format: "%02x", $0) }.joined()
                rotation = AndroidInterfaceRotation(
                    journal: directory.appendingPathComponent(filename + ".json"),
                    adbPath: adbPath, transportID: transportID, executor: commandExecutor
                )
            } else {
                rotation = nil
            }
            // A failing restore must not keep the device from opening: the journal stays, and the
            // end of this Session (or the next acquisition) tries again.
            do {
                try await rotation?.restore()
            } catch {
                AndroidLog.runner.debug(
                    "android_rotation_restore_pending_at_open device=\(device.deviceID, privacy: .public) error=\(error: error)"
                )
            }
            let sessionCleanup = AndroidRunnerSessionCleanup(
                adbPath: adbPath,
                serial: serial,
                token: token,
                processSupervisor: processSupervisor,
                state: state,
                timeoutNanoseconds: policy.resourceCleanupDeadlineNanoseconds
            )
            cleanup = sessionCleanup
            let deviceID = device.deviceID
            // The route binding ends with the generation, however it ends.
            guard await state.attachTeardown(
                { await sessionCleanup.run() },
                // The generation's own serial is captured here: cleanup unbinds the live route
                // before quarantine recovery runs, so the adapter cannot compare against it later.
                recovery: { reachableSerial in
                    await sessionCleanup.recover(guestSerial: reachableSerial == serial ? nil : reachableSerial)
                },
                for: token
            ), await sessionCleanup.attachHostResource(close: { [self] in self.unbindGeneration(deviceID) })
            else {
                throw TrailError(
                    code: .sessionStale,
                    message: "The Android Runner generation became stale during setup."
                )
            }
            bindGeneration(deviceID, route: route)
            bound = true
            let streamHub = runnerSetup.scrcpyCacheDirectory.map {
                makeStreamHub(adbPath: adbPath, serial: serial, cacheDirectory: $0, policy: policy)
            }
            if let streamHub, !(await sessionCleanup.attachStreamHub(streamHub)) {
                _ = await streamHub.shutdown()
                throw TrailError(
                    code: .sessionStale,
                    message: "The Android screen stream became stale during Session setup."
                )
            }

            let launch = AndroidRunnerLaunchContext(
                deviceID: deviceID,
                token: token,
                bootIdentity: token.bootIdentity,
                policy: policy,
                adbPath: adbPath,
                initialSerial: serial,
                cleanup: sessionCleanup
            )
            // Right after a boot, Android does not start the Runner until the first unlock.
            let storage = await AndroidRunnerLauncher.userStorageState(
                adbPath: adbPath,
                serial: serial,
                executor: commandExecutor
            )
            let runner: (any AndroidRunnerSessionCapabilityConnection)? = storage == .locked
                ? nil
                : try await runnerLauncher(runnerSetup, route: route).launch(launch)
            // No curated `adb reverse` here, unlike the emulator: on a phone each rule opens a port
            // of the Mac to every app on it. The React Native app's own port is reversed on demand
            // (`AndroidDevServerReverse.applicationDevServer`).

            let connection = AndroidDeviceSessionConnection(
                connection: nil,
                cleanup: sessionCleanup,
                rotation: rotation,
                adbPath: adbPath,
                serial: serial,
                bootIdentity: token.bootIdentity,
                commandExecutor: commandExecutor,
                applicationProvider: AndroidApplicationProvider(
                    adbPath: adbPath,
                    serial: serial,
                    deviceID: deviceID,
                    commandExecutor: commandExecutor,
                    reversesApplicationDevServer: true
                ),
                applicationContextProvider: AndroidApplicationContextProvider(
                    serial: serial,
                    adbPath: adbPath,
                    commandExecutor: commandExecutor,
                    clock: clock,
                    generation: token.ordinal
                ),
                operationTimeoutNanoseconds: policy.connectionDeadlineNanoseconds,
                deviceID: deviceID,
                routeLost: { [self] in await self.generationRouteLost(deviceID, route: route) },
                streamHub: streamHub,
                scrcpyArtifactProvider: runnerSetup.scrcpyCacheDirectory.map { directory in
                    let store = scrcpyArtifactStore
                    return { try await store.materialize(cacheDirectory: directory) }
                }
            )
            guard await state.publish(connection, for: token) else {
                let report = await connection.shutdown()
                throw SessionSetupFailure(
                    error: TrailError(
                        code: .sessionStale,
                        message: "The Android Runner generation became stale before publication."
                    ),
                    resourceAbsenceProven: report.resourceAbsenceProven
                )
            }
            reserved = false
            if let dataDirectory = runnerSetup.dataDirectory {
                await connection.attachTalkBackRestore(
                    deviceID: deviceID,
                    files: AndroidTalkBackRestoreFiles(dataDirectory: dataDirectory)
                )
            }
            if let runner {
                await connection.activateRunner(runner)
            } else {
                AndroidLog.device.debug("android_device_session_locked serial=\(serial, privacy: .private) generation=\(token.ordinal, privacy: .public)")
                let watcher = Task { [self] in
                    await self.watchForFirstUnlock(connection: connection, launch: launch, setup: runnerSetup, route: route)
                }
                if !(await sessionCleanup.attachUnlockWatcher(watcher)) { watcher.cancel() }
            }
            return connection
        } catch let failure as SessionSetupFailure {
            let report = await rollback(cleanup: cleanup, token: token, reserved: reserved, bound: bound)
            throw SessionSetupFailure(
                error: failure.error,
                resourceAbsenceProven: failure.resourceAbsenceProven && report.resourceAbsenceProven
            )
        } catch {
            let report = await rollback(cleanup: cleanup, token: token, reserved: reserved, bound: bound)
            throw SessionSetupFailure(
                error: AndroidRunnerLauncher.mapSetupError(error),
                resourceAbsenceProven: report.resourceAbsenceProven
            )
        }
    }

    /// The mirror of one generation: the pinned scrcpy server over the generation's adb route,
    /// started by the first viewer or the first input before the Runner. Each session packet
    /// (a turn) reads the geometry again over adb, so the frame matches the turned screen.
    private func makeStreamHub(
        adbPath: String,
        serial: String,
        cacheDirectory: URL,
        policy: RuntimePolicy
    ) -> AndroidScreenStreamHub {
        let clock = self.clock
        let artifactStore = scrcpyArtifactStore
        let visualSampler = AndroidScreenshotVisualSampler()
        let deadline = policy.connectionDeadlineNanoseconds
        let reader = AndroidDisplayGeometryReader(
            adbPath: adbPath,
            serial: serial,
            commandExecutor: commandExecutor,
            timeoutNanoseconds: min(deadline, 10_000_000_000)
        )
        let source = AndroidScrcpyScreenStreamSource(
            adbPath: adbPath,
            serial: serial,
            sessionID: UInt32.random(in: 1 ... 0x7FFF_FFFF),
            artifactProvider: { try await artifactStore.materialize(cacheDirectory: cacheDirectory) },
            visualSampler: { geometry in
                try await visualSampler.sample(
                    adbPath: adbPath,
                    serial: serial,
                    geometry: geometry,
                    capturedAtMonotonicNanoseconds: clock.now(),
                    timeoutNanoseconds: deadline
                )
            },
            liveGeometryResolver: { try await reader.read() },
            clock: clock
        )
        return AndroidScreenStreamHub(source: source, clock: clock)
    }

    /// The usable route of a present device on the boot the Session was planned for.
    private func usableRoute(of deviceID: DeviceID, bootIdentity: String) async -> AndroidPhysicalRoute? {
        guard let observation = await presence.current().devices.first(where: { $0.deviceID == deviceID }),
              AndroidDeviceDescriptorMapper.unusableDiagnostic(observation) == nil,
              observation.identity?.bootID == bootIdentity
        else { return nil }
        return observation.activeRoute
    }

    /// The shared launcher; the target check is this route: still listed and usable, same
    /// transport id (a replug is another transport) and same boot.
    private func runnerLauncher(_ setup: AndroidDeviceRunnerSetup, route: AndroidPhysicalRoute) -> AndroidRunnerLauncher {
        AndroidRunnerLauncher(
            artifactMaterializer: artifactMaterializer,
            artifactInputs: setup.artifactInputs,
            installer: installer,
            processSupervisor: processSupervisor,
            sessionOpener: sessionOpener,
            commandExecutor: commandExecutor,
            guestPort: setup.guestPort,
            confirmTarget: { [self] context in
                guard let current = await usableRoute(of: context.deviceID, bootIdentity: context.bootIdentity),
                      current.adbSerial == route.adbSerial,
                      current.transportID == route.transportID
                else {
                    throw TrailError(
                        code: .deviceChanged,
                        message: "The Android device's adb connection changed during Session setup.",
                        retryable: true
                    )
                }
                return current.adbSerial
            }
        )
    }

    /// Waits for the first unlock after a boot (user storage available), then starts the Runner
    /// once. Trail never unlocks the device. Cancelled by the Session's cleanup.
    private func watchForFirstUnlock(
        connection: AndroidDeviceSessionConnection,
        launch: AndroidRunnerLaunchContext,
        setup: AndroidDeviceRunnerSetup,
        route: AndroidPhysicalRoute
    ) async {
        while !Task.isCancelled {
            do {
                let (deadline, overflow) = clock.now().addingReportingOverflow(setup.unlockPollIntervalNanoseconds)
                try await clock.sleep(untilMonotonicNanoseconds: overflow ? UInt64.max : deadline)
            } catch {
                AndroidLog.device.debug(
                    "android_device_unlock_watch_stopped serial=\(launch.initialSerial, privacy: .private) error=\(error: error)"
                )
                return
            }
            let storage = await AndroidRunnerLauncher.userStorageState(
                adbPath: launch.adbPath,
                serial: launch.initialSerial,
                executor: commandExecutor
            )
            guard storage == .available else { continue }
            await connection.beginUnlocking()
            do {
                await connection.activateRunner(try await runnerLauncher(setup, route: route).launch(launch))
            } catch is CancellationError {
                AndroidLog.device.debug(
                    "android_device_unlock_runner_launch_cancelled serial=\(launch.initialSerial, privacy: .private)"
                )
                return
            } catch {
                let mapped = AndroidRunnerLauncher.mapSetupError(error)
                AndroidLog.device.debug(
                    "android_device_unlock_runner_launch_failed serial=\(launch.initialSerial, privacy: .private) code=\(mapped.code.rawValue, privacy: .private)"
                )
                await connection.failRunner(mapped)
            }
            return
        }
    }

    private func rollback(
        cleanup: AndroidRunnerSessionCleanup?,
        token: GenerationToken,
        reserved: Bool,
        bound: Bool
    ) async -> SessionTeardownReport {
        // Only this generation's own binding: a refused second Session must not unbind the first.
        defer { if bound { unbindGeneration(token.deviceID) } }
        if let cleanup { return await cleanup.run() }
        if reserved { await state.release(token) }
        return SessionTeardownReport(resourceAbsenceProven: true)
    }

    public func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        guard deviceID.namespace == namespace,
              let recovery = await state.recoveryAction(for: deviceID)
        else {
            return SessionTeardownReport(resourceAbsenceProven: true)
        }
        // The generation's own adb serial can be gone (the cable was pulled) while the same boot is
        // still reachable over another route; the proof then rides that one. A different boot is
        // never bridged: that is a reboot, with its own semantics.
        let reachableSerial = await sameBootRouteSerial(of: deviceID)
        let report = await recovery(reachableSerial)
        if report.resourceAbsenceProven {
            await state.clear(deviceID: deviceID)
            unbindGeneration(deviceID)
            return report
        }
        // Out of reach is not a Runner failure: the quarantine keeps saying disconnected.
        guard await presence.current().devices.first(where: { $0.deviceID == deviceID })?.activeRoute == nil
        else { return report }
        return SessionTeardownReport(
            resourceAbsenceProven: false,
            failures: report.failures + [
                CleanupFailure(
                    resource: adapterID,
                    code: .deviceNotReady,
                    message: "The device is disconnected; the next Session retires what its last one left on it."
                ),
            ]
        )
    }

    /// The serial of the present device's usable route on the quarantined generation's boot; the
    /// recovery closure keeps its own serial when they match. Nil when the device is out of reach
    /// or on another boot.
    private func sameBootRouteSerial(of deviceID: DeviceID) async -> String? {
        guard let token = await state.token(for: deviceID) else { return nil }
        return await usableRoute(of: deviceID, bootIdentity: token.bootIdentity)?.adbSerial
    }

    public func shutdownAdapter() async -> [CleanupFailure] {
        await restoreTalkBackLeftOn()
        let actions = await state.beginShutdown()
        let reports = await withTaskGroup(
            of: SessionTeardownReport.self,
            returning: [SessionTeardownReport].self
        ) { group in
            for action in actions { group.addTask { await action() } }
            var reports: [SessionTeardownReport] = []
            for await report in group { reports.append(report) }
            return reports
        }
        await state.finishShutdown()
        await wireless.shutdown()
        await presence.stop()
        var failures = reports.flatMap(\.failures)
        for report in reports where !report.resourceAbsenceProven {
            failures.append(
                CleanupFailure(
                    resource: adapterID,
                    code: .runnerUnavailable,
                    message: "Adapter shutdown could not prove Android Runner absence."
                )
            )
        }
        return failures
    }

    /// Restores TalkBack settings Trail changed on any still-connected physical device when the
    /// daemon shuts down.
    private func restoreTalkBackLeftOn() async {
        guard let adbPath = runnerSetup?.adbPath, let dataDirectory = runnerSetup?.dataDirectory else { return }
        let files = AndroidTalkBackRestoreFiles(dataDirectory: dataDirectory)
        let instances = await activeInstances()
        await withTaskGroup(of: Void.self) { group in
            for instance in instances {
                group.addTask { [commandExecutor] in
                    do {
                        guard let record = try files.load(instance.deviceID),
                              AndroidTalkBackRestoreMoment.runtimeShutdown.applies(to: record)
                        else { return }
                        let result = try await commandExecutor.run(
                            AndroidCommand(
                                executable: adbPath,
                                arguments: ["-s", instance.serial, "shell", record.settings.writeScript],
                                outputLimitBytes: 16 * 1_024
                            ),
                            timeoutNanoseconds: 10_000_000_000
                        )
                        guard result.termination.succeeded else {
                            AndroidLog.screenReader.debug(
                                "TalkBack restore at shutdown failed device=\(instance.deviceID, privacy: .id)"
                            )
                            return
                        }
                        try files.remove(instance.deviceID)
                    } catch {
                        AndroidLog.screenReader.debug(
                            "TalkBack restore at shutdown failed device=\(instance.deviceID, privacy: .id) error=\(error: error)"
                        )
                    }
                }
            }
        }
    }
}
