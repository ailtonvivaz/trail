import Foundation
import Synchronization
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

// MARK: - Fakes

private final class FakeSetupProcess: SetupProcessHandle, @unchecked Sendable {
    enum Ending {
        /// Exits by itself after its scripted output.
        case exits(Int32)
        /// Runs until it receives this signal.
        case diesOnSignal(Int32)
    }

    private struct State {
        var signals: [Int32] = []
        var exit: SetupProcessExit?
        var waiters: [CheckedContinuation<SetupProcessExit, Never>] = []
    }

    let output: AsyncStream<SetupProcessChunk>
    private let continuation: AsyncStream<SetupProcessChunk>.Continuation
    private let ending: Ending
    private let state = Mutex(State())

    init(chunks: [SetupProcessChunk], ending: Ending) {
        let (stream, continuation) = AsyncStream<SetupProcessChunk>.makeStream(bufferingPolicy: .unbounded)
        output = stream
        self.continuation = continuation
        self.ending = ending
        for chunk in chunks { continuation.yield(chunk) }
        if case let .exits(code) = ending { finish(.exited(code)) }
    }

    /// Signals received while alive, like the real handle (it ignores them after the exit).
    var signals: [Int32] { state.withLock { $0.signals } }

    func signalGroup(_ signal: Int32) {
        let dies = state.withLock { state -> Bool in
            guard state.exit == nil else { return false }
            state.signals.append(signal)
            if case let .diesOnSignal(target) = ending { return target == signal }
            return false
        }
        if dies { finish(.signaled(signal)) }
    }

    func waitForExit() async -> SetupProcessExit {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> SetupProcessExit? in
                if let exit = state.exit { return exit }
                state.waiters.append(continuation)
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    private func finish(_ exit: SetupProcessExit) {
        let waiters = state.withLock { state -> [CheckedContinuation<SetupProcessExit, Never>] in
            state.exit = exit
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume(returning: exit) }
        continuation.finish()
    }
}

private final class FakeSetupLauncher: SetupProcessLaunching, @unchecked Sendable {
    private struct State {
        var specs: [SetupProcessSpec] = []
        var processes: [FakeSetupProcess] = []
    }

    private let chunks: [SetupProcessChunk]
    private let ending: FakeSetupProcess.Ending
    private let failure: SetupProcessLaunchError?
    private let state = Mutex(State())

    init(
        chunks: [SetupProcessChunk] = [],
        ending: FakeSetupProcess.Ending,
        failure: SetupProcessLaunchError? = nil
    ) {
        self.chunks = chunks
        self.ending = ending
        self.failure = failure
    }

    var specs: [SetupProcessSpec] { state.withLock { $0.specs } }
    var processes: [FakeSetupProcess] { state.withLock { $0.processes } }

    func launch(_ spec: SetupProcessSpec) throws -> any SetupProcessHandle {
        if let failure { throw failure }
        let process = FakeSetupProcess(chunks: chunks, ending: ending)
        state.withLock {
            $0.specs.append(spec)
            $0.processes.append(process)
        }
        return process
    }
}

private final class FakeToolRunner: XcodeToolRunning, @unchecked Sendable {
    private let invocationsState = Mutex<[XcodeToolInvocation]>([])
    private let handler: @Sendable (XcodeToolInvocation) -> XcodeToolOutput

    init(handler: @escaping @Sendable (XcodeToolInvocation) -> XcodeToolOutput) {
        self.handler = handler
    }

    var invocations: [XcodeToolInvocation] { invocationsState.withLock { $0 } }

    func run(_ invocation: XcodeToolInvocation, timeoutSeconds: Double) async throws -> XcodeToolOutput {
        invocationsState.withLock { $0.append(invocation) }
        return handler(invocation)
    }
}

private struct EmptyFetcher: SimulatorIndexFetching {
    func fetch() async throws -> Data { Data() }
}

private struct PlentyOfDisk: HostDiskSpaceReading {
    func read() -> HostDiskSpace? { HostDiskSpace(freeBytes: 100_000_000_000, volume: "/") }
}

private final class ProgressLog: Sendable {
    private let state = Mutex<[PlatformSetupProgress]>([])
    func record(_ progress: PlatformSetupProgress) { state.withLock { $0.append(progress) } }
    var all: [PlatformSetupProgress] { state.withLock { $0 } }
}

private func chunk(_ text: String, _ stream: SetupProcessChunk.Stream = .standardOutput) -> SetupProcessChunk {
    SetupProcessChunk(stream: stream, data: Data(text.utf8))
}

private func waitUntil(timeout: Double = 2, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

// MARK: - Tests

@Suite("iOS platform setup run", .timeLimit(.minutes(1)))
struct IOSPlatformSetupRunTests {
    private static let toolchain = IOSSimulatorToolchain(
        developerDirectory: "/Applications/Xcode.app/Contents/Developer",
        xcodeVersion: "27.2",
        xcodeBuildVersion: "27B48",
        version: IOSSimulatorVersion(major: 27, minor: 2),
        simulatorKitPath: "/Applications/Xcode.app/Contents/SharedFrameworks/SimulatorKit.framework/SimulatorKit",
        selection: .xcodeSelect
    )

    private static let fastCancellation = SetupCancellationTimings(
        interruptToTerminate: .milliseconds(30),
        terminateToKill: .milliseconds(30)
    )

    private func provider(
        launcher: FakeSetupLauncher = FakeSetupLauncher(ending: .exits(0)),
        runner: FakeToolRunner = FakeToolRunner { _ in
            XcodeToolOutput(exitCode: 1, standardOutput: "", standardError: "no fake")
        },
        toolchain: IOSPlatformSetupProvider.ToolchainResolution = .success(IOSPlatformSetupRunTests.toolchain)
    ) -> IOSPlatformSetupProvider {
        let cache = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-setup-run-\(UUID().uuidString)")
            .appendingPathComponent("simulator-index.plist")
        return IOSPlatformSetupProvider(
            toolchain: { toolchain },
            index: SimulatorDownloadIndex(cacheFile: cache, fetcher: EmptyFetcher()),
            runner: runner,
            disk: PlentyOfDisk(),
            deviceSetChanges: { AsyncStream { $0.finish() } },
            launcher: launcher,
            cancellation: Self.fastCancellation
        )
    }

    private func failure(_ operation: () async throws -> Void) async -> PlatformSetupRunError? {
        do {
            try await operation()
            return nil
        } catch let error as PlatformSetupRunError {
            return error
        } catch {
            Issue.record("Unexpected error: \(error)")
            return nil
        }
    }

    // MARK: Download

    @Test("Download spawns xcodebuild with the build, DEVELOPER_DIR and a stable locale, and maps its progress")
    func downloadSucceeds() async throws {
        let launcher = FakeSetupLauncher(
            chunks: [
                chunk("Finding content...\n"),
                chunk("Downloading iOS 27.2 Simulator (24B114) (arm64): 12.3% (1.02 GB of 8.32 GB)\r"),
                chunk("Downloading iOS 27.2 Simulator (24B114) (arm64): 50.0% (4.16 GB of 8.32 GB)\r"),
                chunk("Downloading iOS 27.2 Simulator (24B114) (arm64): 99.0% (8.2"),
                chunk("4 GB of 8.32 GB)\r\n"),
            ],
            ending: .exits(0)
        )
        let log = ProgressLog()
        try await provider(launcher: launcher).run(
            .download,
            input: PlatformSetupRunInput(build: "24B114"),
            progress: { log.record($0) }
        )

        let spec = try #require(launcher.specs.first)
        #expect(spec.executable == "xcodebuild")
        #expect(spec.arguments == [
            "-downloadPlatform", "iOS", "-architectureVariant", "arm64", "-buildVersion", "24B114",
        ])
        #expect(spec.environment["DEVELOPER_DIR"] == "/Applications/Xcode.app/Contents/Developer")
        #expect(spec.environment["LANG"] == "en_US.UTF-8")
        #expect(spec.environment["LC_ALL"] == "en_US.UTF-8")

        let phases = log.all.map(\.phase)
        #expect(phases.first == .preparing)
        let downloading = log.all.filter { $0.phase == .downloading }
        #expect(downloading.count == 3)
        #expect(downloading.first?.bytesDone == 1_020_000_000)
        #expect(downloading.first?.bytesTotal == 8_320_000_000)
        #expect(downloading.last?.bytesDone == 8_240_000_000)
    }

    @Test("Without a build the buildVersion flag is omitted")
    func downloadWithoutBuild() async throws {
        let launcher = FakeSetupLauncher(ending: .exits(0))
        try await provider(launcher: launcher).run(.download, input: PlatformSetupRunInput(), progress: { _ in })
        #expect(launcher.specs.first?.arguments == ["-downloadPlatform", "iOS", "-architectureVariant", "arm64"])
    }

    @Test("A duplicate of an installed runtime is success even when xcodebuild exits non-zero")
    func alreadyInstalled() async throws {
        let launcher = FakeSetupLauncher(
            chunks: [chunk("error: Duplicate of 24B114\n", .standardError)],
            ending: .exits(1)
        )
        let error = await failure {
            try await provider(launcher: launcher).run(.download, input: PlatformSetupRunInput(), progress: { _ in })
        }
        #expect(error == nil)
    }

    @Test("A non-zero exit is classified from the output tail")
    func downloadFailureClassified() async {
        let launcher = FakeSetupLauncher(
            chunks: [chunk("The Internet connection appears to be offline.\n", .standardError)],
            ending: .exits(70)
        )
        let error = await failure {
            try await provider(launcher: launcher).run(.download, input: PlatformSetupRunInput(), progress: { _ in })
        }
        #expect(error?.failureClass == .network)
        #expect(error?.detail.contains("offline") == true)
    }

    @Test("An unknown failure stays unknown; a launch failure is a tool failure")
    func unknownAndLaunchFailures() async {
        let unknown = await failure {
            try await provider(launcher: FakeSetupLauncher(chunks: [chunk("boom\n", .standardError)], ending: .exits(1)))
                .run(.download, input: PlatformSetupRunInput(), progress: { _ in })
        }
        #expect(unknown?.failureClass == .unknown)

        let launchFailure = FakeSetupLauncher(
            ending: .exits(0),
            failure: SetupProcessLaunchError(executable: "xcodebuild", errnoValue: 2)
        )
        let tool = await failure {
            try await provider(launcher: launchFailure)
                .run(.download, input: PlatformSetupRunInput(), progress: { _ in })
        }
        #expect(tool?.failureClass == .tool)
    }

    @Test("Without a toolchain the download fails as tool, spawning nothing")
    func noToolchain() async {
        let launcher = FakeSetupLauncher(ending: .exits(0))
        let error = await failure {
            try await provider(launcher: launcher, toolchain: .failure(.developerDirectoryUnavailable))
                .run(.download, input: PlatformSetupRunInput(), progress: { _ in })
        }
        #expect(error?.failureClass == .tool)
        #expect(launcher.specs.isEmpty)
    }

    @Test("The install step is a no-op")
    func installIsNoOp() async throws {
        let launcher = FakeSetupLauncher(ending: .exits(0))
        try await provider(launcher: launcher).run(.install, input: PlatformSetupRunInput(), progress: { _ in })
        #expect(launcher.specs.isEmpty)
    }

    // MARK: Cancellation

    @Test("Cancelling sends SIGINT, then SIGTERM, then SIGKILL, until the process dies")
    func cancellationEscalates() async throws {
        let launcher = FakeSetupLauncher(ending: .diesOnSignal(SIGKILL))
        let subject = provider(launcher: launcher)
        let task = Task {
            try await subject.run(.download, input: PlatformSetupRunInput(), progress: { _ in })
        }
        #expect(await waitUntil { launcher.processes.count == 1 })
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(launcher.processes.first?.signals == [SIGINT, SIGTERM, SIGKILL])
    }

    @Test("A process that stops on SIGINT is not signalled again")
    func cancellationStopsAtInterrupt() async throws {
        let launcher = FakeSetupLauncher(ending: .diesOnSignal(SIGINT))
        let subject = provider(launcher: launcher)
        let task = Task {
            try await subject.run(.download, input: PlatformSetupRunInput(), progress: { _ in })
        }
        #expect(await waitUntil { launcher.processes.count == 1 })
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(launcher.processes.first?.signals == [SIGINT])
    }

    // MARK: Create device

    private static let createOutputs: [String: String] = [
        "simctl runtime match list -j": #"{"iphoneos27.2":{"chosenRuntimeBuild":"24B114","defaultBuild":"24B114","platform":"com.apple.platform.iphoneos","sdkVersion":"27.2"}}"#,
        "simctl runtime list -j": #"{"U1":{"build":"24B114","state":"Ready","version":"27.2","platformIdentifier":"com.apple.platform.iphonesimulator","runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-2"}}"#,
        "simctl list -j runtimes": #"{"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-2","version":"27.2","buildversion":"24B114","isAvailable":true,"supportedDeviceTypes":[{"name":"iPhone 18 Pro","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","productFamily":"iPhone"}]}]}"#,
        "simctl list -j devices": #"{"devices":{}}"#,
    ]

    private func creationRunner(createExit: Int32 = 0, createError: String = "") -> FakeToolRunner {
        FakeToolRunner { invocation in
            let key = invocation.arguments.joined(separator: " ")
            if invocation.arguments.starts(with: ["simctl", "create"]) {
                return XcodeToolOutput(exitCode: createExit, standardOutput: "UDID", standardError: createError)
            }
            guard let stdout = Self.createOutputs[key] else {
                return XcodeToolOutput(exitCode: 1, standardOutput: "", standardError: "no fake for \(key)")
            }
            return XcodeToolOutput(exitCode: 0, standardOutput: stdout, standardError: "")
        }
    }

    @Test("Create device defaults to the detected model and runtime, in the default device set")
    func createDeviceDefaults() async throws {
        let runner = creationRunner()
        var steps: [PlatformSetupProgress] = []
        let log = ProgressLog()
        try await provider(runner: runner).run(.createDevice, input: PlatformSetupRunInput(), progress: { log.record($0) })
        steps = log.all
        #expect(steps.first?.phase == .creating)

        let create = try #require(runner.invocations.first { $0.arguments.starts(with: ["simctl", "create"]) })
        #expect(create.executable == "xcrun")
        #expect(create.developerDirectory == "/Applications/Xcode.app/Contents/Developer")
        #expect(create.arguments == [
            "simctl", "create", "iPhone 18 Pro",
            "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro",
            "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
        ])
        #expect(!create.arguments.contains("--set"))
    }

    @Test("An explicit model and name override the defaults")
    func createDeviceExplicit() async throws {
        let runner = creationRunner()
        try await provider(runner: runner).run(
            .createDevice,
            input: PlatformSetupRunInput(
                deviceTypeID: "com.apple.CoreSimulator.SimDeviceType.iPhone-17",
                deviceName: "Example"
            ),
            progress: { _ in }
        )
        let create = try #require(runner.invocations.first { $0.arguments.starts(with: ["simctl", "create"]) })
        #expect(Array(create.arguments.prefix(4)) == [
            "simctl", "create", "Example", "com.apple.CoreSimulator.SimDeviceType.iPhone-17",
        ])
    }

    @Test("A model without a name is named after the model")
    func createDeviceNameFromModel() {
        #expect(
            IOSPlatformSetupProvider.defaultDeviceName(
                deviceTypeID: "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"
            ) == "iPhone 17 Pro"
        )
        #expect(
            IOSPlatformSetupProvider.createArguments(name: "A", deviceTypeID: "T", runtimeID: nil)
                == ["simctl", "create", "A", "T"]
        )
    }

    @Test("A failed simctl create is a classified failure")
    func createDeviceFails() async {
        let error = await failure {
            try await provider(runner: creationRunner(createExit: 1, createError: "No space left on device"))
                .run(.createDevice, input: PlatformSetupRunInput(), progress: { _ in })
        }
        #expect(error?.failureClass == .disk)
    }

    @Test("Lines split on carriage returns and newlines, holding a partial line")
    func lineSplitter() {
        var splitter = SetupLineSplitter()
        #expect(splitter.feed(Data("a\rb\r\n\nc".utf8)) == ["a", "b"])
        #expect(splitter.feed(Data("d\r".utf8)) == ["cd"])
        #expect(splitter.flush() == nil)
        _ = splitter.feed(Data("tail".utf8))
        #expect(splitter.flush() == "tail")
    }
}
