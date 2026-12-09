import Foundation
import Synchronization
import TrailAndroidEmulator
import TrailAndroidShared
@testable import TrailAndroidEmulatorTools
@testable import TrailAndroidToolsShared
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools

enum ObservabilityScriptedOutcome: Sendable {
    case result(AndroidCommandResult)
    case failure(TrailError)
    case cancellation

    static func output(
        _ output: String,
        standardError: String = "",
        exitCode: Int32 = 0,
    ) -> Self {
        .result(AndroidCommandResult(
            termination: .exited(exitCode),
            standardOutput: output,
            standardError: standardError,
        ))
    }
}

actor ObservabilityCommandExecutor: AndroidCommandExecuting {
    private var responses: [String: [ObservabilityScriptedOutcome]]
    private(set) var commands: [AndroidCommand] = []

    init(responses: [String: [ObservabilityScriptedOutcome]]) {
        self.responses = responses
    }

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds _: UInt64,
    ) async throws -> AndroidCommandResult {
        commands.append(command)
        let commandKey = observabilityCommandKey(command.arguments)
        guard var outcomes = responses[commandKey], !outcomes.isEmpty else {
            throw TrailError(
                code: .internal,
                message: "Unexpected Android observability test command.",
                details: [.init(key: "arguments", value: command.arguments.joined(separator: " "))],
            )
        }
        let outcome = outcomes.removeFirst()
        responses[commandKey] = outcomes
        switch outcome {
        case let .result(result): return result
        case let .failure(error): throw error
        case .cancellation: throw CancellationError()
        }
    }

    /// Waits until `arguments` has been run `count` times: a signal that a read happened, where a
    /// sleep would only guess.
    func waitUntilCommandCount(_ arguments: [String], count: Int) async {
        while commands.count(where: { $0.arguments == arguments }) < count {
            await Task.yield()
        }
    }

    func waitUntilCommand(_ arguments: [String]) async {
        while !commands.contains(where: { $0.arguments == arguments }) {
            await Task.yield()
        }
    }
}

/// Opens an `AndroidObservabilityFixture` for `body` and closes it on every exit path.
func withAndroidObservabilityFixture(
    domainResponses: [String: [ObservabilityScriptedOutcome]],
    policy: AndroidToolsPolicy = .init(),
    observedBootIdentities: [String] = [
        AndroidObservabilityFixture.bootIdentity,
        AndroidObservabilityFixture.bootIdentity,
    ],
    adbExecutablePath: String = "adb-observability-test",
    _ body: (AndroidObservabilityFixture) async throws -> Void,
) async throws {
    let fixture = try await AndroidObservabilityFixture(
        domainResponses: domainResponses,
        policy: policy,
        observedBootIdentities: observedBootIdentities,
        adbExecutablePath: adbExecutablePath,
    )
    try await closingOnExit(fixture.close) { try await body(fixture) }
}

/// Created only through `withAndroidObservabilityFixture`, which guarantees the close.
struct AndroidObservabilityFixture {
    static let avdName = "Pixel_Observability_Test"
    static let serial = "emulator-5588"
    static let bootIdentity = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"

    let runtime: RuntimeCoordinator
    let handle: SessionHandle
    let provider: AndroidEmulatorToolsProvider
    let executor: ObservabilityCommandExecutor
    let deviceID: DeviceID

    fileprivate init(
        domainResponses: [String: [ObservabilityScriptedOutcome]],
        policy: AndroidToolsPolicy = .init(),
        observedBootIdentities: [String] = [
            AndroidObservabilityFixture.bootIdentity,
            AndroidObservabilityFixture.bootIdentity,
        ],
        adbExecutablePath: String = "adb-observability-test",
    ) async throws {
        precondition(!observedBootIdentities.isEmpty)
        let deviceID = try DeviceID(
            namespace: .androidEmulator,
            nativeIdentifier: Self.avdName,
        )
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .android,
            environment: .emulator,
            name: Self.avdName,
            runtime: "Android 16",
            observedState: .started,
            bootIdentity: Self.bootIdentity,
            sessionReadiness: .ready,
            observedMonotonicNanoseconds: 1,
        )
        let runtime = try RuntimeCoordinator(
            daemonBootID: "android-observability-daemon-\(UUID().uuidString)",
            adapters: [FakeSessionAdapter(namespace: .androidEmulator, devices: [device])],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator(),
        )
        var responses = Self.resolutionResponses(
            observedBootIdentities: observedBootIdentities,
        )
        for (key, outcomes) in domainResponses {
            responses[key, default: []].append(contentsOf: outcomes)
        }
        let executor = ObservabilityCommandExecutor(responses: responses)
        let tools = AndroidHostToolResolution(
            adb: AndroidResolvedHostTool(
                tool: .adb,
                executablePath: adbExecutablePath,
                source: .explicitOverride,
                searchAttempts: [],
            ),
            emulator: AndroidResolvedHostTool(
                tool: .emulator,
                executablePath: "emulator-observability-test",
                source: .explicitOverride,
                searchAttempts: [],
            ),
        )
        let provider = AndroidEmulatorToolsProvider(
            tools: tools,
            commandExecutor: executor,
            policy: policy,
        )
        let handle = try await runtime.openSession(
            deviceID: deviceID,
            owner: SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "android-observability-tests",
                operation: "tools.observability",
                correlationID: UUID().uuidString,
            ),
        )
        self.runtime = runtime
        self.handle = handle
        self.provider = provider
        self.executor = executor
        self.deviceID = deviceID
    }

    var context: ToolSessionContext {
        ToolSessionContext(access: handle.access)
    }

    func close() async {
        await handle.close()
        _ = await runtime.shutdown()
    }

    private static func resolutionResponses(
        observedBootIdentities: [String],
    ) -> [String: [ObservabilityScriptedOutcome]] {
        func repeated(_ output: String) -> [ObservabilityScriptedOutcome] {
            observedBootIdentities.map { _ in .output(output) }
        }

        return [
            observabilityCommandKey(["devices", "-l"]): repeated(
                "List of devices attached\n\(serial) device transport_id:1\n",
            ),
            observabilityCommandKey(["-s", serial, "emu", "avd", "name"]): repeated(
                "\(avdName)\nOK\n",
            ),
            observabilityCommandKey([
                "-s", serial, "shell", "getprop", "sys.boot_completed",
            ]): repeated("1\n"),
            observabilityCommandKey([
                "-s", serial, "shell", "cat", "/proc/sys/kernel/random/boot_id",
            ]): observedBootIdentities.map { .output("\($0)\n") },
        ]
    }
}

func observabilityCommandKey(_ arguments: [String]) -> String {
    arguments.joined(separator: "\u{1f}")
}

actor ObservabilityAsyncGate {
    private var isOpen = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            precondition(waiter == nil)
            waiter = continuation
        }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let waiter = waiter
        self.waiter = nil
        waiter?.resume()
    }
}

struct ObservabilityLogSourceFixture {
    let source: AndroidLogLineSource
    let state: ObservabilityLogSourceState

    init() {
        let pair = AsyncThrowingStream<
            AndroidLogSourceEvent,
            any Error
        >.makeStream()
        let state = ObservabilityLogSourceState(continuation: pair.continuation)
        self.state = state
        source = AndroidLogLineSource(events: pair.stream) {
            await state.close()
        }
    }
}

actor ObservabilityLogSourceState {
    private let continuation: AsyncThrowingStream<
        AndroidLogSourceEvent,
        any Error
    >.Continuation
    private var closed = false
    private(set) var closeCount = 0

    init(
        continuation: AsyncThrowingStream<AndroidLogSourceEvent, any Error>.Continuation,
    ) {
        self.continuation = continuation
    }

    func close() {
        guard !closed else { return }
        closed = true
        closeCount += 1
        continuation.finish()
    }
}
