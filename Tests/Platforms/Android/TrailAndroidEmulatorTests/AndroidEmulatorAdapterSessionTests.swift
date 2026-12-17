import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

@Suite("Android Emulator adapter Session")
struct AndroidEmulatorAdapterSessionTests {
    @Test("A mismatched generation token is rejected before any external I/O")
    func tokenMismatchPerformsNoIO() async throws {
        let fixture = try AdapterFixture()
        let wrongDeviceID = try DeviceID(
            namespace: .androidEmulator,
            nativeIdentifier: "Other_AVD"
        )
        let wrongToken = GenerationToken(
            daemonBootID: "daemon-1",
            deviceID: wrongDeviceID,
            bootIdentity: AdapterFixture.bootIdentity,
            ordinal: 1,
            sessionID: "session-wrong"
        )

        do {
            _ = try await fixture.adapter.createSession(
                for: fixture.device,
                token: wrongToken,
                policy: .default
            )
            Issue.record("Expected a mismatched generation token to fail.")
        } catch let failure as SessionSetupFailure {
            #expect(failure.error.code == .invalidArgument)
            #expect(failure.resourceAbsenceProven)
        }

        #expect(await fixture.commandExecutor.commands.isEmpty)
        #expect(await fixture.materializer.callCount == 0)
        #expect(await fixture.installer.installCount == 0)
        #expect(fixture.processExecutor.startCount == 0)
        #expect(await fixture.opener.openCount == 0)
    }

    @Test("A ready generation is published once, stays warm for pings, and shuts down once")
    func happyPathStaysWarmAndShutdownIsIdempotent() async throws {
        let rawConnection = FakeRecoverableConnection()
        let fixture = try AdapterFixture(openerOutcomes: [.connection(rawConnection)])

        let connection = try await fixture.adapter.createSession(
            for: fixture.device,
            token: fixture.token,
            policy: .default
        )
        #expect((connection as? any ScreenOutputConnection) != nil)
        #expect((connection as? any PerceptionOutputConnection) != nil)
        #expect((connection as? any InputConnection) != nil)
        #expect((connection as? any ApplicationContextConnection) != nil)
        try await connection.ping()
        try await connection.ping()

        async let firstShutdown = connection.shutdown()
        async let secondShutdown = connection.shutdown()
        let reports = await [firstShutdown, secondShutdown]

        #expect(reports.allSatisfy { $0.resourceAbsenceProven })
        #expect(await fixture.materializer.callCount == 1)
        #expect(await fixture.installer.installCount == 1)
        #expect(fixture.processExecutor.startCount == 1)
        #expect(await fixture.opener.openCount == 1)
        #expect(await rawConnection.pingCount == 2)
        #expect(await rawConnection.shutdownCount == 1)
        #expect(fixture.processExecutor.processes.first?.terminationCount == 1)

        let commands = await fixture.commandExecutor.commands
        #expect(commands.filter { $0.arguments.contains("force-stop") }.count == 2)
        #expect(commands.filter { $0.arguments.contains("pidof") }.count == 2)
    }

    @Test("A changed ADB serial is fenced before the Runner process launches")
    func serialChangeIsFencedBeforeLaunch() async throws {
        let fixture = try AdapterFixture(serials: ["emulator-5554", "emulator-5556"])

        do {
            _ = try await fixture.adapter.createSession(
                for: fixture.device,
                token: fixture.token,
                policy: .default
            )
            Issue.record("Expected an ADB serial change to fail setup.")
        } catch let failure as SessionSetupFailure {
            #expect(failure.error.code == .deviceChanged)
            #expect(failure.resourceAbsenceProven)
        }

        #expect(await fixture.materializer.callCount == 1)
        #expect(await fixture.installer.installCount == 1)
        #expect(fixture.processExecutor.startCount == 0)
        #expect(await fixture.opener.openCount == 0)
        #expect(
            await fixture.commandExecutor.commands.contains {
                $0.arguments.starts(with: ["-s", "emulator-5556", "emu"])
            }
        )
    }

    @Test("A setup failure rolls back the process and releases the generation reservation")
    func setupFailureRollsBackAndAllowsRetry() async throws {
        let recoveredConnection = FakeRecoverableConnection()
        let fixture = try AdapterFixture(openerOutcomes: [
            .failure(
                TrailError(
                    code: .runnerUnavailable,
                    message: "Injected open failure.",
                    retryable: true
                )
            ),
            .connection(recoveredConnection),
        ])

        do {
            _ = try await fixture.adapter.createSession(
                for: fixture.device,
                token: fixture.token,
                policy: .default
            )
            Issue.record("Expected the injected open failure.")
        } catch let failure as SessionSetupFailure {
            #expect(failure.error.code == .runnerUnavailable)
            #expect(failure.resourceAbsenceProven)
        }

        let retried = try await fixture.adapter.createSession(
            for: fixture.device,
            token: fixture.token,
            policy: .default
        )
        let report = await retried.shutdown()

        #expect(report.resourceAbsenceProven)
        #expect(fixture.processExecutor.startCount == 2)
        #expect(fixture.processExecutor.processes.map(\.terminationCount) == [1, 1])
        #expect(await fixture.opener.openCount == 2)
        #expect(await recoveredConnection.shutdownCount == 1)
    }

    @Test("An unknown setup failure preserves its safe type at the Trail boundary")
    func unknownSetupFailurePreservesType() async throws {
        let fixture = try AdapterFixture(openerOutcomes: [
            .failure(AdapterUnknownSetupError()),
        ])

        do {
            _ = try await fixture.adapter.createSession(
                for: fixture.device,
                token: fixture.token,
                policy: .default
            )
            Issue.record("Expected the injected unknown setup failure.")
        } catch let failure as SessionSetupFailure {
            #expect(failure.error.code == .runnerUnavailable)
            #expect(failure.error.retryable)
            #expect(failure.error.details == [
                .init(
                    key: "errorType",
                    value: String(reflecting: AdapterUnknownSetupError.self)
                ),
            ])
            #expect(failure.resourceAbsenceProven)
        }
    }

    @Test("Uncertain teardown keeps recovery state until absence is proven")
    func uncertainTeardownThenRecovery() async throws {
        let rawConnection = FakeRecoverableConnection(
            shutdownReport: SessionTeardownReport(
                resourceAbsenceProven: false,
                failures: [
                    CleanupFailure(
                        resource: "android-runner-channel",
                        code: .timeout,
                        message: "Injected uncertain shutdown."
                    )
                ]
            ),
            recoveryReport: SessionTeardownReport(resourceAbsenceProven: true)
        )
        let fixture = try AdapterFixture(
            pidAbsence: [true, false, true],
            openerOutcomes: [.connection(rawConnection)]
        )
        let connection = try await fixture.adapter.createSession(
            for: fixture.device,
            token: fixture.token,
            policy: .default
        )

        let uncertain = await connection.shutdown()
        #expect(!uncertain.resourceAbsenceProven)

        let recovered = await fixture.adapter.recoverSessionAbsence(
            for: fixture.device.deviceID
        )
        let alreadyRecovered = await fixture.adapter.recoverSessionAbsence(
            for: fixture.device.deviceID
        )

        #expect(recovered.resourceAbsenceProven)
        #expect(alreadyRecovered.resourceAbsenceProven)
        #expect(await rawConnection.shutdownCount == 1)
        #expect(await rawConnection.recoveryCount == 1)
        // One clean preflight, two probes while teardown observes present -> absent, and one
        // authoritative recovery probe because the channel teardown itself was uncertain.
        #expect(await fixture.commandExecutor.pidofCount == 4)
    }
}

extension AndroidEmulatorAdapterSessionTests {
    @Test("A locked device publishes a Session without a Runner and starts it once after unlock")
    func lockedDeviceStartsRunnerAfterUnlock() async throws {
        let rawConnection = FakeRecoverableConnection()
        let fixture = try AdapterFixture(
            userStorage: ["", "", "", "true"],
            openerOutcomes: [.connection(rawConnection)]
        )

        let connection = try await fixture.adapter.createSession(
            for: fixture.device,
            token: fixture.token,
            policy: .default
        )
        let lock = try #require(connection as? any DeviceLockConnection)
        // Published before the unlock: no Runner, but the Session answers.
        #expect(await fixture.opener.openCount == 0)
        #expect(fixture.processExecutor.startCount == 0)
        #expect(await fixture.installer.installCount == 0)
        try await connection.ping()

        #expect(await AdapterWait.until { await lock.deviceLockState() == .unlocked })
        #expect(await fixture.materializer.callCount == 1)
        #expect(await fixture.installer.installCount == 1)
        #expect(fixture.processExecutor.startCount == 1)
        #expect(await fixture.opener.openCount == 1)
        let output = try #require(connection as? any PerceptionOutputConnection)
        _ = try await output.capturePerception(PerceptionRequest(applicationID: "com.example"))

        let report = await connection.shutdown()
        #expect(report.resourceAbsenceProven)
        #expect(await rawConnection.shutdownCount == 1)
        #expect(fixture.processExecutor.processes.first?.terminationCount == 1)
        // The watcher stopped reading once it saw the unlock.
        #expect(await fixture.commandExecutor.userStorageReadCount == 4)
    }

    @Test("A Session shut down while locked proves absence and never starts a Runner")
    func lockedShutdownNeverStartsRunner() async throws {
        let fixture = try AdapterFixture(userStorage: [""])
        let connection = try await fixture.adapter.createSession(
            for: fixture.device,
            token: fixture.token,
            policy: .default
        )
        let lock = try #require(connection as? any DeviceLockConnection)
        #expect(await lock.deviceLockState() == .locked)
        let output = try #require(connection as? any PerceptionOutputConnection)
        await #expect(throws: TrailError.self) {
            _ = try await output.capturePerception(PerceptionRequest(applicationID: "com.example"))
        }

        let report = await connection.shutdown()
        #expect(report.resourceAbsenceProven)
        #expect(fixture.processExecutor.startCount == 0)
        #expect(await fixture.opener.openCount == 0)
        // Absence is still proven for the Runner package.
        #expect(await fixture.commandExecutor.pidofCount == 1)
        let reads = await fixture.commandExecutor.userStorageReadCount
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(await fixture.commandExecutor.userStorageReadCount == reads)
    }

    @Test("A Runner that cannot start after the unlock fails the Session's ping")
    func runnerFailureAfterUnlockFailsPing() async throws {
        let fixture = try AdapterFixture(
            userStorage: ["", "true"],
            openerOutcomes: [.failure(TrailError(
                code: .runnerUnavailable,
                message: "Injected open failure.",
                retryable: true
            ))]
        )
        let connection = try await fixture.adapter.createSession(
            for: fixture.device,
            token: fixture.token,
            policy: .default
        )
        #expect(await AdapterWait.until { await fixture.opener.openCount == 1 })
        #expect(await AdapterWait.until {
            do {
                try await connection.ping()
                return false
            } catch let error as TrailError {
                return error.code == .runnerUnavailable
            } catch {
                return false
            }
        })
        let report = await connection.shutdown()
        #expect(report.resourceAbsenceProven)
        #expect(fixture.processExecutor.processes.allSatisfy { $0.terminationCount == 1 })
    }

    @Test("A device that returned from outside forgets its Runner install record once on the next Session")
    func returnedDeviceInvalidatesInstallerOnce() async throws {
        let fixture = try AdapterFixture(openerOutcomes: [
            .connection(FakeRecoverableConnection()),
            .connection(FakeRecoverableConnection()),
        ])

        await fixture.adapter.deviceReturned(fixture.device.deviceID)
        let first = try await fixture.adapter.createSession(
            for: fixture.device,
            token: fixture.token,
            policy: .default
        )
        _ = await first.shutdown()
        #expect(await fixture.installer.invalidatedSerials == ["emulator-5554"])

        let secondToken = GenerationToken(
            daemonBootID: "daemon-1",
            deviceID: fixture.device.deviceID,
            bootIdentity: AdapterFixture.bootIdentity,
            ordinal: 2,
            sessionID: "session-2"
        )
        let second = try await fixture.adapter.createSession(
            for: fixture.device,
            token: secondToken,
            policy: .default
        )
        _ = await second.shutdown()
        #expect(await fixture.installer.invalidatedSerials == ["emulator-5554"])
    }
}

private enum AdapterWait {
    static func until(
        timeoutNanoseconds: UInt64 = 5_000_000_000,
        _ condition: @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return await condition()
    }
}

private struct AdapterFixture {
    static let bootIdentity = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"

    let device: DeviceDescriptor
    let token: GenerationToken
    let commandExecutor: AdapterCommandExecutor
    let materializer: AdapterArtifactMaterializer
    let installer: AdapterInstaller
    let processExecutor: AdapterProcessExecutor
    let opener: AdapterSessionOpener
    let adapter: AndroidEmulatorAdapter

    init(
        serials: [String] = ["emulator-5554"],
        pidAbsence: [Bool] = [],
        userStorage: [String]? = nil,
        openerOutcomes: [AdapterOpenOutcome] = [
            .connection(FakeRecoverableConnection())
        ]
    ) throws {
        let deviceID = try DeviceID(
            namespace: .androidEmulator,
            nativeIdentifier: "Pixel_API_36"
        )
        device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .android,
            environment: .emulator,
            name: "Pixel API 36",
            runtime: "Android",
            observedState: .started,
            bootIdentity: Self.bootIdentity,
            sessionReadiness: .ready,
            observedMonotonicNanoseconds: 1
        )
        token = GenerationToken(
            daemonBootID: "daemon-1",
            deviceID: deviceID,
            bootIdentity: Self.bootIdentity,
            ordinal: 1,
            sessionID: "session-1"
        )
        commandExecutor = AdapterCommandExecutor(
            serials: serials,
            bootIdentity: Self.bootIdentity,
            pidAbsence: pidAbsence,
            userStorage: userStorage
        )
        materializer = AdapterArtifactMaterializer()
        installer = AdapterInstaller()
        processExecutor = AdapterProcessExecutor()
        opener = AdapterSessionOpener(outcomes: openerOutcomes)
        let tools = AndroidHostToolResolution(
            adb: AndroidResolvedHostTool(
                tool: .adb,
                executablePath: "/sdk/platform-tools/adb",
                source: .explicitOverride,
                searchAttempts: []
            ),
            emulator: AndroidResolvedHostTool(
                tool: .emulator,
                executablePath: "/sdk/emulator/emulator",
                source: .explicitOverride,
                searchAttempts: []
            )
        )
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-android-adapter-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        adapter = AndroidEmulatorAdapter(
            configuration: AndroidEmulatorConfiguration(
                dataDirectory: root,
                developmentArtifactDirectory: root,
                packagedArtifactDirectory: root,
                unlockPollIntervalNanoseconds: 5_000_000
            ),
            tools: tools,
            commandExecutor: commandExecutor,
            artifactMaterializer: materializer,
            installer: installer,
            processSupervisor: AndroidRunnerProcessSupervisor(
                processExecutor: processExecutor,
                commandExecutor: commandExecutor
            ),
            sessionOpener: opener
        )
    }
}

private actor AdapterCommandExecutor: AndroidCommandExecuting {
    private let serials: [String]
    private let bootIdentity: String
    private var pidAbsence: [Bool]
    /// `sys.user.0.ce_available` answers in order, the last repeating; nil fails the read (the
    /// launch then goes ahead, as before the lock was known).
    private var userStorage: [String]?
    private var deviceListCount = 0
    private(set) var commands: [AndroidCommand] = []
    private(set) var pidofCount = 0
    private(set) var userStorageReadCount = 0

    init(serials: [String], bootIdentity: String, pidAbsence: [Bool], userStorage: [String]?) {
        self.serials = serials
        self.bootIdentity = bootIdentity
        self.pidAbsence = pidAbsence
        self.userStorage = userStorage
    }

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds _: UInt64
    ) async throws -> AndroidCommandResult {
        commands.append(command)
        let arguments = command.arguments
        if arguments == ["devices", "-l"] {
            let serial = serials[min(deviceListCount, serials.count - 1)]
            deviceListCount += 1
            return success("List of devices attached\n\(serial) device transport_id:1\n")
        }
        if arguments.contains("emu"), arguments.contains("avd"), arguments.contains("name") {
            return success("Pixel_API_36\nOK\n")
        }
        if arguments.contains("getprop"), arguments.contains("sys.boot_completed") {
            return success("1\n")
        }
        if arguments.contains("getprop"), arguments.contains("sys.user.0.ce_available"),
           var answers = userStorage {
            userStorageReadCount += 1
            let answer = answers.count > 1 ? answers.removeFirst() : answers[0]
            userStorage = answers
            return success("\(answer)\n")
        }
        if arguments.contains("cat"), arguments.contains("/proc/sys/kernel/random/boot_id") {
            return success("\(bootIdentity)\n")
        }
        if arguments.contains("force-stop") {
            return success("")
        }
        if arguments.contains("pidof") {
            pidofCount += 1
            let absent = pidAbsence.isEmpty ? true : pidAbsence.removeFirst()
            return AndroidCommandResult(
                termination: .exited(absent ? 1 : 0),
                standardOutput: absent ? "" : "8842\n",
                standardError: ""
            )
        }
        throw TrailError(
            code: .internal,
            message: "Unexpected adapter test command.",
            details: [.init(key: "arguments", value: arguments.joined(separator: " "))]
        )
    }

    private func success(_ output: String) -> AndroidCommandResult {
        AndroidCommandResult(
            termination: .exited(0),
            standardOutput: output,
            standardError: ""
        )
    }
}

private actor AdapterArtifactMaterializer: AndroidRunnerArtifactMaterializing {
    private(set) var callCount = 0

    func materialize(inputs: AndroidRunnerArtifactInputs) async throws -> AndroidRunnerArtifact {
        callCount += 1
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
                apkSHA256: String(repeating: "a", count: 64)
            ),
            cacheIdentity: "cache-1"
        )
    }
}

private actor AdapterInstaller: AndroidRunnerInstalling {
    private(set) var installCount = 0
    private(set) var invalidatedSerials: [String] = []

    func ensureInstalled(
        artifact: AndroidRunnerArtifact,
        target: AndroidRunnerInstallTarget,
        adbExecutable _: String,
        timeoutNanoseconds _: UInt64,
        forceReinstall _: Bool
    ) async throws -> AndroidRunnerInstallReceipt {
        installCount += 1
        return AndroidRunnerInstallReceipt(
            target: target,
            artifactGeneration: artifact.manifest.artifactGeneration,
            versionCode: artifact.manifest.versionCode,
            outcome: .installed
        )
    }

    func invalidate(serial: String) {
        invalidatedSerials.append(serial)
    }
}

private enum AdapterOpenOutcome: @unchecked Sendable {
    case connection(FakeRecoverableConnection)
    case failure(any Error)
}

private struct AdapterUnknownSetupError: Error {}

private actor AdapterSessionOpener: AndroidRunnerSessionOpening {
    private var outcomes: [AdapterOpenOutcome]
    private(set) var openCount = 0

    init(outcomes: [AdapterOpenOutcome]) {
        self.outcomes = outcomes
    }

    func open(
        adbPath _: String,
        executor _: any AndroidCommandExecuting,
        serial _: String,
        guestPort _: UInt16,
        expectation _: AndroidRunnerHandshakeExpectation,
        secret _: Data,
        policy _: RuntimePolicy
    ) async throws -> any AndroidRunnerSessionCapabilityConnection {
        openCount += 1
        guard !outcomes.isEmpty else {
            throw TrailError(code: .internal, message: "Missing adapter opener outcome.")
        }
        switch outcomes.removeFirst() {
        case let .connection(connection): return connection
        case let .failure(error): throw error
        }
    }
}

private final class AdapterProcessExecutor: AndroidRunnerProcessExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [AdapterRunningProcess] = []

    var processes: [AdapterRunningProcess] {
        lock.withLock { storage }
    }

    var startCount: Int {
        lock.withLock { storage.count }
    }

    func start(_: AndroidCommand) -> any AndroidRunnerRunningProcess {
        let process = AdapterRunningProcess()
        lock.withLock { storage.append(process) }
        return process
    }
}

private final class AdapterRunningProcess: AndroidRunnerRunningProcess, @unchecked Sendable {
    nonisolated let identity = UUID()

    private let lock = NSLock()
    private var result: AndroidCommandResult?
    private var waiters: [UUID: CheckedContinuation<AndroidCommandResult, any Error>] = [:]
    private var cancelledBeforeInstall: Set<UUID> = []
    private var terminations = 0

    var terminationCount: Int {
        lock.withLock { terminations }
    }

    func wait() async throws -> AndroidCommandResult {
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate = lock.withLock { () -> Result<AndroidCommandResult, any Error>? in
                    if let result { return .success(result) }
                    if cancelledBeforeInstall.remove(waiterID) != nil || Task.isCancelled {
                        return .failure(CancellationError())
                    }
                    waiters[waiterID] = continuation
                    return nil
                }
                if let immediate {
                    switch immediate {
                    case let .success(result): continuation.resume(returning: result)
                    case let .failure(error): continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            let continuation = self.lock.withLock {
                () -> CheckedContinuation<AndroidCommandResult, any Error>? in
                guard let waiter = self.waiters.removeValue(forKey: waiterID) else {
                    self.cancelledBeforeInstall.insert(waiterID)
                    return nil
                }
                return waiter
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    func waitUntilTerminal() async {
        do {
            _ = try await wait()
        } catch {
            // The supervisor's observer is best-effort; cancellation is not absence proof.
        }
    }

    func terminate() async -> AndroidCommandResult? {
        let terminal = AndroidCommandResult(
            termination: .signaled(2),
            standardOutput: "",
            standardError: ""
        )
        let pending = lock.withLock { () -> [CheckedContinuation<AndroidCommandResult, any Error>] in
            if result != nil { return [] }
            terminations += 1
            result = terminal
            let pending = Array(waiters.values)
            waiters.removeAll()
            return pending
        }
        for waiter in pending { waiter.resume(returning: terminal) }
        return lock.withLock { result }
    }
}

actor FakeRecoverableConnection: AndroidRunnerSessionCapabilityConnection {
    private let shutdownReport: SessionTeardownReport
    private let recoveryReport: SessionTeardownReport
    private(set) var pingCount = 0
    private(set) var shutdownCount = 0
    private(set) var recoveryCount = 0

    init(
        shutdownReport: SessionTeardownReport = SessionTeardownReport(
            resourceAbsenceProven: true
        ),
        recoveryReport: SessionTeardownReport = SessionTeardownReport(
            resourceAbsenceProven: true
        )
    ) {
        self.shutdownReport = shutdownReport
        self.recoveryReport = recoveryReport
    }

    func ping() async throws {
        pingCount += 1
    }

    func screenGeometry() async throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400),
            scale: 2,
            devicePhysicalOrientation: .portrait
        )
    }

    func capturePerception(
        _ request: PerceptionRequest
    ) async throws -> PlatformPerceptionObservation {
        let geometry = try await screenGeometry()
        return PlatformPerceptionObservation(
            applicationID: request.applicationID,
            geometry: geometry,
            nodes: [
                PlatformPerceptionNode(
                    index: 0,
                    parentIndex: nil,
                    role: .application,
                    platformRole: "Application",
                    frameInScreenPoints: geometry.viewportInScreenPoints,
                    enabled: true
                ),
            ]
        )
    }

    func performInput(_ request: PlatformInputActionRequest) async throws -> PlatformActionResult {
        PlatformActionResult(
            resolution: nil,
            resolutionNanoseconds: 0,
            dispatchNanoseconds: 1
        )
    }

    func shutdown() async -> SessionTeardownReport {
        shutdownCount += 1
        return shutdownReport
    }

    func recoverAbsence() async -> SessionTeardownReport {
        recoveryCount += 1
        return recoveryReport
    }
}
