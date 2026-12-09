import Foundation
import Synchronization
import Testing
import TrailIOSSimulator
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
@testable import TrailIOSSimulatorTools

struct IOSSimulatorLogsToolProviderTests {
    @Test("Device log backfill uses the bounded simctl NDJSON command")
    func readsDeviceBackfillWithExactCommand() async throws {
        let executor = ScriptedLogCommandExecutor(outcomes: [
            .result(
                SimulatorCommandResult(
                    termination: .exited(0),
                    standardOutput: "{\"messageType\":\"Info\",\"eventMessage\":\"one\"}\n{\"messageType\":\"Error\",\"eventMessage\":\"two\"}\n{\"count\":2,\"finished\":1}\n",
                    standardError: ""
                )
            )
        ])
        let request = try LogBackfillRequest(scope: .device, limit: 2, lookbackSeconds: 7)

        let payload = try await withLogRuntimeFixture { fixture in
            let provider = fixture.provider(commandExecutor: executor)
            return try await fixture.read(request, from: provider)
        }

        #expect(payload.entries.map(\.message) == ["one", "two"])
        #expect(payload.entries.map(\.severity) == [.info, .error])
        #expect(payload.truncated == false)
        #expect(payload.droppedLineCount == 0)
        #expect(executor.commands == [
            SimulatorCommand(
                executable: fixtureXcrunPath,
                arguments: [
                    "simctl", "spawn", "IOS-LOG-TEST", "log", "show", "--style", "ndjson",
                    "--last", "7s", "--info", "--debug",
                ],
                outputLimitBytes: LogBackfillLimits.maximumAggregateRawBytes
            )
        ])
    }

    @Test("Application log backfill resolves an exact positive PID before it applies a predicate")
    func readsApplicationBackfillWithExactProcessPredicate() async throws {
        let executor = ScriptedLogCommandExecutor(outcomes: [
            .result(
                SimulatorCommandResult(
                    termination: .exited(0),
                    standardOutput: "0\t0\tUIKitApplication:com.example.zero[dead]\n812\t0\tUIKitApplication:com.example.Sample[abcd][rb-legacy]\n813\t0\tUIKitApplication:com.example.SampleExtra[abcd][rb-legacy]\n",
                    standardError: ""
                )
            ),
            .result(
                SimulatorCommandResult(
                    termination: .exited(0),
                    standardOutput: "{\"messageType\":\"Default\",\"eventMessage\":\"scoped\",\"processID\":812}\n",
                    standardError: ""
                )
            ),
        ])
        let request = try LogBackfillRequest(
            scope: .application,
            applicationID: "com.example.Sample",
            limit: 10,
            lookbackSeconds: 11
        )

        let payload = try await withLogRuntimeFixture { fixture in
            let provider = fixture.provider(commandExecutor: executor)
            return try await fixture.read(request, from: provider)
        }

        #expect(payload.entries.map(\.message) == ["scoped"])
        #expect(payload.entries.first?.processID == 812)
        #expect(executor.commands == [
            SimulatorCommand(
                executable: fixtureXcrunPath,
                arguments: ["simctl", "spawn", "IOS-LOG-TEST", "launchctl", "list"],
                outputLimitBytes: 4 * 1_024 * 1_024
            ),
            SimulatorCommand(
                executable: fixtureXcrunPath,
                arguments: [
                    "simctl", "spawn", "IOS-LOG-TEST", "log", "show", "--style", "ndjson",
                    "--last", "11s", "--info", "--debug", "--predicate", "processID == 812",
                ],
                outputLimitBytes: LogBackfillLimits.maximumAggregateRawBytes
            ),
        ])
    }

    @Test("A tail capacity equal to the request limit preserves entries before self-event and trailer")
    func reservesControlSlotsAtTailBoundary() async throws {
        let executor = ScriptedLogCommandExecutor(outcomes: [
            .result(
                SimulatorCommandResult(
                    termination: .exited(0),
                    standardOutput: "{\"eventMessage\":\"first\",\"messageType\":\"Info\"}\n{\"eventMessage\":\"second\",\"messageType\":\"Info\"}\n{\"processImagePath\":\"/usr/bin/log\",\"subsystem\":\"com.apple.log\",\"eventMessage\":\"log run noninteractively with args: 'log' 'show' --style ndjson\"}\n{\"count\":2,\"finished\":1}\n",
                    standardError: ""
                )
            )
        ])
        let request = try LogBackfillRequest(scope: .device, limit: 2, lookbackSeconds: 5)
        let policy = IOSSimulatorToolsPolicy(rawLogTailCapacity: 2)

        let payload = try await withLogRuntimeFixture { fixture in
            let provider = fixture.provider(commandExecutor: executor, policy: policy)
            return try await fixture.read(request, from: provider)
        }

        #expect(payload.entries.map(\.message) == ["first", "second"])
        #expect(payload.truncated == false)
        #expect(payload.droppedLineCount == 0)
        #expect(payload.diagnostics.isEmpty)
    }

    @Test("An application without a PID never broadens its logs to device scope")
    func rejectsMissingApplicationProcessWithoutLogCommand() async throws {
        let executor = ScriptedLogCommandExecutor(outcomes: [
            .result(
                SimulatorCommandResult(
                    termination: .exited(0),
                    standardOutput: "123\t0\tUIKitApplication:com.example.Other[abcd]\n",
                    standardError: ""
                )
            )
        ])
        let request = try LogBackfillRequest(
            scope: .application,
            applicationID: "com.example.Missing"
        )

        try await withLogRuntimeFixture { fixture in
            let provider = fixture.provider(commandExecutor: executor)
            do {
                _ = try await fixture.read(request, from: provider)
                Issue.record("Expected application_not_running")
            } catch let error as TrailError {
                #expect(error.code == .applicationNotRunning)
                #expect(error.retryable)
                #expect(error.message == "The requested application is not running in the iOS Simulator.")
                #expect(
                    error.details.contains(
                        .init(key: "applicationId", value: "com.example.Missing")
                    )
                )
            }
        }

        #expect(executor.commands.count == 1)
    }

    @Test("A failed native log command never returns its partial stdout or stderr")
    func rejectsNonzeroLogCommandWithSanitizedError() async throws {
        let executor = ScriptedLogCommandExecutor(outcomes: [
            .result(
                SimulatorCommandResult(
                    termination: .exited(1),
                    standardOutput: "{\"eventMessage\":\"must not escape\"}\n",
                    standardError: "private simulator failure /Users/example"
                )
            )
        ])
        let request = try LogBackfillRequest(scope: .device)

        try await withLogRuntimeFixture { fixture in
            let provider = fixture.provider(commandExecutor: executor)
            do {
                _ = try await fixture.read(request, from: provider)
                Issue.record("Expected a sanitized native failure")
            } catch let error as TrailError {
                #expect(error.code == .hostTransportUnavailable)
                #expect(error.retryable)
                #expect(error.message == "Could not read logs from the iOS Simulator.")
                #expect(!error.message.contains("private simulator failure"))
                #expect(!error.details.contains(.init(key: "stderr", value: "private simulator failure /Users/example")))
            }
        }
    }

    @Test("Timeout remains typed while the executor failure remains private")
    func preservesTimeoutCodeWithSanitizedError() async throws {
        let executor = ScriptedLogCommandExecutor(outcomes: [
            .failure(
                TrailError(
                    code: .timeout,
                    message: "subprocess secret failure /Users/example",
                    details: [.init(key: "stderr", value: "private")]
                )
            )
        ])
        let request = try LogBackfillRequest(scope: .device)

        try await withLogRuntimeFixture { fixture in
            let provider = fixture.provider(commandExecutor: executor)
            do {
                _ = try await fixture.read(request, from: provider)
                Issue.record("Expected timeout")
            } catch let error as TrailError {
                #expect(error.code == .timeout)
                #expect(error.retryable)
                #expect(error.message == "Reading iOS Simulator logs exceeded its deadline.")
                #expect(!error.message.contains("secret"))
                #expect(error.details == [.init(key: "deviceId", value: fixtureDeviceID)])
            }
        }
    }

    @Test("Cancellation interrupts the finite native read")
    func propagatesCancellation() async throws {
        let executor = ScriptedLogCommandExecutor(outcomes: [.suspendUntilCancelled])
        let fixture = try LogRuntimeFixture()
        let request = try LogBackfillRequest(scope: .device)
        let provider = fixture.provider(commandExecutor: executor)
        try await closingOnExit({ _ = await fixture.runtime.shutdown() }) {
            let task = Task {
                try await fixture.read(request, from: provider)
            }

            try await Task.sleep(nanoseconds: 10_000_000)
            task.cancel()
            do {
                _ = try await task.value
                Issue.record("Expected cancellation")
            } catch is CancellationError {
                // Expected: neither a timeout nor a host failure should replace cancellation.
            }
        }
    }

    @Test("The native policy has the bounded production defaults")
    func usesBoundedProductionDefaults() {
        let policy = IOSSimulatorToolsPolicy()
        #expect(policy.launchctlTimeoutNanoseconds == 5_000_000_000)
        #expect(policy.logBackfillTimeoutNanoseconds == 10_000_000_000)
        #expect(policy.standardErrorLimitBytes == 64 * 1_024)
        #expect(policy.maxLogLineBytes == 256 * 1_024)
        #expect(policy.rawLogTailCapacity == 1_000)
        #expect(policy.rawLogTailCapacity <= IOSSimulatorToolsPolicy.maximumRawLogTailCapacity)
        #expect(policy.hooksCommandTimeoutNanoseconds == 8_000_000_000)
    }

    @Test("Log follow uses one native forward stream and reports parsed and dropped events")
    func followsDeviceLogsAndClosesSource() async throws {
        let follower = ScriptedLogFollower(events: [
            .line("{\"messageType\":\"Info\",\"eventMessage\":\"live\",\"subsystem\":\"com.example.app\"}"),
            .line("{not-json}"),
            .dropped(count: 3, reason: .bufferOverflow),
        ])
        let fixture = try LogRuntimeFixture()
        let provider = fixture.provider(
            commandExecutor: ScriptedLogCommandExecutor(outcomes: []),
            logFollower: follower
        )
        var received: [LogFollowProviderEvent] = []
        try await closingOnExit({ _ = await fixture.runtime.shutdown() }) {
            try await fixture.runtime.withSessionHandle(
                deviceID: fixture.deviceID,
                owner: fixture.owner
            ) { handle in
                let subscription = try await provider.followLogs(
                    try LogFollowRequest(scope: .device),
                    for: ToolSessionContext(access: handle.access)
                )
                try await closingOnExit({ await subscription.close() }) {
                    for try await event in subscription.events { received.append(event) }
                }
            }

            #expect(received.count == 3)
            if case let .entry(entry) = received[0] {
                #expect(entry.message == "live")
            } else {
                Issue.record("Expected parsed log entry")
            }
            #expect(received[1] == .dropped(try LogFollowDrop(count: 1, reason: .malformedSourceLine)))
            #expect(received[2] == .dropped(try LogFollowDrop(count: 3, reason: .bufferOverflow)))
            #expect(follower.commands == [SimulatorCommand(
                executable: fixtureXcrunPath,
                arguments: ["simctl", "spawn", "IOS-LOG-TEST", "log", "stream", "--style", "ndjson", "--level", "info"],
                outputLimitBytes: LogBackfillLimits.maximumAggregateRawBytes
            )])
            #expect(follower.closeCount == 1)
        }
    }

    @Test("Application log follow follows the app's executable, so a relaunched app stays followed")
    func followsApplicationLogsWithProcessPredicate() async throws {
        // The app bundle `simctl get_app_container … app` answers, with its Info.plist.
        let bundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("log-follow-\(UUID().uuidString)/Sample \"Q\".app", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bundle.deletingLastPathComponent()) }
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Sample"], format: .xml, options: 0)
            .write(to: bundle.appendingPathComponent("Info.plist"))
        let executor = ScriptedLogCommandExecutor(outcomes: [
            .result(SimulatorCommandResult(
                termination: .exited(0),
                standardOutput: "441\t0\tUIKitApplication:com.example.Sample[abcd][rb-legacy]\n",
                standardError: ""
            )),
            .result(SimulatorCommandResult(termination: .exited(0), standardOutput: bundle.path + "\n", standardError: "")),
        ])
        let follower = ScriptedLogFollower(events: [
            .line("{\"messageType\":\"Info\",\"eventMessage\":\"empty subsystem\",\"subsystem\":\"\",\"processID\":441}"),
            .line("{\"messageType\":\"Debug\",\"eventMessage\":\"Apple subsystem\",\"subsystem\":\"com.apple.network\",\"processID\":441}"),
        ])
        let fixture = try LogRuntimeFixture()
        let provider = fixture.provider(commandExecutor: executor, logFollower: follower)
        var received: [LogEntry] = []
        try await closingOnExit({ _ = await fixture.runtime.shutdown() }) {
            try await fixture.runtime.withSessionHandle(
                deviceID: fixture.deviceID,
                owner: fixture.owner
            ) { handle in
                let subscription = try await provider.followLogs(
                    try LogFollowRequest(scope: .application, applicationID: "com.example.Sample"),
                    for: ToolSessionContext(access: handle.access)
                )
                try await closingOnExit({ await subscription.close() }) {
                    for try await event in subscription.events {
                        guard case let .entry(entry) = event else {
                            Issue.record("Expected an application log entry")
                            continue
                        }
                        received.append(entry)
                    }
                }
            }

            #expect(received.map(\.message) == ["empty subsystem", "Apple subsystem"])
            #expect(received.map(\.severity) == [.info, .debug])
            #expect(received.first?.subsystem == nil)
            #expect(received.last?.subsystem == "com.apple.network")
            #expect(follower.commands.first?.arguments == [
                "simctl", "spawn", "IOS-LOG-TEST", "log", "stream", "--style", "ndjson", "--level", "info",
                "--predicate", #"process == "Sample" AND processImagePath ENDSWITH "/Sample \"Q\".app/Sample""#,
            ])
        }
    }

    @Test("Application log follow never widens to device scope when the app is not running")
    func rejectsMissingApplicationProcessWithoutOpeningGlobalFollow() async throws {
        let executor = ScriptedLogCommandExecutor(outcomes: [
            .result(SimulatorCommandResult(
                termination: .exited(0),
                standardOutput: "123\t0\tUIKitApplication:com.example.Other[abcd]\n",
                standardError: ""
            )),
        ])
        let follower = ScriptedLogFollower(events: [])

        try await withLogRuntimeFixture { fixture in
            let provider = fixture.provider(commandExecutor: executor, logFollower: follower)
            try await fixture.runtime.withSessionHandle(
                deviceID: fixture.deviceID,
                owner: fixture.owner
            ) { handle in
                do {
                    _ = try await provider.followLogs(
                        try LogFollowRequest(
                            scope: .application,
                            applicationID: "com.example.Missing"
                        ),
                        for: ToolSessionContext(access: handle.access)
                    )
                    Issue.record("Expected application_not_running")
                } catch let error as TrailError {
                    #expect(error.code == .applicationNotRunning)
                    #expect(error.retryable)
                    #expect(
                        error.details.contains(
                            .init(key: "applicationId", value: "com.example.Missing")
                        )
                    )
                }
            }
        }

        #expect(executor.commands == [SimulatorCommand(
            executable: fixtureXcrunPath,
            arguments: ["simctl", "spawn", "IOS-LOG-TEST", "launchctl", "list"],
            outputLimitBytes: 4 * 1_024 * 1_024
        )])
        #expect(follower.commands.isEmpty)
        #expect(follower.closeCount == 0)
    }

    @Test("Application PID lookup failure remains typed and never opens a global follow")
    func propagatesApplicationFollowLookupFailureWithoutOpeningGlobalFollow() async throws {
        let executor = ScriptedLogCommandExecutor(outcomes: [
            .failure(TrailError(
                code: .timeout,
                message: "private launchctl timeout",
                details: [.init(key: "stderr", value: "must not escape")]
            )),
        ])
        let follower = ScriptedLogFollower(events: [])

        try await withLogRuntimeFixture { fixture in
            let provider = fixture.provider(commandExecutor: executor, logFollower: follower)
            try await fixture.runtime.withSessionHandle(
                deviceID: fixture.deviceID,
                owner: fixture.owner
            ) { handle in
                do {
                    _ = try await provider.followLogs(
                        try LogFollowRequest(
                            scope: .application,
                            applicationID: "com.example.Sample"
                        ),
                        for: ToolSessionContext(access: handle.access)
                    )
                    Issue.record("Expected a typed PID lookup failure")
                } catch let error as TrailError {
                    #expect(error.code == .timeout)
                    #expect(error.retryable)
                    #expect(!error.message.contains("private"))
                    #expect(!error.details.contains(.init(key: "stderr", value: "must not escape")))
                }
            }
        }

        #expect(executor.commands == [SimulatorCommand(
            executable: fixtureXcrunPath,
            arguments: ["simctl", "spawn", "IOS-LOG-TEST", "launchctl", "list"],
            outputLimitBytes: 4 * 1_024 * 1_024
        )])
        #expect(follower.commands.isEmpty)
        #expect(follower.closeCount == 0)
    }

    @Test("Cancellation during application PID lookup is not swallowed or widened")
    func propagatesApplicationFollowLookupCancellationWithoutOpeningGlobalFollow() async throws {
        let startProbe = CommandStartProbe()
        let executor = ScriptedLogCommandExecutor(outcomes: [
            .suspendUntilCancelledAfterStart(startProbe),
        ])
        let follower = ScriptedLogFollower(events: [])

        try await withLogRuntimeFixture { fixture in
            let provider = fixture.provider(commandExecutor: executor, logFollower: follower)
            try await fixture.runtime.withSessionHandle(
                deviceID: fixture.deviceID,
                owner: fixture.owner
            ) { handle in
                let task = Task {
                    try await provider.followLogs(
                        try LogFollowRequest(
                            scope: .application,
                            applicationID: "com.example.Sample"
                        ),
                        for: ToolSessionContext(access: handle.access)
                    )
                }

                await startProbe.waitUntilStarted()
                task.cancel()
                do {
                    _ = try await task.value
                    Issue.record("Expected cancellation")
                } catch is CancellationError {
                    // Expected: cancellation must remain typed and no global stream may open.
                }
            }
        }

        #expect(executor.commands == [SimulatorCommand(
            executable: fixtureXcrunPath,
            arguments: ["simctl", "spawn", "IOS-LOG-TEST", "launchctl", "list"],
            outputLimitBytes: 4 * 1_024 * 1_024
        )])
        #expect(follower.commands.isEmpty)
        #expect(follower.closeCount == 0)
    }
}

private let fixtureXcrunPath = "/usr/bin/xcrun-log-tools-test"
private let fixtureDeviceID = "ios-simulator:IOS-LOG-TEST"

private func withLogRuntimeFixture<Result: Sendable>(
    _ operation: (LogRuntimeFixture) async throws -> Result
) async throws -> Result {
    let fixture = try LogRuntimeFixture()
    do {
        let result = try await operation(fixture)
        _ = await fixture.runtime.shutdown()
        return result
    } catch {
        _ = await fixture.runtime.shutdown()
        throw error
    }
}

private struct LogRuntimeFixture: Sendable {
    let deviceID: DeviceID
    let runtime: RuntimeCoordinator
    let owner: SessionOwnerRequest
    let configuration: IOSSimulatorConfiguration

    init() throws {
        deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "IOS-LOG-TEST")
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "iOS Logs Test Device",
            runtime: "test-runtime",
            observedState: .started,
            bootIdentity: "boot-ios-log-test",
            observedMonotonicNanoseconds: 1
        )
        runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-ios-log-test",
            adapters: [FakeSessionAdapter(namespace: .iOSSimulator, devices: [device])],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator()
        )
        owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "ios-simulator-log-provider-tests",
            operation: "log-backfill",
            correlationID: "ios-simulator-log-provider-tests"
        )
        configuration = IOSSimulatorConfiguration(
            dataDirectory: URL(fileURLWithPath: "/private/tmp/trail-ios-log-tools-tests"),
            xcrunPath: fixtureXcrunPath
        )
    }

    func provider(
        commandExecutor: any SimulatorCommandExecuting,
        logFollower: (any IOSSimulatorLogFollowing)? = nil,
        policy: IOSSimulatorToolsPolicy = .init()
    ) -> IOSSimulatorToolsProvider {
        if let logFollower {
            return IOSSimulatorToolsProvider(
                configuration: configuration,
                commandExecutor: commandExecutor,
                logFollower: logFollower,
                policy: policy
            )
        }
        return IOSSimulatorToolsProvider(
            configuration: configuration,
            commandExecutor: commandExecutor,
            policy: policy
        )
    }

    func read(
        _ request: LogBackfillRequest,
        from provider: IOSSimulatorToolsProvider
    ) async throws -> LogBackfillProviderPayload {
        try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
            try await provider.readLogBackfill(request, for: ToolSessionContext(access: access))
        }
    }
}

private final class ScriptedLogFollower: IOSSimulatorLogFollowing, Sendable {
    private struct State: Sendable {
        var commands: [SimulatorCommand] = []
        var closeCount = 0
    }

    private let scriptedEvents: [IOSSimulatorLogSourceEvent]
    private let state = Mutex(State())

    init(events: [IOSSimulatorLogSourceEvent]) {
        scriptedEvents = events
    }

    var commands: [SimulatorCommand] { state.withLock { $0.commands } }
    var closeCount: Int { state.withLock { $0.closeCount } }

    func open(
        _ command: SimulatorCommand,
        maximumLineBytes _: Int,
        bufferCapacity _: Int
    ) async throws -> IOSSimulatorLogLineSource {
        state.withLock { $0.commands.append(command) }
        let pair = AsyncThrowingStream<IOSSimulatorLogSourceEvent, any Error>.makeStream()
        for event in scriptedEvents { pair.continuation.yield(event) }
        pair.continuation.finish()
        return IOSSimulatorLogLineSource(
            events: pair.stream,
            close: { [weak self] in self?.state.withLock { $0.closeCount += 1 } }
        )
    }
}

private final class ScriptedLogCommandExecutor: SimulatorCommandExecuting, Sendable {
    private struct State: Sendable {
        var outcomes: [Outcome]
        var commands: [SimulatorCommand] = []
    }

    fileprivate enum Outcome: Sendable {
        case result(SimulatorCommandResult)
        case failure(TrailError)
        case suspendUntilCancelled
        case suspendUntilCancelledAfterStart(CommandStartProbe)
    }

    private let state: Mutex<State>

    init(outcomes: [Outcome]) {
        state = Mutex(State(outcomes: outcomes))
    }

    var commands: [SimulatorCommand] {
        state.withLock { $0.commands }
    }

    func run(
        _ command: SimulatorCommand,
        timeoutNanoseconds _: UInt64
    ) async throws -> SimulatorCommandResult {
        let outcome = state.withLock { state in
            state.commands.append(command)
            guard !state.outcomes.isEmpty else {
                return Outcome.failure(
                    TrailError(
                        code: .internal,
                        message: "The scripted command executor ran out of outcomes."
                    )
                )
            }
            return state.outcomes.removeFirst()
        }
        switch outcome {
        case let .result(result):
            return result
        case let .failure(error):
            throw error
        case .suspendUntilCancelled:
            try await Task.sleep(nanoseconds: 60_000_000_000)
            throw CancellationError()
        case let .suspendUntilCancelledAfterStart(startProbe):
            await startProbe.markStarted()
            try await Task.sleep(nanoseconds: 60_000_000_000)
            throw CancellationError()
        }
    }

    func start(_: SimulatorCommand) -> any SimulatorRunningCommand {
        CompletedLogRunningCommand()
    }
}

private actor CommandStartProbe {
    private var started = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func markStarted() {
        guard !started else { return }
        started = true
        let currentWaiters = waiters
        waiters.removeAll()
        for waiter in currentWaiters {
            waiter.resume()
        }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

private struct CompletedLogRunningCommand: SimulatorRunningCommand {
    func wait() async throws -> SimulatorCommandResult {
        SimulatorCommandResult(
            termination: .exited(0),
            standardOutput: "",
            standardError: ""
        )
    }

    func terminate() async -> SimulatorCommandResult? {
        try? await wait()
    }
}
