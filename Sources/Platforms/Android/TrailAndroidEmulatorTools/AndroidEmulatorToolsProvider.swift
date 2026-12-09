import TrailAndroidEmulator
import TrailAndroidShared
import TrailAndroidToolsShared
import TrailRuntime
import TrailTools

/// Android Emulator implementation boundary for the shared Trail Tools contracts.
///
/// The adb + Runner Tools come from `AndroidToolsBacking` (shared with physical devices); the
/// Emulator-only domains (camera, biometrics, location, network) live in this module. Discovery
/// is assembled here so the daemon observes one stable, deterministic Android capability catalog.
package struct AndroidEmulatorToolsProvider: AndroidToolsBacking, Sendable {
    package let providerID = "android-emulator-tools"
    package let namespace = DeviceNamespace.androidEmulator

    let configuration: AndroidEmulatorConfiguration
    let tools: AndroidHostToolResolution?
    package let hostToolDiagnostic: SafeDiagnostic?
    package let commandExecutor: any AndroidCommandExecuting
    let instanceResolver: AndroidEmulatorInstanceResolver?
    let networkCoordinator: AndroidNetworkCoordinator?
    let cameraRegistry: AndroidCameraRegistry
    /// How Trail reaches each running Emulator's own control endpoint (gRPC).
    let emulatorLocator: any AndroidCameraEmulatorLocating
    let fingerprintPacer = AndroidFingerprintPacer()
    /// The Mac's camera grant and inventory. The Emulator reads the Mac camera as a child of
    /// Trail, so Trail's grant is the one that matters; `nil` where the host has none to report.
    let hostCameraInventory: (any HostCameraInventory)?
    package let accessibilitySettingsRestoreStore = AndroidAccessibilitySettingsRestoreStore()
    /// TalkBack settings Trail changed, persisted under the data home.
    package let screenReaderRestoreStore: AndroidScreenReaderRestoreStore
    package let performanceSamplingCoordinator = PerformanceSamplingCoordinator()
    package let policy: AndroidToolsPolicy
    /// The adb server's device-list change signal (one fresh stream per call): what wakes the
    /// log follow's boot fence. Where it gives no signal (tests, adb server away) the fence's
    /// safety interval is what notices a changed instance.
    package let deviceChanges: AndroidDeviceListChanges
    package init(
        configuration: AndroidEmulatorConfiguration = .developmentDefault(),
        overrides: AndroidHostToolOverrides = AndroidHostToolOverrides(),
        environment: AndroidHostEnvironment = .process,
        policy: AndroidToolsPolicy = .init(),
        hostCameraInventory: (any HostCameraInventory)? = nil,
        deviceChanges: @escaping AndroidDeviceListChanges = AndroidEmulatorToolsProvider.adbDeviceChanges,
    ) {
        let executor = AndroidSubprocessCommandExecutor()
        self.init(
            configuration: configuration,
            resolution: Result {
                try AndroidHostToolResolver().resolve(
                    overrides: overrides,
                    environment: environment,
                )
            },
            commandExecutor: executor,
            policy: policy,
            hostCameraInventory: hostCameraInventory,
            deviceChanges: deviceChanges,
        )
    }

    package init(
        configuration: AndroidEmulatorConfiguration = .developmentDefault(),
        tools: AndroidHostToolResolution,
        commandExecutor: any AndroidCommandExecuting,
        policy: AndroidToolsPolicy = .init(),
        hostCameraInventory: (any HostCameraInventory)? = nil,
    ) {
        self.init(
            configuration: configuration,
            resolution: .success(tools),
            commandExecutor: commandExecutor,
            policy: policy,
            hostCameraInventory: hostCameraInventory,
        )
    }

    /// Tests reach the camera through `cameraLocator` instead of the Emulator discovery files.
    init(
        configuration: AndroidEmulatorConfiguration = .developmentDefault(),
        tools: AndroidHostToolResolution,
        commandExecutor: any AndroidCommandExecuting,
        policy: AndroidToolsPolicy = .init(),
        hostCameraInventory: (any HostCameraInventory)? = nil,
        cameraLocator: any AndroidCameraEmulatorLocating,
    ) {
        self.init(
            configuration: configuration,
            resolution: .success(tools),
            commandExecutor: commandExecutor,
            policy: policy,
            hostCameraInventory: hostCameraInventory,
            cameraLocator: cameraLocator,
        )
    }

    init(
        configuration: AndroidEmulatorConfiguration,
        resolution: Result<AndroidHostToolResolution, any Error>,
        commandExecutor: any AndroidCommandExecuting,
        policy: AndroidToolsPolicy,
        hostCameraInventory: (any HostCameraInventory)?,
        cameraLocator: (any AndroidCameraEmulatorLocating)? = nil,
        sessionConnections: AndroidEmulatorSessionConnections = .process,
        deviceChanges: @escaping AndroidDeviceListChanges = AndroidEmulatorToolsProvider.noDeviceChanges,
    ) {
        self.deviceChanges = deviceChanges
        self.configuration = configuration
        self.hostCameraInventory = hostCameraInventory
        screenReaderRestoreStore = AndroidScreenReaderRestoreStore(
            persistence: AndroidScreenReaderRestoreFiles(
                files: AndroidTalkBackRestoreFiles(dataDirectory: configuration.dataDirectory)
            )
        )
        let emulatorLocator = cameraLocator ?? AndroidCameraDiscoveryLocator(
            avdHome: AndroidAVDHome.directory(),
            sessionConnections: sessionConnections
        )
        self.emulatorLocator = emulatorLocator
        self.commandExecutor = commandExecutor
        self.policy = policy
        switch resolution {
        case let .success(tools):
            self.tools = tools
            hostToolDiagnostic = nil
            instanceResolver = AndroidEmulatorInstanceResolver(
                adbPath: tools.adb.executablePath,
                executor: commandExecutor,
            )
            networkCoordinator = AndroidNetworkCoordinator(
                adbPath: tools.adb.executablePath,
                commandExecutor: commandExecutor,
                timeoutNanoseconds: policy.commandTimeoutNanoseconds,
            )
            cameraRegistry = AndroidCameraRegistry(
                configuration: configuration,
                hostCameraInventory: hostCameraInventory,
                locator: emulatorLocator,
            )
        case let .failure(error as AndroidHostToolResolutionError):
            tools = nil
            hostToolDiagnostic = SafeDiagnostic(
                code: error.diagnostic.code,
                message: error.diagnostic.message,
                fields: [
                    .init(key: "tool", value: error.diagnostic.tool.rawValue),
                    .init(
                        key: "searchAttemptCount",
                        value: String(error.diagnostic.searchAttempts.count),
                    ),
                ],
            )
            instanceResolver = nil
            networkCoordinator = nil
            cameraRegistry = AndroidCameraRegistry(
                configuration: configuration,
                hostCameraInventory: hostCameraInventory,
                locator: emulatorLocator,
            )
        case .failure:
            tools = nil
            hostToolDiagnostic = SafeDiagnostic(
                code: "android_host_tool_resolution_failed",
                message: "Android host tooling could not be resolved.",
            )
            instanceResolver = nil
            networkCoordinator = nil
            cameraRegistry = AndroidCameraRegistry(
                configuration: configuration,
                hostCameraInventory: hostCameraInventory,
                locator: emulatorLocator,
            )
        }
    }

    /// adb's own device tracking (`host:track-devices-l`), as the daemon's device catalog uses.
    package static let adbDeviceChanges: AndroidDeviceListChanges = {
        AndroidAdbDeviceTracker(log: { message in
            AndroidObservabilityLog.native.debug("\(message, privacy: .private)")
        }).changes()
    }

    /// No host signal: a stream that ends at once.
    package static let noDeviceChanges: AndroidDeviceListChanges = {
        AsyncStream { $0.finish() }
    }

    package func capabilities(
        for context: ToolSessionContext,
    ) async throws -> [ToolCapabilityAvailability] {
        try validate(context)
        return try await capabilityCatalog(for: context)
    }

    func capabilityCatalog(
        for context: ToolSessionContext,
    ) async throws -> [ToolCapabilityAvailability] {
        let runner = try await runnerToolsReadiness(for: context)
        return observabilityCapabilities
            + [screenReaderOperations(installed: runner.talkBackInstalled)]
            + accessibilityClipboardCapabilities(
                accessibilityReady: runner.accessibility,
                clipboardReady: runner.clipboard,
                clipboardWriteReady: runner.clipboardWrite,
            )
            + environmentCapabilities
            + appDataCapabilities
            + networkCapabilities
            + [cameraCapabilities]
            + [regionalCapability(runnerReady: runner.regional)]
    }

    package var adbExecutablePath: String? { tools?.adb.executablePath }

    package func crashWatchInstance(for deviceID: DeviceID) async throws -> AndroidRunningInstance {
        guard let instanceResolver else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Android crash watcher cannot serve this device.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)],
                causes: [.hostTransportUnavailable]
            )
        }
        return try await instanceResolver.resolve(deviceID)
    }

    package func validate(_ context: ToolSessionContext) throws {
        guard context.deviceID.namespace == namespace else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Android Emulator Tools provider cannot serve this device namespace.",
                details: [
                    .init(key: "providerId", value: providerID),
                    .init(key: "expectedNamespace", value: namespace.rawValue),
                    .init(key: "actualNamespace", value: context.deviceID.namespace.rawValue),
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                    .init(key: "sessionId", value: context.sessionID),
                ],
            )
        }
    }

    package func requireInstance(
        for context: ToolSessionContext,
    ) async throws -> AndroidRunningInstance {
        guard let instanceResolver else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Android host tooling is unavailable for this Tool operation.",
                details: [
                    .init(key: "providerId", value: providerID),
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                ],
                causes: [.hostTransportUnavailable],
            )
        }
        do {
            return try await instanceResolver.resolve(
                context.deviceID,
                expectedBootIdentity: context.access.bootIdentity,
            )
        } catch let error as TrailError where error.code == .deviceChanged {
            await context.access.invalidateSession(error)
            throw error
        }
    }

    package func confirmInstance(
        _ expected: AndroidRunningInstance,
        for context: ToolSessionContext,
    ) async throws {
        let current = try await requireInstance(for: context)
        guard current == expected else {
            let error = TrailError(
                code: .deviceChanged,
                message: "The Android Emulator instance changed during the Tool operation.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                    .init(key: "expectedSerial", value: expected.serial),
                    .init(key: "actualSerial", value: current.serial),
                ],
            )
            await context.access.invalidateSession(error)
            throw error
        }
    }
}
