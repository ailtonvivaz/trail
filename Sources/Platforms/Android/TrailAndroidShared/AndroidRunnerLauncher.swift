import Foundation
import TrailRuntime

/// What starting a Runner for one generation needs, at Session setup or after an unlock.
package struct AndroidRunnerLaunchContext: Sendable {
    package let deviceID: DeviceID
    package let token: GenerationToken
    /// The boot the Runner starts on: the token's, or the new one after a restart inside the
    /// Session (the Runner still carries the token's identity in its handshake).
    package var bootIdentity: String
    package let policy: RuntimePolicy
    package let adbPath: String
    package let initialSerial: String
    package let cleanup: AndroidRunnerSessionCleanup
    /// See `AndroidRunnerInstallTarget.launchIdentity`.
    package let launchIdentity: String?

    package init(
        deviceID: DeviceID,
        token: GenerationToken,
        bootIdentity: String,
        policy: RuntimePolicy,
        adbPath: String,
        initialSerial: String,
        cleanup: AndroidRunnerSessionCleanup,
        launchIdentity: String? = nil
    ) {
        self.launchIdentity = launchIdentity
        self.deviceID = deviceID
        self.token = token
        self.bootIdentity = bootIdentity
        self.policy = policy
        self.adbPath = adbPath
        self.initialSerial = initialSerial
        self.cleanup = cleanup
    }
}

/// Installs, starts and authenticates one generation's Runner, the same way on every Android
/// device: the emulator and a physical device differ only in how the launch target is confirmed
/// right before the Runner starts (`confirmTarget`).
package struct AndroidRunnerLauncher: Sendable {
    /// Re-resolves the device just before the Runner starts and returns the adb serial to start
    /// it on; throws when the device changed under the setup (another boot, another transport).
    package typealias TargetConfirmation = @Sendable (AndroidRunnerLaunchContext) async throws -> String

    private let artifactMaterializer: any AndroidRunnerArtifactMaterializing
    private let artifactInputs: AndroidRunnerArtifactInputs
    private let installer: any AndroidRunnerInstalling
    private let processSupervisor: AndroidRunnerProcessSupervisor
    private let sessionOpener: any AndroidRunnerSessionOpening
    private let commandExecutor: any AndroidCommandExecuting
    private let guestPort: UInt16
    private let confirmTarget: TargetConfirmation

    package init(
        artifactMaterializer: any AndroidRunnerArtifactMaterializing,
        artifactInputs: AndroidRunnerArtifactInputs,
        installer: any AndroidRunnerInstalling,
        processSupervisor: AndroidRunnerProcessSupervisor,
        sessionOpener: any AndroidRunnerSessionOpening,
        commandExecutor: any AndroidCommandExecuting,
        guestPort: UInt16,
        confirmTarget: @escaping TargetConfirmation
    ) {
        self.artifactMaterializer = artifactMaterializer
        self.artifactInputs = artifactInputs
        self.installer = installer
        self.processSupervisor = processSupervisor
        self.sessionOpener = sessionOpener
        self.commandExecutor = commandExecutor
        self.guestPort = guestPort
        self.confirmTarget = confirmTarget
    }

    /// Installs, starts and authenticates the generation's Runner and attaches it to the
    /// generation's cleanup. A Runner the cleanup no longer accepts is shut down here.
    ///
    /// The installer remembers a healthy install, so a Runner removed or replaced from outside
    /// (another Trail, an uninstall) is not noticed up front: the normal path stays free of
    /// probes. When the Runner does not start, or starts with another build's identity, the
    /// record is dropped and the whole setup runs once more, which probes, installs or updates
    /// and starts again. Exactly one retry: a second failure is reported with what to do. Each
    /// try keeps its own deadlines; the retry is reached only after a fast failure (the process
    /// exited, or the handshake named another build), never after a deadline ran out.
    package func launch(
        _ context: AndroidRunnerLaunchContext
    ) async throws -> any AndroidRunnerSessionCapabilityConnection {
        do {
            return try await launchOnce(context)
        } catch {
            guard let retryReason = Self.reinstallRetryReason(for: error) else { throw error }
            try Task.checkCancellation()
            AndroidLog.runner.warning(
                "android_runner_reinstall_retry serial=\(context.initialSerial, privacy: .id) reason=\(retryReason, privacy: .public) error=\(error: error)"
            )
            await installer.invalidate(serial: context.initialSerial)
            do {
                return try await launchOnce(context)
            } catch {
                throw Self.reinstallFailure(error)
            }
        }
    }

    /// Closed public cause for retrying setup after forgetting the cached Runner install.
    private enum ReinstallRetryReason: String, CaseIterable, Sendable {
        case buildMismatch = "build_mismatch"
        case instrumentationMissing = "instrumentation_missing"
        case processCrashed = "process_crashed"
        case runnerIncompatible = "runner_incompatible"
        case runnerExitedBeforeReady = "runner_exited_before_ready"
    }

    /// A Runner that exited before its channel opened (absent, replaced or crashing) or that
    /// answered with another build's identity. Anything else (cancellation, a deadline, an
    /// authentication failure, a transport error) is not fixed by installing again.
    private static func reinstallRetryReason(for error: any Error) -> ReinstallRetryReason? {
        if error is CancellationError { return nil }
        if let exited = error as? RunnerExitedBeforeReady {
            switch exited.exitReason {
            case .buildMismatch: return .buildMismatch
            case .instrumentationMissing: return .instrumentationMissing
            case .processCrashed: return .processCrashed
            default: return .runnerExitedBeforeReady
            }
        }
        if let failure = error as? SessionSetupFailure, failure.error.code == .runnerIncompatible {
            return .runnerIncompatible
        }
        if let trailError = error as? TrailError, trailError.code == .runnerIncompatible {
            return .runnerIncompatible
        }
        if let protocolError = error as? AndroidRunnerPrivateProtocolError,
           protocolError.trailError.code == .runnerIncompatible
        {
            return .runnerIncompatible
        }
        return nil
    }

    /// The error of the second try, naming the cause and the way out. Installing again already
    /// failed to fix it, so a definite cause (the Runner still does not start, still has another
    /// identity, or the install was refused) is not retryable: the device usage settles as failed
    /// with this message instead of repeating. A cancellation or a transient error keeps its shape.
    private static func reinstallFailure(_ error: any Error) -> any Error {
        if error is CancellationError { return error }
        let underlying: TrailError
        let code: TrailErrorCode
        let message: String
        let reason: RunnerReinstallFailureReason
        switch error {
        case let exited as RunnerExitedBeforeReady where exited.exitReason == .buildMismatch:
            underlying = exited.error
            code = .runnerIncompatible
            reason = .runnerStillIncompatible
            message = Self.stillIncompatibleMessage
        case let exited as RunnerExitedBeforeReady:
            underlying = exited.error
            code = exited.error.code
            reason = .runnerNotStarting
            message = "The Android Runner (Trail Helper) did not start even after Trail installed it again. "
                + "Another Trail or a person may be replacing or removing it on this device. "
                + "Close the other Trail that uses this device, or uninstall "
                + "\(AndroidRunnerLaunchRequest.runnerApplicationID) from the device, then open it again."
        case let failure as SessionSetupFailure where failure.error.code == .runnerIncompatible:
            underlying = failure.error
            code = failure.error.code
            message = Self.stillIncompatibleMessage
            reason = .runnerStillIncompatible
        case let trailError as TrailError where trailError.code == .runnerIncompatible:
            underlying = trailError
            code = trailError.code
            message = Self.stillIncompatibleMessage
            reason = .runnerStillIncompatible
        case let installer as AndroidRunnerInstallerError
            where installer.diagnostic.code == "android_runner_install_failed"
                || installer.diagnostic.code == "android_runner_uninstall_failed":
            let diagnostic = installer.diagnostic
            let mapped = TrailError(
                code: .runnerInstallFailed,
                message: "The Android Runner (Trail Helper) could not be installed again on this device. "
                    + "Check the device allows installs over USB or adb, free its storage, or uninstall "
                    + "\(AndroidRunnerLaunchRequest.runnerApplicationID) from the device, then open it again.",
                retryable: false,
                details: Self.withoutReason(diagnostic.fields.map { TrailErrorDetail(key: $0.key, value: $0.value) })
                    + [
                        .init(key: "reinstallAttempted", value: "true"),
                        .init(key: "reason", value: RunnerReinstallFailureReason.runnerInstallRefused.rawValue),
                    ]
            )
            return mapped
        default:
            return error
        }
        let mapped = TrailError(
            code: code,
            message: message,
            retryable: false,
            details: Self.withoutReason(underlying.details) + [
                .init(key: "reinstallAttempted", value: "true"),
                .init(key: "reason", value: reason.rawValue),
                .init(key: "cause", value: underlying.message),
            ]
        )
        if let failure = error as? SessionSetupFailure {
            return SessionSetupFailure(error: mapped, resourceAbsenceProven: failure.resourceAbsenceProven)
        }
        return mapped
    }

    /// The `reason` detail of a definite Runner failure: clients word it (the apps say what to do).
    private enum RunnerReinstallFailureReason: String {
        /// The Runner's process exits even after a fresh install.
        case runnerNotStarting = "runner_not_starting"
        /// The Runner answers with another build's identity even after a fresh install.
        case runnerStillIncompatible = "runner_still_incompatible"
        /// The device refused the install or the uninstall before it.
        case runnerInstallRefused = "runner_install_refused"
    }

    /// `details` without a `reason`: the definite failure names its own.
    private static func withoutReason(_ details: [TrailErrorDetail]) -> [TrailErrorDetail] {
        details.filter { $0.key != "reason" }
    }

    private static let stillIncompatibleMessage =
        "The Android Runner (Trail Helper) on this device is still another build after Trail installed it again. "
        + "Another Trail may be installing its own Runner on this device. Close it, or uninstall "
        + "\(AndroidRunnerLaunchRequest.runnerApplicationID) from the device, then open it again."

    /// The Runner's process ended before its private channel was ready.
    private struct RunnerExitedBeforeReady: Error {
        let exitReason: AndroidRunnerExitReason
        let error: TrailError
    }

    private func launchOnce(
        _ context: AndroidRunnerLaunchContext
    ) async throws -> any AndroidRunnerSessionCapabilityConnection {
        let artifact = try await artifactMaterializer.materialize(inputs: artifactInputs)
        _ = try await installer.ensureInstalled(
            artifact: artifact,
            target: AndroidRunnerInstallTarget(
                serial: context.initialSerial,
                bootIdentity: context.bootIdentity,
                launchIdentity: context.launchIdentity
            ),
            adbExecutable: context.adbPath,
            timeoutNanoseconds: context.policy.installationDeadlineNanoseconds
        )

        // A previous daemon may have left only the guest component alive. Trail owns this
        // package, so clear it and prove absence before publishing a new generation.
        let preflightAbsence = try await processSupervisor.stopAndProveAbsence(
            adbPath: context.adbPath,
            serial: context.initialSerial,
            timeoutNanoseconds: context.policy.resourceCleanupDeadlineNanoseconds
        )
        guard preflightAbsence.resourceAbsenceProven else {
            throw TrailError(
                code: .runnerUnavailable,
                message: "A previous Android Runner generation could not be retired.",
                retryable: true
            )
        }

        let serial = try await confirmTarget(context)

        let secret = AndroidRunnerPrivateProtocol.makeSecret()
        let nonce = AndroidRunnerPrivateProtocol.makeNonce()
        let expectation = try AndroidRunnerHandshakeExpectation(
            buildIdentity: artifact.manifest.buildIdentity,
            artifactGeneration: artifact.manifest.artifactGeneration,
            generationToken: context.token,
            nonce: nonce
        )
        let launch = try AndroidRunnerLaunchRequest(
            adbPath: context.adbPath,
            serial: serial,
            guestPort: guestPort,
            secretBase64: secret.base64EncodedString(),
            nonce: nonce,
            generationToken: context.token,
            artifactGeneration: artifact.manifest.artifactGeneration,
            buildIdentity: artifact.manifest.buildIdentity,
            user: await AndroidDeviceUser.resolve(
                adbPath: context.adbPath,
                serial: serial,
                executor: commandExecutor
            )
        )
        let process = try await processSupervisor.start(launch)
        let rawConnection = try await awaitReadyConnection(
            process: process,
            adbPath: context.adbPath,
            serial: serial,
            expectation: expectation,
            secret: secret,
            policy: context.policy
        )
        guard await context.cleanup.attachConnection(rawConnection) else {
            _ = await rawConnection.shutdown()
            throw TrailError(
                code: .sessionStale,
                message: "The Android Runner connection became stale during setup."
            )
        }
        return rawConnection
    }

    private func awaitReadyConnection(
        process: any AndroidRunnerRunningProcess,
        adbPath: String,
        serial: String,
        expectation: AndroidRunnerHandshakeExpectation,
        secret: Data,
        policy: RuntimePolicy
    ) async throws -> any AndroidRunnerSessionCapabilityConnection {
        let sessionOpener = sessionOpener
        let commandExecutor = commandExecutor
        let guestPort = guestPort
        return try await withThrowingTaskGroup(
            of: (any AndroidRunnerSessionCapabilityConnection).self
        ) { group in
            group.addTask {
                try await sessionOpener.open(
                    adbPath: adbPath,
                    executor: commandExecutor,
                    serial: serial,
                    guestPort: guestPort,
                    expectation: expectation,
                    secret: secret,
                    policy: policy
                )
            }
            group.addTask {
                let result = try await process.wait()
                let outcome = AndroidRunnerInstrumentationOutcome(output: result.standardOutput)
                let exitReason = outcome.exitReason(
                    termination: result.termination,
                    standardError: result.standardError
                )
                throw RunnerExitedBeforeReady(
                    exitReason: exitReason,
                    error: TrailError(
                        code: .runnerUnavailable,
                        message: "The Android Runner process exited before its private channel was ready.",
                        retryable: true,
                        details: [
                            .init(key: "termination", value: String(describing: result.termination)),
                            .init(key: "exitReason", value: exitReason.rawValue),
                        ]
                    )
                )
            }
            defer { group.cancelAll() }
            guard let connection = try await group.next() else {
                throw TrailError(
                    code: .runnerUnavailable,
                    message: "Android Runner startup ended without a result."
                )
            }
            return connection
        }
    }

    /// One Trail error for whatever a Runner setup threw.
    package static func mapSetupError(_ error: any Error) -> TrailError {
        if let trailError = error as? TrailError { return trailError }
        if let exited = error as? RunnerExitedBeforeReady { return exited.error }
        if let protocolError = error as? AndroidRunnerPrivateProtocolError {
            return protocolError.trailError
        }
        if let transportError = error as? AndroidRunnerTransportError {
            return transportError.trailError
        }
        if let processError = error as? AndroidRunnerProcessError {
            return processError.trailError
        }
        if let artifactError = error as? AndroidRunnerArtifactError {
            return artifactError.trailError
        }
        if error is CancellationError {
            return TrailError(
                code: .cancelled,
                message: "The Android Runner Session setup was cancelled."
            )
        }
        return TrailError(
            code: .runnerUnavailable,
            message: "The Android Runner Session could not become ready.",
            retryable: true,
            details: [
                .init(key: "errorType", value: String(reflecting: type(of: error)))
            ]
        )
    }

    /// Whether the user's credential-encrypted storage is available. A device with a screen
    /// lock keeps it locked after boot until its user unlocks it, and Android refuses to start
    /// the Runner (not direct-boot aware) until then. `unknown` when the read failed (logged).
    package enum UserStorageState: Sendable, Equatable {
        case available
        case locked
        case unknown
    }

    package static func userStorageState(
        adbPath: String,
        serial: String,
        executor: any AndroidCommandExecuting
    ) async -> UserStorageState {
        let result: AndroidCommandResult
        do {
            result = try await executor.run(
                AndroidCommand(
                    executable: adbPath,
                    arguments: ["-s", serial, "shell", "getprop", "sys.user.0.ce_available"],
                    outputLimitBytes: 4 * 1_024
                ),
                timeoutNanoseconds: 10_000_000_000
            )
        } catch {
            AndroidLog.device.debug(
                "android_user_storage_probe_failed serial=\(serial, privacy: .private) error.type=\(String(reflecting: type(of: error)), privacy: .private)"
            )
            return .unknown
        }
        guard result.termination.succeeded else {
            AndroidLog.device.debug(
                "android_user_storage_probe_failed serial=\(serial, privacy: .private) termination=\(String(describing: result.termination), privacy: .private)"
            )
            return .unknown
        }
        return result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
            ? .available
            : .locked
    }
}
