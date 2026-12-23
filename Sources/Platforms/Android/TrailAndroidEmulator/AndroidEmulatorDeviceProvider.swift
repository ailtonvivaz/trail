import Foundation
import Synchronization
import TrailAndroidEmulatorControl
import TrailAndroidShared
import TrailRuntime

/// Android Emulator adapter backed by one authenticated, warm Runner generation per device.
public final class AndroidEmulatorAdapter: SessionAdapter, Sendable {
    public let adapterID = "android-emulator"
    public let namespace = DeviceNamespace.androidEmulator

    private let configuration: AndroidEmulatorConfiguration
    /// Where this adapter publishes each generation's Emulator connection for the Tools.
    private let sessionConnections: AndroidEmulatorSessionConnections
    private let tools: AndroidHostToolResolution?
    private let hostToolDiagnostic: SafeDiagnostic?
    private let absentSDK: Bool
    private let commandExecutor: any AndroidCommandExecuting
    private let discovery: AndroidEmulatorDiscovery?
    private let instanceResolver: AndroidEmulatorInstanceResolver?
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
    private let screenshotCapturer: AndroidScreenshotCapturer
    private let deviceFrameResolver: any AndroidDeviceFrameResolving
    private let skinInspector: AndroidAVDSkinInspector
    /// Android Studio's art downloaded on demand, shared by the mirror and the repair.
    private let artStore: AndroidDeviceArtStore
    private let emulatorLauncher: any AndroidEmulatorLaunching
    private let clock: any RuntimeClock
    private let state: AndroidRunnerGenerationState
    /// adb's device-list change signal; nil keeps the start/restart waits on the poll interval.
    private let deviceChanges: AndroidDeviceListChanges?

    public convenience init(
        configuration: AndroidEmulatorConfiguration = .developmentDefault(),
        overrides: AndroidHostToolOverrides = AndroidHostToolOverrides(),
        environment: AndroidHostEnvironment = .process,
        sessionConnections: AndroidEmulatorSessionConnections = .process,
        emulatorLauncher: (any AndroidEmulatorLaunching)? = nil,
        deviceChanges: AndroidDeviceListChanges? = nil,
        clock: any RuntimeClock = ContinuousRuntimeClock()
    ) {
        let executor = AndroidSubprocessCommandExecutor()
        do {
            let tools = try AndroidHostToolResolver().resolve(
                overrides: overrides,
                environment: environment
            )
            self.init(
                configuration: configuration,
                tools: tools,
                hostToolDiagnostic: nil,
                commandExecutor: executor,
                artifactMaterializer: AndroidRunnerArtifactMaterializer(),
                installer: AndroidRunnerInstaller(commandExecutor: executor),
                processSupervisor: AndroidRunnerProcessSupervisor(
                    commandExecutor: executor
                ),
                sessionOpener: AndroidRunnerSessionOpener(clock: clock),
                screenshotCapturer: AndroidScreenshotCapturer(),
                emulatorLauncher: emulatorLauncher,
                sessionConnections: sessionConnections,
                clock: clock
            )
        } catch let error as AndroidHostToolResolutionError {
            // Why Android devices are missing on a machine: the first thing support asks.
            AndroidLog.device.notice("Android host tools unavailable", [
                "error.code": .private(error.diagnostic.code),
                "tool": .public(error.diagnostic.tool),
                "attempts": .public(error.diagnostic.searchAttempts.count),
                "sdk.absent": .public(error.indicatesAbsentSDK(environment: environment)),
            ])
            self.init(
                configuration: configuration,
                tools: nil,
                absentSDK: error.indicatesAbsentSDK(environment: environment),
                hostToolDiagnostic: SafeDiagnostic(
                    code: error.diagnostic.code,
                    message: error.diagnostic.message,
                    fields: [
                        .init(key: "tool", value: error.diagnostic.tool.rawValue),
                        .init(
                            key: "searchAttemptCount",
                            value: String(error.diagnostic.searchAttempts.count)
                        ),
                    ]
                ),
                commandExecutor: executor,
                artifactMaterializer: AndroidRunnerArtifactMaterializer(),
                installer: AndroidRunnerInstaller(commandExecutor: executor),
                processSupervisor: AndroidRunnerProcessSupervisor(
                    commandExecutor: executor
                ),
                sessionOpener: AndroidRunnerSessionOpener(clock: clock),
                screenshotCapturer: AndroidScreenshotCapturer(),
                sessionConnections: sessionConnections,
                clock: clock
            )
        } catch {
            AndroidLog.device.warning(
                "Android host tools could not be resolved",
                ["error.type": .type(of: error), "error": .error(error)]
            )
            self.init(
                configuration: configuration,
                tools: nil,
                hostToolDiagnostic: SafeDiagnostic(
                    code: "android_host_tool_resolution_failed",
                    message: "Android host tooling could not be resolved."
                ),
                commandExecutor: executor,
                artifactMaterializer: AndroidRunnerArtifactMaterializer(),
                installer: AndroidRunnerInstaller(commandExecutor: executor),
                processSupervisor: AndroidRunnerProcessSupervisor(
                    commandExecutor: executor
                ),
                sessionOpener: AndroidRunnerSessionOpener(clock: clock),
                screenshotCapturer: AndroidScreenshotCapturer(),
                sessionConnections: sessionConnections,
                clock: clock
            )
        }
    }

    /// Tests: a frame resolver of their own over a scripted host.
    convenience init(
        tools: AndroidHostToolResolution,
        commandExecutor: any AndroidCommandExecuting,
        deviceFrameResolver: any AndroidDeviceFrameResolving,
        avdIsInstalled: (@Sendable (_ avdName: String, _ avdDirectory: URL) -> Bool)? = nil,
        clock: any RuntimeClock
    ) {
        self.init(
            configuration: .developmentDefault(),
            tools: tools,
            hostToolDiagnostic: nil,
            commandExecutor: commandExecutor,
            artifactMaterializer: AndroidRunnerArtifactMaterializer(),
            installer: AndroidRunnerInstaller(commandExecutor: commandExecutor),
            processSupervisor: AndroidRunnerProcessSupervisor(commandExecutor: commandExecutor),
            sessionOpener: AndroidRunnerSessionOpener(clock: clock),
            screenshotCapturer: AndroidScreenshotCapturer(),
            deviceFrameResolver: deviceFrameResolver,
            avdIsInstalled: avdIsInstalled,
            clock: clock
        )
    }

    public convenience init(
        tools: AndroidHostToolResolution,
        configuration: AndroidEmulatorConfiguration = .developmentDefault(),
        commandExecutor: any AndroidCommandExecuting,
        emulatorLauncher: (any AndroidEmulatorLaunching)? = nil,
        deviceChanges: AndroidDeviceListChanges? = nil,
        avdIsInstalled: (@Sendable (_ avdName: String, _ avdDirectory: URL) -> Bool)? = nil,
        clock: any RuntimeClock = ContinuousRuntimeClock()
    ) {
        self.init(
            configuration: configuration,
            tools: tools,
            hostToolDiagnostic: nil,
            commandExecutor: commandExecutor,
            artifactMaterializer: AndroidRunnerArtifactMaterializer(),
            installer: AndroidRunnerInstaller(commandExecutor: commandExecutor),
            processSupervisor: AndroidRunnerProcessSupervisor(
                commandExecutor: commandExecutor
            ),
            sessionOpener: AndroidRunnerSessionOpener(clock: clock),
            screenshotCapturer: AndroidScreenshotCapturer(),
            emulatorLauncher: emulatorLauncher,
            deviceChanges: deviceChanges,
            avdIsInstalled: avdIsInstalled,
            clock: clock
        )
    }

    convenience init(
        configuration: AndroidEmulatorConfiguration,
        tools: AndroidHostToolResolution,
        commandExecutor: any AndroidCommandExecuting,
        artifactMaterializer: any AndroidRunnerArtifactMaterializing,
        installer: any AndroidRunnerInstalling,
        processSupervisor: AndroidRunnerProcessSupervisor,
        sessionOpener: any AndroidRunnerSessionOpening,
        screenshotCapturer: AndroidScreenshotCapturer = AndroidScreenshotCapturer(),
        emulatorLauncher: (any AndroidEmulatorLaunching)? = nil,
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        state: AndroidRunnerGenerationState = AndroidRunnerGenerationState(deviceKind: "Android Emulator")
    ) {
        self.init(
            configuration: configuration,
            tools: Optional(tools),
            hostToolDiagnostic: nil,
            commandExecutor: commandExecutor,
            artifactMaterializer: artifactMaterializer,
            installer: installer,
            processSupervisor: processSupervisor,
            sessionOpener: sessionOpener,
            screenshotCapturer: screenshotCapturer,
            emulatorLauncher: emulatorLauncher,
            clock: clock,
            state: state
        )
    }

    private init(
        configuration: AndroidEmulatorConfiguration,
        tools: AndroidHostToolResolution?,
        absentSDK: Bool = false,
        hostToolDiagnostic: SafeDiagnostic?,
        commandExecutor: any AndroidCommandExecuting,
        artifactMaterializer: any AndroidRunnerArtifactMaterializing,
        installer: any AndroidRunnerInstalling,
        processSupervisor: AndroidRunnerProcessSupervisor,
        sessionOpener: any AndroidRunnerSessionOpening,
        screenshotCapturer: AndroidScreenshotCapturer,
        deviceFrameResolver: (any AndroidDeviceFrameResolving)? = nil,
        skinInspector: AndroidAVDSkinInspector? = nil,
        emulatorLauncher: (any AndroidEmulatorLaunching)? = nil,
        sessionConnections: AndroidEmulatorSessionConnections = .process,
        deviceChanges: AndroidDeviceListChanges? = nil,
        avdIsInstalled: (@Sendable (_ avdName: String, _ avdDirectory: URL) -> Bool)? = nil,
        clock: any RuntimeClock,
        state: AndroidRunnerGenerationState = AndroidRunnerGenerationState(deviceKind: "Android Emulator")
    ) {
        self.configuration = configuration
        self.deviceChanges = deviceChanges
        self.sessionConnections = sessionConnections
        self.tools = tools
        self.hostToolDiagnostic = hostToolDiagnostic
        self.absentSDK = tools == nil && absentSDK
        self.commandExecutor = commandExecutor
        discovery = tools.map { tools in
            if let avdIsInstalled {
                return AndroidEmulatorDiscovery(tools: tools, executor: commandExecutor, avdIsInstalled: avdIsInstalled)
            }
            return AndroidEmulatorDiscovery(tools: tools, executor: commandExecutor)
        }
        instanceResolver = tools.map {
            AndroidEmulatorInstanceResolver(
                adbPath: $0.adb.executablePath,
                executor: commandExecutor
            )
        }
        self.artifactMaterializer = artifactMaterializer
        self.installer = installer
        self.processSupervisor = processSupervisor
        self.sessionOpener = sessionOpener
        self.screenshotCapturer = screenshotCapturer
        // One art store for the mirror and the repair: Android Studio's art for a hardware profile
        // without a local skin, downloaded on demand into Trail's data folder.
        let artStore = AndroidDeviceArtStore(dataDirectory: configuration.dataDirectory)
        self.artStore = artStore
        self.deviceFrameResolver = deviceFrameResolver ?? AndroidAVDDeviceFrameResolver(artStore: artStore)
        self.skinInspector = skinInspector ?? AndroidAVDSkinInspector(artStore: artStore)
        self.emulatorLauncher = emulatorLauncher ?? LocalAndroidEmulatorLauncher()
        self.clock = clock
        self.state = state
    }

    public func discoverDevices() async throws -> [DeviceDescriptor] {
        guard let discovery else { throw unavailableHostTools() }
        return try await discovery.discover(observedMonotonicNanoseconds: clock.now())
    }

    public func hostPlatformConfiguration() async -> HostPlatformConfiguration {
        guard absentSDK else { return .configured }
        return .notConfigured(HostPlatformSetup(
            adapterID: adapterID,
            platform: .android,
            reason: .androidSDKNotFound
        ))
    }

    public func probeHostReadiness() async throws -> HostReadinessProbe {
        if case let .notConfigured(setup) = await hostPlatformConfiguration() {
            return try HostReadinessProbe.notConfigured(setup)
        }
        if let hostToolDiagnostic {
            return try HostReadinessProbe.unavailable(
                adapterID: adapterID,
                namespace: namespace,
                diagnostic: hostToolDiagnostic
            )
        }
        let devices = try await discoverDevices()
        return try HostReadinessProbe.discovery(
            adapterID: adapterID,
            namespace: namespace,
            devices: devices,
            toolchain: resolvedToolchainEvidence(),
            shellFrameAdvisories: shellFrameAdvisories(for: devices)
        )
    }

    private func resolvedToolchainEvidence() -> HostToolchainEvidence? {
        guard let tools else { return nil }
        let sdkRoot = tools.sdkRootPath
        let selection: String = switch tools.emulator.source {
        case .androidHome: "android_home"
        case .androidSDKRoot: "android_sdk_root"
        case .explicitOverride: "explicit_override"
        case .path: "path"
        case .packageManager: "package_manager"
        case .knownLocation: "known_location"
        }
        let version = Self.readSDKRevision(sdkRoot: sdkRoot) ?? "detected"
        return HostToolchainEvidence(
            selection: selection,
            path: sdkRoot,
            version: version
        )
    }

    private static func readSDKRevision(sdkRoot: String) -> String? {
        let rootURL = URL(fileURLWithPath: sdkRoot, isDirectory: true)
        let candidates = [
            rootURL.appendingPathComponent("platform-tools/source.properties"),
            rootURL.appendingPathComponent("emulator/source.properties"),
        ]
        for file in candidates {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for rawLine in text.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("Pkg.Revision=") {
                    let value = String(line.dropFirst("Pkg.Revision=".count))
                        .trimmingCharacters(in: .whitespaces)
                    if !value.isEmpty { return value }
                }
            }
        }
        return nil
    }

    public func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID.namespace == namespace else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The device does not belong to the Android Emulator adapter.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        guard let device = try await discoverDevices().first(where: {
            $0.deviceID == deviceID
        }) else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The Android Emulator was not found.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        return device
    }

    public func startDevice(_ deviceID: DeviceID) async throws -> DeviceStartResult {
        try await startDevice(deviceID, coldBoot: false)
    }

    /// Boots from the AVD's quickboot snapshot when it has one and `coldBoot` is false. The first
    /// cold boot of an AVD (or one after the Emulator refused the snapshot) saves it once the guest
    /// is ready. The snapshot never makes a boot fail: any refusal or failed save ends in a usable
    /// cold boot.
    public func startDevice(_ deviceID: DeviceID, coldBoot: Bool) async throws -> DeviceStartResult {
        let initial = try await resolveDevice(deviceID)
        if initial.observedState == .started {
            // A running Emulator cannot change how it booted: say so instead of reporting a start
            // that changed nothing.
            if coldBoot {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The Android Emulator is already running, so it cannot boot cold. Stop it first, then start it with a cold boot.",
                    details: [.init(key: "deviceId", value: deviceID.rawValue)]
                )
            }
            return DeviceStartResult(device: initial, alreadyStarted: true)
        }
        guard initial.observedState == .stopped || initial.observedState == .transitioning else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The Android Emulator cannot be started from its current state.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        guard let tools else { throw unavailableHostTools() }

        var bootMode: AndroidEmulatorBootMode?
        if initial.observedState == .stopped {
            bootMode = try await emulatorLauncher.launch(
                executablePath: tools.emulator.executablePath,
                avdName: deviceID.nativeIdentifier,
                coldBoot: coldBoot
            )
        }

        let startedAt = clock.now()
        let deadline = startedAt.addingReportingOverflow(configuration.bootTimeoutNanoseconds)
        let deadlineValue = deadline.overflow ? UInt64.max : deadline.partialValue
        let changeWaiter = deviceChanges.map { AndroidDeviceChangeWaiter(changes: $0()) }
        defer { changeWaiter?.stop() }
        while clock.now() < deadlineValue {
            try Task.checkCancellation()
            let observed = try await discoverDevices().first(where: { $0.deviceID == deviceID })
            if let observed,
               observed.observedState == .started,
               observed.sessionReadiness == .ready {
                try await awaitLauncherSettled(deviceID, deadline: deadlineValue)
                if let bootMode {
                    await discardRefusedQuickbootSnapshot(deviceID, bootMode: bootMode)
                }
                return DeviceStartResult(device: observed, alreadyStarted: false)
            }
            try await awaitBootProgress(observed: observed, changeWaiter: changeWaiter)
        }

        throw TrailError(
            code: .timeout,
            message: "The Android Emulator did not become ready before the start deadline.",
            retryable: true,
            details: [.init(key: "deviceId", value: deviceID.rawValue)]
        )
    }

    /// A snapshot the Emulator refused (the AVD's hardware changed since the save) is dropped: the
    /// boot went cold, and the stop that ends this run saves a new one.
    private func discardRefusedQuickbootSnapshot(
        _ deviceID: DeviceID,
        bootMode: AndroidEmulatorBootMode
    ) async {
        guard bootMode == .snapshot else { return }
        let avdName = deviceID.nativeIdentifier
        guard await emulatorLauncher.restoredSnapshot(avdName: avdName) == false else { return }
        AndroidLog.device.debug(
            "Emulator did not restore the quickboot snapshot; dropping it",
            ["avd": .private(avdName)]
        )
        AndroidEmulatorQuickbootSnapshot.discard(avdName: avdName, avdHome: AndroidAVDHome.directory())
    }

    /// `adb emu avd snapshot save`. True when the Emulator confirmed it. Best effort: a failure is
    /// logged, never thrown, and a partial snapshot stays (the Emulator refuses it at the next boot
    /// and that boot saves a new one; removing it here could cut a write still in flight).
    private func saveQuickbootSnapshot(_ deviceID: DeviceID) async -> Bool {
        guard let tools, let instanceResolver else { return false }
        let avdName = deviceID.nativeIdentifier
        do {
            let serial = try await instanceResolver.resolveLifecycleSerial(deviceID)
            let command = try await commandExecutor.run(
                AndroidCommand(
                    executable: tools.adb.executablePath,
                    arguments: ["-s", serial, "emu", "avd", "snapshot", "save", AndroidEmulatorQuickbootSnapshot.name]
                ),
                timeoutNanoseconds: configuration.stopTimeoutNanoseconds
            )
            // The console answers `OK` on success and `KO: <reason>` otherwise, with exit status 0.
            let output = command.standardOutput
            let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            guard command.termination.succeeded,
                  lines.contains("OK"),
                  !lines.contains(where: { $0.hasPrefix("KO") }) else {
                AndroidLog.device.debug(
                    "Quickboot snapshot save failed",
                    ["avd": .private(avdName), "output": .private(output)]
                )
                return false
            }
            return true
        } catch {
            AndroidLog.device.debug(
                "Quickboot snapshot save failed",
                ["avd": .private(avdName), "error": .error(error)]
            )
            return false
        }
    }

    /// The Emulator process this Session runs on: the discovery file's, else the one this daemon
    /// launched. Nil when neither is known (an Emulator started elsewhere that wrote no file).
    private func emulatorLaunchIdentity(serial: String, avdName: String) async -> String? {
        if let endpoint = AndroidEmulatorControlEndpointLocator.endpoint(serial: serial) {
            return String(endpoint.processID)
        }
        return await emulatorLauncher.processIdentifier(avdName: avdName).map { String($0) }
    }

    public func stopDevice(_ deviceID: DeviceID) async throws -> DeviceStopResult {
        let initial = try await resolveDevice(deviceID)
        if initial.observedState == .stopped {
            return DeviceStopResult(device: initial, alreadyStopped: true)
        }
        guard initial.observedState == .started || initial.observedState == .transitioning else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The Android Emulator cannot be stopped from its current state.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        guard let tools, let instanceResolver else { throw unavailableHostTools() }

        let serial = try await instanceResolver.resolveLifecycleSerial(deviceID)
        // The next boot restores the snapshot, so it has to hold what the user did. Only a guest that
        // finished booting can be saved.
        if initial.observedState == .started, initial.sessionReadiness == .ready {
            _ = await saveQuickbootSnapshot(deviceID)
        }
        // A refused kill is not a failed stop when the Emulator is already off or on its way
        // down (a second quit, a guest that powered itself off): the wait below confirms it. Any
        // other refusal is retried once, then reported with adb's own status and output.
        var attempt = 0
        while true {
            attempt += 1
            let command = try await commandExecutor.run(
                AndroidCommand(
                    executable: tools.adb.executablePath,
                    arguments: ["-s", serial, "emu", "kill"]
                ),
                timeoutNanoseconds: configuration.stopTimeoutNanoseconds
            )
            if command.termination.succeeded { break }
            let status = Self.describe(command.termination)
            AndroidLog.device.warning(
                "Android Emulator shutdown command failed",
                [
                    "device": .public(deviceID),
                    "attempt": .public(attempt),
                    "adb.exit": .public(Self.exitCode(command.termination)),
                    "adb.signal": .public(Self.signal(command.termination)),
                    "stdout": .private(command.standardOutput),
                    "stderr": .private(command.standardError),
                ]
            )
            let refreshed = try await resolveDevice(deviceID)
            if refreshed.observedState == .stopped {
                return DeviceStopResult(device: refreshed, alreadyStopped: false)
            }
            // Still refused after a retry while the state is changing: the Emulator is on its way
            // down, and the wait below says whether it got there.
            if refreshed.observedState == .transitioning, attempt >= 2 { break }
            guard attempt < 2 else {
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "The Android Emulator shutdown command failed.",
                    retryable: true,
                    details: [
                        .init(key: "deviceId", value: deviceID.rawValue),
                        .init(key: "serial", value: serial),
                        .init(key: "adbStatus", value: status),
                    ]
                )
            }
            try await Task.sleep(nanoseconds: configuration.stopPollIntervalNanoseconds)
        }

        let deadlineResult = clock.now().addingReportingOverflow(
            configuration.stopTimeoutNanoseconds
        )
        let deadline = deadlineResult.overflow ? UInt64.max : deadlineResult.partialValue
        // An Emulator this daemon launched has a known pid: wait for its exit event (EVFILT_PROC)
        // instead of polling. One started outside Trail has none and keeps the poll below, which
        // also confirms the stopped state once the process is gone.
        if let pid = await emulatorLauncher.processIdentifier(avdName: deviceID.nativeIdentifier) {
            // A timeout is not an error here: the confirmation loop below reads the real state
            // and raises the stop timeout with its details.
            _ = await ProcessExitWaiter.waitForExit(
                of: pid,
                timeoutNanoseconds: configuration.stopTimeoutNanoseconds
            )
        }
        while clock.now() < deadline {
            try Task.checkCancellation()
            let observed = try await resolveDevice(deviceID)
            if observed.observedState == .stopped {
                return DeviceStopResult(device: observed, alreadyStopped: false)
            }
            try await Task.sleep(nanoseconds: configuration.stopPollIntervalNanoseconds)
        }

        throw TrailError(
            code: .timeout,
            message: "The Android Emulator did not stop before the shutdown deadline.",
            retryable: true,
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "serial", value: serial),
            ]
        )
    }

    private static func exitCode(_ termination: AndroidCommandTermination) -> Int {
        if case let .exited(code) = termination { return Int(code) }
        return -1
    }

    private static func signal(_ termination: AndroidCommandTermination) -> Int {
        if case let .signaled(signal) = termination { return Int(signal) }
        return 0
    }

    private static func describe(_ termination: AndroidCommandTermination) -> String {
        switch termination {
        case let .exited(code): "exited \(code)"
        case let .signaled(signal): "signaled \(signal)"
        }
    }

    /// Deletes the AVD: its folder and its `<name>.ini` pointer, under the AVD home the discovery
    /// reads (`AndroidAVDHome`), the way the setup writes them (no `avdmanager`, so no Java). The
    /// Emulator must be stopped (the Runtime stops it before calling here).
    public func deleteDevice(_ deviceID: DeviceID) async throws -> DeviceDeleteResult {
        // The Runtime stopped it just now and the emulator process may still be exiting: wait a moment
        // for the discovered state to say stopped before refusing.
        var initial = try await resolveDevice(deviceID)
        for _ in 0..<20 where initial.observedState != .stopped {
            try await Task.sleep(nanoseconds: configuration.stopPollIntervalNanoseconds)
            initial = try await resolveDevice(deviceID)
        }
        guard initial.observedState == .stopped else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The Android Emulator must be stopped before it is deleted.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        let avdName = deviceID.nativeIdentifier
        let avdHome = AndroidAVDHome.directory()
        let folder = AndroidAVDInstallation.avdFolder(avdName: avdName, in: avdHome)
        let pointer = avdHome.appendingPathComponent("\(avdName).ini", isDirectory: false)
        // The `.ini` declares the folder (`path=`): never remove a recursive tree it merely points at. Only an
        // AVD folder (`*.avd` holding its `config.ini`) goes; anything else is refused.
        let folderExists = FileManager.default.fileExists(atPath: folder.path)
        let isAVDFolder = folder.pathExtension == "avd"
            && FileManager.default.fileExists(atPath: folder.appendingPathComponent("config.ini").path)
        guard !folderExists || isAVDFolder else {
            AndroidLog.device.debug(
                "AVD delete refused: declared folder is not an AVD folder",
                ["avd": .private(avdName), "path": .private(folder.path)]
            )
            throw TrailError(
                code: .invalidArgument,
                message: "The Android Emulator's `.ini` points at a folder that is not an AVD folder, so Trail will not delete it. Delete the emulator in Android Studio.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        do {
            // The folder first, the pointer last: a crash never leaves a pointer to a folder
            // that is half removed, and a retry finds nothing left to remove.
            try Self.removeIfPresent(folder)
            try Self.removeIfPresent(pointer)
        } catch {
            AndroidLog.device.debug(
                "AVD could not be deleted",
                ["avd": .private(avdName), "path": .private(folder.path), "error": .error(error)]
            )
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android Emulator could not be deleted: its files could not be removed. Close what uses them and try again.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        let remaining = try await discoverDevices().contains { $0.deviceID == deviceID }
        guard !remaining else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android Emulator is still listed after it was deleted.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        return DeviceDeleteResult(deviceID: deviceID, wasRunning: false)
    }

    private static func removeIfPresent(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // Already gone: a retry after a partial delete.
        }
    }

    /// Reboots the guest in place (`adb reboot`) instead of killing the emulator: the emulator
    /// process keeps its launch options (virtual-scene camera) and its gRPC token. Returns once a
    /// new boot (a `boot_id` different from the one rebooted) reports `sys.boot_completed`. The
    /// screen is never unlocked here: a device with a screen lock stays locked for its user.
    /// A stopped device is only started (`wasStopped`).
    public func restartDevice(_ deviceID: DeviceID) async throws -> DeviceRestartResult {
        let initial = try await resolveDevice(deviceID)
        if initial.observedState == .stopped {
            let started = try await startDevice(deviceID)
            return DeviceRestartResult(device: started.device, wasStopped: true)
        }
        guard initial.observedState == .started else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The Android Emulator cannot be restarted while it is starting or stopping.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        return try await rebootAndAwaitNewBoot(deviceID)
    }

    /// `adb reboot` and the wait for a different, completed boot: the restart's own work, shared
    /// by the cold restart and the one inside a Session (the Emulator process, its gRPC endpoint
    /// and the mirror stay up).
    private func rebootAndAwaitNewBoot(_ deviceID: DeviceID) async throws -> DeviceRestartResult {
        guard let tools, let instanceResolver else { throw unavailableHostTools() }

        // The running instance proves the boot being replaced; without it a poll cannot tell the
        // old boot (still up for a moment after `reboot`) from the new one.
        let instance = try await instanceResolver.resolve(deviceID)
        let previousBoot = instance.bootIdentity.lowercased()
        let command = try await commandExecutor.run(
            AndroidCommand(
                executable: tools.adb.executablePath,
                arguments: ["-s", instance.serial, "reboot"]
            ),
            timeoutNanoseconds: configuration.stopTimeoutNanoseconds
        )
        guard command.termination.succeeded else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android Emulator reboot command failed.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "serial", value: instance.serial),
                ]
            )
        }

        let deadlineResult = clock.now().addingReportingOverflow(
            configuration.bootTimeoutNanoseconds
        )
        let deadline = deadlineResult.overflow ? UInt64.max : deadlineResult.partialValue
        let changeWaiter = deviceChanges.map { AndroidDeviceChangeWaiter(changes: $0()) }
        defer { changeWaiter?.stop() }
        while clock.now() < deadline {
            try Task.checkCancellation()
            // While the guest reboots adb loses the device; discovery reports it as transitioning
            // or stopped, and only a different, completed boot ends the wait.
            let observed = try await discoverDevices().first(where: { $0.deviceID == deviceID })
            if let observed,
               observed.observedState == .started,
               observed.sessionReadiness == .ready,
               let bootIdentity = observed.bootIdentity,
               bootIdentity.lowercased() != previousBoot {
                try await awaitLauncherSettled(deviceID, deadline: deadline)
                return DeviceRestartResult(device: observed, wasStopped: false)
            }
            try await awaitBootProgress(observed: observed, changeWaiter: changeWaiter)
        }

        throw TrailError(
            code: .timeout,
            message: "The Android Emulator did not finish rebooting before the boot deadline.",
            retryable: true,
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "serial", value: instance.serial),
            ]
        )
    }

    /// Waits before the next read of the device list during a start or restart.
    ///
    /// Event-driven while the device is absent from adb or still the old boot (it appears, goes
    /// offline or leaves: adb's tracker announces it), with `deviceChangeSafetyIntervalNanoseconds`
    /// as the net. Once adb sees the guest but boot is not complete (transitioning, or started and
    /// not ready), the wait is the poll interval: `sys.boot_completed` is a guest property and
    /// produces no adb event. Without a change source every wait is the poll interval.
    private func awaitBootProgress(
        observed: DeviceDescriptor?,
        changeWaiter: AndroidDeviceChangeWaiter?
    ) async throws {
        let bootInFlight = observed.map {
            $0.observedState == .transitioning
                || ($0.observedState == .started && $0.sessionReadiness != .ready)
        } ?? false
        if let changeWaiter, !bootInFlight {
            await changeWaiter.wait(
                timeoutNanoseconds: configuration.deviceChangeSafetyIntervalNanoseconds
            )
            return
        }
        try await Task.sleep(nanoseconds: configuration.bootPollIntervalNanoseconds)
    }

    /// `sys.boot_completed` is not "usable": the launcher resumes a moment later, and an app
    /// launched in that gap ends up behind it. Start and restart wait for the Home package to be
    /// the resumed activity, bounded by the boot deadline and `launcherSettleTimeoutNanoseconds`.
    /// The probe reads the guest's activity stack, which adb does not announce, so this wait stays
    /// on the poll interval (bounded by `launcherSettleTimeoutNanoseconds`).
    /// Best effort by design: a guest the probe cannot read, or one that never shows its
    /// launcher (setup wizard), is returned as booted, with the reason in the debug log.
    private func awaitLauncherSettled(_ deviceID: DeviceID, deadline: UInt64) async throws {
        guard let tools, let instanceResolver else { return }
        let settleCap = clock.now().addingReportingOverflow(
            configuration.launcherSettleTimeoutNanoseconds
        )
        let settleDeadline = min(
            deadline,
            settleCap.overflow ? UInt64.max : settleCap.partialValue
        )
        let probe: AndroidLauncherSettleProbe
        do {
            let instance = try await instanceResolver.resolve(deviceID)
            probe = AndroidLauncherSettleProbe(
                adbPath: tools.adb.executablePath,
                serial: instance.serial,
                executor: commandExecutor,
                commandTimeoutNanoseconds: 10_000_000_000
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.debugLog("android_launcher_settle_skipped", deviceID, "resolve failed: \(error)")
            return
        }
        var lastResumed = ""
        while true {
            try Task.checkCancellation()
            do {
                switch try await probe.observe() {
                case .settled:
                    return
                case .unobservable:
                    Self.debugLog("android_launcher_settle_unobservable", deviceID, "")
                    return
                case let .notSettled(resumedPackage):
                    lastResumed = resumedPackage
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Self.debugLog("android_launcher_settle_skipped", deviceID, "probe failed: \(error)")
                return
            }
            guard clock.now() < settleDeadline else {
                Self.debugLog(
                    "android_launcher_settle_expired",
                    deviceID,
                    "resumed=\(lastResumed)"
                )
                return
            }
            try await Task.sleep(nanoseconds: configuration.bootPollIntervalNanoseconds)
        }
    }

    private static func debugLog(_ event: String, _ deviceID: DeviceID, _ detail: String) {
        AndroidLog.device.debug(
            "\(event, privacy: .private)",
            ["device": .public(deviceID), "detail": .private(detail)]
        )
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
                    message: "The Session token does not match the Android Emulator."
                ),
                resourceAbsenceProven: true
            )
        }
        guard device.observedState == .started,
              device.sessionReadiness == .ready,
              let deviceBootIdentity = device.bootIdentity,
              deviceBootIdentity == token.bootIdentity
        else {
            throw SessionSetupFailure(
                error: TrailError(
                    code: .deviceNotReady,
                    message: "The Android Emulator is not ready for a Session.",
                    retryable: true,
                    details: [.init(key: "deviceId", value: device.deviceID.rawValue)]
                ),
                resourceAbsenceProven: true
            )
        }

        var cleanup: AndroidRunnerSessionCleanup?
        var reserved = false
        do {
            try Task.checkCancellation()
            guard let tools, let instanceResolver else { throw unavailableHostTools() }
            let initialInstance = try await instanceResolver.resolve(
                device.deviceID,
                expectedBootIdentity: token.bootIdentity
            )
            try await state.reserve(token, recoveringOverSerial: initialInstance.serial)
            reserved = true

            let sessionCleanup = AndroidRunnerSessionCleanup(
                adbPath: tools.adb.executablePath,
                serial: initialInstance.serial,
                token: token,
                processSupervisor: processSupervisor,
                state: state,
                timeoutNanoseconds: policy.resourceCleanupDeadlineNanoseconds
            )
            cleanup = sessionCleanup
            guard await state.attachTeardown(
                { await sessionCleanup.run() },
                recovery: { _ in await sessionCleanup.recover() },
                for: token
            ) else {
                throw TrailError(
                    code: .sessionStale,
                    message: "The Android Runner generation became stale during setup."
                )
            }

            let adbPath = tools.adb.executablePath
            let serial = initialInstance.serial
            await forgetInstallIfReturned(device.deviceID, serial: serial)
            // One gRPC connection to the Emulator for the whole generation; cleanup closes it.
            let emulator = AndroidEmulatorSessionEmulatorConnection(serial: serial)
            guard await sessionCleanup.attachEmulatorConnection(emulator, registry: sessionConnections, token: token) else {
                throw TrailError(
                    code: .sessionStale,
                    message: "The Android Runner generation became stale during setup."
                )
            }
            let runnerLaunch = AndroidRunnerLaunchContext(
                deviceID: device.deviceID,
                token: token,
                bootIdentity: token.bootIdentity,
                policy: policy,
                adbPath: adbPath,
                initialSerial: serial,
                cleanup: sessionCleanup,
                // A snapshot restore keeps the boot ID but not the installs made after the save:
                // the Emulator process is what differs between launches.
                launchIdentity: await emulatorLaunchIdentity(serial: serial, avdName: device.deviceID.nativeIdentifier)
            )
            // A locked device does not start the Runner until its user unlocks it. The Session
            // comes up without it so the mirror shows the lock screen and takes the unlock.
            let locked = await userStorageState(adbPath: adbPath, serial: serial) == .locked
            let rawConnection: (any AndroidRunnerSessionCapabilityConnection)? = if locked {
                nil
            } else {
                try await runnerLauncher().launch(runnerLaunch)
            }
            if locked {
                Self.debugLog("android_session_locked serial=\(serial) generation=\(token.ordinal)")
            }
            // No curated `adb reverse` set: the React Native app's own dev-server port is reversed
            // when Trail launches it, opens its dev client or looks for its inspector.

            // The stream asks the same fold authority for the geometry (lit display included) of each epoch.
            let fold = await makeFoldController(
                adbPath: adbPath,
                serial: serial,
                policy: policy,
                emulator: emulator
            )
            let streamHub = makeStreamHub(
                adbPath: adbPath,
                serial: serial,
                generation: token.ordinal,
                policy: policy,
                fold: fold,
                emulator: emulator
            )
            guard await sessionCleanup.attachStreamHub(streamHub) else {
                await fold?.close()
                _ = await streamHub.shutdown()
                throw TrailError(
                    code: .sessionStale,
                    message: "The Android screen stream became stale during Session setup."
                )
            }

            let connection = AndroidEmulatorSessionConnection(
                connection: rawConnection,
                cleanup: sessionCleanup,
                screenshotCapturer: screenshotCapturer,
                adbPath: adbPath,
                serial: serial,
                screenshotDeadlineNanoseconds: policy.connectionDeadlineNanoseconds,
                deviceFrameResolver: deviceFrameResolver,
                avdName: device.deviceID.nativeIdentifier,
                streamHub: streamHub,
                applicationProvider: AndroidApplicationProvider(
                    adbPath: adbPath,
                    serial: serial,
                    deviceID: device.deviceID,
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
                commandExecutor: commandExecutor,
                fold: fold,
                emulatorInput: { try emulator.connection() },
                emulatorControl: { try emulator.connection() },
                hostFrame: AndroidEmulatorSessionHostFrameCapture(connection: { try emulator.connection() }),
                clock: clock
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
            await connection.attachRestarter(AndroidSessionRestarter(
                reboot: { [self] in try await self.rebootAndAwaitNewBoot(device.deviceID) },
                resumeRunner: { [self] connection, bootIdentity in
                    var launch = runnerLaunch
                    if let bootIdentity { launch.bootIdentity = bootIdentity }
                    return await self.resumeRunner(connection: connection, launch: launch)
                }
            ))
            // Over ADB, so it works locked too; before the first lease, so nothing reads the old state.
            await connection.attachTalkBackRestore(
                deviceID: device.deviceID,
                files: AndroidTalkBackRestoreFiles(dataDirectory: configuration.dataDirectory)
            )
            if locked {
                await startUnlockWatcher(connection: connection, launch: runnerLaunch)
            }
            return connection
        } catch let failure as SessionSetupFailure {
            let report = await rollback(cleanup: cleanup, token: token, reserved: reserved)
            throw SessionSetupFailure(
                error: failure.error,
                resourceAbsenceProven: failure.resourceAbsenceProven
                    && report.resourceAbsenceProven
            )
        } catch {
            let report = await rollback(cleanup: cleanup, token: token, reserved: reserved)
            throw SessionSetupFailure(
                error: AndroidRunnerLauncher.mapSetupError(error),
                resourceAbsenceProven: report.resourceAbsenceProven
            )
        }
    }

    /// A real two-panel foldable (one guest read at setup) gets the fold authority. It drives the
    /// Session's Emulator connection, opened on first use (an Emulator Trail started).
    private func makeFoldController(
        adbPath: String,
        serial: String,
        policy: RuntimePolicy,
        emulator: AndroidEmulatorSessionEmulatorConnection
    ) async -> AndroidHostFoldController? {
        let guest = AndroidADBFoldGuestReader(
            adbPath: adbPath,
            serial: serial,
            commandExecutor: commandExecutor,
            timeoutNanoseconds: min(policy.connectionDeadlineNanoseconds, 5_000_000_000)
        )
        guard let layout = await AndroidFoldLayoutProbe.probe(guest, serial: serial) else { return nil }
        return AndroidHostFoldController(layout: layout, serial: serial, guest: guest) {
            try emulator.connection()
        }
    }

    public func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        guard deviceID.namespace == namespace else {
            return SessionTeardownReport(resourceAbsenceProven: true)
        }
        guard let recovery = await state.recoveryAction(for: deviceID) else {
            return SessionTeardownReport(resourceAbsenceProven: true)
        }
        let report = await recovery(nil)
        if report.resourceAbsenceProven {
            await state.clear(deviceID: deviceID)
        }
        return report
    }


    public func shutdownAdapter() async -> [CleanupFailure] {
        await restoreTalkBackLeftOn()
        let actions = await state.beginShutdown()
        let reports = await withTaskGroup(
            of: SessionTeardownReport.self,
            returning: [SessionTeardownReport].self
        ) { group in
            for action in actions {
                group.addTask { await action() }
            }
            var reports: [SessionTeardownReport] = []
            for await report in group { reports.append(report) }
            return reports
        }
        await state.finishShutdown()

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

    /// A Session that retired for idleness keeps TalkBack on (the CLI's `on` must outlive it), so
    /// a ready Session's own restore (`prepareForRuntimeShutdown`) never sees it. The daemon
    /// stopping puts back what this process changed, over ADB, on every running emulator.
    private func restoreTalkBackLeftOn() async {
        guard let tools, let instanceResolver else { return }
        let files = AndroidTalkBackRestoreFiles(dataDirectory: configuration.dataDirectory)
        let devices: [DeviceDescriptor]
        do {
            devices = try await discoverDevices()
        } catch {
            AndroidLog.screenReader.debug(
                "TalkBack restore at shutdown skipped: discovery failed error=\(error: error)"
            )
            return
        }
        await withTaskGroup(of: Void.self) { group in
            for device in devices where device.observedState == .started {
                group.addTask { [commandExecutor] in
                    let deviceID = device.deviceID
                    do {
                        guard let record = try files.load(deviceID),
                              AndroidTalkBackRestoreMoment.runtimeShutdown.applies(to: record)
                        else { return }
                        let serial = try await instanceResolver.resolveLifecycleSerial(deviceID)
                        let result = try await commandExecutor.run(
                            AndroidCommand(
                                executable: tools.adb.executablePath,
                                arguments: ["-s", serial, "shell", record.settings.writeScript]
                            ),
                            timeoutNanoseconds: Self.talkBackRestoreTimeoutNanoseconds
                        )
                        guard result.termination.succeeded else {
                            AndroidLog.screenReader.debug(
                                "TalkBack restore at shutdown failed device=\(deviceID, privacy: .id) termination=\(String(describing: result.termination), privacy: .private)"
                            )
                            return
                        }
                        try files.remove(deviceID)
                        AndroidLog.screenReader.debug(
                            "TalkBack restored at shutdown without a ready Session device=\(deviceID, privacy: .id)"
                        )
                    } catch {
                        AndroidLog.screenReader.debug(
                            "TalkBack restore at shutdown failed device=\(deviceID, privacy: .id) error=\(error: error)"
                        )
                    }
                }
            }
        }
    }

    static let talkBackRestoreTimeoutNanoseconds: UInt64 = 10_000_000_000

    private func rollback(
        cleanup: AndroidRunnerSessionCleanup?,
        token: GenerationToken,
        reserved: Bool
    ) async -> SessionTeardownReport {
        if let cleanup {
            return await cleanup.run()
        }
        if reserved { await state.release(token) }
        return SessionTeardownReport(resourceAbsenceProven: true)
    }

    /// The generation's Runner launcher: the shared one, with the Emulator's own target check
    /// (the adb instance must still be the boot the Session was set up on).
    private func runnerLauncher() throws -> AndroidRunnerLauncher {
        guard let instanceResolver else { throw unavailableHostTools() }
        return AndroidRunnerLauncher(
            artifactMaterializer: artifactMaterializer,
            artifactInputs: configuration.artifactInputs,
            installer: installer,
            processSupervisor: processSupervisor,
            sessionOpener: sessionOpener,
            commandExecutor: commandExecutor,
            guestPort: configuration.guestPort,
            confirmTarget: { context in
                let launchInstance = try await instanceResolver.resolve(
                    context.deviceID,
                    expectedBootIdentity: context.bootIdentity
                )
                guard launchInstance.serial == context.initialSerial else {
                    throw TrailError(
                        code: .deviceChanged,
                        message: "The Android Emulator ADB instance changed during Session setup.",
                        retryable: true
                    )
                }
                return launchInstance.serial
            }
        )
    }

    private func userStorageState(adbPath: String, serial: String) async -> AndroidRunnerLauncher.UserStorageState {
        await AndroidRunnerLauncher.userStorageState(adbPath: adbPath, serial: serial, executor: commandExecutor)
    }

    /// The new boot after a restart inside the Session, like a new Session's setup: a locked
    /// device waits for its user (unlock watcher); otherwise the Runner starts now. Returns
    /// whether the boot is locked.
    private func resumeRunner(
        connection: AndroidEmulatorSessionConnection,
        launch: AndroidRunnerLaunchContext
    ) async -> Bool {
        // A reboot drops the app's reverse rule with the adb transport; the next launch or React
        // Native look puts it back.
        let locked = await userStorageState(adbPath: launch.adbPath, serial: launch.initialSerial) == .locked
        await connection.finishReboot(locked: locked)
        if locked {
            Self.debugLog("android_session_locked_after_restart serial=\(launch.initialSerial)")
            await startUnlockWatcher(connection: connection, launch: launch)
            return true
        }
        do {
            let runner = try await runnerLauncher().launch(launch)
            await connection.activateRunner(runner)
            Self.debugLog("android_runner_ready_after_restart serial=\(launch.initialSerial)")
        } catch is CancellationError {
            Self.debugLog("android_restart_runner_launch_cancelled serial=\(launch.initialSerial)")
        } catch {
            let mapped = AndroidRunnerLauncher.mapSetupError(error)
            Self.debugLog(
                "android_restart_runner_launch_failed serial=\(launch.initialSerial) code=\(mapped.code.rawValue)"
            )
            await connection.failRunner(mapped)
        }
        return false
    }

    /// The task that starts the Runner once the user unlocks; the Session's cleanup owns it.
    private func startUnlockWatcher(
        connection: AndroidEmulatorSessionConnection,
        launch: AndroidRunnerLaunchContext
    ) async {
        let watcher = Task { [self] in
            await self.watchForUnlock(connection: connection, launch: launch)
        }
        if !(await launch.cleanup.attachUnlockWatcher(watcher)) {
            Self.debugLog("android_unlock_watcher_rejected serial=\(launch.initialSerial)")
            watcher.cancel()
        }
    }

    /// Waits for the user to unlock the device (polling its user storage, bounded per read),
    /// then starts the Runner once and hands it to the Session. Trail never unlocks the device.
    /// Cancelled by the Session's cleanup.
    private func watchForUnlock(
        connection: AndroidEmulatorSessionConnection,
        launch: AndroidRunnerLaunchContext
    ) async {
        let serial = launch.initialSerial
        while !Task.isCancelled {
            do {
                let (deadline, overflow) = clock.now().addingReportingOverflow(
                    configuration.unlockPollIntervalNanoseconds
                )
                try await clock.sleep(untilMonotonicNanoseconds: overflow ? UInt64.max : deadline)
            } catch {
                Self.debugLog("android_unlock_watch_stopped serial=\(serial)")
                return
            }
            guard await userStorageState(adbPath: launch.adbPath, serial: serial) == .available else {
                continue
            }
            Self.debugLog("android_unlock_observed serial=\(serial) generation=\(launch.token.ordinal)")
            await connection.beginUnlocking()
            do {
                let runner = try await runnerLauncher().launch(launch)
                await connection.activateRunner(runner)
                Self.debugLog("android_runner_ready_after_unlock serial=\(serial)")
            } catch is CancellationError {
                Self.debugLog("android_unlock_runner_launch_cancelled serial=\(serial)")
            } catch {
                let mapped = AndroidRunnerLauncher.mapSetupError(error)
                Self.debugLog(
                    "android_unlock_runner_launch_failed serial=\(serial) code=\(mapped.code.rawValue)"
                )
                await connection.failRunner(mapped)
            }
            return
        }
    }

    /// The mirror: the Emulator's own host composition over the Session's gRPC connection,
    /// encoded on the Mac.
    private func makeStreamHub(
        adbPath: String,
        serial: String,
        generation: UInt64,
        policy: RuntimePolicy,
        fold: AndroidHostFoldController?,
        emulator: AndroidEmulatorSessionEmulatorConnection
    ) -> AndroidScreenStreamHub {
        let clock = self.clock
        #if canImport(VideoToolbox)
            let reader = AndroidDisplayGeometryReader(
                adbPath: adbPath,
                serial: serial,
                commandExecutor: commandExecutor,
                timeoutNanoseconds: min(policy.connectionDeadlineNanoseconds, 10_000_000_000)
            )
            var liveGeometry: AndroidEmulatorScreenStreamSource.GeometryResolver?
            if let fold {
                liveGeometry = { try await fold.decorate(try await reader.read()) }
            }
            let source = AndroidEmulatorScreenStreamSource(
                serial: serial,
                connection: { try emulator.connection() },
                mappingURL: configuration.emulatorFramesDirectory
                    .appendingPathComponent("\(serial)-\(generation).frames", isDirectory: false),
                rotationSignal: AndroidLogcatDisplayRotationSignal(adbPath: adbPath, serial: serial),
                readRotation: { try await reader.readSurfaceRotation() },
                liveGeometry: liveGeometry,
                clock: clock
            )
        #else
            let source = AndroidUnavailableScreenStreamSource()
        #endif
        return AndroidScreenStreamHub(source: source, clock: clock)
    }

    private static func debugLog(_ message: String) {
        AndroidLog.device.debug("\(message, privacy: .private)")
    }

    private func unavailableHostTools() -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: hostToolDiagnostic?.message
                ?? "Android host tooling is unavailable.",
            retryable: true,
            details: hostToolDiagnostic?.fields.map {
                TrailErrorDetail(key: $0.key, value: $0.value)
            } ?? []
        )
    }
}

extension AndroidEmulatorAdapter: DeviceShellFrameProvider {
    /// The AVD skin at its configured panel, for a device without a Session (stopped, booting,
    /// not ready). A foldable's shell takes the posture its AVD boots in (`hw.sensor.hinge.defaults`)
    /// while stopped or booting: Trail boots without saving a snapshot, so a booting fold is in that
    /// posture. A running one gets none: its posture is unknown without a Session.
    public func resolveShellFrame(_ deviceID: DeviceID) async throws -> PlatformDeviceFrame? {
        guard deviceID.namespace == namespace else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The device does not belong to the Android Emulator adapter.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        let avdName = deviceID.nativeIdentifier
        guard let geometry = await deviceFrameResolver.naturalScreenGeometry(forAVDName: avdName)
        else { return nil }
        if geometry.display?.isFoldable == true {
            // A running fold may be folded either way: a guessed shell would lie to the CLI, MCP and
            // the 2D mirror. Stopped and booting are in the boot posture.
            let state: DeviceObservedState?
            do {
                state = try await discoverDevices().first { $0.deviceID == deviceID }?.observedState
            } catch {
                AndroidLog.deviceFrame.debug("Foldable shell: device state unreadable \(error: error)")
                state = nil
            }
            guard state == .stopped || state == .transitioning else {
                AndroidLog.deviceFrame.debug(
                    "Foldable shell left out: the device runs in an unknown posture state=\(state?.rawValue ?? "unknown", privacy: .private)"
                )
                return nil
            }
        }
        return await deviceFrameResolver.resolveDeviceFrame(
            forAVDName: avdName,
            screenGeometry: geometry
        )
    }
}

extension AndroidEmulatorAdapter: DeviceShellArtProviding {
    public func downloadedShellArt() async -> [String] {
        artStore.downloadedModels()
    }

    public func shellArtChanges() -> AsyncStream<Void> {
        artStore.changes()
    }
}

extension AndroidEmulatorAdapter: DeviceShellFrameRepairing {
    /// Why the AVD has, or lacks, its skin; reads only its `config.ini` and the SDK's skins.
    public func diagnoseShellFrame(_ deviceID: DeviceID) async throws -> DeviceShellFrameDiagnosis {
        try requireOwnNamespace(deviceID)
        return try skinInspector.diagnose(deviceID)
    }

    /// Writes the AVD's `skin.*` lines when confirmed, then drops the resolved frame so the next
    /// read shows the skin right away. The Emulator's own window picks it up on its next boot.
    public func repairShellFrame(
        _ deviceID: DeviceID,
        confirmed: Bool
    ) async throws -> DeviceShellFrameRepairResult {
        try requireOwnNamespace(deviceID)
        let result = try await skinInspector.repair(deviceID, confirmed: confirmed)
        if result.applied {
            await deviceFrameResolver.invalidateDeviceFrame(forAVDName: deviceID.nativeIdentifier)
        }
        return result
    }

    /// One diagnosis per AVD without its skin; reads only each `config.ini`. A diagnosis that
    /// fails is logged and left out: the Doctor's verdict never depends on it.
    func shellFrameAdvisories(for devices: [DeviceDescriptor]) -> [DeviceShellFrameDiagnosis] {
        devices.compactMap { device in
            guard device.deviceID.namespace == namespace else { return nil }
            do {
                let diagnosis = try skinInspector.diagnose(device.deviceID)
                return diagnosis.needsAttention ? diagnosis : nil
            } catch {
                AndroidLog.deviceFrame.debug(
                    "Shell frame advisory skipped avd=\(device.deviceID.nativeIdentifier, privacy: .private) \(error: error)"
                )
                return nil
            }
        }
    }

    private func requireOwnNamespace(_ deviceID: DeviceID) throws {
        guard deviceID.namespace == namespace else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The device does not belong to the Android Emulator adapter.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
    }
}
