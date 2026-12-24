import Foundation
import TrailAndroidDevice
import TrailAndroidShared
import TrailAndroidToolsShared
import TrailRuntime
import TrailTools

/// Tools of physical Android devices.
///
/// The adb + Runner Tools are the ones the Emulator serves (`AndroidToolsBacking`); only the way
/// to the device differs. A Tool operation addresses the exact adb route and boot the Session
/// generation rides on (`AndroidToolsTargetConnection`), never a serial resolved on the side, so
/// a device that rebooted or changed route under the Session fails as `deviceChanged`. Emulator-only
/// domains (camera, biometrics, location by console) are not offered here; location is the
/// shell's mock location (`AndroidMockLocation`). Network is offered as
/// `unavailable` with `physical_unsupported`: no interception on a physical phone in v1.
package struct AndroidDeviceToolsProvider: AndroidToolsBacking, Sendable {
    package let providerID = "android-device-tools"
    package let namespace = DeviceNamespace.androidDevice

    package let adbExecutablePath: String?
    package let hostToolDiagnostic: SafeDiagnostic?
    package let commandExecutor: any AndroidCommandExecuting
    package let policy: AndroidToolsPolicy
    /// A physical phone is the person's own: clipboard and accessibility changes ask first and are
    /// undone by the restore ledger.
    package var guardsDeviceChanges: Bool { true }
    package let accessibilitySettingsRestoreStore = AndroidAccessibilitySettingsRestoreStore()
    /// TalkBack settings Trail changed, persisted under the data home (give the device back
    /// as Trail found it).
    package let screenReaderRestoreStore: AndroidScreenReaderRestoreStore
    package let performanceSamplingCoordinator = PerformanceSamplingCoordinator()
    package let deviceChanges: AndroidDeviceListChanges
    /// Where a crash watch, which holds no lease, finds the device's adb route.
    private let crashInstances: @Sendable (DeviceID) async throws -> AndroidRunningInstance

    package init(
        adapter: AndroidDeviceAdapter,
        dataDirectory: URL,
        commandExecutor: any AndroidCommandExecuting = AndroidSubprocessCommandExecutor(),
        policy: AndroidToolsPolicy = .init(),
        deviceChanges: @escaping AndroidDeviceListChanges = AndroidDeviceToolsProvider.noDeviceChanges
    ) {
        self.init(
            adbExecutablePath: adapter.resolvedADBPath,
            dataDirectory: dataDirectory,
            commandExecutor: commandExecutor,
            policy: policy,
            deviceChanges: deviceChanges,
            crashInstances: { deviceID in try await adapter.resolveActiveInstance(for: deviceID) }
        )
    }

    init(
        adbExecutablePath: String?,
        dataDirectory: URL,
        commandExecutor: any AndroidCommandExecuting,
        policy: AndroidToolsPolicy = .init(),
        deviceChanges: @escaping AndroidDeviceListChanges = AndroidDeviceToolsProvider.noDeviceChanges,
        crashInstances: @escaping @Sendable (DeviceID) async throws -> AndroidRunningInstance
    ) {
        self.adbExecutablePath = adbExecutablePath
        hostToolDiagnostic = adbExecutablePath == nil
            ? SafeDiagnostic(
                code: "android_adb_unavailable",
                message: "ADB is unavailable for physical Android Tools.",
                fields: [.init(key: "providerId", value: "android-device-tools")]
            )
            : nil
        self.commandExecutor = commandExecutor
        self.policy = policy
        self.deviceChanges = deviceChanges
        self.crashInstances = crashInstances
        screenReaderRestoreStore = AndroidScreenReaderRestoreStore(
            persistence: AndroidScreenReaderRestoreFiles(
                files: AndroidTalkBackRestoreFiles(dataDirectory: dataDirectory)
            )
        )
    }

    /// No host signal: a stream that ends at once (the log follow's boot fence falls back to its
    /// safety interval).
    package static let noDeviceChanges: AndroidDeviceListChanges = {
        AsyncStream { $0.finish() }
    }

    package func capabilities(
        for context: ToolSessionContext
    ) async throws -> [ToolCapabilityAvailability] {
        try validate(context)
        let runner = try await runnerToolsReadiness(for: context)
        return observabilityCapabilities
            + [screenReaderOperations(installed: runner.talkBackInstalled)]
            + accessibilityClipboardCapabilities(
                accessibilityReady: runner.accessibility,
                clipboardReady: runner.clipboard,
                clipboardWriteReady: runner.clipboardWrite
            )
            + [permissionsCapability]
            + appDataCapabilities
            + [regionalCapability(runnerReady: runner.regional)]
            + [networkCapability, locationCapability]
    }

    package func validate(_ context: ToolSessionContext) throws {
        guard context.deviceID.namespace == namespace else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The physical Android Tools provider cannot serve this device namespace.",
                details: [
                    .init(key: "providerId", value: providerID),
                    .init(key: "expectedNamespace", value: namespace.rawValue),
                    .init(key: "actualNamespace", value: context.deviceID.namespace.rawValue),
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                    .init(key: "sessionId", value: context.sessionID),
                ]
            )
        }
    }

    package func requireInstance(for context: ToolSessionContext) async throws -> AndroidRunningInstance {
        guard adbExecutablePath != nil else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Android host tooling is unavailable for this Tool operation.",
                details: [
                    .init(key: "providerId", value: providerID),
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                ],
                causes: [.hostTransportUnavailable]
            )
        }
        let instance = try await context.access.withPlatformConnection(
            as: (any AndroidToolsTargetConnection).self
        ) { connection in
            try await connection.androidToolsTarget()
        }
        let expected = context.access.bootIdentity
        guard expected.isEmpty || instance.bootIdentity.lowercased() == expected.lowercased() else {
            let error = TrailError(
                code: .deviceChanged,
                message: "The physical Android device rebooted under the Session.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                    .init(key: "expectedBootIdentity", value: expected.lowercased()),
                    .init(key: "actualBootIdentity", value: instance.bootIdentity.lowercased()),
                ]
            )
            await context.access.invalidateSession(error)
            throw error
        }
        return instance
    }

    package func confirmInstance(
        _ expected: AndroidRunningInstance,
        for context: ToolSessionContext
    ) async throws {
        do {
            try await context.access.withPlatformConnection(
                as: (any AndroidToolsTargetConnection).self
            ) { connection in
                try await connection.confirmAndroidToolsTarget(expected)
            }
        } catch let error as TrailError where error.code == .deviceChanged {
            await context.access.invalidateSession(error)
            throw error
        }
    }

    /// A phone is the person's own: its crashes are watched through the Session it has, and the
    /// watch never opens one. What died in between enters through `history`.
    package var requiresSession: Bool { true }

    package func installedApplications(_ target: CrashWatchTarget) async throws -> [InstalledApplication] {
        guard let session = target.session else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The crash watch of a physical Android device needs its Session.",
                retryable: true,
                details: [.init(key: "deviceId", value: target.deviceID.rawValue)]
            )
        }
        return try await session.withPlatformConnection(as: (any ApplicationConnection).self) { connection in
            try await connection.listInstalledApplications()
        }
    }

    package func crashWatchInstance(for deviceID: DeviceID) async throws -> AndroidRunningInstance {
        try await crashInstances(deviceID)
    }
}
