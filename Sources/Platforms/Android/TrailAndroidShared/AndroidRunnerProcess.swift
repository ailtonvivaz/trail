import Foundation
import Subprocess
import TrailRuntime

package struct AndroidRunnerLaunchRequest: Sendable, Hashable {
    package static let runnerApplicationID = "app.vivaz.trail.runner"
    package static let runnerComponent =
        "app.vivaz.trail.runner/.TrailRunnerInstrumentation"

    package let adbPath: String
    package let serial: String
    package let guestPort: UInt16
    package let secretBase64: String
    package let nonce: String
    package let generationToken: GenerationToken
    package let artifactGeneration: String
    package let buildIdentity: String
    package let outputLimitBytes: Int
    /// The Android user the instrumentation runs in (`am instrument --user N`).
    package let user: AndroidDeviceUser

    package init(
        adbPath: String,
        serial: String,
        guestPort: UInt16,
        secretBase64: String,
        nonce: String,
        generationToken: GenerationToken,
        artifactGeneration: String,
        buildIdentity: String,
        outputLimitBytes: Int = 1 * 1_024 * 1_024,
        user: AndroidDeviceUser = .owner
    ) throws {
        let handshake = try AndroidRunnerHandshakeExpectation(
            buildIdentity: buildIdentity,
            artifactGeneration: artifactGeneration,
            generationToken: generationToken,
            nonce: nonce
        )
        guard !adbPath.isEmpty,
              !serial.isEmpty,
              guestPort != 0,
              generationToken.ordinal <= UInt64(Int64.max),
              outputLimitBytes > 0,
              let secret = Data(base64Encoded: secretBase64),
              secret.count >= AndroidRunnerPrivateProtocol.minimumSecretBytes
        else {
            throw AndroidRunnerProcessError.invalidLaunch(
                SafeDiagnostic(
                    code: "android_runner_launch_invalid",
                    message: "Android Runner launch arguments are invalid."
                )
            )
        }

        self.adbPath = adbPath
        self.serial = serial
        self.guestPort = guestPort
        self.secretBase64 = secretBase64
        self.nonce = handshake.nonce
        self.generationToken = handshake.generationToken
        self.artifactGeneration = handshake.artifactGeneration
        self.buildIdentity = handshake.buildIdentity
        self.outputLimitBytes = outputLimitBytes
        self.user = user
    }

    package var command: AndroidCommand {
        // Every `-e` value reaches the device `sh` through adb, so each goes through the one
        // shell quoting; `deviceID` carries the adb serial, which is device-supplied text.
        func extra(_ key: AndroidShellCommand.Word, _ value: String) -> [AndroidShellCommand.Word] {
            ["-e", key, .value(value)]
        }
        let shell = AndroidShellCommand(
            ["am", "instrument"] + user.words + ["-w"]
                + extra("port", String(guestPort))
                + extra("secret", secretBase64)
                + extra("nonce", nonce)
                + extra("deviceID", generationToken.deviceID.rawValue)
                + extra("bootIdentity", generationToken.bootIdentity)
                + extra("daemonBootID", generationToken.daemonBootID)
                + extra("sessionID", generationToken.sessionID)
                + extra("generationOrdinal", String(generationToken.ordinal))
                + extra("artifactGeneration", artifactGeneration)
                + extra("buildIdentity", buildIdentity)
                + [.literal(Self.runnerComponent)]
        )
        return AndroidCommand(
            executable: adbPath,
            arguments: ["-s", serial] + shell.adbArguments,
            outputLimitBytes: outputLimitBytes
        )
    }
}

package enum AndroidRunnerProcessError: Error, Sendable, Hashable {
    case invalidLaunch(SafeDiagnostic)
    case conflictingLaunch(SafeDiagnostic)
    case commandFailed(SafeDiagnostic)
    case absenceUnproven(SafeDiagnostic)

    package var diagnostic: SafeDiagnostic {
        switch self {
        case let .invalidLaunch(diagnostic),
             let .conflictingLaunch(diagnostic),
             let .commandFailed(diagnostic),
             let .absenceUnproven(diagnostic):
            diagnostic
        }
    }

    package var trailError: TrailError {
        let code: TrailErrorCode
        let retryable: Bool
        switch self {
        case .invalidLaunch:
            code = .invalidArgument
            retryable = false
        case .conflictingLaunch, .commandFailed, .absenceUnproven:
            code = .runnerUnavailable
            retryable = true
        }
        return TrailError(
            code: code,
            message: diagnostic.message,
            retryable: retryable,
            details: diagnostic.fields.map {
                TrailErrorDetail(key: $0.key, value: $0.value)
            }
        )
    }
}

extension AndroidRunnerProcessError: CustomStringConvertible {
    package var description: String { diagnostic.message }
}

package protocol AndroidRunnerProcessExecuting: Sendable {
    func start(_ command: AndroidCommand) -> any AndroidRunnerRunningProcess
}

package protocol AndroidRunnerRunningProcess: Sendable {
    var identity: UUID { get }

    func wait() async throws -> AndroidCommandResult
    func waitUntilTerminal() async

    @discardableResult
    func terminate() async -> AndroidCommandResult?
}

package struct AndroidSubprocessRunnerProcessExecutor: AndroidRunnerProcessExecuting {
    package init() {}

    package func start(_ command: AndroidCommand) -> any AndroidRunnerRunningProcess {
        let completion = AndroidRunnerProcessCompletion()
        let task = Task {
            let result: Result<AndroidCommandResult, AndroidRunnerProcessError>
            do {
                result = .success(try await Self.execute(command))
            } catch let error as AndroidRunnerProcessError {
                result = .failure(error)
            } catch is CancellationError {
                result = .failure(
                    .commandFailed(
                        SafeDiagnostic(
                            code: "android_runner_process_cancelled",
                            message: "The Android Runner host process was cancelled."
                        )
                    )
                )
            } catch {
                result = .failure(
                    .commandFailed(
                        SafeDiagnostic(
                            code: "android_runner_process_failed",
                            message: "The Android Runner host process could not be executed.",
                            fields: [
                                .init(key: "causeType", value: String(reflecting: type(of: error)))
                            ]
                        )
                    )
                )
            }
            await completion.finish(result)
        }
        return AndroidSubprocessRunningRunnerProcess(
            command: command,
            task: task,
            completion: completion
        )
    }

    private static func execute(_ command: AndroidCommand) async throws -> AndroidCommandResult {
        guard command.outputLimitBytes > 0 else {
            throw AndroidRunnerProcessError.invalidLaunch(
                SafeDiagnostic(
                    code: "android_runner_output_limit_invalid",
                    message: "The Android Runner process output limit must be positive."
                )
            )
        }

        var environmentOverrides: [Environment.Key: String?] = [:]
        for (name, value) in command.environment {
            guard let key = Environment.Key(rawValue: name) else {
                throw AndroidRunnerProcessError.invalidLaunch(
                    SafeDiagnostic(
                        code: "android_runner_environment_invalid",
                        message: "An Android Runner process environment key is invalid.",
                        fields: [.init(key: "environmentKey", value: name)]
                    )
                )
            }
            environmentOverrides[key] = value
        }

        var options = PlatformOptions()
        #if os(Windows)
        options.teardownSequence = [
            .gracefulShutDown(allowedDurationToNextStep: .seconds(2))
        ]
        #else
        options.processGroupID = 0
        options.teardownSequence = [
            .send(signal: .interrupt, allowedDurationToNextStep: .seconds(2)),
            .gracefulShutDown(allowedDurationToNextStep: .seconds(2)),
        ]
        #endif

        do {
            SpawnLedger.shared.recordStart(
                executable: command.executable,
                arguments: command.arguments
            )
            let record = try await Subprocess.run(
                .path(.init(command.executable)),
                arguments: Arguments(command.arguments),
                environment: Environment.inherit.updating(environmentOverrides),
                platformOptions: options,
                output: .string(limit: command.outputLimitBytes),
                error: .string(limit: command.outputLimitBytes)
            )
            let termination: AndroidCommandTermination
            switch record.terminationStatus {
            case let .exited(code): termination = .exited(code)
            case let .signaled(signal): termination = .signaled(signal)
            }
            return AndroidCommandResult(
                termination: termination,
                standardOutput: record.standardOutput ?? "",
                standardError: record.standardError ?? ""
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AndroidRunnerProcessError {
            throw error
        } catch {
            throw AndroidRunnerProcessError.commandFailed(
                SafeDiagnostic(
                    code: "android_runner_process_failed",
                    message: "The Android Runner host process could not be executed.",
                    fields: [
                        .init(key: "causeType", value: String(reflecting: type(of: error)))
                    ]
                )
            )
        }
    }
}

package actor AndroidSubprocessRunningRunnerProcess: AndroidRunnerRunningProcess {
    package nonisolated let identity = UUID()

    private let task: Task<Void, Never>
    private let completion: AndroidRunnerProcessCompletion
    private var terminalResult: Result<AndroidCommandResult, AndroidRunnerProcessError>?

    init(
        command _: AndroidCommand,
        task: Task<Void, Never>,
        completion: AndroidRunnerProcessCompletion
    ) {
        self.task = task
        self.completion = completion
    }

    package func wait() async throws -> AndroidCommandResult {
        if let terminalResult { return try terminalResult.get() }
        switch await completion.wait() {
        case let .terminal(result):
            terminalResult = result
            return try result.get()
        case .cancelled:
            throw CancellationError()
        }
    }

    package func waitUntilTerminal() async {
        if terminalResult != nil { return }
        terminalResult = await completion.waitUntilTerminal()
    }

    @discardableResult
    package func terminate() async -> AndroidCommandResult? {
        if let terminalResult {
            switch terminalResult {
            case let .success(result): return result
            case .failure: return nil
            }
        }
        task.cancel()
        let result = await completion.waitUntilTerminal()
        terminalResult = result
        switch result {
        case let .success(value): return value
        case .failure: return nil
        }
    }
}

enum AndroidRunnerProcessWaitOutcome: Sendable {
    case terminal(Result<AndroidCommandResult, AndroidRunnerProcessError>)
    case cancelled
}

actor AndroidRunnerProcessCompletion {
    private var result: Result<AndroidCommandResult, AndroidRunnerProcessError>?
    private var waiters: [UUID: CheckedContinuation<AndroidRunnerProcessWaitOutcome, Never>] = [:]
    private var terminalWaiters: [
        UUID: CheckedContinuation<Result<AndroidCommandResult, AndroidRunnerProcessError>, Never>
    ] = [:]
    private var cancelledBeforeInstall: Set<UUID> = []

    func finish(_ result: Result<AndroidCommandResult, AndroidRunnerProcessError>) {
        guard self.result == nil else { return }
        self.result = result
        let pending = waiters.values
        waiters.removeAll()
        for waiter in pending { waiter.resume(returning: .terminal(result)) }
        let terminalPending = terminalWaiters.values
        terminalWaiters.removeAll()
        for waiter in terminalPending { waiter.resume(returning: result) }
    }

    func wait() async -> AndroidRunnerProcessWaitOutcome {
        if let result { return .terminal(result) }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            if Task.isCancelled { return .cancelled }
            return await withCheckedContinuation { continuation in
                if let result {
                    continuation.resume(returning: .terminal(result))
                } else if cancelledBeforeInstall.remove(waiterID) != nil || Task.isCancelled {
                    continuation.resume(returning: .cancelled)
                } else {
                    waiters[waiterID] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID) }
        }
    }

    func waitUntilTerminal() async -> Result<AndroidCommandResult, AndroidRunnerProcessError> {
        if let result { return result }
        return await withCheckedContinuation { continuation in
            if let result {
                continuation.resume(returning: result)
            } else {
                terminalWaiters[UUID()] = continuation
            }
        }
    }

    private func cancelWaiter(_ waiterID: UUID) {
        guard let waiter = waiters.removeValue(forKey: waiterID) else {
            cancelledBeforeInstall.insert(waiterID)
            return
        }
        waiter.resume(returning: .cancelled)
    }
}
