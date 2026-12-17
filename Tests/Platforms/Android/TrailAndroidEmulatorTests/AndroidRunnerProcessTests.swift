import Foundation
import Synchronization
import Testing
import TrailRuntime

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

@Suite("Android Runner process")
struct AndroidRunnerProcessTests {
    @Test("Builds the exact structured adb instrumentation launch")
    func buildsStructuredLaunch() throws {
        let request = try Self.request()

        #expect(request.command.executable == "/sdk/platform-tools/adb")
        #expect(request.command.arguments == [
            "-s", "emulator-5554",
            "shell", "am", "instrument", "--user", "0", "-w",
            "-e", "port", "43127",
            "-e", "secret", Self.secret,
            "-e", "nonce", "nonce-1",
            "-e", "deviceID", "android-emulator:Pixel_API_36",
            "-e", "bootIdentity", "12345678-1234-4234-8234-123456789abc",
            "-e", "daemonBootID", "daemon-boot-1",
            "-e", "sessionID", "session-1",
            "-e", "generationOrdinal", "7",
            "-e", "artifactGeneration", "generation-1",
            "-e", "buildIdentity", "build-1",
            "app.vivaz.trail.runner/.TrailRunnerInstrumentation",
        ])
        #expect(request.command.outputLimitBytes == 1_048_576)
    }

    @Test("Quotes device-supplied values so the device shell reads each as one word")
    func quotesDeviceSuppliedValues() throws {
        let request = try AndroidRunnerLaunchRequest(
            adbPath: "/sdk/platform-tools/adb",
            serial: "emulator-5554",
            guestPort: 43_127,
            secretBase64: Self.secret,
            nonce: "nonce-1",
            generationToken: GenerationToken(
                daemonBootID: "daemon-boot-1",
                deviceID: try DeviceID(namespace: .androidDevice, nativeIdentifier: "R5CT"),
                bootIdentity: "12345678-1234-4234-8234-123456789abc",
                ordinal: 7,
                sessionID: "s;touch /x $(id)"
            ),
            artifactGeneration: "generation-1",
            buildIdentity: "build-1"
        )
        let arguments = request.command.arguments
        let index = try #require(arguments.firstIndex(of: "sessionID"))
        #expect(arguments[index + 1] == "'s;touch /x $(id)'")
        // The device id is percent-encoded already, so it stays a plain word.
        #expect(arguments.contains("android-device:R5CT"))
    }

    @Test("Rejects invalid launch boundaries", arguments: [
        InvalidLaunch.zeroPort,
        .shortSecret,
    ])
    func rejectsInvalidLaunch(_ invalid: InvalidLaunch) throws {
        let failure = #expect(throws: AndroidRunnerProcessError.self) {
            _ = try Self.request(invalid: invalid)
        }
        #expect(failure?.diagnostic.code == "android_runner_launch_invalid")
    }

    @Test("A launch for another platform's device namespace is an invalid argument")
    func rejectsForeignDeviceNamespace() throws {
        let failure = #expect(throws: TrailError.self) {
            _ = try Self.request(invalid: .wrongDeviceNamespace)
        }
        #expect(failure?.code == .invalidArgument)
    }

    @Test("Cancelling a readiness watcher does not fake process termination")
    func cancelledWatcherDoesNotFakeTermination() async throws {
        let completion = AndroidRunnerProcessCompletion()
        let cancellation = ProcessCancellationProbe()
        let processTask = Task<Void, Never> {
            while !Task.isCancelled { await Task.yield() }
            await cancellation.markObserved()
            await completion.finish(
                .success(
                    AndroidCommandResult(
                        termination: .signaled(2),
                        standardOutput: "",
                        standardError: ""
                    )
                )
            )
        }
        let process = AndroidSubprocessRunningRunnerProcess(
            command: try Self.request().command,
            task: processTask,
            completion: completion
        )
        let readinessWatcher = Task { try await process.wait() }

        readinessWatcher.cancel()
        await #expect(throws: CancellationError.self) {
            try await readinessWatcher.value
        }

        let result = await process.terminate()
        #expect(result?.termination == .signaled(2))
        #expect(await cancellation.wasObserved)
    }

    @Test("Executor launches an absolute executable path")
    func launchesAbsoluteExecutablePath() async throws {
        let process = AndroidSubprocessRunnerProcessExecutor().start(
            AndroidCommand(
                executable: "/usr/bin/printf",
                arguments: ["runner-ready"],
                outputLimitBytes: 1_024
            )
        )

        let result = try await process.wait()

        #expect(result.termination == .exited(0))
        #expect(result.standardOutput == "runner-ready")
        #expect(result.standardError.isEmpty)
    }

    @Test("Process failures preserve their safe diagnostic at the Trail boundary")
    func processFailurePreservesDiagnostic() {
        let error = AndroidRunnerProcessError.commandFailed(
            SafeDiagnostic(
                code: "android_runner_process_failed",
                message: "The Android Runner host process could not be executed.",
                fields: [.init(key: "causeType", value: "Subprocess.SubprocessError")]
            )
        ).trailError

        #expect(error.code == .runnerUnavailable)
        #expect(error.retryable)
        #expect(error.message == "The Android Runner host process could not be executed.")
        #expect(error.details == [
            .init(key: "causeType", value: "Subprocess.SubprocessError"),
        ])
    }

    enum InvalidLaunch: Sendable, Equatable {
        case zeroPort
        case shortSecret
        case wrongDeviceNamespace
    }

    fileprivate static let secret = Data(repeating: 0xA5, count: 32).base64EncodedString()

    fileprivate static func request(
        nonce: String = "nonce-1",
        invalid: InvalidLaunch? = nil
    ) throws -> AndroidRunnerLaunchRequest {
        try AndroidRunnerLaunchRequest(
            adbPath: "/sdk/platform-tools/adb",
            serial: "emulator-5554",
            guestPort: invalid == .zeroPort ? 0 : 43_127,
            secretBase64: invalid == .shortSecret
                ? Data(repeating: 0xA5, count: 8).base64EncodedString()
                : secret,
            nonce: nonce,
            generationToken: GenerationToken(
                daemonBootID: "daemon-boot-1",
                deviceID: try DeviceID(
                    namespace: invalid == .wrongDeviceNamespace ? .iOSSimulator : .androidEmulator,
                    nativeIdentifier: "Pixel_API_36"
                ),
                bootIdentity: "12345678-1234-4234-8234-123456789abc",
                ordinal: 7,
                sessionID: "session-1"
            ),
            artifactGeneration: "generation-1",
            buildIdentity: "build-1"
        )
    }
}

private actor ProcessCancellationProbe {
    private(set) var wasObserved = false

    func markObserved() {
        wasObserved = true
    }
}

@Suite("Android Runner instrumentation outcome")
struct AndroidRunnerInstrumentationOutcomeTests {
    @Test("Reads why a Runner generation ended from the instrumentation result")
    func readsFailedOutcome() {
        // What `am instrument -w` printed when a platform exception escaped the Runner's request loop.
        let output = """
        INSTRUMENTATION_STATUS: runnerReady=true
        INSTRUMENTATION_STATUS: port=41234
        INSTRUMENTATION_STATUS_CODE: 2
        INSTRUMENTATION_RESULT: closed=false
        INSTRUMENTATION_RESULT: errorType=java.lang.NullPointerException
        INSTRUMENTATION_RESULT: message=NullPointerException
        INSTRUMENTATION_CODE: 1
        """

        #expect(AndroidRunnerInstrumentationOutcome(output: output) == AndroidRunnerInstrumentationOutcome(
            code: "1",
            closed: "false",
            errorType: "java.lang.NullPointerException",
            message: "NullPointerException"
        ))
    }

    @Test("A Runner killed before reporting leaves no outcome")
    func killedRunnerHasNoOutcome() {
        #expect(AndroidRunnerInstrumentationOutcome(output: "INSTRUMENTATION_STATUS_CODE: 2\n")
            == AndroidRunnerInstrumentationOutcome(code: nil, closed: nil, errorType: nil, message: nil))
    }

    @Test("Classifies instrumentation exits into closed public reasons", arguments: [
        (
            "INSTRUMENTATION_RESULT: closed=true\nINSTRUMENTATION_CODE: 0\n",
            "",
            AndroidCommandTermination.exited(0),
            AndroidRunnerExitReason.closedCleanly
        ),
        (
            """
            INSTRUMENTATION_RESULT: closed=false
            INSTRUMENTATION_RESULT: errorType=java.lang.IllegalArgumentException
            INSTRUMENTATION_RESULT: message=buildIdentity does not identify this Runner build
            INSTRUMENTATION_CODE: 1
            """,
            "",
            AndroidCommandTermination.exited(0),
            AndroidRunnerExitReason.buildMismatch
        ),
        (
            """
            INSTRUMENTATION_RESULT: closed=false
            INSTRUMENTATION_RESULT: errorType=java.lang.IllegalArgumentException
            INSTRUMENTATION_RESULT: message=artifactGeneration does not identify this Runner artifact
            INSTRUMENTATION_CODE: 1
            """,
            "",
            AndroidCommandTermination.exited(0),
            AndroidRunnerExitReason.buildMismatch
        ),
        (
            """
            INSTRUMENTATION_RESULT: closed=false
            INSTRUMENTATION_RESULT: errorType=java.lang.IllegalArgumentException
            INSTRUMENTATION_RESULT: message=port must be an integer
            INSTRUMENTATION_CODE: 1
            """,
            "",
            AndroidCommandTermination.exited(0),
            AndroidRunnerExitReason.invalidArguments
        ),
        (
            """
            INSTRUMENTATION_RESULT: closed=false
            INSTRUMENTATION_RESULT: errorType=app.vivaz.trail.runner.RunnerProtocolException
            INSTRUMENTATION_RESULT: message=control frame is not valid JSON
            INSTRUMENTATION_CODE: 1
            """,
            "",
            AndroidCommandTermination.exited(0),
            AndroidRunnerExitReason.protocolError
        ),
        (
            """
            INSTRUMENTATION_RESULT: closed=false
            INSTRUMENTATION_RESULT: errorType=app.vivaz.trail.runner.RunnerInputOutcomeUnknownException
            INSTRUMENTATION_RESULT: message=RunnerInputOutcomeUnknownException
            INSTRUMENTATION_CODE: 1
            """,
            "",
            AndroidCommandTermination.exited(0),
            AndroidRunnerExitReason.inputOutcomeUnknown
        ),
        (
            """
            INSTRUMENTATION_STATUS: Error=Unable to find instrumentation info for: ComponentInfo{app.vivaz.trail.runner/app.vivaz.trail.runner.TrailRunnerInstrumentation}
            INSTRUMENTATION_STATUS_CODE: -1
            android.util.AndroidException: INSTRUMENTATION_FAILED: app.vivaz.trail.runner/.TrailRunnerInstrumentation
            """,
            "",
            AndroidCommandTermination.exited(1),
            AndroidRunnerExitReason.instrumentationMissing
        ),
        (
            """
            INSTRUMENTATION_RESULT: shortMsg=Process crashed.
            INSTRUMENTATION_CODE: 0
            """,
            "",
            AndroidCommandTermination.exited(0),
            AndroidRunnerExitReason.processCrashed
        ),
        (
            """
            INSTRUMENTATION_RESULT: closed=false
            INSTRUMENTATION_RESULT: errorType=java.lang.NullPointerException
            INSTRUMENTATION_RESULT: message=NullPointerException
            INSTRUMENTATION_CODE: 1
            """,
            "",
            AndroidCommandTermination.exited(0),
            AndroidRunnerExitReason.runnerException
        ),
        (
            "INSTRUMENTATION_STATUS_CODE: 2\n",
            "",
            AndroidCommandTermination.signaled(2),
            AndroidRunnerExitReason.signaled
        ),
        (
            "INSTRUMENTATION_STATUS_CODE: 2\n",
            "",
            AndroidCommandTermination.exited(0),
            AndroidRunnerExitReason.exitedWithoutOutcome
        ),
    ])
    func classifiesExitReasons(
        output: String,
        standardError: String,
        termination: AndroidCommandTermination,
        expected: AndroidRunnerExitReason
    ) {
        let outcome = AndroidRunnerInstrumentationOutcome(output: output)
        #expect(outcome.exitReason(termination: termination, standardError: standardError) == expected)
    }

    @Test("Outcome log line exposes reason and termination publicly while keeping raw strings and physical serials private")
    func outcomeLogLineRedactsOnlyPrivateFields() {
        let result = AndroidCommandResult(
            termination: .exited(0),
            standardOutput: """
            INSTRUMENTATION_RESULT: closed=false
            INSTRUMENTATION_RESULT: errorType=java.lang.IllegalArgumentException
            INSTRUMENTATION_RESULT: message=buildIdentity does not identify this Runner build
            INSTRUMENTATION_CODE: 1
            """,
            standardError: ""
        )
        let formatted = TrailLog.$revealsOverride.withValue(false) {
            AndroidRunnerProcessSupervisor.outcomeLogMessage(
                serial: "TESTSERIAL01",
                result: result
            )
        }

        #expect(formatted.level == .notice)
        #expect(formatted.reason == .buildMismatch)
        let line = formatted.message.description
        #expect(line.contains("reason=build_mismatch"))
        #expect(line.contains("termination=exited status=0"))
        #expect(!line.contains("TESTSERIAL01"))
        #expect(line.contains("serial=<hash:"))
        #expect(line.contains("message=<private>"))
        #expect(!line.contains("buildIdentity does not identify"))
    }
}

@Suite("Android Runner process supervisor")
struct AndroidRunnerProcessSupervisorTests {
    @Test("Reuses one live process for an identical launch")
    func reusesIdenticalLaunch() async throws {
        let processExecutor = FakeAndroidRunnerProcessExecutor()
        let supervisor = AndroidRunnerProcessSupervisor(
            processExecutor: processExecutor,
            commandExecutor: FakeAndroidCommandExecutor(results: [])
        )
        let request = try AndroidRunnerProcessTests.request()

        let first = try await supervisor.start(request)
        let second = try await supervisor.start(request)

        #expect(first.identity == second.identity)
        #expect(processExecutor.startCount == 1)
        #expect(await supervisor.stop(serial: request.serial))
        #expect(await (first as? FakeAndroidRunnerProcess)?.terminationCount == 1)
        #expect(await supervisor.stop(serial: request.serial))
        #expect(await (first as? FakeAndroidRunnerProcess)?.terminationCount == 1)
    }

    @Test("Rejects a conflicting launch instead of replacing a live process")
    func rejectsConflictingLaunch() async throws {
        let processExecutor = FakeAndroidRunnerProcessExecutor()
        let supervisor = AndroidRunnerProcessSupervisor(
            processExecutor: processExecutor,
            commandExecutor: FakeAndroidCommandExecutor(results: [])
        )
        let firstRequest = try AndroidRunnerProcessTests.request()
        _ = try await supervisor.start(firstRequest)

        do {
            _ = try await supervisor.start(
                AndroidRunnerProcessTests.request(nonce: "another-nonce")
            )
            Issue.record("Expected a conflicting launch to fail.")
        } catch let error as AndroidRunnerProcessError {
            #expect(error.diagnostic.code == "android_runner_launch_conflict")
        }
        #expect(processExecutor.startCount == 1)
        _ = await supervisor.stop(serial: firstRequest.serial)
    }

    @Test("Force-stop plus an empty pidof result proves guest absence")
    func provesGuestAbsence() async throws {
        let commands = FakeAndroidCommandExecutor(results: [
            .success(.init(termination: .exited(0), standardOutput: "", standardError: "")),
            .success(.init(termination: .exited(1), standardOutput: "", standardError: "")),
        ])
        let supervisor = AndroidRunnerProcessSupervisor(
            processExecutor: FakeAndroidRunnerProcessExecutor(),
            commandExecutor: commands
        )

        let report = try await supervisor.stopAndProveAbsence(
            adbPath: "adb",
            serial: "emulator-5554",
            timeoutNanoseconds: 1_000_000_000
        )

        #expect(report.resourceAbsenceProven)
        #expect(report.forceStopSucceeded)
        #expect(await commands.commands.map(\.arguments) == [
            [
                "-s", "emulator-5554", "shell", "am", "force-stop", "--user", "0",
                "app.vivaz.trail.runner",
            ],
            [
                "-s", "emulator-5554", "shell", "pidof",
                "app.vivaz.trail.runner",
            ],
        ])
    }

    @Test("A guest serial override moves the adb guest commands while the host stop stays on the launch serial")
    func guestSerialOverrideKeepsHostStopOnLaunchSerial() async throws {
        let commands = FakeAndroidCommandExecutor(results: [
            .success(.init(termination: .exited(0), standardOutput: "", standardError: "")),
            .success(.init(termination: .exited(1), standardOutput: "", standardError: "")),
        ])
        let processExecutor = FakeAndroidRunnerProcessExecutor()
        let supervisor = AndroidRunnerProcessSupervisor(
            processExecutor: processExecutor,
            commandExecutor: commands
        )
        let request = try AndroidRunnerProcessTests.request()
        _ = try await supervisor.start(request)

        let report = try await supervisor.stopAndProveAbsence(
            adbPath: "adb",
            serial: request.serial,
            guestSerial: "adb-WIFI._adb-tls-connect._tcp",
            timeoutNanoseconds: 1_000_000_000
        )

        #expect(report.resourceAbsenceProven)
        #expect(await commands.commands.map(\.arguments) == [
            ["-s", "adb-WIFI._adb-tls-connect._tcp", "shell", "am", "force-stop", "--user", "0", "app.vivaz.trail.runner"],
            ["-s", "adb-WIFI._adb-tls-connect._tcp", "shell", "pidof", "app.vivaz.trail.runner"],
        ])
        // The entry keyed by the launch serial is gone: the same request starts a new process.
        _ = try await supervisor.start(request)
        #expect(processExecutor.startCount == 2)
        _ = await supervisor.stop(serial: request.serial)
    }

    @Test("A live guest pid is not reported absent")
    func refusesFalseAbsenceForLivePID() async throws {
        let clock = RunnerProcessTestClock(now: 100)
        let commands = FakeAndroidCommandExecutor(results: [
            .success(.init(termination: .exited(0), standardOutput: "", standardError: "")),
            .success(.init(termination: .exited(0), standardOutput: "8842\n", standardError: "")),
            .success(.init(termination: .exited(0), standardOutput: "8842\n", standardError: "")),
        ])
        let supervisor = AndroidRunnerProcessSupervisor(
            processExecutor: FakeAndroidRunnerProcessExecutor(),
            commandExecutor: commands,
            clock: clock
        )

        let report = try await supervisor.stopAndProveAbsence(
            adbPath: "adb",
            serial: "emulator-5554",
            timeoutNanoseconds: 100_000_000
        )

        #expect(!report.resourceAbsenceProven)
        #expect(!report.guestProcessAbsent)
        #expect(clock.now() == 100_000_100)
        #expect(await commands.commands.count == 3)
    }

    @Test("Polls a transient guest pid until force-stop becomes observable")
    func provesGuestAbsenceAfterTransientPID() async throws {
        let clock = RunnerProcessTestClock(now: 100)
        let commands = FakeAndroidCommandExecutor(results: [
            .success(.init(termination: .exited(0), standardOutput: "", standardError: "")),
            .success(.init(termination: .exited(0), standardOutput: "8842\n", standardError: "")),
            .success(.init(termination: .exited(1), standardOutput: "", standardError: "")),
        ])
        let supervisor = AndroidRunnerProcessSupervisor(
            processExecutor: FakeAndroidRunnerProcessExecutor(),
            commandExecutor: commands,
            clock: clock
        )

        let report = try await supervisor.stopAndProveAbsence(
            adbPath: "adb",
            serial: "emulator-5554",
            timeoutNanoseconds: 1_000_000_000
        )

        #expect(report.resourceAbsenceProven)
        #expect(report.guestProcessAbsent)
        #expect(clock.now() == 50_000_100)
        #expect(await commands.commands.count == 3)
    }

    @Test("Persistent guest pid is preserved as a teardown failure diagnostic")
    func persistentPIDProducesCleanupDiagnostic() async throws {
        let clock = RunnerProcessTestClock(now: 100)
        let commands = FakeAndroidCommandExecutor(results: [
            .success(.init(termination: .exited(0), standardOutput: "", standardError: "")),
            .success(.init(termination: .exited(0), standardOutput: "8842\n", standardError: "")),
            .success(.init(termination: .exited(0), standardOutput: "8842\n", standardError: "")),
        ])
        let request = try AndroidRunnerProcessTests.request()
        let cleanup = AndroidRunnerSessionCleanup(
            adbPath: "adb",
            serial: request.serial,
            token: request.generationToken,
            processSupervisor: AndroidRunnerProcessSupervisor(
                processExecutor: FakeAndroidRunnerProcessExecutor(),
                commandExecutor: commands,
                clock: clock
            ),
            state: AndroidRunnerGenerationState(deviceKind: "Android Emulator"),
            timeoutNanoseconds: 100_000_000
        )

        let report = await cleanup.run()

        #expect(!report.resourceAbsenceProven)
        #expect(report.failures.contains {
            $0.resource == "android-runner-guest-process"
                && $0.code == .runnerUnavailable
        })
    }

    @Test("ADB unavailability never counts as process absence")
    func refusesFalseAbsenceWhenADBIsUnavailable() async throws {
        let commands = FakeAndroidCommandExecutor(results: [
            .failure(AndroidCommandExecutionError.subprocessFailed(
                AndroidCommandExecutionDiagnostic(
                    code: "adb_unavailable",
                    executable: "adb",
                    message: "ADB unavailable"
                )
            )),
        ])
        let supervisor = AndroidRunnerProcessSupervisor(
            processExecutor: FakeAndroidRunnerProcessExecutor(),
            commandExecutor: commands
        )

        do {
            _ = try await supervisor.stopAndProveAbsence(
                adbPath: "adb",
                serial: "emulator-5554",
                timeoutNanoseconds: 1_000_000_000
            )
            Issue.record("Expected unavailable ADB to leave absence unproven.")
        } catch let error as AndroidRunnerProcessError {
            #expect(error.diagnostic.code == "android_runner_absence_transport_unavailable")
        }
    }

    @Test("An offline-device pidof response never counts as process absence")
    func refusesFalseAbsenceForOfflineDeviceResponse() async throws {
        let commands = FakeAndroidCommandExecutor(results: [
            .success(.init(termination: .exited(1), standardOutput: "", standardError: "device offline")),
            .success(.init(termination: .exited(1), standardOutput: "", standardError: "adb: device offline")),
        ])
        let supervisor = AndroidRunnerProcessSupervisor(
            processExecutor: FakeAndroidRunnerProcessExecutor(),
            commandExecutor: commands
        )

        do {
            _ = try await supervisor.stopAndProveAbsence(
                adbPath: "adb",
                serial: "emulator-5554",
                timeoutNanoseconds: 1_000_000_000
            )
            Issue.record("Expected an offline emulator to leave absence unproven.")
        } catch let error as AndroidRunnerProcessError {
            #expect(error.diagnostic.code == "android_runner_absence_probe_failed")
        }
    }
}

private final class FakeAndroidRunnerProcessExecutor: AndroidRunnerProcessExecuting,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var starts = 0

    var startCount: Int {
        lock.withLock { starts }
    }

    func start(_ command: AndroidCommand) -> any AndroidRunnerRunningProcess {
        lock.withLock { starts += 1 }
        return FakeAndroidRunnerProcess()
    }
}

private actor FakeAndroidRunnerProcess: AndroidRunnerRunningProcess {
    nonisolated let identity = UUID()
    private var result: AndroidCommandResult?
    private var waiters: [CheckedContinuation<AndroidCommandResult, Never>] = []
    private(set) var terminationCount = 0

    func wait() async -> AndroidCommandResult {
        if let result { return result }
        return await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func waitUntilTerminal() async {
        _ = await wait()
    }

    func terminate() async -> AndroidCommandResult? {
        if let result { return result }
        terminationCount += 1
        let result = AndroidCommandResult(
            termination: .signaled(2),
            standardOutput: "",
            standardError: ""
        )
        self.result = result
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume(returning: result) }
        return result
    }
}

private actor FakeAndroidCommandExecutor: AndroidCommandExecuting {
    private var results: [Result<AndroidCommandResult, any Error>]
    private(set) var commands: [AndroidCommand] = []

    init(results: [Result<AndroidCommandResult, any Error>]) {
        self.results = results
    }

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds: UInt64
    ) async throws -> AndroidCommandResult {
        // `am get-current-user` is answered here and kept out of the recorded commands.
        if command.arguments.suffix(2) == ["am", "get-current-user"] {
            return AndroidCommandResult(termination: .exited(0), standardOutput: "0\n", standardError: "")
        }
        commands.append(command)
        guard !results.isEmpty else {
            throw AndroidRunnerProcessError.commandFailed(
                SafeDiagnostic(
                    code: "unexpected_test_command",
                    message: "The test received an unexpected command."
                )
            )
        }
        return try results.removeFirst().get()
    }
}

private final class RunnerProcessTestClock: RuntimeClock, Sendable {
    private let value: Mutex<UInt64>

    init(now: UInt64) {
        value = Mutex(now)
    }

    func now() -> UInt64 {
        value.withLock { $0 }
    }

    func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws {
        value.withLock { $0 = max($0, deadline) }
    }
}
