import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidShared

@Suite("Android Runner launcher reinstall")
struct AndroidRunnerLauncherReinstallTests {
    @Test("A healthy open probes once and a repeated open probes nothing")
    func healthyPathAddsNoProbe() async throws {
        let fixture = try LauncherFixture(attempts: [.healthy, .healthy])

        _ = try await fixture.launch()
        let firstProbes = await fixture.device.probeCount
        _ = try await fixture.launch()

        #expect(firstProbes == 1)
        #expect(await fixture.device.probeCount == 1)
        #expect(await fixture.device.installCount == 0)
        #expect(fixture.script.startCount == 2)
    }

    @Test("A Runner removed after a good open is installed again inside the next open")
    func removedRunnerIsReinstalled() async throws {
        let fixture = try LauncherFixture(attempts: [.healthy, .runnerMissing, .healthy])
        _ = try await fixture.launch()
        await fixture.device.uninstall()

        _ = try await fixture.launch()

        #expect(await fixture.device.installCount == 1)
        #expect(await fixture.device.probeCount == 2)
        #expect(fixture.script.startCount == 3)
    }

    @Test("A Runner replaced by another build is updated inside the same open")
    func replacedRunnerIsUpdated() async throws {
        let fixture = try LauncherFixture(attempts: [.healthy, .wrongBuild, .healthy])
        _ = try await fixture.launch()
        await fixture.device.replaceWithOtherBuild()

        _ = try await fixture.launch()

        #expect(await fixture.device.installCount == 1)
        #expect(await fixture.device.installedDigest == LauncherFixture.digest)
        #expect(fixture.script.startCount == 3)
    }

    @Test("A second failure says what happened and what to do, and there is no third try")
    func secondFailureIsReportedOnce() async throws {
        let fixture = try LauncherFixture(attempts: [.runnerMissing, .runnerMissing, .healthy])

        do {
            _ = try await fixture.launch()
            Issue.record("Expected the open to fail.")
        } catch let error as TrailError {
            #expect(error.code == .runnerUnavailable)
            #expect(error.message.contains("installed it again"))
            #expect(error.message.contains("app.vivaz.trail.runner"))
            #expect(error.details.contains { $0.key == "reinstallAttempted" })
            #expect(error.details.filter { $0.key == "reason" } == [.init(key: "reason", value: "runner_not_starting")])
            #expect(!error.retryable)
        }

        #expect(fixture.script.startCount == 2)
    }

    @Test("A Runner that is still another build after the update is a definite, non-retryable failure")
    func stillWrongBuildIsDefinite() async throws {
        let fixture = try LauncherFixture(attempts: [.wrongBuild, .wrongBuild, .healthy])

        do {
            _ = try await fixture.launch()
            Issue.record("Expected the open to fail.")
        } catch let failure as SessionSetupFailure {
            #expect(failure.error.code == .runnerIncompatible)
            #expect(!failure.error.retryable)
            #expect(failure.error.message.contains("still another build"))
            #expect(
                failure.error.details.filter { $0.key == "reason" }
                    == [.init(key: "reason", value: "runner_still_incompatible")]
            )
        }

        #expect(fixture.script.startCount == 2)
    }

    @Test("A Runner that exits with a buildIdentity mismatch even after reinstall reports runner_still_incompatible")
    func buildMismatchExitAfterReinstallIsStillIncompatible() async throws {
        let fixture = try LauncherFixture(attempts: [.buildMismatchExit, .buildMismatchExit, .healthy])

        do {
            _ = try await fixture.launch()
            Issue.record("Expected the open to fail.")
        } catch let error as TrailError {
            #expect(error.code == .runnerIncompatible)
            #expect(!error.retryable)
            #expect(error.details.filter { $0.key == "reason" } == [.init(key: "reason", value: "runner_still_incompatible")])
            #expect(error.details.filter { $0.key == "exitReason" } == [.init(key: "exitReason", value: "build_mismatch")])
        }

        #expect(fixture.script.startCount == 2)
    }

    @Test("A device that refuses the reinstall is a definite failure that names it")
    func refusedReinstallIsDefinite() async throws {
        let fixture = try LauncherFixture(attempts: [.healthy, .runnerMissing, .healthy])
        _ = try await fixture.launch()
        await fixture.device.uninstall()
        await fixture.device.refuseInstalls()

        do {
            _ = try await fixture.launch()
            Issue.record("Expected the open to fail.")
        } catch let error as TrailError {
            #expect(error.code == .runnerInstallFailed)
            #expect(!error.retryable)
            #expect(error.details.filter { $0.key == "reason" } == [.init(key: "reason", value: "runner_install_refused")])
        }

        #expect(fixture.script.startCount == 2)
    }

    @Test("A deadline or an unrelated failure is not retried")
    func unrelatedFailureIsNotRetried() async throws {
        let fixture = try LauncherFixture(attempts: [
            .failure(TrailError(code: .timeout, message: "slow", retryable: true)),
            .healthy,
        ])

        do {
            _ = try await fixture.launch()
            Issue.record("Expected the open to fail.")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
        }

        #expect(fixture.script.startCount == 1)
        #expect(await fixture.device.installCount == 0)
    }

    @Test("Cancelling during the retry stops the open without another try")
    func cancellationDuringRetry() async throws {
        let fixture = try LauncherFixture(attempts: [.runnerMissing, .hangs, .healthy])

        let task = Task { try await fixture.launch() }
        while fixture.script.startCount < 2 { try await Task.sleep(for: .milliseconds(5)) }
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("Expected the open to be cancelled.")
        } catch is CancellationError {
        } catch let error as TrailError {
            #expect(error.code == .cancelled)
        }
        #expect(fixture.script.startCount == 2)
    }
}

// MARK: - Fixture

private enum LauncherAttempt: @unchecked Sendable {
    case healthy
    case runnerMissing
    case buildMismatchExit
    case wrongBuild
    case hangs
    case failure(any Error)
}

private final class LauncherScript: @unchecked Sendable {
    private let lock = NSLock()
    private let attempts: [LauncherAttempt]
    private var started = 0

    init(attempts: [LauncherAttempt]) { self.attempts = attempts }

    var startCount: Int { lock.withLock { started } }

    func begin() -> LauncherAttempt {
        lock.withLock {
            let attempt = attempts[min(started, attempts.count - 1)]
            started += 1
            return attempt
        }
    }

    var current: LauncherAttempt {
        lock.withLock { attempts[min(max(started - 1, 0), attempts.count - 1)] }
    }
}

private struct LauncherFixture: Sendable {
    static let digest = String(repeating: "a", count: 64)

    let script: LauncherScript
    let device = LauncherDevice()
    let launcher: AndroidRunnerLauncher
    let deviceID: DeviceID
    let supervisor: AndroidRunnerProcessSupervisor

    init(attempts: [LauncherAttempt]) throws {
        script = LauncherScript(attempts: attempts)
        let executor = device
        let supervisor = AndroidRunnerProcessSupervisor(
            processExecutor: LauncherProcessExecutor(script: script),
            commandExecutor: executor
        )
        launcher = AndroidRunnerLauncher(
            artifactMaterializer: LauncherMaterializer(),
            artifactInputs: AndroidRunnerArtifactInputs(
                cacheDirectory: FileManager.default.temporaryDirectory, sources: []
            ),
            installer: AndroidRunnerInstaller(commandExecutor: executor),
            processSupervisor: supervisor,
            sessionOpener: LauncherOpener(script: script),
            commandExecutor: executor,
            guestPort: 8765,
            confirmTarget: { $0.initialSerial }
        )
        deviceID = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_API_36")
        self.supervisor = supervisor
    }

    /// One context per open, as a Session setup has: a generation's cleanup takes one connection.
    private func makeContext() -> AndroidRunnerLaunchContext {
        let token = GenerationToken(
            daemonBootID: "daemon-1",
            deviceID: deviceID,
            bootIdentity: "boot-1",
            ordinal: 1,
            sessionID: "session-1"
        )
        return AndroidRunnerLaunchContext(
            deviceID: deviceID,
            token: token,
            bootIdentity: "boot-1",
            policy: RuntimePolicy(),
            adbPath: "adb",
            initialSerial: "emulator-5554",
            cleanup: AndroidRunnerSessionCleanup(
                adbPath: "adb",
                serial: "emulator-5554",
                token: token,
                processSupervisor: supervisor,
                state: AndroidRunnerGenerationState(deviceKind: "Android Emulator"),
                timeoutNanoseconds: 1_000_000_000
            )
        )
    }

    func launch() async throws -> any AndroidRunnerSessionCapabilityConnection {
        try await launcher.launch(makeContext())
    }
}

/// The device as adb sees it: the Runner package, its APK digest and the commands that change them.
private actor LauncherDevice: AndroidCommandExecuting {
    private(set) var installedDigest: String? = LauncherFixture.digest
    private(set) var probeCount = 0
    private(set) var installCount = 0
    private var installed = true
    private var refusesInstalls = false

    func refuseInstalls() { refusesInstalls = true }

    func uninstall() {
        installed = false
        installedDigest = nil
    }

    func replaceWithOtherBuild() { installedDigest = String(repeating: "b", count: 64) }

    func run(_ command: AndroidCommand, timeoutNanoseconds _: UInt64) async throws -> AndroidCommandResult {
        let arguments = command.arguments
        if arguments.suffix(2) == ["am", "get-current-user"] { return ok("0\n") }
        if arguments.contains("--show-versioncode") {
            probeCount += 1
            return ok(installed ? "package:app.vivaz.trail.runner versionCode:1\n" : "")
        }
        if arguments.contains(where: { $0.contains("sha256sum") }) {
            guard let installedDigest else { return AndroidCommandResult(termination: .exited(1), standardOutput: "", standardError: "") }
            return ok("\(installedDigest)  /data/app/base.apk\n")
        }
        if arguments.contains("install") {
            installCount += 1
            if refusesInstalls {
                return AndroidCommandResult(
                    termination: .exited(1),
                    standardOutput: "Failure [INSTALL_FAILED_INSUFFICIENT_STORAGE]\n",
                    standardError: ""
                )
            }
            installed = true
            installedDigest = LauncherFixture.digest
            return ok("Success\n")
        }
        if arguments.contains("force-stop") { return ok("") }
        if arguments.contains("pidof") {
            return AndroidCommandResult(termination: .exited(1), standardOutput: "", standardError: "")
        }
        throw TrailError(code: .internal, message: "Unexpected command \(arguments.joined(separator: " "))")
    }

    private func ok(_ output: String) -> AndroidCommandResult {
        AndroidCommandResult(termination: .exited(0), standardOutput: output, standardError: "")
    }
}

private struct LauncherMaterializer: AndroidRunnerArtifactMaterializing {
    func materialize(inputs: AndroidRunnerArtifactInputs) async throws -> AndroidRunnerArtifact {
        let identities = AndroidRunnerArtifactIdentities.approved
        return AndroidRunnerArtifact(
            rootDirectory: inputs.cacheDirectory,
            manifest: AndroidRunnerArtifactManifest(
                artifactGeneration: "artifact-1",
                buildIdentity: "build-1",
                applicationID: identities.applicationID,
                instrumentationRunner: identities.instrumentationRunner,
                metadataProviderAuthority: identities.metadataProviderAuthority,
                protocolMajor: identities.protocolMajor,
                protocolMinor: identities.protocolMinor,
                versionCode: 1,
                versionName: "1.0",
                apk: "runner.apk",
                apkSHA256: LauncherFixture.digest
            ),
            cacheIdentity: "cache-1"
        )
    }
}

private struct LauncherProcessExecutor: AndroidRunnerProcessExecuting {
    let script: LauncherScript

    func start(_: AndroidCommand) -> any AndroidRunnerRunningProcess {
        switch script.begin() {
        case .runnerMissing: LauncherProcess(exitsAtOnce: true)
        case .buildMismatchExit:
            LauncherProcess(
                exitsAtOnce: true,
                result: AndroidCommandResult(
                    termination: .exited(0),
                    standardOutput: """
                    INSTRUMENTATION_RESULT: closed=false
                    INSTRUMENTATION_RESULT: errorType=java.lang.IllegalArgumentException
                    INSTRUMENTATION_RESULT: message=buildIdentity does not identify this Runner build
                    INSTRUMENTATION_CODE: 1
                    """,
                    standardError: ""
                )
            )
        default: LauncherProcess(exitsAtOnce: false)
        }
    }
}

private final class LauncherProcess: AndroidRunnerRunningProcess, @unchecked Sendable {
    nonisolated let identity = UUID()
    private let lock = NSLock()
    private var terminated: Bool
    private let result: AndroidCommandResult
    private static let defaultResult = AndroidCommandResult(
        termination: .exited(1), standardOutput: "", standardError: ""
    )

    init(exitsAtOnce: Bool, result: AndroidCommandResult = LauncherProcess.defaultResult) {
        terminated = exitsAtOnce
        self.result = result
    }

    func wait() async throws -> AndroidCommandResult {
        while !lock.withLock({ terminated }) { try await Task.sleep(for: .milliseconds(2)) }
        return result
    }

    func waitUntilTerminal() async { _ = try? await wait() }

    func terminate() async -> AndroidCommandResult? {
        lock.withLock { terminated = true }
        return result
    }
}

private struct LauncherOpener: AndroidRunnerSessionOpening {
    let script: LauncherScript

    func open(
        adbPath _: String,
        executor _: any AndroidCommandExecuting,
        serial _: String,
        guestPort _: UInt16,
        expectation _: AndroidRunnerHandshakeExpectation,
        secret _: Data,
        policy _: RuntimePolicy
    ) async throws -> any AndroidRunnerSessionCapabilityConnection {
        switch script.current {
        case .healthy:
            return FakeRecoverableConnection()
        case .wrongBuild:
            throw SessionSetupFailure(
                error: TrailError(code: .runnerIncompatible, message: "The handshake does not match buildIdentity."),
                resourceAbsenceProven: true
            )
        case let .failure(error):
            throw error
        case .runnerMissing, .buildMismatchExit, .hangs:
            while true { try await Task.sleep(for: .milliseconds(5)) }
        }
    }
}
