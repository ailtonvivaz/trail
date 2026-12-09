import Foundation
import Synchronization
import Testing
import TrailIOSSimulator
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
@testable import TrailIOSSimulatorTools

@Suite("iOS Simulator performance Tool")
struct IOSSimulatorPerformanceToolProviderTests {
    @Test("Explicit PID wins without native target lookup")
    func explicitProcessPrecedence() async throws {
        let fixture = try await PerformanceFixture(commandOutcomes: [])
        try await closingOnExit({ await fixture.close() }) {
            let sample = try await fixture.sample(
                try PerformanceSampleRequest(applicationID: "com.example.App", processID: 777)
            )

            #expect(sample.selectedProcessID == 777)
            #expect(sample.applicationID == "com.example.App")
            #expect(sample.targetSource == .explicitProcess)
            #expect(sample.metrics.cpuPercent == 12.5)
            #expect(sample.metrics.residentMemoryBytes == 8_388_608)
            #expect(sample.metrics.memory?.physicalFootprintBytes == 7_340_032)
            #expect(sample.metrics.memory?.peakPhysicalFootprintBytes == 9_437_184)
            #expect(sample.metrics.memory?.virtualMemoryBytes == 67_108_864)
            #expect(sample.metrics.memory?.wiredMemoryBytes == 1_048_576)
            #expect(sample.metrics.process?.threadCount == 12)
            #expect(sample.metrics.process?.runningThreadCount == 2)
            #expect(sample.metrics.process?.fileDescriptorCount == 48)
            #expect(sample.metrics.diskIO?.readBytes == 4_096)
            #expect(sample.metrics.diskIO?.writtenBytesPerSecond == 512)
            #expect(sample.metrics.network?.openSocketCount == 5)
            #expect(sample.metrics.network?.establishedConnectionCount == 3)
            #expect(sample.metrics.frames == nil)
            #expect(sample.metrics.hang == nil)
            #expect(sample.diagnostics.map(\.code).contains("ios_performance_frames_unavailable"))
            #expect(sample.diagnostics.map(\.code).contains("ios_performance_hang_unavailable"))
            #expect(sample.diagnostics.map(\.code).contains("ios_performance_network_throughput_unavailable"))
            #expect(fixture.executor.commands.isEmpty)
            #expect(fixture.sampler.processIDs == [777])
        }
    }

    @Test("Bundle target resolves through launchctl before sampling")
    func applicationResolution() async throws {
        let fixture = try await PerformanceFixture(commandOutcomes: [
            SimulatorCommandResult(
                termination: .exited(0),
                standardOutput: "611\t0\tUIKitApplication:com.example.App[abcd][rb-legacy]\n",
                standardError: ""
            ),
        ])
        try await closingOnExit({ await fixture.close() }) {
            let sample = try await fixture.sample(
                try PerformanceSampleRequest(applicationID: "com.example.App")
            )

            #expect(sample.selectedProcessID == 611)
            #expect(sample.targetSource == .application)
            #expect(fixture.executor.commands.first?.arguments == [
                "simctl", "spawn", "PERF-TEST", "launchctl", "list",
            ])
            #expect(fixture.sampler.processIDs == [611])
        }
    }

    @Test("Application lookup transport failure is not degraded into a stopped app sample")
    func propagatesApplicationLookupFailure() async throws {
        let fixture = try await PerformanceFixture(commandOutcomes: [
            SimulatorCommandResult(
                termination: .exited(1),
                standardOutput: "",
                standardError: "launchctl unavailable"
            ),
        ])
        try await closingOnExit({ await fixture.close() }) {
            do {
                _ = try await fixture.sample(
                    try PerformanceSampleRequest(applicationID: "com.example.App")
                )
                Issue.record("Expected the native application lookup failure")
            } catch let error as TrailError {
                #expect(error.code == .hostTransportUnavailable)
                #expect(error.retryable)
            }
        }
    }

    @Test("Foreground fallback replays FrontBoard history and ignores non-app processes")
    func foregroundResolution() async throws {
        let history = """
        [com.apple.FrontBoard:Process] [app<com.example.Old>:40] Setting process visibility to: Foreground
        [com.apple.FrontBoard:Process] [app<com.apple.chrono.WidgetRenderer-Default>:50] Setting process visibility to: Foreground
        [com.apple.FrontBoard:Process] [app<com.example.New>:60] Setting process visibility to: Foreground
        [com.apple.FrontBoard:Process] [app<com.example.Old>:40] Setting process visibility to: Background
        """
        let fixture = try await PerformanceFixture(commandOutcomes: [
            SimulatorCommandResult(
                termination: .exited(0),
                standardOutput: history,
                standardError: ""
            ),
        ])
        try await closingOnExit({ await fixture.close() }) {
            let sample = try await fixture.sample(try PerformanceSampleRequest())

            #expect(sample.selectedProcessID == 60)
            #expect(sample.applicationID == "com.example.New")
            #expect(sample.targetSource == .foreground)
            #expect(fixture.executor.commands.first?.arguments.contains("10m") == true)
        }
    }

    @Test("Foreground lookup transport failure is not degraded into absent metrics")
    func propagatesForegroundLookupFailure() async throws {
        let fixture = try await PerformanceFixture(commandOutcomes: [
            SimulatorCommandResult(
                termination: .exited(1),
                standardOutput: "",
                standardError: "FrontBoard unavailable"
            ),
        ])
        try await closingOnExit({ await fixture.close() }) {
            do {
                _ = try await fixture.sample(try PerformanceSampleRequest())
                Issue.record("Expected the native foreground lookup failure")
            } catch let error as TrailError {
                #expect(error.code == .hostTransportUnavailable)
                #expect(error.retryable)
            }
        }
    }

    @Test("Missing target and a vanished process keep metrics absent instead of zero")
    func honestMissingMetrics() async throws {
        let noTarget = try await PerformanceFixture(commandOutcomes: [
            SimulatorCommandResult(termination: .exited(0), standardOutput: "", standardError: ""),
        ])
        try await closingOnExit({ await noTarget.close() }) {
            let unresolved = try await noTarget.sample(try PerformanceSampleRequest())
            #expect(unresolved.targetSource == .unresolved)
            #expect(unresolved.selectedProcessID == nil)
            #expect(unresolved.metrics.cpuPercent == nil)
            #expect(unresolved.metrics.residentMemoryBytes == nil)
        }

        let vanished = try await PerformanceFixture(commandOutcomes: [], measurement: nil)
        try await closingOnExit({ await vanished.close() }) {
            let missing = try await vanished.sample(try PerformanceSampleRequest(processID: 99))
            #expect(missing.selectedProcessID == 99)
            #expect(missing.metrics.cpuPercent == nil)
            #expect(missing.noteCode == .processUnavailable)
        }
    }

    @Test("libproc byte rates require a monotonic counter and elapsed interval")
    func computesLibprocByteRates() {
        #expect(LibprocIOSProcessSampler.byteRate(
            from: 1_000,
            to: 1_500,
            elapsedNanoseconds: 250_000_000
        ) == 2_000)
        #expect(LibprocIOSProcessSampler.byteRate(
            from: 1_500,
            to: 1_000,
            elapsedNanoseconds: 250_000_000
        ) == nil)
        #expect(LibprocIOSProcessSampler.byteRate(
            from: nil,
            to: 1_000,
            elapsedNanoseconds: 250_000_000
        ) == nil)
    }

    @Test(
        "Provider copies serialize one delta window for the same Session target",
        .timeLimit(.minutes(1))
    )
    func serializesConcurrentSamples() async throws {
        let controlled = ControlledPerformanceSampler(
            measurement: IOSProcessMeasurement(
                cpuPercent: 1,
                residentMemoryBytes: 1_024
            )
        )
        let fixture = try await PerformanceFixture(
            commandOutcomes: [],
            processSampler: controlled
        )
        try await closingOnExit({ await fixture.close() }) {
            let request = try PerformanceSampleRequest(processID: 777)

            let first = Task { try await fixture.sample(request) }
            await controlled.waitUntilStarted(count: 1)
            let second = Task { try await fixture.sample(request) }

            await controlled.releaseNext()
            #expect(try await first.value.metrics.cpuPercent == 1)
            await controlled.waitUntilStarted(count: 2)
            #expect(await controlled.maximumConcurrentCount == 1)

            await controlled.releaseNext()
            #expect(try await second.value.metrics.cpuPercent == 1)
            #expect(await controlled.maximumConcurrentCount == 1)
        }
    }
}

private final class PerformanceExecutor: SimulatorCommandExecuting, Sendable {
    private struct State: Sendable {
        var outcomes: [SimulatorCommandResult]
        var commands: [SimulatorCommand] = []
    }
    private let state: Mutex<State>

    init(outcomes: [SimulatorCommandResult]) {
        state = Mutex(State(outcomes: outcomes))
    }

    var commands: [SimulatorCommand] { state.withLock { $0.commands } }

    func run(
        _ command: SimulatorCommand,
        timeoutNanoseconds _: UInt64
    ) async throws -> SimulatorCommandResult {
        try state.withLock { state in
            state.commands.append(command)
            guard !state.outcomes.isEmpty else {
                throw TrailError(code: .internal, message: "No scripted performance outcome.")
            }
            return state.outcomes.removeFirst()
        }
    }

    func start(_: SimulatorCommand) -> any SimulatorRunningCommand {
        PerformanceRunningCommand()
    }
}

private struct PerformanceRunningCommand: SimulatorRunningCommand {
    func wait() async throws -> SimulatorCommandResult {
        SimulatorCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
    }
    func terminate() async -> SimulatorCommandResult? { try? await wait() }
}

private final class PerformanceSampler: IOSProcessSampling, Sendable {
    private let measurement: IOSProcessMeasurement?
    private let recorded = Mutex<[Int]>([])

    init(measurement: IOSProcessMeasurement?) { self.measurement = measurement }
    var processIDs: [Int] { recorded.withLock { $0 } }

    func sample(processID: Int) async -> IOSProcessMeasurement? {
        recorded.withLock { $0.append(processID) }
        return measurement
    }
}

private actor ControlledPerformanceSampler: IOSProcessSampling {
    private struct StartWaiter {
        let count: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private let measurement: IOSProcessMeasurement
    private var startWaiters: [StartWaiter] = []
    private var releaseContinuations: [CheckedContinuation<Void, Never>] = []
    private var currentCount = 0
    private(set) var startedCount = 0
    private(set) var maximumConcurrentCount = 0

    init(measurement: IOSProcessMeasurement) {
        self.measurement = measurement
    }

    func sample(processID _: Int) async throws -> IOSProcessMeasurement? {
        startedCount += 1
        currentCount += 1
        maximumConcurrentCount = max(maximumConcurrentCount, currentCount)
        resumeSatisfiedStartWaiters()

        await withCheckedContinuation { continuation in
            releaseContinuations.append(continuation)
        }
        defer { currentCount -= 1 }
        try Task.checkCancellation()
        return measurement
    }

    func waitUntilStarted(count: Int) async {
        guard startedCount < count else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(StartWaiter(count: count, continuation: continuation))
        }
    }

    func releaseNext() {
        guard !releaseContinuations.isEmpty else {
            Issue.record("No iOS performance sample was waiting for release")
            return
        }
        releaseContinuations.removeFirst().resume()
    }

    private func resumeSatisfiedStartWaiters() {
        var pending: [StartWaiter] = []
        for waiter in startWaiters {
            if startedCount >= waiter.count {
                waiter.continuation.resume()
            } else {
                pending.append(waiter)
            }
        }
        startWaiters = pending
    }
}

private struct UnusedLogFollower: IOSSimulatorLogFollowing {
    func open(
        _: SimulatorCommand,
        maximumLineBytes _: Int,
        bufferCapacity _: Int
    ) async throws -> IOSSimulatorLogLineSource {
        let pair = AsyncThrowingStream<IOSSimulatorLogSourceEvent, any Error>.makeStream()
        pair.continuation.finish()
        return IOSSimulatorLogLineSource(events: pair.stream, close: {})
    }
}

private struct PerformanceFixture {
    let runtime: RuntimeCoordinator
    let handle: SessionHandle
    let provider: IOSSimulatorToolsProvider
    let executor: PerformanceExecutor
    let sampler: PerformanceSampler

    init(
        commandOutcomes: [SimulatorCommandResult],
        processSampler: (any IOSProcessSampling)? = nil,
        measurement: IOSProcessMeasurement? = IOSProcessMeasurement(
            cpuPercent: 12.5,
            residentMemoryBytes: 8_388_608,
            physicalFootprintBytes: 7_340_032,
            peakPhysicalFootprintBytes: 9_437_184,
            virtualMemoryBytes: 67_108_864,
            wiredMemoryBytes: 1_048_576,
            threadCount: 12,
            runningThreadCount: 2,
            fileDescriptorCount: 48,
            diskReadBytes: 4_096,
            diskWrittenBytes: 8_192,
            diskReadBytesPerSecond: 256,
            diskWrittenBytesPerSecond: 512,
            openSocketCount: 5,
            establishedConnectionCount: 3
        )
    ) async throws {
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "PERF-TEST")
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "Performance Test",
            runtime: "iOS",
            observedState: .started,
            bootIdentity: "perf-boot",
            observedMonotonicNanoseconds: 1
        )
        let runtime = try RuntimeCoordinator(
            daemonBootID: "perf-daemon",
            adapters: [FakeSessionAdapter(namespace: .iOSSimulator, devices: [device])],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator()
        )
        let executor = PerformanceExecutor(outcomes: commandOutcomes)
        let sampler = PerformanceSampler(measurement: measurement)
        let provider = IOSSimulatorToolsProvider(
            configuration: IOSSimulatorConfiguration(
                dataDirectory: URL(fileURLWithPath: "/private/tmp/trail-performance-tests"),
                xcrunPath: "/usr/bin/xcrun-performance-test"
            ),
            commandExecutor: executor,
            logFollower: UnusedLogFollower(),
            processSampler: processSampler ?? sampler
        )
        let handle = try await runtime.openSession(
            deviceID: deviceID,
            owner: try SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "performance-tests",
                operation: "performance.sample",
                correlationID: UUID().uuidString
            )
        )
        self.runtime = runtime
        self.handle = handle
        self.provider = provider
        self.executor = executor
        self.sampler = sampler
    }

    func sample(_ request: PerformanceSampleRequest) async throws -> TrailTools.PerformanceSample {
        try await provider.samplePerformance(
            request,
            for: ToolSessionContext(access: handle.access)
        )
    }

    func close() async {
        await handle.close()
        _ = await runtime.shutdown()
    }
}
