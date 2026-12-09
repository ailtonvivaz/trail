import TrailIOSSimulator
import TrailRuntime
import TrailTools

/// The iOS Simulator implementation boundary for Trail Tools.
///
/// Discovery does not launch a native subprocess. It reports the stable product
/// catalog and checks only local hook-binary availability.
public struct IOSSimulatorToolsProvider: ToolProvider, Sendable {
    public let providerID = "ios-simulator-tools"
    public let namespace = DeviceNamespace.iOSSimulator

    // Internal so domain conformances can live in their own files while sharing
    // exactly one configured native substrate owned by this provider value.
    let configuration: IOSSimulatorConfiguration
    let commandExecutor: any SimulatorCommandExecuting
    let logFollower: any IOSSimulatorLogFollowing
    let processSampler: any IOSProcessSampling
    let performanceSamplingCoordinator: PerformanceSamplingCoordinator
    let policy: IOSSimulatorToolsPolicy
    let accessibilityInspector: any IOSSimulatorAccessibilityInspecting
    let hostAccessibilitySettingsController: any IOSSimulatorHostAccessibilitySettingsControlling
    let guestAccessibilitySettingsController: any IOSSimulatorGuestAccessibilitySettingsControlling
    let notificationSettingsController: any IOSSimulatorNotificationSettingsControlling
    let hooksCoordinator: IOSSimulatorHooksCoordinator
    let cameraRegistry: IOSSimulatorCameraProviderRegistry
    /// Refuses an action whose guest feature this Simulator has turned off, and offers to turn
    /// it on, instead of letting it succeed and change nothing.
    let featureGate: SimulatorFeatureGate
    /// The custom status bar time; the same instance as the adapter's, which puts it back and
    /// keeps it moving while a Session is open.
    let statusBarClock: IOSSimulatorStatusBarClock

    public init(
        configuration: IOSSimulatorConfiguration = .developmentDefault(),
        commandExecutor: any SimulatorCommandExecuting = SubprocessCommandExecutor(),
        policy: IOSSimulatorToolsPolicy = .init(),
        accessibilityInspector: any IOSSimulatorAccessibilityInspecting = IOSSimulatorAccessibilityBridge.shared,
        hostAccessibilitySettingsController: any IOSSimulatorHostAccessibilitySettingsControlling = IOSSimulatorAccessibilityBridge.shared,
        guestAccessibilitySettingsController: (any IOSSimulatorGuestAccessibilitySettingsControlling)? = nil,
        notificationSettingsController: (any IOSSimulatorNotificationSettingsControlling)? = nil,
        hooksCoordinator: IOSSimulatorHooksCoordinator? = nil,
        cameraRuntimeFactory: @escaping IOSSimulatorCameraRuntimeFactory = { _ in
            IOSSimulatorCameraRuntime()
        },
        profileConfiguration: any SimulatorProfileConfiguring = StaticSimulatorProfileConfiguration(),
        statusBarClock: IOSSimulatorStatusBarClock? = nil
    ) {
        self.featureGate = SimulatorFeatureGate(configuration: profileConfiguration)
        self.statusBarClock = statusBarClock ?? IOSSimulatorStatusBarClock(dataDirectory: configuration.dataDirectory)
        self.configuration = configuration
        self.commandExecutor = commandExecutor
        self.logFollower = SubprocessIOSSimulatorLogFollower()
        self.processSampler = LibprocIOSProcessSampler()
        self.performanceSamplingCoordinator = PerformanceSamplingCoordinator()
        self.policy = policy
        self.accessibilityInspector = accessibilityInspector
        self.hostAccessibilitySettingsController = hostAccessibilitySettingsController
        self.guestAccessibilitySettingsController = guestAccessibilitySettingsController
            ?? IOSSimulatorGuestAccessibilitySettingsController(
                configuration: configuration,
                commandExecutor: commandExecutor
            )
        self.notificationSettingsController = notificationSettingsController
            ?? IOSSimulatorNotificationSettingsController(
                configuration: configuration,
                commandExecutor: commandExecutor
            )
        self.hooksCoordinator = hooksCoordinator ?? IOSSimulatorHooksCoordinator(
            configuration: configuration,
            commandExecutor: commandExecutor,
            timeoutNanoseconds: policy.hooksCommandTimeoutNanoseconds
        )
        cameraRegistry = IOSSimulatorCameraProviderRegistry(
            makeRuntime: cameraRuntimeFactory,
            selections: IOSSimulatorCameraSelectionStore(configuration: configuration)
        )
    }

    init(
        configuration: IOSSimulatorConfiguration,
        commandExecutor: any SimulatorCommandExecuting,
        logFollower: any IOSSimulatorLogFollowing,
        processSampler: any IOSProcessSampling = LibprocIOSProcessSampler(),
        performanceSamplingCoordinator: PerformanceSamplingCoordinator = .init(),
        policy: IOSSimulatorToolsPolicy = .init(),
        accessibilityInspector: any IOSSimulatorAccessibilityInspecting = IOSSimulatorAccessibilityBridge.shared,
        hostAccessibilitySettingsController: any IOSSimulatorHostAccessibilitySettingsControlling = IOSSimulatorAccessibilityBridge.shared,
        guestAccessibilitySettingsController: (any IOSSimulatorGuestAccessibilitySettingsControlling)? = nil,
        notificationSettingsController: (any IOSSimulatorNotificationSettingsControlling)? = nil,
        hooksCoordinator: IOSSimulatorHooksCoordinator? = nil,
        cameraRuntimeFactory: @escaping IOSSimulatorCameraRuntimeFactory = { _ in
            IOSSimulatorCameraRuntime()
        },
        cameraProcessExitWatcher: any IOSCameraProcessExitWatching = DispatchCameraProcessExitWatcher(),
        profileConfiguration: any SimulatorProfileConfiguring = StaticSimulatorProfileConfiguration(),
        statusBarClock: IOSSimulatorStatusBarClock? = nil
    ) {
        self.featureGate = SimulatorFeatureGate(configuration: profileConfiguration)
        self.statusBarClock = statusBarClock ?? IOSSimulatorStatusBarClock(dataDirectory: configuration.dataDirectory)
        self.configuration = configuration
        self.commandExecutor = commandExecutor
        self.logFollower = logFollower
        self.processSampler = processSampler
        self.performanceSamplingCoordinator = performanceSamplingCoordinator
        self.policy = policy
        self.accessibilityInspector = accessibilityInspector
        self.hostAccessibilitySettingsController = hostAccessibilitySettingsController
        self.guestAccessibilitySettingsController = guestAccessibilitySettingsController
            ?? IOSSimulatorGuestAccessibilitySettingsController(
                configuration: configuration,
                commandExecutor: commandExecutor
            )
        self.notificationSettingsController = notificationSettingsController
            ?? IOSSimulatorNotificationSettingsController(
                configuration: configuration,
                commandExecutor: commandExecutor
            )
        self.hooksCoordinator = hooksCoordinator ?? IOSSimulatorHooksCoordinator(
            configuration: configuration,
            commandExecutor: commandExecutor,
            timeoutNanoseconds: policy.hooksCommandTimeoutNanoseconds
        )
        cameraRegistry = IOSSimulatorCameraProviderRegistry(
            makeRuntime: cameraRuntimeFactory,
            selections: IOSSimulatorCameraSelectionStore(configuration: configuration),
            processExit: cameraProcessExitWatcher
        )
    }

    public func capabilities(
        for context: ToolSessionContext
    ) async throws -> [ToolCapabilityAvailability] {
        guard context.deviceID.namespace == namespace else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator Tools provider cannot serve this device namespace.",
                details: [
                    .init(key: "providerId", value: providerID),
                    .init(key: "expectedNamespace", value: namespace.rawValue),
                    .init(key: "actualNamespace", value: context.deviceID.namespace.rawValue),
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                    .init(key: "sessionId", value: context.sessionID),
                ]
            )
        }

        let hooksReady = await hooksCoordinator.hookBinaryIsAvailable()
        return Self.catalog(hooksReady: hooksReady)
    }

    /// Discovery describes only capabilities backed by code in this build.
    /// Planned domains are added by their own slices instead of appearing as unavailable stubs.
    private static func catalog(hooksReady: Bool) -> [ToolCapabilityAvailability] { [
        ToolCapabilityAvailability(
            id: .appData,
            status: .ready,
            operations: [
                ToolOperationAvailability(id: "listSources", status: .ready),
                ToolOperationAvailability(id: "readContent", status: .ready),
                ToolOperationAvailability(id: "readTable", status: .ready),
            ]
        ),
        ToolCapabilityAvailability(
            id: .logs,
            status: .ready,
            operations: [
                ToolOperationAvailability(id: "backfill", status: .ready),
                ToolOperationAvailability(id: "follow", status: .ready),
            ]
        ),
        ToolCapabilityAvailability(
            id: .performance,
            status: .ready,
            operations: [ToolOperationAvailability(id: "sample", status: .ready)]
        ),
        ToolCapabilityAvailability(
            id: .accessibility,
            status: .ready,
            operations: [
                ToolOperationAvailability(id: "hitTest", status: .ready),
                ToolOperationAvailability(id: "settings.read", status: .ready),
                ToolOperationAvailability(id: "settings.restore", status: .ready),
                ToolOperationAvailability(id: "settings.set", status: .ready),
                ToolOperationAvailability(id: "tree", status: .ready),
            ]
        ),
        ToolCapabilityAvailability(
            id: .location,
            status: .ready,
            operations: [
                ToolOperationAvailability(id: "clear", status: .ready),
                ToolOperationAvailability(id: "current", status: .ready),
                ToolOperationAvailability(id: "set", status: .ready),
            ]
        ),
        ToolCapabilityAvailability(
            id: .permissions,
            status: .ready,
            operations: [
                ToolOperationAvailability(id: "list", status: .ready),
                ToolOperationAvailability(id: "reset", status: .ready),
                ToolOperationAvailability(id: "set", status: .ready),
            ]
        ),
        ToolCapabilityAvailability(
            id: .biometrics,
            status: .ready,
            operations: [
                ToolOperationAvailability(id: "detect-prompt", status: .ready),
                ToolOperationAvailability(id: "get-enrollment", status: .ready),
                ToolOperationAvailability(id: "match", status: .ready),
                ToolOperationAvailability(id: "non-match", status: .ready),
                ToolOperationAvailability(id: "set-enrollment", status: .ready),
            ]
        ),
        ToolCapabilityAvailability(
            id: .clipboard,
            status: .ready,
            operations: [
                ToolOperationAvailability(id: "read", status: .ready),
                ToolOperationAvailability(id: "write", status: .ready),
            ]
        ),
        ToolCapabilityAvailability(
            id: .network,
            status: hooksReady ? .ready : .unavailable,
            operations: ["clear", "configure", "probe"].map {
                return ToolOperationAvailability(
                    id: $0,
                    status: hooksReady ? .ready : .unavailable,
                    diagnostic: hooksReady ? nil : networkUnavailableDiagnostic(operation: $0)
                )
            },
            diagnostic: hooksReady ? nil : networkUnavailableDiagnostic(operation: nil)
        ),
        ToolCapabilityAvailability(
            id: .camera,
            status: hooksReady ? .ready : .degraded,
            operations: [
                "clear", "codes", "confirm", "describe", "health", "host-cameras", "preview",
                "release", "restart", "set",
            ].map {
                if $0 == "host-cameras" {
                    return ToolOperationAvailability(id: $0, status: .ready)
                }
                return ToolOperationAvailability(
                    id: $0,
                    status: hooksReady ? .ready : .unavailable,
                    diagnostic: hooksReady ? nil : cameraUnavailableDiagnostic(operation: $0)
                )
            },
            diagnostic: hooksReady ? nil : cameraUnavailableDiagnostic(operation: nil)
        ),
        ToolCapabilityAvailability(
            id: .regional,
            status: .ready,
            operations: [
                ToolOperationAvailability(id: "get", status: .ready),
                ToolOperationAvailability(id: "set", status: .ready),
            ]
        ),
        screenReaderAvailability(),
    ] }

    private static func networkUnavailableDiagnostic(operation: String?) -> SafeDiagnostic {
        var fields = [
            DiagnosticField(key: "providerId", value: "ios-simulator-tools"),
            DiagnosticField(key: "capability", value: ToolCapabilityID.network.rawValue),
        ]
        if let operation {
            fields.append(DiagnosticField(key: "operation", value: operation))
        }
        return SafeDiagnostic(
            code: "ios_simulator_hooks_binary_unavailable",
            message: "The iOS hooks binary is not installed in the Trail cache.",
            fields: fields
        )
    }

}
