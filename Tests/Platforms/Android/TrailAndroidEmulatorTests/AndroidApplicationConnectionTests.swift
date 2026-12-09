import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

@Suite("Android Application Session connection")
struct AndroidApplicationConnectionTests {
    @Test("The Android Session exposes Application and delegates list plus mutation to ADB")
    func conformanceAndDelegation() async throws {
        let executor = ConnectionApplicationCommandExecutor()
        let connection = try Self.makeConnection(commandExecutor: executor)
        let erased: any DeviceSessionConnection = connection
        let application = try #require(erased as? any ApplicationConnection)

        let applications = try await application.listInstalledApplications()
        try await application.terminateApplication("app.vivaz.sample")

        let expected = try InstalledApplication(
            applicationID: "app.vivaz.sample",
            name: "app.vivaz.sample",
            isSystem: false,
            bundlePath: nil
        )
        #expect(applications == [expected])
        let invocations = await executor.invocations
        #expect(invocations.contains { invocation in
            invocation.command.executable == "adb"
                && invocation.command.arguments.contains("query-activities")
                && invocation.command.arguments.contains("--components")
        })
        #expect(invocations.contains { invocation in
            invocation.command.executable == "adb"
                && invocation.command.arguments.contains("force-stop")
                && invocation.command.arguments.contains("app.vivaz.sample")
        })
    }

    @Test("Shutdown rejects a new Application operation")
    func shutdownRejectsNewApplicationOperation() async throws {
        let executor = ConnectionApplicationCommandExecutor()
        let connection = try Self.makeConnection(commandExecutor: executor)
        let erased: any DeviceSessionConnection = connection
        let application = try #require(erased as? any ApplicationConnection)

        let report = await connection.shutdown()
        #expect(report.resourceAbsenceProven)

        do {
            _ = try await application.listInstalledApplications()
            Issue.record("Expected shutdown to reject a new Application admission.")
        } catch let error as TrailError {
            #expect(error.code == .runnerUnavailable)
        } catch {
            Issue.record("Expected TrailError, received \(error).")
        }
        #expect((await executor.invocations).isEmpty)
    }

    @Test("Shutdown drains an admitted ADB Application operation before completing")
    func shutdownWaitsForAdmittedApplicationOperation() async throws {
        let executor = ConnectionApplicationCommandExecutor(blockFirstCommand: true)
        let connection = try Self.makeConnection(commandExecutor: executor)
        let erased: any DeviceSessionConnection = connection
        let application = try #require(erased as? any ApplicationConnection)
        let completion = ApplicationCompletionProbe()

        let operationTask = Task {
            try await application.terminateApplication("app.vivaz.sample")
        }
        await executor.waitUntilCommandStarted()
        let shutdownTask = Task {
            let report = await connection.shutdown()
            await completion.markCompleted()
            return report
        }
        await Self.waitUntilShutdownBegins(connection)

        #expect(!(await completion.completed))

        await executor.releaseCommand()
        try await operationTask.value
        let report = await shutdownTask.value

        #expect(report.resourceAbsenceProven)
        #expect(await completion.completed)
    }

    private static func makeConnection(
        commandExecutor: any AndroidCommandExecuting
    ) throws -> AndroidEmulatorSessionConnection {
        let deviceID = try DeviceID(
            namespace: .androidEmulator,
            nativeIdentifier: "Pixel_API_36"
        )
        let token = GenerationToken(
            daemonBootID: "daemon-application",
            deviceID: deviceID,
            bootIdentity: "12345678-1234-4234-8234-123456789abc",
            ordinal: 1,
            sessionID: "session-application"
        )
        let cleanup = AndroidRunnerSessionCleanup(
            adbPath: "adb",
            serial: "emulator-5554",
            token: token,
            processSupervisor: AndroidRunnerProcessSupervisor(
                commandExecutor: ApplicationCleanupADBExecutor()
            ),
            state: AndroidRunnerGenerationState(deviceKind: "Android Emulator"),
            timeoutNanoseconds: 1_000_000_000
        )
        return AndroidEmulatorSessionConnection(
            connection: ApplicationRawConnection(),
            cleanup: cleanup,
            screenshotCapturer: AndroidScreenshotCapturer(),
            adbPath: "adb",
            serial: "emulator-5554",
            screenshotDeadlineNanoseconds: 1_000_000_000,
            commandExecutor: commandExecutor
        )
    }

    private static func waitUntilShutdownBegins(
        _ connection: AndroidEmulatorSessionConnection
    ) async {
        while !(await connection.hasBegunShutdownForTesting()) {
            await Task.yield()
        }
        for _ in 0..<10 {
            await Task.yield()
        }
    }
}

private struct ConnectionApplicationCommandInvocation: Sendable {
    let command: AndroidCommand
    let timeoutNanoseconds: UInt64
}

private actor ConnectionApplicationCommandExecutor: AndroidCommandExecuting {
    private let blockFirstCommand: Bool
    private var hasBlockedCommand = false
    private var commandStarted = false
    private var commandStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var commandReleaseContinuation: CheckedContinuation<Void, Never>?

    private(set) var invocations: [ConnectionApplicationCommandInvocation] = []

    init(blockFirstCommand: Bool = false) {
        self.blockFirstCommand = blockFirstCommand
    }

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds: UInt64
    ) async throws -> AndroidCommandResult {
        invocations.append(
            ConnectionApplicationCommandInvocation(
                command: command,
                timeoutNanoseconds: timeoutNanoseconds
            )
        )
        if blockFirstCommand, !hasBlockedCommand {
            hasBlockedCommand = true
            commandStarted = true
            let waiters = commandStartWaiters
            commandStartWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            await withCheckedContinuation { continuation in
                commandReleaseContinuation = continuation
            }
        }
        return Self.result(for: command)
    }

    func waitUntilCommandStarted() async {
        guard !commandStarted else { return }
        await withCheckedContinuation { continuation in
            commandStartWaiters.append(continuation)
        }
    }

    func releaseCommand() {
        commandReleaseContinuation?.resume()
        commandReleaseContinuation = nil
    }

    private static func result(for command: AndroidCommand) -> AndroidCommandResult {
        let arguments = command.arguments
        if arguments.contains("query-activities") {
            return AndroidCommandResult(
                termination: .exited(0),
                standardOutput: "app.vivaz.sample/app.vivaz.sample.MainActivity\n",
                standardError: ""
            )
        }
        if arguments.contains("packages"), arguments.contains("-3") {
            return AndroidCommandResult(
                termination: .exited(0),
                standardOutput: "package:app.vivaz.sample\n",
                standardError: ""
            )
        }
        if arguments.contains("path"), arguments.contains("app.vivaz.sample") {
            return AndroidCommandResult(
                termination: .exited(0),
                standardOutput: "package:/data/app/app.vivaz.sample/base.apk\n",
                standardError: ""
            )
        }
        return AndroidCommandResult(
            termination: .exited(0),
            standardOutput: "",
            standardError: ""
        )
    }
}

private struct ApplicationCleanupADBExecutor: AndroidCommandExecuting {
    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds _: UInt64
    ) async throws -> AndroidCommandResult {
        AndroidCommandResult(
            termination: command.arguments.contains("pidof") ? .exited(1) : .exited(0),
            standardOutput: "",
            standardError: ""
        )
    }
}

private actor ApplicationRawConnection: AndroidRunnerSessionCapabilityConnection {
    func ping() async throws {}

    func screenGeometry() async throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 2, height: 3),
            pixelSize: ScreenPixelSize(width: 2, height: 3),
            scale: 1
        )
    }

    func capturePerception(
        _: PerceptionRequest
    ) async throws -> PlatformPerceptionObservation {
        throw TrailError(code: .capabilityUnavailable, message: "Unused test capability.")
    }

    func performInput(
        _: PlatformInputActionRequest
    ) async throws -> PlatformActionResult {
        throw TrailError(code: .capabilityUnavailable, message: "Unused test capability.")
    }

    func shutdown() async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func recoverAbsence() async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }
}

private actor ApplicationCompletionProbe {
    private(set) var completed = false

    func markCompleted() {
        completed = true
    }
}
