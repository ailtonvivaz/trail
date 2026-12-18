import Foundation
import Synchronization
import TrailIOSDeviceFrame
import TrailRuntime

public final class IOSSimulatorAdapter: SessionAdapter, Sendable {
    public let adapterID = "ios-simulator"
    public let namespace = DeviceNamespace.iOSSimulator

    private let configuration: IOSSimulatorConfiguration
    let commandExecutor: any SimulatorCommandExecuting
    private let bootIdentityResolver: any IOSSimulatorBootIdentityResolving
    private let displayProbe: any IOSSimulatorDisplayProbing
    private let clock: any RuntimeClock
    /// Opens a stream of device-set changes; a stop waits on it instead of polling the state.
    private let stateChanges: IOSSimulatorStateChanges
    private let toolchainResolver: IOSSimulatorToolchainResolver
    private let systemResources: IOSSimulatorSystemResources
    private let discoveryParser = IOSSimulatorDiscoveryParser()
    private let state = IOSSimulatorAdapterState()
    private let powerStateReader: IOSSimulatorPowerStateReader
    let slimService: SimulatorSlimService
    /// Puts back, on a new boot, the time zone Trail set before it.
    let regionalEnvironment: IOSSimulatorRegionalEnvironment
    /// The custom status bar time, put back and kept moving while a Session is open.
    /// Shared with the tools provider, which sets and clears it.
    public let statusBarClock: IOSSimulatorStatusBarClock
    private let featureGate: SimulatorFeatureGate
    private let shellFrameResolvers = Mutex<[String: IOSDeviceFrameResolver]>([:])
    /// Device type identifier → its name (`DeviceDescriptor.modelName`). Read from `simctl` once,
    /// and again only when discovery meets a device type that is not here (a new Xcode or
    /// runtime); an identifier still unnamed after a read that succeeded is not asked for again.
    private let deviceTypeNames = Mutex<(names: [String: String], asked: Set<String>)>(([:], []))
    /// Reads the accessibility tree for perception and element targeting. Set by the composition
    /// root, because the implementation lives in `TrailIOSSimulatorTools`, which depends on this
    /// module. Unset, perception and element input are unavailable.
    private let accessibilitySurfaceBox = Mutex<(any IOSAccessibilitySurfaceReading)?>(nil)

    var accessibilitySurface: (any IOSAccessibilitySurfaceReading)? {
        accessibilitySurfaceBox.withLock { $0 }
    }

    public func useAccessibilitySurface(_ reader: any IOSAccessibilitySurfaceReading) {
        accessibilitySurfaceBox.withLock { $0 = reader }
    }

    public convenience init(
        configuration: IOSSimulatorConfiguration = .developmentDefault(),
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        profileConfiguration: any SimulatorProfileConfiguring = StaticSimulatorProfileConfiguration()
    ) {
        self.init(
            configuration: configuration,
            commandExecutor: SubprocessCommandExecutor(),
            clock: clock,
            profileConfiguration: profileConfiguration
        )
    }

    public convenience init(
        configuration: IOSSimulatorConfiguration,
        commandExecutor: any SimulatorCommandExecuting,
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        toolchainResolver: IOSSimulatorToolchainResolver = .init(),
        profileConfiguration: any SimulatorProfileConfiguring = StaticSimulatorProfileConfiguration()
    ) {
        self.init(
            configuration: configuration,
            commandExecutor: commandExecutor,
            clock: clock,
            toolchainResolver: toolchainResolver,
            displayProbe: IOSSimulatorFramebufferDisplayProbe(),
            profileConfiguration: profileConfiguration
        )
    }

    init(
        configuration: IOSSimulatorConfiguration,
        commandExecutor: any SimulatorCommandExecuting,
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        toolchainResolver: IOSSimulatorToolchainResolver = .init(),
        systemResources: IOSSimulatorSystemResources = .init(),
        displayProbe: any IOSSimulatorDisplayProbing,
        stateChanges: @escaping IOSSimulatorStateChanges = { IOSSimulatorDeviceSetWatcher.changes() },
        profileConfiguration: any SimulatorProfileConfiguring = StaticSimulatorProfileConfiguration(),
        statusBarClock: IOSSimulatorStatusBarClock? = nil
    ) {
        self.statusBarClock = statusBarClock ?? IOSSimulatorStatusBarClock(dataDirectory: configuration.dataDirectory)
        self.displayProbe = displayProbe
        self.stateChanges = stateChanges
        self.toolchainResolver = toolchainResolver
        self.systemResources = systemResources
        let powerStateReader = IOSSimulatorPowerStateReader(resolver: toolchainResolver)
        self.powerStateReader = powerStateReader
        featureGate = SimulatorFeatureGate(configuration: profileConfiguration)
        slimService = SimulatorSlimService(
            configuration: profileConfiguration,
            dataDirectory: configuration.dataDirectory,
            commandExecutor: commandExecutor,
            powerStateReader: powerStateReader,
            xcrunPath: configuration.xcrunPath
        )
        regionalEnvironment = IOSSimulatorRegionalEnvironment(
            configuration: configuration,
            commandExecutor: commandExecutor
        )
        self.configuration = configuration
        self.commandExecutor = commandExecutor
        self.bootIdentityResolver = IOSSimulatorBootIdentityResolver()
        self.clock = clock
    }

    /// A supported Xcode and a supported macOS are the iOS platform's prerequisites. Their
    /// absence (no Xcode selected, an older one, an older macOS) means "not configured"; an
    /// active Xcode whose version or SimulatorKit cannot be read is present-but-broken and stays
    /// configured, so its own failure surfaces instead of setup guidance.
    public func hostPlatformConfiguration() async -> HostPlatformConfiguration {
        Self.hostPlatformConfiguration(adapterID: adapterID, resolver: toolchainResolver)
    }

    static func hostPlatformConfiguration(
        adapterID: String,
        resolver: IOSSimulatorToolchainResolver
    ) -> HostPlatformConfiguration {
        let reason: HostPlatformSetupReason
        do {
            _ = try resolver.resolve()
            return .configured
        } catch .developerDirectoryUnavailable, .notAnXcodeInstallation {
            reason = .xcodeNotInstalled
        } catch .xcodeTooOld {
            reason = .xcodeUnsupported
        } catch .macOSTooOld {
            reason = .macOSUnsupported
        } catch {
            IOSSimulatorLog.runtime.debug(
                "iOS toolchain is present but unusable; reporting as configured: \(error.reason, privacy: .private)"
            )
            return .configured
        }
        return .notConfigured(HostPlatformSetup(
            adapterID: adapterID,
            platform: .iOS,
            reason: reason
        ))
    }

    /// The Xcode this adapter drives and how it was picked, so the probe and the doctor can
    /// name it — plus whether the machine-wide simulator payload is behind it, which is the one
    /// way an Xcode can look healthy while half of what it drives is missing from the guest.
    public func hostToolchainEvidence() async -> HostToolchainEvidence? {
        do {
            let toolchain = try toolchainResolver.resolve()
            let skew = systemResources.skew(against: toolchain)
            if let skew {
                IOSSimulatorLog.runtime.debug(
                    "The simulator payload is \(skew.installedVersion, privacy: .private) under Xcode \(skew.activeXcodeVersion, privacy: .private)."
                )
            }
            return HostToolchainEvidence(
                selection: toolchain.selection.rawValue,
                path: toolchain.developerDirectory,
                version: toolchain.xcodeVersion,
                build: toolchain.xcodeBuildVersion,
                payloadSkew: skew.map {
                    HostToolchainPayloadSkew(
                        installedVersion: $0.installedVersion,
                        repairCommand: $0.repairCommand
                    )
                },
                selectedVersion: toolchain.steppedOver?.version,
                selectedPath: toolchain.steppedOver?.developerDirectory
            )
        } catch {
            IOSSimulatorLog.runtime.debug(
                "No Xcode to report as toolchain evidence: \(error.reason, privacy: .private)"
            )
            return nil
        }
    }

    public func discoverDevices() async throws -> [DeviceDescriptor] {
        let result = try await commandExecutor.run(
            SimulatorCommand(
                executable: configuration.xcrunPath,
                arguments: ["simctl", "list", "devices", "--json"]
            ),
            timeoutNanoseconds: configuration.discoveryTimeoutNanoseconds
        )
        guard result.termination.succeeded else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Could not list iOS Simulators.",
                retryable: true,
                details: [.init(key: "adapterId", value: adapterID)]
            )
        }
        let discovered = try discoveryParser.parse(
            Data(result.standardOutput.utf8),
            observedMonotonicNanoseconds: clock.now()
        )
        let names = await deviceTypeNames(for: discovered.compactMap(\.hardwareModel))
        return try enrichMissingBootIdentities(discovered).map { device in
            try device.withModelName(device.hardwareModel.flatMap { names[$0] })
        }
    }

    /// The names of the device types `identifiers`, reading `simctl list -j devicetypes` only when
    /// one of them was never asked for. A failed read leaves the devices unnamed (clients show the
    /// identifier) and is logged.
    private func deviceTypeNames(for identifiers: [String]) async -> [String: String] {
        let unasked = deviceTypeNames.withLock { cache in
            identifiers.contains { !cache.asked.contains($0) }
        }
        guard unasked else { return deviceTypeNames.withLock { $0.names } }
        var read: [String: String]?
        do {
            let result = try await commandExecutor.run(
                SimulatorCommand(
                    executable: configuration.xcrunPath,
                    arguments: ["simctl", "list", "-j", "devicetypes"],
                    outputLimitBytes: 32 * 1_024 * 1_024
                ),
                timeoutNanoseconds: configuration.discoveryTimeoutNanoseconds
            )
            if result.termination.succeeded {
                read = try IOSSimulatorDeviceTypeNames.parse(Data(result.standardOutput.utf8))
            } else {
                IOSSimulatorLog.runtime.debug(
                    "Simulator device type names not read: simctl exited unsuccessfully; stderr=\(result.standardError, privacy: .private)"
                )
            }
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Simulator device type names not read: \(String(describing: error), privacy: .private)"
            )
        }
        return deviceTypeNames.withLock { cache in
            // Only a read that succeeded settles the identifiers: a failed one is tried again on
            // the next discovery.
            if let read {
                cache.names.merge(read) { _, new in new }
                cache.asked.formUnion(identifiers)
            }
            return cache.names
        }
    }

    /// Starts the Simulator and proves it usable: a started device whose guest has no display
    /// (`IOSSimulatorFramebufferDisplayProbe`) is restarted once, also when it was already booted.
    /// A device booted elsewhere reads `started` before its guest finished booting, so an already
    /// started device also waits for boot completion (~0.6s when it is long done).
    public func startDevice(_ deviceID: DeviceID) async throws -> DeviceStartResult {
        let initial = try await resolveDevice(deviceID)
        if initial.observedState == .started {
            let ready = try await bootAndAwaitReadiness(
                deviceID,
                bootFirst: false,
                runtime: initial.runtime
            )
            guard await displayIsAbsent(deviceID) else {
                // The guest is already up, so there is no pre-boot window: its jobs are unloaded
                // in place and nothing is written to the device.
                await slimService.slimRunningDevice(
                    udid: deviceID.nativeIdentifier,
                    runtimeIdentifier: initial.runtime
                )
                return DeviceStartResult(device: ready, alreadyStarted: true)
            }
            let restarted = try await restartForMissingDisplay(deviceID, runtime: initial.runtime)
            return DeviceStartResult(device: restarted, alreadyStarted: false)
        }
        guard initial.observedState == .stopped || initial.observedState == .transitioning else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The iOS Simulator cannot be started from its current state.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }

        let started = try await bootAndAwaitReadiness(
            deviceID,
            bootFirst: initial.observedState == .stopped,
            runtime: initial.runtime
        )
        guard await displayIsAbsent(deviceID) else {
            return DeviceStartResult(device: started, alreadyStarted: false)
        }
        let restarted = try await restartForMissingDisplay(deviceID, runtime: initial.runtime)
        return DeviceStartResult(device: restarted, alreadyStarted: false)
    }

    /// Waits for a slim boot's undo to finish. For an orderly shutdown and for live tests.
    public func awaitSlimUndo(_ deviceID: DeviceID) async {
        await slimService.awaitUndo(udid: deviceID.nativeIdentifier)
    }

    /// Undoes every slim boot a previous daemon did not finish. Runs at daemon start, before
    /// anything touches a device, so no Simulator is ever left slim outside Trail.
    @discardableResult
    public func recoverPendingSlimBoots() async -> [SlimJournalRecovery] {
        await slimService.recoverPendingSlimBoots()
    }

    private func bootAndAwaitReadiness(
        _ deviceID: DeviceID,
        bootFirst: Bool,
        runtime: String
    ) async throws -> DeviceDescriptor {
        // The override store is only read when launchd_sim starts, so this window — device down,
        // boot not yet asked for — is the one chance to boot slim.
        var slimPlan: SimulatorSlimBootPlan?
        if bootFirst {
            // The same window is the only one where SpringBoard's layout can be edited; a change
            // there only ever exists because the person asked for it.
            await slimService.applyPendingHomeLayoutChange(udid: deviceID.nativeIdentifier)
            slimPlan = await slimService.prepareSlimBoot(
                udid: deviceID.nativeIdentifier,
                runtimeIdentifier: runtime
            )
        }
        if bootFirst {
            // Booting is as slow as readiness on a loaded host; a shorter deadline kills
            // `simctl` while CoreSimulator keeps booting the device unobserved.
            let boot = try await commandExecutor.run(
                SimulatorCommand(
                    executable: configuration.xcrunPath,
                    arguments: ["simctl", "boot", deviceID.nativeIdentifier]
                ),
                timeoutNanoseconds: configuration.bootTimeoutNanoseconds
            )
            if !boot.termination.succeeded {
                let refreshed = try await resolveDevice(deviceID)
                guard refreshed.observedState == .started else {
                    // simctl says why on stderr ("Unable to boot…"); without it the failure has no cause.
                    IOSSimulatorLog.runtime.notice(
                        "simctl boot failed device=\(deviceID, privacy: .id) termination=\(String(describing: boot.termination), privacy: .private) stderr=\(boot.standardError, privacy: .private)"
                    )
                    throw TrailError(
                        code: .hostTransportUnavailable,
                        message: "The iOS Simulator could not be started.",
                        retryable: true,
                        details: [.init(key: "deviceId", value: deviceID.rawValue)]
                    )
                }
            }
        }

        let readiness = try await commandExecutor.run(
            SimulatorCommand(
                executable: configuration.xcrunPath,
                arguments: ["simctl", "bootstatus", deviceID.nativeIdentifier, "-b"]
            ),
            timeoutNanoseconds: configuration.bootTimeoutNanoseconds
        )
        guard readiness.termination.succeeded else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The iOS Simulator did not become ready after start.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }

        let started = try await resolveDevice(deviceID)
        guard started.observedState == .started else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The iOS Simulator start completed without a started observation.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        if let slimPlan {
            // Reconcile before the undo: once the disabled bits are cleared, the guest's own
            // view no longer shows what this boot honored.
            await slimService.completeSlimBoot(slimPlan)
        }
        return started
    }

    /// The only heal for a guest booted without its display. One attempt; a second missing
    /// display is terminal for this start and carries no restart recovery, so nothing loops.
    private func restartForMissingDisplay(
        _ deviceID: DeviceID,
        runtime: String
    ) async throws -> DeviceDescriptor {
        IOSSimulatorLog.runtime.notice(
            "Restarting iOS Simulator booted without display device=\(deviceID, privacy: .id)"
        )
        _ = try await stopDevice(deviceID)
        let restarted = try await bootAndAwaitReadiness(deviceID, bootFirst: true, runtime: runtime)
        guard await displayIsAbsent(deviceID) else {
            return restarted
        }
        throw TrailError(
            code: .deviceNotReady,
            message: "The iOS Simulator booted without its display again after a restart.",
            retryable: true,
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "cause", value: Self.displayUnavailableCause),
            ]
        )
    }

    /// True only on proof: the probe saw the booted device without a display for the whole
    /// grace window. An inconclusive probe never triggers a restart. The wait stays on a timer:
    /// attach is framebuffer state in SimulatorKit, not in `device.plist`, so the device-set
    /// watcher has no event for it.
    private func displayIsAbsent(_ deviceID: DeviceID) async -> Bool {
        let udid = deviceID.nativeIdentifier
        let graceResult = clock.now().addingReportingOverflow(
            configuration.displayGraceNanoseconds
        )
        let graceDeadline = graceResult.overflow ? UInt64.max : graceResult.partialValue
        while true {
            switch await displayProbe.observe(udid: udid) {
            case .attached:
                return false
            case let .inconclusive(reason):
                IOSSimulatorLog.runtime.debug(
                    "Display probe inconclusive device=\(deviceID, privacy: .id) reason=\(reason, privacy: .private)"
                )
                return false
            case .absent:
                guard clock.now() < graceDeadline else { return true }
                do {
                    try await Task.sleep(nanoseconds: configuration.displayPollIntervalNanoseconds)
                } catch {
                    IOSSimulatorLog.runtime.debug(
                        "Display probe wait cancelled device=\(deviceID, privacy: .id)"
                    )
                    return false
                }
            }
        }
    }

    static let displayUnavailableCause = "display_unavailable"

    public func stopDevice(_ deviceID: DeviceID) async throws -> DeviceStopResult {
        let initial = try await resolveDevice(deviceID)
        if initial.observedState == .stopped {
            return DeviceStopResult(device: initial, alreadyStopped: true)
        }
        guard initial.observedState == .started || initial.observedState == .transitioning else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The iOS Simulator cannot be stopped from its current state.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }

        // Open before the shutdown so the state change it causes cannot slip between the command
        // and the first wait. The signal only says "something changed": the loop re-reads.
        let changeWaiter = IOSSimulatorStateChangeWaiter(changes: stateChanges())
        defer { changeWaiter.stop() }
        let shutdown = try await commandExecutor.run(
            SimulatorCommand(
                executable: configuration.xcrunPath,
                arguments: ["simctl", "shutdown", deviceID.nativeIdentifier]
            ),
            timeoutNanoseconds: configuration.stopTimeoutNanoseconds
        )
        if !shutdown.termination.succeeded {
            let refreshed = try await resolveDevice(deviceID)
            guard refreshed.observedState == .stopped else {
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "The iOS Simulator shutdown command failed.",
                    retryable: true,
                    details: [.init(key: "deviceId", value: deviceID.rawValue)]
                )
            }
            return DeviceStopResult(device: refreshed, alreadyStopped: false)
        }

        let deadlineResult = clock.now().addingReportingOverflow(
            configuration.stopTimeoutNanoseconds
        )
        let deadline = deadlineResult.overflow ? UInt64.max : deadlineResult.partialValue
        while clock.now() < deadline {
            try Task.checkCancellation()
            let observed = try await resolveDevice(deviceID)
            if observed.observedState == .stopped {
                return DeviceStopResult(device: observed, alreadyStopped: false)
            }
            // Wake on the device set changing; the interval is only the safety net.
            await changeWaiter.wait(timeoutNanoseconds: configuration.stopPollIntervalNanoseconds)
        }

        throw TrailError(
            code: .timeout,
            message: "The iOS Simulator did not stop before the shutdown deadline.",
            retryable: true,
            details: [.init(key: "deviceId", value: deviceID.rawValue)]
        )
    }

    /// Deletes the simulator with `simctl delete`. It must be shut down first (the Runtime stops
    /// it before calling here); a device still on is refused instead of being stopped silently.
    public func deleteDevice(_ deviceID: DeviceID) async throws -> DeviceDeleteResult {
        let initial = try await resolveDevice(deviceID)
        guard initial.observedState == .stopped else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The iOS Simulator must be shut down before it is deleted.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        let deletion = try await commandExecutor.run(
            SimulatorCommand(
                executable: configuration.xcrunPath,
                arguments: ["simctl", "delete", deviceID.nativeIdentifier]
            ),
            timeoutNanoseconds: configuration.stopTimeoutNanoseconds
        )
        let remaining = try await discoverDevices().contains { $0.deviceID == deviceID }
        guard !remaining else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: deletion.termination.succeeded
                    ? "The iOS Simulator is still listed after it was deleted."
                    : "The iOS Simulator delete command failed.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        return DeviceDeleteResult(deviceID: deviceID, wasRunning: false)
    }

    private func enrichMissingBootIdentities(
        _ devices: [DeviceDescriptor]
    ) throws -> [DeviceDescriptor] {
        try devices.map(enrichMissingBootIdentity)
    }

    private func enrichMissingBootIdentity(
        _ device: DeviceDescriptor
    ) throws -> DeviceDescriptor {
        guard device.observedState == .started, device.bootIdentity == nil else {
            return device
        }

        do {
            let bootIdentity = try bootIdentityResolver.resolveBootIdentity(for: device)
            return try replacingBootIdentity(
                in: device,
                with: bootIdentity,
                diagnostic: nil
            )
        } catch let error as TrailError {
            return try replacingBootIdentity(
                in: device,
                with: nil,
                diagnostic: SafeDiagnostic(
                    code: "ios_simulator_boot_identity_unavailable",
                    message: "The iOS Simulator boot instance could not be identified.",
                    fields: [
                        .init(key: "deviceId", value: device.deviceID.rawValue),
                        .init(
                            key: "cause",
                            value: error.details.first { $0.key == "cause" }?.value
                                ?? error.code.rawValue
                        ),
                    ]
                )
            )
        } catch {
            return try replacingBootIdentity(
                in: device,
                with: nil,
                diagnostic: SafeDiagnostic(
                    code: "ios_simulator_boot_identity_unavailable",
                    message: "The iOS Simulator boot instance could not be identified.",
                    fields: [
                        .init(key: "deviceId", value: device.deviceID.rawValue),
                        .init(key: "cause", value: "internal"),
                    ]
                )
            )
        }
    }

    private func replacingBootIdentity(
        in device: DeviceDescriptor,
        with bootIdentity: String?,
        diagnostic: SafeDiagnostic?
    ) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: device.deviceID,
            platform: device.platform,
            environment: device.environment,
            name: device.name,
            runtime: device.runtime,
            hardwareModel: device.hardwareModel,
            modelName: device.modelName,
            manufacturer: device.manufacturer,
            observedState: device.observedState,
            bootIdentity: bootIdentity,
            sessionReadiness: device.sessionReadiness,
            diagnostic: diagnostic,
            observedMonotonicNanoseconds: device.observedMonotonicNanoseconds
        )
    }

    public func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID.namespace == namespace else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The device does not belong to the iOS Simulator adapter.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        guard let device = try await discoverDevices().first(where: {
            $0.deviceID == deviceID
        }) else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The iOS Simulator was not found.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        return device
    }

    public func createSession(
        for device: DeviceDescriptor,
        token: GenerationToken,
        policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        guard device.deviceID == token.deviceID, token.deviceID.namespace == namespace else {
            throw SessionSetupFailure(
                error: TrailError(
                    code: .invalidArgument,
                    message: "The Session token does not match the iOS Simulator."
                ),
                resourceAbsenceProven: true
            )
        }

        do {
            try Task.checkCancellation()
            let current = try await resolveDevice(device.deviceID)
            guard current.observedState == .started,
                  let bootIdentity = current.bootIdentity
            else {
                throw TrailError(
                    code: .deviceNotReady,
                    message: "The iOS Simulator is not already booted.",
                    retryable: true,
                    details: [.init(key: "deviceId", value: device.deviceID.rawValue)]
                )
            }
            // A device that runs with services Trail should have off is slimmed in place, beside
            // the Session rather than before it: unloading takes seconds and the mirror and input
            // do not wait for it.
            let slimService = slimService
            let udid = device.deviceID.nativeIdentifier
            let runtimeIdentifier = current.runtime
            Task(priority: .utility) {
                await slimService.slimOnSessionOpen(
                    udid: udid,
                    runtimeIdentifier: runtimeIdentifier,
                    bootIdentity: bootIdentity
                )
            }
            guard bootIdentity == device.bootIdentity, bootIdentity == token.bootIdentity else {
                throw TrailError(
                    code: .deviceChanged,
                    message: "The iOS Simulator boot identity changed before Session setup.",
                    retryable: true,
                    details: [.init(key: "deviceId", value: device.deviceID.rawValue)]
                )
            }

            // A guest booted without its display can never stream or take input;
            // the coordinator restarts it once instead of surfacing a dead Session.
            if await displayIsAbsent(device.deviceID) {
                throw DeviceRecovery.restartRequired(
                    message: "The iOS Simulator booted without its display.",
                    deviceID: device.deviceID,
                    cause: Self.displayUnavailableCause
                )
            }
            // Before anything launches the app under test, so it starts in the zone set for it.
            await regionalEnvironment.restoreTimeZone(deviceID: device.deviceID, bootIdentity: bootIdentity)
            try await state.reserve(token)
        } catch {
            throw Self.setupFailure(
                for: error,
                teardown: SessionTeardownReport(resourceAbsenceProven: true)
            )
        }

        // The generation publishes on its host substrate.
        let state = self.state
        let connection = IOSSimulatorSessionConnection(
            deviceID: token.deviceID,
            runtimeIdentifier: device.runtime,
            sessionGeneration: token.ordinal,
            responseTimeoutNanoseconds: policy.pingDeadlineNanoseconds,
            releaseReservation: { [statusBarClock] in
                await statusBarClock.suspend(deviceID: token.deviceID, generation: token.ordinal)
                await state.release(token)
            },
            xcrunPath: configuration.xcrunPath,
            commandExecutor: commandExecutor,
            featureGate: featureGate,
            accessibilitySurface: accessibilitySurface,
            voiceOver: IOSSimulatorVoiceOver(
                deviceID: token.deviceID,
                configuration: configuration,
                commandExecutor: commandExecutor,
                restoreFiles: IOSVoiceOverRestoreFiles(dataDirectory: configuration.dataDirectory)
            )
        )
        do {
            try await connection.prepareHostSubstrate()
            try Task.checkCancellation()
        } catch {
            let report = await connection.shutdown()
            throw Self.setupFailure(for: error, teardown: report)
        }
        guard await state.publish(connection, for: token) else {
            let report = await connection.shutdown()
            throw mergingCleanupReport(
                report,
                into: SessionSetupFailure(
                    error: TrailError(
                        code: .sessionStale,
                        message: "The iOS Simulator generation became stale before publication."
                    ),
                    resourceAbsenceProven: true
                )
            )
        }
        await connection.restoreVoiceOverLeftByDeadDaemon()
        // After publication, so the minute ticks always end with this Session's release.
        await statusBarClock.resume(deviceID: token.deviceID, generation: token.ordinal)
        return connection
    }

    /// In process through CoreSimulator, so the power watch sees a stop as it starts.
    public func livePowerState(of deviceID: DeviceID) async -> DeviceObservedState? {
        await powerStateReader.state(udid: deviceID.nativeIdentifier)
    }

    /// The Session's resources live in this daemon (HID, stream, helper connections) and
    /// nothing runs inside the guest on its behalf, so a dropped generation leaves nothing to
    /// terminate: absence is proven by clearing the reservation.
    public func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        await state.clear(deviceID: deviceID)
        return SessionTeardownReport(resourceAbsenceProven: true)
    }

    public func shutdownAdapter() async -> [CleanupFailure] {
        await restoreVoiceOverLeftOn()
        let actions = await state.beginShutdown()
        let reports = await withTaskGroup(
            of: SessionTeardownReport.self,
            returning: [SessionTeardownReport].self
        ) { group in
            for action in actions {
                group.addTask { await action() }
            }
            var reports: [SessionTeardownReport] = []
            for await report in group {
                reports.append(report)
            }
            return reports
        }
        await state.finishShutdown()

        var failures = reports.flatMap(\.failures)
        for report in reports where !report.resourceAbsenceProven {
            failures.append(
                CleanupFailure(
                    resource: adapterID,
                    code: .runnerUnavailable,
                    message: "Adapter shutdown could not prove the Session resources absent."
                )
            )
        }
        return failures
    }

    /// A Session that retired for idleness keeps VoiceOver on (the CLI's `on` must outlive it), so
    /// a ready Session's own restore (`prepareForRuntimeShutdown`) never sees it. The daemon
    /// stopping puts back what this process turned on, on every booted Simulator.
    private func restoreVoiceOverLeftOn() async {
        let files = IOSVoiceOverRestoreFiles(dataDirectory: configuration.dataDirectory)
        let devices: [DeviceDescriptor]
        do {
            devices = try await discoverDevices()
        } catch {
            IOSSimulatorLog.runtime.debug(
                "VoiceOver restore at shutdown skipped: discovery failed cause=\(error: error)"
            )
            return
        }
        var owned: [DeviceID] = []
        for device in devices where device.observedState == .started {
            do {
                if let record = try files.load(device.deviceID),
                   IOSVoiceOverRestoreMoment.runtimeShutdown.applies(to: record)
                {
                    owned.append(device.deviceID)
                }
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "VoiceOver restore record unreadable device=\(device.deviceID, privacy: .id) cause=\(error: error)"
                )
            }
        }
        await withTaskGroup(of: Void.self) { group in
            for deviceID in owned {
                group.addTask { [configuration, commandExecutor] in
                    let voiceOver = IOSSimulatorVoiceOver(
                        deviceID: deviceID,
                        configuration: configuration,
                        commandExecutor: commandExecutor,
                        restoreFiles: files
                    )
                    _ = await voiceOver.restore(.runtimeShutdown)
                    await voiceOver.close()
                }
            }
        }
    }

    private static func setupFailure(
        for error: any Error,
        teardown: SessionTeardownReport
    ) -> SessionSetupFailure {
        let trailError: TrailError
        if let existing = error as? TrailError {
            trailError = existing
        } else if error is CancellationError {
            trailError = TrailError(
                code: .cancelled,
                message: "The iOS Simulator Session setup was cancelled."
            )
        } else {
            trailError = TrailError(
                code: .runnerUnavailable,
                message: "The iOS Simulator Session could not become ready.",
                retryable: true
            )
        }
        return mergingCleanupReport(
            teardown,
            into: SessionSetupFailure(
                error: trailError,
                resourceAbsenceProven: true
            )
        )
    }
}

extension IOSSimulatorAdapter: DevicePresentationProvider {
    /// Bounds `open -a Simulator`, which answers at once unless it is stuck.
    static let presentationTimeoutNanoseconds: UInt64 = 10_000_000_000

    /// Shows this device in Xcode 26's `Simulator.app`, launched on it. Explicit only: Trail
    /// never opens it on its own.
    ///
    /// Xcode 27 dropped Simulator, so there this is a typed refusal: Trail's own mirror is how a
    /// device is watched, and Trail does not open Device Hub in its place — attaching it
    /// disconnects the legacy HID input surface the device needs.
    public func presentDevice(
        _ deviceID: DeviceID
    ) async throws -> DevicePresentationReceipt {
        let device = try await resolveDevice(deviceID)
        let toolchain: IOSSimulatorToolchain
        do {
            toolchain = try toolchainResolver.resolve()
        } catch {
            throw error.trailError(code: .capabilityUnavailable)
        }
        try Self.requireSimulatorApplication(in: toolchain)
        // A launch argument, not UI scripting: Simulator reads the device to show from it.
        let command = SimulatorCommand(
            executable: "/usr/bin/open",
            arguments: [
                "-a", toolchain.simulatorApplicationPath,
                "--args", "-CurrentDeviceUDID", device.deviceID.nativeIdentifier,
            ]
        )
        let result = try await commandExecutor.run(
            command,
            timeoutNanoseconds: Self.presentationTimeoutNanoseconds
        )
        guard result.termination.succeeded else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Simulator could not be opened for the iOS Simulator device.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "termination", value: String(describing: result.termination)),
                ]
            )
        }
        return DevicePresentationReceipt(deviceID: device.deviceID)
    }

    /// Simulator is Xcode 26's; Xcode 27 dropped it, so there showing a device is a typed
    /// refusal rather than opening something else.
    static func requireSimulatorApplication(
        in toolchain: IOSSimulatorToolchain,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) throws {
        guard fileExists(toolchain.simulatorApplicationPath) else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Simulator was dropped in Xcode 27; the selected Xcode \(toolchain.xcodeVersion) does not ship it.",
                details: [
                    .init(key: "path", value: toolchain.simulatorApplicationPath),
                    .init(key: "xcodeVersion", value: toolchain.xcodeVersion),
                ]
            )
        }
    }
}

extension IOSSimulatorAdapter: DeviceShellFrameProvider {
    /// The portrait DeviceKit shell of the device type; works for stopped Simulators. One resolver
    /// per device keeps its single-flight lookup and rasterization cache across requests.
    public func resolveShellFrame(_ deviceID: DeviceID) async throws -> PlatformDeviceFrame? {
        guard deviceID.namespace == namespace else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The device does not belong to the iOS Simulator adapter.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        let udid = deviceID.nativeIdentifier
        let geometry = try await IOSSimulatorHostScreenGeometry(udid: udid, requireBooted: false)
            .resolve()
        let resolver = shellFrameResolvers.withLock { resolvers in
            if let existing = resolvers[udid] { return existing }
            let created = IOSDeviceFrameResolver(
                deviceUDID: udid,
                xcrunPath: configuration.xcrunPath,
                commandExecutor: commandExecutor
            )
            resolvers[udid] = created
            return created
        }
        return try await resolver.resolve(screenGeometry: geometry)
    }
}
