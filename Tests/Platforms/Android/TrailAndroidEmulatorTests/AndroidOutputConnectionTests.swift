import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

@Suite("Android output Session connection")
struct AndroidOutputConnectionTests {
    @Test(
        "Screenshot retries exactly once with fresh Runner geometry after a rotation race",
        .timeLimit(.minutes(1)),
    )
    func screenshotRetriesOneRotationRace() async throws {
        let portrait = try Self.geometry(width: 2, height: 3)
        let landscape = try Self.geometry(width: 3, height: 2)
        let raw = OutputRawConnection(geometries: [portrait, landscape])
        let executor = OutputScreenshotExecutor(results: [
            Self.screenshotResult(width: 3, height: 2),
            Self.screenshotResult(width: 3, height: 2),
        ])
        let connection = try Self.makeConnection(
            raw: raw,
            screenshotCapturer: AndroidScreenshotCapturer(executor: executor),
            screenshotDeadlineNanoseconds: 30_000_000_000,
            clock: FakeRuntimeClock(),
        )

        let screenshot = try await connection.captureScreenshot()

        #expect(screenshot.geometry == landscape)
        #expect(await raw.geometryCount == 2)
        #expect(await executor.commandCount == 2)
        #expect(await raw.perceptionCount == 0)
    }

    @Test("A malformed screenshot never consumes the one rotation retry")
    func malformedScreenshotDoesNotRetry() async throws {
        let raw = try OutputRawConnection(geometries: [Self.geometry(width: 2, height: 3)])
        let executor = OutputScreenshotExecutor(results: [
            AndroidScreenshotCommandResult(
                termination: .exited(0),
                standardOutput: Data([0x00, 0x01, 0x02]),
                standardError: Data(),
            ),
        ])
        let connection = try Self.makeConnection(
            raw: raw,
            screenshotCapturer: AndroidScreenshotCapturer(executor: executor),
            clock: FakeRuntimeClock(),
        )

        do {
            _ = try await connection.captureScreenshot()
            Issue.record("Expected the malformed PNG to fail.")
        } catch let error as TrailError {
            #expect(error.code == .protocolMismatch)
            #expect(error.details.contains(
                .init(key: "reason", value: "screenshot_png_header_invalid"),
            ))
        }

        #expect(await raw.geometryCount == 1)
        #expect(await executor.commandCount == 1)
    }

    @Test("An unchanged geometry does not disguise a PNG mismatch as rotation")
    func unchangedGeometryDoesNotRetry() async throws {
        let portrait = try Self.geometry(width: 2, height: 3)
        let raw = OutputRawConnection(geometries: [portrait, portrait])
        let executor = OutputScreenshotExecutor(results: [
            Self.screenshotResult(width: 3, height: 2),
        ])
        let connection = try Self.makeConnection(
            raw: raw,
            screenshotCapturer: AndroidScreenshotCapturer(executor: executor),
            clock: FakeRuntimeClock(),
        )

        do {
            _ = try await connection.captureScreenshot()
            Issue.record("Expected an unchanged geometry mismatch to fail without retry.")
        } catch let error as TrailError {
            #expect(error.code == .protocolMismatch)
            #expect(error.details.contains(
                .init(key: "reason", value: "screenshot_pixel_size_mismatch"),
            ))
        }

        #expect(await raw.geometryCount == 2)
        #expect(await executor.commandCount == 1)
    }

    @Test("Screenshot retries consume one total monotonic deadline", .timeLimit(.minutes(1)))
    func screenshotUsesOneTotalDeadline() async throws {
        let clock = FakeRuntimeClock(now: 100)
        let portrait = try Self.geometry(width: 2, height: 3)
        let landscape = try Self.geometry(width: 3, height: 2)
        let raw = OutputRawConnection(geometries: [portrait, landscape])
        let executor = AdvancingOutputScreenshotExecutor(
            results: [
                Self.screenshotResult(width: 3, height: 2),
                Self.screenshotResult(width: 3, height: 2),
            ],
            clock: clock,
            advanceAfterFirst: 4_000_000_000,
        )
        let connection = try Self.makeConnection(
            raw: raw,
            screenshotCapturer: AndroidScreenshotCapturer(executor: executor),
            screenshotDeadlineNanoseconds: 10_000_000_000,
            clock: clock,
        )

        _ = try await connection.captureScreenshot()

        #expect(await executor.timeouts == [10_000_000_000, 6_000_000_000])
    }

    @Test("Shutdown closes admissions and waits for an in-flight ADB screenshot")
    func shutdownWaitsForScreenshot() async throws {
        let geometry = try Self.geometry(width: 2, height: 3)
        let raw = OutputRawConnection(geometries: [geometry])
        let executor = BlockingOutputScreenshotExecutor(
            result: Self.screenshotResult(width: 2, height: 3),
        )
        let connection = try Self.makeConnection(
            raw: raw,
            screenshotCapturer: AndroidScreenshotCapturer(executor: executor),
            clock: FakeRuntimeClock(),
        )
        let completion = OutputCompletionProbe()

        let screenshotTask = Task { try await connection.captureScreenshot() }
        await executor.waitUntilStarted()
        let shutdownTask = Task {
            let report = await connection.shutdown()
            await completion.markCompleted()
            return report
        }
        while !(await connection.hasBegunShutdownForTesting()) {
            try Task.checkCancellation()
            await Task.yield()
        }

        #expect(await !(completion.completed))
        do {
            try await connection.ping()
            Issue.record("Expected shutdown to reject a new operation admission.")
        } catch let error as TrailError {
            #expect(error.code == .runnerUnavailable)
        }

        await executor.release()
        _ = try await screenshotTask.value
        let report = await shutdownTask.value
        #expect(report.resourceAbsenceProven)
        #expect(await completion.completed)
    }

    @Test("Shutdown closes admissions and waits for an in-flight input mutation")
    func shutdownWaitsForInput() async throws {
        let raw = try OutputRawConnection(
            geometries: [Self.geometry(width: 2, height: 3)],
            blockInput: true,
        )
        let connection = try Self.makeConnection(raw: raw)
        let completion = OutputCompletionProbe()
        let request = PlatformInputActionRequest(
            actionID: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
            action: .physical(.home),
        )

        let inputTask = Task { try await connection.performInput(request) }
        await raw.waitForInputToStart()
        let shutdownTask = Task {
            let report = await connection.shutdown()
            await completion.markCompleted()
            return report
        }
        while !(await connection.hasBegunShutdownForTesting()) {
            try Task.checkCancellation()
            await Task.yield()
        }

        #expect(await !(completion.completed))
        do {
            _ = try await connection.performInput(request)
            Issue.record("Expected shutdown to reject a new Input admission.")
        } catch let error as TrailError {
            #expect(error.code == .runnerUnavailable)
        }

        await raw.releaseInput()
        _ = try await inputTask.value
        let report = await shutdownTask.value
        #expect(report.resourceAbsenceProven)
        #expect(await completion.completed)
    }

    @Test("Semantic Perception errors preserve the warm Runner connection")
    func semanticPerceptionErrorPreservesWarmConnection() async throws {
        let raw = try OutputRawConnection(
            geometries: [Self.geometry(width: 2, height: 3)],
            perceptionResult: .failure(
                TrailError(
                    code: .applicationNotForeground,
                    message: "The requested application is not foreground.",
                    retryable: true,
                ),
            ),
        )
        let connection = try Self.makeConnection(raw: raw)
        let request = try PerceptionRequest(applicationID: "app.vivaz.sample")

        do {
            _ = try await connection.capturePerception(request)
            Issue.record("Expected the semantic Runner rejection.")
        } catch let error as TrailError {
            #expect(error.code == .applicationNotForeground)
        }

        try await connection.ping()
        #expect(await raw.perceptionCount == 1)
        #expect(await raw.pingCount == 1)
        #expect(await raw.shutdownCount == 0)
    }

    @Test("Structural Perception errors are relayed without a semantic retry")
    func structuralPerceptionErrorIsRelayed() async throws {
        let raw = try OutputRawConnection(
            geometries: [Self.geometry(width: 2, height: 3)],
            perceptionResult: .failure(
                TrailError(
                    code: .protocolMismatch,
                    message: "The Runner response is malformed.",
                ),
            ),
        )
        let connection = try Self.makeConnection(raw: raw)
        let request = try PerceptionRequest(applicationID: "app.vivaz.sample")

        do {
            _ = try await connection.capturePerception(request)
            Issue.record("Expected the structural Runner failure.")
        } catch let error as TrailError {
            #expect(error.code == .protocolMismatch)
        }

        #expect(await raw.perceptionCount == 1)
    }

    @Test("Session wrapper publishes Runner Accessibility and Clipboard nominal capabilities")
    func wrapperPublishesRunnerToolCapabilities() async throws {
        let geometry = try Self.geometry(width: 2, height: 3)
        let raw = OutputRawConnection(geometries: [geometry])
        let connection = try Self.makeConnection(raw: raw)
        let device = try Self.deviceDescriptor()
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-output-tools",
            adapters: [OutputWrapperAdapter(device: device, connection: connection)],
        )
        let owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "android-output-tools",
            operation: "tools.wrapper",
            correlationID: "android-output-tools-correlation",
        )
        try await runtime.withSessionHandle(deviceID: device.deviceID, owner: owner) { handle in
            let tree = try await handle.access.withPlatformConnection(
                as: (any AndroidRunnerAccessibilityToolsConnection).self,
            ) { accessibility in
                try await accessibility.captureAccessibilityTree(
                    maximumNodeCount: 3000,
                    maximumDepth: 60,
                )
            }
            let hit = try await handle.access.withPlatformConnection(
                as: (any AndroidRunnerAccessibilityToolsConnection).self,
            ) { accessibility in
                try await accessibility.hitTestAccessibility(
                    at: NormalizedPoint(x: 0.5, y: 0.5),
                    maximumNodeCount: 3000,
                    maximumDepth: 60,
                )
            }
            let text = try await handle.access.withPlatformConnection(
                as: (any AndroidRunnerClipboardToolsConnection).self,
            ) { clipboard in
                try await clipboard.readClipboard()
            }
            let byteCount = try await handle.access.withPlatformConnection(
                as: (any AndroidRunnerClipboardToolsConnection).self,
            ) { clipboard in
                try await clipboard.writeClipboard("novo")
            }

            #expect(tree.nodes.count == 1)
            #expect(hit.node?.index == 0)
            #expect(text == "clipboard")
            #expect(byteCount == 4)
        }
        let shutdown = await runtime.shutdown()
        #expect(shutdown.cleanupFailures.isEmpty)
    }

    @Test("Session wrapper reports absent inner Runner tool protocols as unsupported")
    func wrapperDoesNotInventRunnerToolCapabilities() async throws {
        let raw = try OutputRawConnection(
            geometries: [Self.geometry(width: 2, height: 3)],
        )
        let connection = try Self.makeConnection(
            raw: OutputRawConnectionWithoutRunnerTools(base: raw),
        )

        #expect(try await connection.supportsAccessibilityTools() == false)
        #expect(try await connection.supportsClipboardTools() == false)
        #expect(try await connection.supportsClipboardWrite() == false)
    }

    private static func makeConnection(
        raw: any AndroidRunnerSessionCapabilityConnection,
        screenshotCapturer: AndroidScreenshotCapturer = AndroidScreenshotCapturer(),
        screenshotDeadlineNanoseconds: UInt64 = 1_000_000_000,
        clock: any RuntimeClock = ContinuousRuntimeClock(),
    ) throws -> AndroidEmulatorSessionConnection {
        let deviceID = try DeviceID(
            namespace: .androidEmulator,
            nativeIdentifier: "Pixel_API_36",
        )
        let token = GenerationToken(
            daemonBootID: "daemon-output",
            deviceID: deviceID,
            bootIdentity: "12345678-1234-4234-8234-123456789abc",
            ordinal: 1,
            sessionID: "session-output",
        )
        let cleanup = AndroidRunnerSessionCleanup(
            adbPath: "adb",
            serial: "emulator-5554",
            token: token,
            processSupervisor: AndroidRunnerProcessSupervisor(
                commandExecutor: OutputADBExecutor(),
            ),
            state: AndroidRunnerGenerationState(deviceKind: "Android Emulator"),
            timeoutNanoseconds: 1_000_000_000,
        )
        return AndroidEmulatorSessionConnection(
            connection: raw,
            cleanup: cleanup,
            screenshotCapturer: screenshotCapturer,
            adbPath: "adb",
            serial: "emulator-5554",
            screenshotDeadlineNanoseconds: screenshotDeadlineNanoseconds,
            commandExecutor: OutputADBExecutor(),
            clock: clock,
        )
    }

    private static func geometry(width: Int, height: Int) throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(
                x: 0,
                y: 0,
                width: Double(width),
                height: Double(height),
            ),
            pixelSize: ScreenPixelSize(width: width, height: height),
            scale: 1,
        )
    }

    private static func deviceDescriptor() throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(
                namespace: .androidEmulator,
                nativeIdentifier: "Pixel_API_36",
            ),
            platform: .android,
            environment: .emulator,
            name: "Pixel API 36",
            runtime: "Android 16",
            observedState: .started,
            bootIdentity: "12345678-1234-4234-8234-123456789abc",
            sessionReadiness: .ready,
            observedMonotonicNanoseconds: 1,
        )
    }

    private static func screenshotResult(
        width: UInt32,
        height: UInt32,
    ) -> AndroidScreenshotCommandResult {
        AndroidScreenshotCommandResult(
            termination: .exited(0),
            standardOutput: png(width: width, height: height),
            standardError: Data(),
        )
    }

    private static func png(width: UInt32, height: UInt32) -> Data {
        var png = Data([137, 80, 78, 71, 13, 10, 26, 10])
        png.append(contentsOf: [0, 0, 0, 13])
        png.append(Data("IHDR".utf8))
        png.append(bigEndianBytes(width))
        png.append(bigEndianBytes(height))
        return png
    }

    private static func bigEndianBytes(_ value: UInt32) -> Data {
        var value = value.bigEndian
        return Data(bytes: &value, count: MemoryLayout<UInt32>.size)
    }
}

private struct OutputWrapperAdapter: SessionAdapter {
    let adapterID = "android-output-tools-wrapper"
    let namespace = DeviceNamespace.androidEmulator
    let device: DeviceDescriptor
    let connection: AndroidEmulatorSessionConnection

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID == device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "Output test device not found.")
        }
        return device
    }

    func createSession(
        for _: DeviceDescriptor,
        token _: GenerationToken,
        policy _: RuntimePolicy,
    ) async throws -> any DeviceSessionConnection {
        connection
    }

    func recoverSessionAbsence(for _: DeviceID) async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}

private struct OutputADBExecutor: AndroidCommandExecuting {
    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds _: UInt64,
    ) async throws -> AndroidCommandResult {
        AndroidCommandResult(
            termination: command.arguments.contains("pidof") ? .exited(1) : .exited(0),
            standardOutput: "",
            standardError: "",
        )
    }
}

private actor OutputRawConnection: AndroidRunnerSessionCapabilityConnection,
    AndroidRunnerAccessibilityToolsConnection,
    AndroidRunnerClipboardToolsConnection
{
    private var geometries: [ScreenGeometry]
    private let perceptionResult: Result<PlatformPerceptionObservation, TrailError>?
    private let blockInput: Bool
    private var inputStarted = false
    private var inputStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var inputReleaseContinuation: CheckedContinuation<Void, Never>?

    private(set) var geometryCount = 0
    private(set) var perceptionCount = 0
    private(set) var pingCount = 0
    private(set) var shutdownCount = 0

    init(
        geometries: [ScreenGeometry],
        perceptionResult: Result<PlatformPerceptionObservation, TrailError>? = nil,
        blockInput: Bool = false,
    ) {
        self.geometries = geometries
        self.perceptionResult = perceptionResult
        self.blockInput = blockInput
    }

    func ping() async throws {
        pingCount += 1
    }

    func screenGeometry() async throws -> ScreenGeometry {
        geometryCount += 1
        guard !geometries.isEmpty else {
            throw TrailError(code: .internal, message: "Missing test geometry.")
        }
        if geometries.count == 1 {
            return geometries[0]
        }
        return geometries.removeFirst()
    }

    func capturePerception(
        _ request: PerceptionRequest,
    ) async throws -> PlatformPerceptionObservation {
        perceptionCount += 1
        if let perceptionResult {
            return try perceptionResult.get()
        }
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
                    enabled: true,
                ),
            ],
        )
    }

    func performInput(_: PlatformInputActionRequest) async throws -> PlatformActionResult {
        inputStarted = true
        let waiters = inputStartWaiters
        inputStartWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        if blockInput {
            await withCheckedContinuation { continuation in
                inputReleaseContinuation = continuation
            }
        }
        return PlatformActionResult(
            resolution: nil,
            resolutionNanoseconds: 0,
            dispatchNanoseconds: 1,
        )
    }

    func captureAccessibilityTree(
        maximumNodeCount _: Int,
        maximumDepth _: Int,
    ) async throws -> AndroidRunnerAccessibilitySnapshot {
        try await AndroidRunnerAccessibilitySnapshot(
            geometry: screenGeometry(),
            nodes: [accessibilityNode],
        )
    }

    func hitTestAccessibility(
        at _: NormalizedPoint,
        maximumNodeCount _: Int,
        maximumDepth _: Int,
    ) async throws -> AndroidRunnerAccessibilityHitTest {
        try await AndroidRunnerAccessibilityHitTest(
            geometry: screenGeometry(),
            node: accessibilityNode,
        )
    }

    func readClipboard() -> String { "clipboard" }

    func writeClipboard(_ text: String) -> Int { text.utf8.count }

    func waitForInputToStart() async {
        guard !inputStarted else { return }
        await withCheckedContinuation { continuation in
            inputStartWaiters.append(continuation)
        }
    }

    func releaseInput() {
        inputReleaseContinuation?.resume()
        inputReleaseContinuation = nil
    }

    func shutdown() async -> SessionTeardownReport {
        shutdownCount += 1
        return SessionTeardownReport(resourceAbsenceProven: true)
    }

    func recoverAbsence() async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    private var accessibilityNode: AndroidRunnerAccessibilityNode {
        AndroidRunnerAccessibilityNode(
            index: 0,
            parentIndex: nil,
            depth: 0,
            role: "window",
            subrole: nil,
            label: "Output",
            identifier: "output-root",
            value: nil,
            help: nil,
            placeholder: nil,
            roleDescription: nil,
            frameInScreenPoints: nil,
            enabled: true,
            focused: false,
            selected: false,
            traitsRaw: 0,
            secure: false,
        )
    }
}

private struct OutputRawConnectionWithoutRunnerTools: AndroidRunnerSessionCapabilityConnection {
    let base: OutputRawConnection

    func ping() async throws {
        try await base.ping()
    }

    func screenGeometry() async throws -> ScreenGeometry {
        try await base.screenGeometry()
    }

    func capturePerception(
        _ request: PerceptionRequest,
    ) async throws -> PlatformPerceptionObservation {
        try await base.capturePerception(request)
    }

    func performInput(_ request: PlatformInputActionRequest) async throws -> PlatformActionResult {
        try await base.performInput(request)
    }

    func shutdown() async -> SessionTeardownReport {
        await base.shutdown()
    }

    func recoverAbsence() async -> SessionTeardownReport {
        await base.recoverAbsence()
    }
}

private actor OutputScreenshotExecutor: AndroidScreenshotCommandExecuting {
    private var results: [AndroidScreenshotCommandResult]
    private(set) var commandCount = 0

    init(results: [AndroidScreenshotCommandResult]) {
        self.results = results
    }

    func run(
        _: AndroidScreenshotCommand,
        timeoutNanoseconds _: UInt64,
    ) async throws -> AndroidScreenshotCommandResult {
        commandCount += 1
        guard !results.isEmpty else {
            throw AndroidScreenshotCommandExecutionError.subprocessFailed
        }
        return results.removeFirst()
    }
}

private actor AdvancingOutputScreenshotExecutor: AndroidScreenshotCommandExecuting {
    private var results: [AndroidScreenshotCommandResult]
    private let clock: FakeRuntimeClock
    private let advanceAfterFirst: UInt64
    private(set) var timeouts: [UInt64] = []

    init(
        results: [AndroidScreenshotCommandResult],
        clock: FakeRuntimeClock,
        advanceAfterFirst: UInt64,
    ) {
        self.results = results
        self.clock = clock
        self.advanceAfterFirst = advanceAfterFirst
    }

    func run(
        _: AndroidScreenshotCommand,
        timeoutNanoseconds: UInt64,
    ) async throws -> AndroidScreenshotCommandResult {
        timeouts.append(timeoutNanoseconds)
        guard !results.isEmpty else {
            throw AndroidScreenshotCommandExecutionError.subprocessFailed
        }
        let result = results.removeFirst()
        if timeouts.count == 1 {
            clock.advance(by: advanceAfterFirst)
        }
        return result
    }
}

private actor BlockingOutputScreenshotExecutor: AndroidScreenshotCommandExecuting {
    private let result: AndroidScreenshotCommandResult
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    init(result: AndroidScreenshotCommandResult) {
        self.result = result
    }

    func run(
        _: AndroidScreenshotCommand,
        timeoutNanoseconds _: UInt64,
    ) async throws -> AndroidScreenshotCommandResult {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
        return result
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor OutputCompletionProbe {
    private(set) var completed = false

    func markCompleted() {
        completed = true
    }
}
