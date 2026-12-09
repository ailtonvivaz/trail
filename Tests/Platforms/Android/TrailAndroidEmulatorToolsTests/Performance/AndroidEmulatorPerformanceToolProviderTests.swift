import Testing
@testable import TrailAndroidEmulatorTools
@testable import TrailAndroidToolsShared
import TrailRuntime
import TrailTools

@Suite("Android Emulator performance Tool")
struct AndroidEmulatorPerformanceToolProviderTests {
    @Test("Explicit PID uses an in-sample /proc delta and TOTAL PSS without PID lookup")
    func samplesExplicitProcess() async throws {
        let cpuArguments = Self.cpuArguments(processID: 555)
        let memoryArguments = Self.memoryArguments(target: "555")
        let frameArguments = Self.frameArguments(applicationID: "com.example_app.release")
        try await withAndroidObservabilityFixture(domainResponses: [
            observabilityCommandKey(cpuArguments): [
                .output(Self.cpuSnapshot(process: 150, system: 1000, pid: 555)),
                .output(Self.cpuSnapshot(process: 200, system: 1100, pid: 555)),
            ],
            observabilityCommandKey(memoryArguments): [
                .output(Self.memorySnapshot()),
            ],
            observabilityCommandKey(frameArguments): [
                .output(Self.frameSnapshot()),
            ],
        ]) { fixture in
            let sample = try await fixture.provider.samplePerformance(
                PerformanceSampleRequest(
                    applicationID: "com.example_app.release",
                    processID: 555,
                ),
                for: fixture.context,
            )

            #expect(sample.selectedProcessID == 555)
            #expect(sample.applicationID == "com.example_app.release")
            #expect(sample.targetSource == .explicitProcess)
            #expect(sample.metrics.cpuPercent == 50)
            #expect(sample.metrics.residentMemoryBytes == 12_641_280)
            #expect(sample.metrics.memory?.javaHeapBytes == 1_024_000)
            #expect(sample.metrics.process?.threadCount == 18)
            #expect(sample.metrics.process?.fileDescriptorCount == 73)
            #expect(sample.metrics.diskIO?.readBytes == 4_096)
            #expect(sample.metrics.diskIO?.readBytesPerSecond == 0)
            #expect(sample.metrics.network == nil)
            #expect(sample.metrics.frames?.jankPercent == 10)
            #expect(sample.metrics.frames?.p95Milliseconds == 16)
            #expect(sample.metrics.hang == nil)
            #expect(sample.diagnostics.map(\.code).contains("android_performance_hang_unavailable"))
            #expect(sample.diagnostics.map(\.code).contains("android_performance_network_unavailable"))
            #expect(sample.note == nil)
            let commands = await fixture.executor.commands.map(\.arguments)
            #expect(!commands.contains { $0.contains("pidof") })
            #expect(commands.count(where: { $0 == cpuArguments }) == 2)
            #expect(commands.count(where: { $0 == memoryArguments }) == 1)
            #expect(commands.count(where: { $0 == frameArguments }) == 1)
        }
    }

    @Test("Application target resolves pidof and keeps unavailable metrics nil instead of zero")
    func samplesApplicationWithExplicitAbsence() async throws {
        let pidArguments = [
            "-s", AndroidObservabilityFixture.serial,
            "shell", "pidof", "com.example_app.release",
        ]
        let cpuArguments = Self.cpuArguments(processID: 777)
        let memoryArguments = Self.memoryArguments(target: "com.example_app.release")
        let frameArguments = Self.frameArguments(applicationID: "com.example_app.release")
        try await withAndroidObservabilityFixture(domainResponses: [
            observabilityCommandKey(pidArguments): [.output("777\n")],
            observabilityCommandKey(cpuArguments): [.output("malformed")],
            observabilityCommandKey(memoryArguments): [.output("No process memory available\n")],
            observabilityCommandKey(frameArguments): [.output("Total frames rendered: 0\n")],
        ]) { fixture in
            let sample = try await fixture.provider.samplePerformance(
                PerformanceSampleRequest(applicationID: "com.example_app.release"),
                for: fixture.context,
            )

            #expect(sample.selectedProcessID == 777)
            #expect(sample.targetSource == .application)
            #expect(sample.metrics.cpuPercent == nil)
            #expect(sample.metrics.residentMemoryBytes == nil)
            #expect(sample.metrics.memory == nil)
            #expect(sample.metrics.frames == nil)
            #expect(sample.diagnostics.map(\.code).contains("android_performance_memory_unavailable"))
            #expect(sample.diagnostics.map(\.code).contains("android_performance_resident_memory_unavailable"))
            #expect(sample.diagnostics.map(\.code).contains("android_performance_frames_unavailable"))
            #expect(sample.noteCode == .metricsUnavailable)
        }
    }

    @Test("A stale CPU counter is absent with a specific delta diagnostic")
    func diagnosesInvalidCPUDelta() async throws {
        let cpuArguments = Self.cpuArguments(processID: 903)
        let memoryArguments = Self.memoryArguments(target: "903")
        try await withAndroidObservabilityFixture(domainResponses: [
            observabilityCommandKey(cpuArguments): [
                .output(Self.cpuSnapshot(process: 150, system: 1_000, pid: 903)),
                .output(Self.cpuSnapshot(process: 140, system: 1_100, pid: 903)),
            ],
            observabilityCommandKey(memoryArguments): [.output("TOTAL PSS: 100\n")],
        ]) { fixture in

            let sample = try await fixture.provider.samplePerformance(
                PerformanceSampleRequest(processID: 903),
                for: fixture.context,
            )

            #expect(sample.metrics.cpuPercent == nil)
            #expect(sample.metrics.residentMemoryBytes == 102_400)
            #expect(sample.diagnostics.map(\.code).contains("android_performance_cpu_unavailable"))
        }
    }

    @Test("Missing target and stopped app are unresolved without invented zero metrics")
    func unresolvedTargets() async throws {
        try await withAndroidObservabilityFixture(domainResponses: [:]) { missingTarget in
            let empty = try await missingTarget.provider.samplePerformance(
                PerformanceSampleRequest(),
                for: missingTarget.context,
            )
            #expect(empty.targetSource == .unresolved)
            #expect(empty.selectedProcessID == nil)
            #expect(empty.metrics.cpuPercent == nil)
            #expect(empty.metrics.residentMemoryBytes == nil)
            #expect(empty.noteCode == .noApplicationSelected)
        }

        let pidArguments = [
            "-s", AndroidObservabilityFixture.serial,
            "shell", "pidof", "com.example.Stopped",
        ]
        try await withAndroidObservabilityFixture(domainResponses: [
            observabilityCommandKey(pidArguments): [.output("", exitCode: 1)],
        ]) { stopped in
            let absent = try await stopped.provider.samplePerformance(
                PerformanceSampleRequest(applicationID: "com.example.Stopped"),
                for: stopped.context,
            )
            #expect(absent.targetSource == .unresolved)
            #expect(absent.applicationID == "com.example.Stopped")
            #expect(absent.selectedProcessID == nil)
            #expect(absent.metrics.cpuPercent == nil)
            #expect(absent.metrics.residentMemoryBytes == nil)
            #expect(absent.noteCode == .applicationNotRunning)
            #expect(absent.note == "The requested application is not running.")
        }
    }

    @Test("A boot swap after native sampling prevents resolved result publication")
    func rejectsBootSwapBeforeResolvedPublication() async throws {
        let cpuArguments = Self.cpuArguments(processID: 555)
        let memoryArguments = Self.memoryArguments(target: "555")
        let changedBoot = "ffffffff-eeee-4ddd-8ccc-bbbbbbbbbbbb"
        try await withAndroidObservabilityFixture(
            domainResponses: [
                observabilityCommandKey(cpuArguments): [
                    .output(Self.cpuSnapshot(process: 150, system: 1000, pid: 555)),
                    .output(Self.cpuSnapshot(process: 200, system: 1100, pid: 555)),
                ],
                observabilityCommandKey(memoryArguments): [.output("TOTAL PSS: 12345\n")],
            ],
            observedBootIdentities: [AndroidObservabilityFixture.bootIdentity, changedBoot],
        ) { fixture in

            do {
                _ = try await fixture.provider.samplePerformance(
                    PerformanceSampleRequest(processID: 555),
                    for: fixture.context,
                )
                Issue.record("Expected device_changed before resolved sample publication")
            } catch let error as TrailError {
                #expect(error.code == .deviceChanged)
                #expect(error.retryable)
                #expect(error.details.contains(.init(key: "actualBootIdentity", value: changedBoot)))
            }
            #expect(await fixture.executor.commands.contains { $0.arguments == memoryArguments })
        }
    }

    @Test("A boot swap prevents unresolved result publication")
    func rejectsBootSwapBeforeUnresolvedPublication() async throws {
        let changedBoot = "ffffffff-eeee-4ddd-8ccc-bbbbbbbbbbbb"
        try await withAndroidObservabilityFixture(
            domainResponses: [:],
            observedBootIdentities: [AndroidObservabilityFixture.bootIdentity, changedBoot],
        ) { fixture in

            do {
                _ = try await fixture.provider.samplePerformance(
                    PerformanceSampleRequest(),
                    for: fixture.context,
                )
                Issue.record("Expected device_changed before unresolved sample publication")
            } catch let error as TrailError {
                #expect(error.code == .deviceChanged)
                #expect(error.retryable)
            }
        }
    }

    @Test("A typed CPU timeout is never degraded into an unavailable metric")
    func propagatesCPUSamplingTimeout() async throws {
        let cpuArguments = Self.cpuArguments(processID: 901)
        let memoryArguments = Self.memoryArguments(target: "901")
        try await withAndroidObservabilityFixture(domainResponses: [
            observabilityCommandKey(cpuArguments): [
                .failure(TrailError(
                    code: .timeout,
                    message: "scripted timeout",
                    retryable: true,
                )),
            ],
            observabilityCommandKey(memoryArguments): [.output("TOTAL PSS: 100\n")],
        ]) { fixture in

            do {
                _ = try await fixture.provider.samplePerformance(
                    PerformanceSampleRequest(processID: 901),
                    for: fixture.context,
                )
                Issue.record("Expected the typed CPU timeout to propagate")
            } catch let error as TrailError {
                #expect(error.code == .timeout)
                #expect(error.retryable)
            }
        }
    }

    @Test("A typed memory transport failure is never degraded into an unavailable metric")
    func propagatesMemoryTransportFailure() async throws {
        let cpuArguments = Self.cpuArguments(processID: 902)
        let memoryArguments = Self.memoryArguments(target: "902")
        try await withAndroidObservabilityFixture(domainResponses: [
            observabilityCommandKey(cpuArguments): [.output("malformed")],
            observabilityCommandKey(memoryArguments): [
                .failure(TrailError(
                    code: .hostTransportUnavailable,
                    message: "scripted transport failure",
                    retryable: true,
                )),
            ],
        ]) { fixture in

            do {
                _ = try await fixture.provider.samplePerformance(
                    PerformanceSampleRequest(processID: 902),
                    for: fixture.context,
                )
                Issue.record("Expected the typed memory transport failure to propagate")
            } catch let error as TrailError {
                #expect(error.code == .hostTransportUnavailable)
                #expect(error.retryable)
            }
        }
    }

    @Test(
        "Cancellation during the bounded CPU window propagates as CancellationError",
        .timeLimit(.minutes(1)),
    )
    func cancelsInSampleDelta() async throws {
        let cpuArguments = Self.cpuArguments(processID: 888)
        let memoryArguments = Self.memoryArguments(target: "888")
        try await withAndroidObservabilityFixture(domainResponses: [
            observabilityCommandKey(cpuArguments): [
                .output(Self.cpuSnapshot(process: 10, system: 100, pid: 888)),
            ],
            observabilityCommandKey(memoryArguments): [.output("TOTAL PSS: 100\n")],
        ]) { fixture in
            let task = Task {
                try await fixture.provider.samplePerformance(
                    PerformanceSampleRequest(processID: 888),
                    for: fixture.context,
                )
            }
            await fixture.executor.waitUntilCommand(cpuArguments)
            task.cancel()
            do {
                _ = try await task.value
                Issue.record("Expected performance sample cancellation")
            } catch is CancellationError {
                // Expected. The second /proc read must never be started after cancellation.
            }
            let commands = await fixture.executor.commands.map(\.arguments)
            #expect(commands.count(where: { $0 == cpuArguments }) == 1)
        }
    }

    private static func cpuArguments(processID: Int) -> [String] {
        [
            "-s", AndroidObservabilityFixture.serial,
            "shell",
            "cat /proc/\(processID)/stat; echo '@@@'; cat /proc/stat; echo '@@@'; cat /proc/\(processID)/status 2>/dev/null; echo '@@@'; ls /proc/\(processID)/fd 2>/dev/null | wc -l; echo '@@@'; cat /proc/\(processID)/io 2>/dev/null; true",
        ]
    }

    private static func memoryArguments(target: String) -> [String] {
        [
            "-s", AndroidObservabilityFixture.serial,
            "shell", "dumpsys", "meminfo", target,
        ]
    }

    private static func frameArguments(applicationID: String) -> [String] {
        [
            "-s", AndroidObservabilityFixture.serial,
            "shell", "dumpsys", "gfxinfo", applicationID, "framestats",
        ]
    }

    private static func cpuSnapshot(process: UInt64, system: UInt64, pid: Int) -> String {
        """
        \(pid) (app) S 1 1 1 0 -1 0 0 0 0 0 \(process) 0
        @@@
        cpu  \(system) 0 0 0 0 0 0 0 0 0
        @@@
        Name:\tapp
        Threads:\t18
        @@@
        73
        @@@
        read_bytes: 4096
        write_bytes: 8192

        """
    }

    private static func memorySnapshot() -> String {
        """
        Java Heap:      1000
        Native Heap:    2000
        Code:            300
        Stack:           100
        Graphics:        400
        System:          500
        TOTAL PSS:      12345
        """
    }

    private static func frameSnapshot() -> String {
        """
        Total frames rendered: 120
        Janky frames: 12 (10.00%)
        50th percentile: 8ms
        90th percentile: 12ms
        95th percentile: 16ms
        99th percentile: 24ms
        """
    }
}
