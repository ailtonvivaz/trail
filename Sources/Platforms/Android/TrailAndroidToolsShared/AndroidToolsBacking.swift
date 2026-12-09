import Foundation
import TrailAndroidShared
import TrailLogging
import TrailRuntime
import TrailTools

/// Shared command and stream timeouts for Android Tool providers (emulator and physical device).
public struct AndroidToolsPolicy: Sendable, Hashable {
    public let commandTimeoutNanoseconds: UInt64
    public let streamTerminationTimeoutNanoseconds: UInt64

    public init(
        commandTimeoutNanoseconds: UInt64 = 15_000_000_000,
        streamTerminationTimeoutNanoseconds: UInt64 = 5_000_000_000
    ) {
        self.commandTimeoutNanoseconds = commandTimeoutNanoseconds
        self.streamTerminationTimeoutNanoseconds = streamTerminationTimeoutNanoseconds
    }
}

package enum AndroidEnvironmentToolsLog {
    package static let native = TrailLogger(.android, "environment")
}

/// Shared substrate of the Android Tool providers (Emulator and physical device).
///
/// Every adb + Runner Tool (logs, performance, accessibility, clipboard, permissions, app data,
/// regional, screen reader, React Native, crashes) is implemented once in an extension of this
/// protocol, and those implementations are the witnesses of the TrailTools protocols it refines.
/// A concrete provider only says how it reaches the device: the adb executable, the running
/// instance for a Session context, and the crash watch target. Platform-specific Tools (camera,
/// biometrics, location, network on the Emulator) stay in the concrete provider's module.
package protocol AndroidToolsBacking:
    AccessibilityToolProvider,
    AppDataChangeObserving,
    ClipboardToolProvider,
    CrashEvidenceProvider,
    LogsToolProvider,
    PerformanceToolProvider,
    PermissionsChangeObserving,
    ReactNativeToolProvider,
    RegionalToolProvider,
    ScreenReaderSpeechChangeObserving
{
    var adbExecutablePath: String? { get }
    var hostToolDiagnostic: SafeDiagnostic? { get }
    var commandExecutor: any AndroidCommandExecuting { get }
    var policy: AndroidToolsPolicy { get }
    var accessibilitySettingsRestoreStore: AndroidAccessibilitySettingsRestoreStore { get }
    var screenReaderRestoreStore: AndroidScreenReaderRestoreStore { get }
    var performanceSamplingCoordinator: PerformanceSamplingCoordinator { get }
    var deviceChanges: AndroidDeviceListChanges { get }
    /// `true` on a physical phone: a change to the clipboard or the accessibility
    /// settings needs the person's confirmation and is written to the restore ledger BEFORE it
    /// happens, so the Runtime puts the device back. The Emulator is disposable: `false`.
    var guardsDeviceChanges: Bool { get }

    func validate(_ context: ToolSessionContext) throws
    func requireInstance(for context: ToolSessionContext) async throws -> AndroidRunningInstance
    func confirmInstance(_ expected: AndroidRunningInstance, for context: ToolSessionContext) async throws
    /// The running instance of a device for a crash watch, which runs outside any Session.
    func crashWatchInstance(for deviceID: DeviceID) async throws -> AndroidRunningInstance
}

package extension AndroidToolsBacking {
    var guardsDeviceChanges: Bool { false }

    /// `confirmation_required` unless confirmed now or earlier in this Session. A no-op when
    /// this backing does not guard device changes (Emulator).
    func confirmDeviceChange(
        effect: ConfirmableEffect,
        summary: String,
        for context: ToolSessionContext
    ) async throws {
        guard guardsDeviceChanges else { return }
        try await context.access.requireConfirmation(
            ConfirmationRequest(effect: effect, summary: summary),
            confirmed: SessionCallConfirmation.isConfirmed
        )
    }

    /// Writes what the device has now to the ledger, BEFORE the change; the first original of a
    /// key is kept. A no-op when this backing does not guard device changes (Emulator).
    func recordDeviceRestore(
        _ key: DeviceRestoreKey,
        original: some Encodable & Sendable,
        for context: ToolSessionContext
    ) async throws {
        guard guardsDeviceChanges else { return }
        try await context.access.recordRestore(key, original: original, lifetime: .session)
    }
}

/// What the Session's Runner can serve right now, probed once per capability catalog.
package struct AndroidRunnerToolsReadiness: Sendable, Hashable {
    package let accessibility: Bool
    package let clipboard: Bool
    package let clipboardWrite: Bool
    package let talkBackInstalled: Bool
    package let regional: Bool
}

package extension AndroidToolsBacking {
    func runnerToolsReadiness(for context: ToolSessionContext) async throws -> AndroidRunnerToolsReadiness {
        let accessibility = try await probePlatformConnection(
            (any AndroidRunnerAccessibilityToolsConnection).self,
            for: context
        ) { connection in
            try await connection.supportsAccessibilityTools()
        }
        let clipboard = try await probePlatformConnection(
            (any AndroidRunnerClipboardToolsConnection).self,
            for: context
        ) { connection in
            try await connection.supportsClipboardTools()
        }
        let clipboardWrite = clipboard
            ? try await probePlatformConnection(
                (any AndroidRunnerClipboardToolsConnection).self,
                for: context
            ) { connection in
                try await connection.supportsClipboardWrite()
            }
            : false
        let talkBackInstalled = try await probePlatformConnection(
            (any AndroidScreenReaderConnection).self,
            for: context
        ) { connection in
            try await connection.talkBackObservationNow().installed
        }
        let regional = try await probePlatformConnection(
            (any AndroidRunnerRegionalToolsConnection).self,
            for: context
        ) { connection in
            try await connection.supportsRegionalTools()
        }
        return AndroidRunnerToolsReadiness(
            accessibility: accessibility,
            clipboard: clipboard,
            clipboardWrite: clipboardWrite,
            talkBackInstalled: talkBackInstalled,
            regional: regional
        )
    }

    func probePlatformConnection<Connection: Sendable>(
        _ connectionType: Connection.Type,
        for context: ToolSessionContext,
        probe: @escaping @Sendable (Connection) async throws -> Bool
    ) async throws -> Bool {
        do {
            return try await context.access.withPlatformConnection(as: connectionType) { connection in
                try await probe(connection)
            }
        } catch let error as TrailError
            where error.code == .capabilityUnavailable
            && error.details.contains(where: {
                $0.key == "capability" && $0.value == "platformConnection"
            })
        {
            return false
        }
    }

    var permissionsCapability: ToolCapabilityAvailability {
        let hostUnavailable = adbExecutablePath == nil
        let hostDiagnostic = hostUnavailable ? environmentHostUnavailableDiagnostic : nil
        let permissionsResetDiagnostic = SafeDiagnostic(
            code: "android_permissions_reset_best_effort",
            message: "Hard-restricted or non-revocable Android runtime permissions may remain unchanged after reset.",
            fields: [
                .init(key: "providerId", value: providerID),
                .init(key: "capability", value: ToolCapabilityID.permissions.rawValue),
                .init(key: "operation", value: "reset"),
            ]
        )
        return ToolCapabilityAvailability(
            id: .permissions,
            status: hostUnavailable ? .unavailable : .degraded,
            operations: [
                ToolOperationAvailability(
                    id: "list",
                    status: hostUnavailable ? .unavailable : .ready,
                    diagnostic: hostDiagnostic
                ),
                ToolOperationAvailability(
                    id: "reset",
                    status: hostUnavailable ? .unavailable : .degraded,
                    diagnostic: hostUnavailable ? hostDiagnostic : permissionsResetDiagnostic
                ),
                ToolOperationAvailability(
                    id: "set",
                    status: hostUnavailable ? .unavailable : .ready,
                    diagnostic: hostDiagnostic
                ),
            ],
            diagnostic: hostUnavailable ? hostDiagnostic : permissionsResetDiagnostic
        )
    }

    func runEnvironmentADB(
        _ arguments: [String],
        operation: String,
        context: ToolSessionContext,
        outputLimitBytes: Int = 16 * 1024 * 1024,
        requireSuccess: Bool = true
    ) async throws -> AndroidCommandResult {
        guard let adbPath = adbExecutablePath else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "ADB is unavailable for this Android Tool operation.",
                details: environmentErrorDetails(operation: operation, context: context),
                causes: [.hostTransportUnavailable]
            )
        }

        let result: AndroidCommandResult
        do {
            result = try await commandExecutor.run(
                AndroidCommand(
                    executable: adbPath,
                    arguments: arguments,
                    outputLimitBytes: outputLimitBytes
                ),
                timeoutNanoseconds: max(1, policy.commandTimeoutNanoseconds)
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AndroidCommandExecutionError {
            AndroidEnvironmentToolsLog.native.debug(
                "Android environment command execution failed.",
                [
                    "device": .public(context.deviceID),
                    "operation": .private(operation),
                    "error.code": .private(error.diagnostic.code),
                    "cause": .error(error),
                ]
            )
            if case .timedOut = error {
                throw TrailError(
                    code: .timeout,
                    message: "The Android Tool operation exceeded its deadline.",
                    retryable: true,
                    details: environmentErrorDetails(operation: operation, context: context)
                )
            }
            throw environmentTransportError(operation: operation, context: context)
        } catch let error as TrailError where error.code == .timeout {
            AndroidEnvironmentToolsLog.native.debug(
                "Android environment command timed out.",
                [
                    "device": .public(context.deviceID),
                    "operation": .private(operation),
                    "cause": .error(error),
                ]
            )
            throw TrailError(
                code: .timeout,
                message: "The Android Tool operation exceeded its deadline.",
                retryable: true,
                details: environmentErrorDetails(operation: operation, context: context)
            )
        } catch {
            AndroidEnvironmentToolsLog.native.debug(
                "Android environment command failed.",
                [
                    "device": .public(context.deviceID),
                    "operation": .private(operation),
                    "error.type": .type(of: error),
                    "cause": .error(error),
                ]
            )
            throw environmentTransportError(operation: operation, context: context)
        }

        guard !requireSuccess || result.termination.succeeded else {
            AndroidEnvironmentToolsLog.native.debug(
                "Android environment command returned a failing termination.",
                [
                    "device": .public(context.deviceID),
                    "operation": .private(operation),
                    "termination": .private(String(describing: result.termination)),
                    "stderr.bytes": .public(result.standardError.utf8.count),
                ]
            )
            throw environmentTransportError(operation: operation, context: context)
        }
        return result
    }

    func environmentUnsupportedError(
        capability: ToolCapabilityID,
        operation: String,
        context: ToolSessionContext,
        message: String
    ) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: message,
            details: [
                .init(key: "providerId", value: providerID),
                .init(key: "deviceId", value: context.deviceID.rawValue),
                .init(key: "capability", value: capability.rawValue),
                .init(key: "operation", value: operation),
            ]
        )
    }

    func verifyEnvironmentBootFence(
        _ instance: AndroidRunningInstance,
        operation: String,
        context: ToolSessionContext
    ) async throws {
        let result = try await runEnvironmentADB(
            [
                "-s", instance.serial, "shell", "cat",
                "/proc/sys/kernel/random/boot_id",
            ],
            operation: "\(operation).boot-fence",
            context: context,
            outputLimitBytes: 4 * 1024
        )
        let actual = result.standardOutput
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard actual == instance.bootIdentity.lowercased() else {
            let error = TrailError(
                code: .deviceChanged,
                message: "The Android device changed during the Tool operation.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                    .init(key: "serial", value: instance.serial),
                    .init(key: "expectedBootIdentity", value: instance.bootIdentity.lowercased()),
                    .init(key: "actualBootIdentity", value: actual),
                    .init(key: "operation", value: operation),
                ]
            )
            await context.access.invalidateSession(error)
            throw error
        }
    }

    var environmentHostUnavailableDiagnostic: SafeDiagnostic {
        hostToolDiagnostic ?? SafeDiagnostic(
            code: "android_adb_unavailable",
            message: "ADB is unavailable for Android environment Tools.",
            fields: [.init(key: "providerId", value: providerID)]
        )
    }

    private func environmentTransportError(
        operation: String,
        context: ToolSessionContext
    ) -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: "An Android Tool command could not be completed.",
            retryable: true,
            details: environmentErrorDetails(operation: operation, context: context)
        )
    }

    private func environmentErrorDetails(
        operation: String,
        context: ToolSessionContext
    ) -> [TrailErrorDetail] {
        [
            .init(key: "providerId", value: providerID),
            .init(key: "deviceId", value: context.deviceID.rawValue),
            .init(key: "operation", value: operation),
        ]
    }
}
