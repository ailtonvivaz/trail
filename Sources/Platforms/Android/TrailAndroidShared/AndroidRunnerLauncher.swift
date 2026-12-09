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
    package func launch(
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
                throw TrailError(
                    code: .runnerUnavailable,
                    message: "The Android Runner process exited before its private channel was ready.",
                    retryable: true,
                    details: [
                        .init(key: "termination", value: String(describing: result.termination))
                    ]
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
