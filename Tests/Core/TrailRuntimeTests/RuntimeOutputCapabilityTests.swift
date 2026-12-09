import Foundation
import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

@Suite("Runtime Output capabilities")
struct RuntimeOutputCapabilityTests {
    @Test("Screen, screenshot, and perception share one Session and release its owner")
    func happyOutputSlice() async throws {
        let fixture = try Self.makeFixture(withOutput: true)

        let result = try await RuntimeConformanceHarness.exerciseOutputSlice(
            runtime: fixture.runtime,
            deviceID: fixture.device.deviceID,
            applicationID: Self.applicationID
        )

        #expect(result.screen.sessionID == result.screenshot.sessionID)
        #expect(result.screen.sessionID == result.perception.sessionID)
        #expect(result.screen.generation == result.screenshot.generation)
        #expect(result.screen.generation == result.perception.generation)
        #expect(result.screenshot.png == Self.png)
        #expect(result.perception.applicationID == Self.applicationID)
        #expect(result.perception.elements.map(\.elementID) == ["node-0", "node-1"])

        let idle = try #require(result.finalSnapshots.first)
        #expect(result.finalSnapshots.count == 1)
        #expect(idle.state == .ready)
        #expect(idle.refcount == 0)
        #expect(idle.owners.isEmpty)
        #expect(idle.claims.isEmpty)

        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("An absent Output refinement fails typed without retiring the Session")
    func capabilityAbsent() async throws {
        let fixture = try Self.makeFixture(withOutput: false)

        let screenError = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("missing-screen")
            ) { access in
                try await access.screenGeometry()
            }
        }
        #expect(screenError.code == .capabilityUnavailable)
        #expect(screenError.details == [.init(key: "capability", value: "screen")])

        let perceptionError = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("missing-perception")
            ) { access in
                try await access.capturePerceptionSnapshot(
                    try PerceptionRequest(applicationID: Self.applicationID)
                )
            }
        }
        #expect(perceptionError.code == .capabilityUnavailable)
        #expect(perceptionError.details == [.init(key: "capability", value: "perception")])

        let idle = try #require((await fixture.runtime.sessionSnapshots()).first)
        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("still-healthy")
        ) { access in
            try await access.ping()
        }
        #expect(receipt.sessionID == idle.sessionID)
        #expect(receipt.generation == idle.generation)
        #expect(idle.state == .ready)
        #expect(idle.refcount == 0)
        #expect(idle.owners.isEmpty)
        #expect(idle.lastFailure == nil)

        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("applicationNotForeground is semantic and preserves the live Session")
    func semanticFailurePreservesSession() async throws {
        let fixture = try Self.makeFixture(withOutput: true)

        let error = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("background-app")
            ) { access in
                try await access.capturePerceptionSnapshot(
                    try PerceptionRequest(applicationID: "app.vivaz.background")
                )
            }
        }
        #expect(error.code == .applicationNotForeground)

        let preserved = try #require((await fixture.runtime.sessionSnapshots()).first)
        #expect(preserved.state == .ready)
        #expect(preserved.refcount == 0)
        #expect(preserved.owners.isEmpty)
        #expect(preserved.lastFailure == nil)

        let recovered = try await RuntimeConformanceHarness.exerciseOutputSlice(
            runtime: fixture.runtime,
            deviceID: fixture.device.deviceID,
            applicationID: Self.applicationID
        )
        #expect(recovered.screen.sessionID == preserved.sessionID)
        #expect(recovered.screen.generation == preserved.generation)

        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test(
        "Structural Output faults retire the generation before another is admitted",
        arguments: [TrailErrorCode.runnerUnavailable, .protocolMismatch]
    )
    func structuralFailureRetiresGeneration(code: TrailErrorCode) async throws {
        let fixture = try Self.makeFixture(withOutput: true)
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("structural-\(code.rawValue)")
        )
        try await closingOnExit({ await handle.close() }) {
            let retiredSessionID = handle.access.sessionID
            let retiredGeneration = handle.access.generation
            let shutdown = await fixture.adapter.barrier(for: .shutdown)
            await shutdown.close()
            await fixture.adapter.setFault(
                FakeStageFault(error: TrailError(code: code, message: "Injected Output fault.")),
                at: .screen
            )

            let error = await Self.captureTrailError {
                try await handle.access.screenGeometry()
            }
            #expect(error.code == code)
            await shutdown.waitForArrivals(1)

            let retiring = try #require((await fixture.runtime.sessionSnapshots()).first)
            #expect(retiring.sessionID == retiredSessionID)
            #expect(retiring.generation == retiredGeneration)
            #expect(retiring.state == .retiring)
            #expect(retiring.refcount == 0)
            #expect(retiring.owners.isEmpty)
            #expect(retiring.lastFailure == code)

            await fixture.adapter.setFault(nil, at: .screen)
            await shutdown.open()
            let replacement = try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("replacement-\(code.rawValue)")
            )
            try await closingOnExit({ await replacement.close() }) {
                #expect(replacement.access.generation == retiredGeneration + 1)
                #expect(replacement.access.sessionID != retiredSessionID)

                await handle.close()
                await replacement.close()
            }
        }
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test(
        "A Runner failure the connection contained keeps the Session generation",
        arguments: [TrailErrorCode.runnerUnavailable, .timeout, .protocolMismatch]
    )
    func containedRunnerFailurePreservesSession(code: TrailErrorCode) async throws {
        let fixture = try Self.makeFixture(withOutput: true)
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("contained-\(code.rawValue)")
        )
        try await closingOnExit({ await handle.close() }) {
            let sessionID = handle.access.sessionID
            let generation = handle.access.generation
            await fixture.adapter.setFault(
                FakeStageFault(
                    error: TrailError(code: code, message: "Injected Runner fault.")
                        .containedToRunner()
                ),
                at: .screen
            )

            let error = await Self.captureTrailError {
                try await handle.access.screenGeometry()
            }
            #expect(error.code == code)
            #expect(error.isContainedToRunner)
            #expect(error.retryable)

            let preserved = try #require((await fixture.runtime.sessionSnapshots()).first)
            #expect(preserved.sessionID == sessionID)
            #expect(preserved.generation == generation)
            #expect(preserved.state == .ready)
            #expect(preserved.lastFailure == nil)

            await fixture.adapter.setFault(nil, at: .screen)
            let geometry = try await handle.access.screenGeometry()
            #expect(geometry.generation == generation)
            await handle.close()
        }
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test(
        "A failure marked generationIntact keeps the Session generation",
        arguments: [TrailErrorCode.timeout, .runnerUnavailable]
    )
    func generationIntactFailurePreservesSession(code: TrailErrorCode) async throws {
        let fixture = try Self.makeFixture(withOutput: true)
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("intact-\(code.rawValue)")
        )
        try await closingOnExit({ await handle.close() }) {
            let generation = handle.access.generation
            await fixture.adapter.setFault(
                FakeStageFault(
                    error: TrailError(code: code, message: "Injected service timeout.")
                        .generationIntact()
                ),
                at: .screen
            )

            let error = await Self.captureTrailError {
                try await handle.access.screenGeometry()
            }
            #expect(error.code == code)
            #expect(error.isGenerationIntact)
            #expect(error.sparesSession)
            #expect(!error.isContainedToRunner)
            #expect(!error.isAbandonedRunnerRead)

            let preserved = try #require((await fixture.runtime.sessionSnapshots()).first)
            #expect(preserved.generation == generation)
            #expect(preserved.state == .ready)
            #expect(preserved.lastFailure == nil)

            await fixture.adapter.setFault(nil, at: .screen)
            #expect(try await handle.access.screenGeometry().generation == generation)
            await handle.close()
        }
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("The generationIntact marker is idempotent and keeps code, retryability and causes")
    func generationIntactMarkerIsStable() {
        let base = TrailError(code: .timeout, message: "Slow.", retryable: false)
        #expect(!base.isGenerationIntact)
        #expect(!base.sparesSession)

        let marked = base.generationIntact()
        #expect(marked.isGenerationIntact)
        #expect(marked.sparesSession)
        #expect(marked.code == .timeout)
        #expect(marked.retryable == false)
        #expect(marked.message == base.message)
        #expect(marked.generationIntact().details == marked.details)

        let container = TrailError(code: .runnerUnavailable, message: "Gone.").containedToRunner()
        #expect(!container.isGenerationIntact)
        #expect(container.sparesSession)
    }

    @Test(
        "Without the generationIntact marker a timeout or disconnection retires as before",
        arguments: [TrailErrorCode.timeout, .runnerUnavailable]
    )
    func unmarkedFailureRetiresGeneration(code: TrailErrorCode) async throws {
        let fixture = try Self.makeFixture(withOutput: true)
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("unmarked-\(code.rawValue)")
        )
        try await closingOnExit({ await handle.close() }) {
            let retiredSessionID = handle.access.sessionID
            let shutdown = await fixture.adapter.barrier(for: .shutdown)
            await shutdown.close()
            await fixture.adapter.setFault(
                FakeStageFault(error: TrailError(code: code, message: "Injected service fault.")),
                at: .screen
            )

            let error = await Self.captureTrailError {
                try await handle.access.screenGeometry()
            }
            #expect(error.code == code)
            #expect(!error.sparesSession)
            await shutdown.waitForArrivals(1)

            let retiring = try #require((await fixture.runtime.sessionSnapshots()).first)
            #expect(retiring.sessionID == retiredSessionID)
            #expect(retiring.state == .retiring)
            #expect(retiring.lastFailure == code)

            await fixture.adapter.setFault(nil, at: .screen)
            await shutdown.open()
            await handle.close()
        }
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("A read abandoned with its Runner kept never retires the Session generation")
    func abandonedRunnerReadPreservesSession() async throws {
        let fixture = try Self.makeFixture(withOutput: true)
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("abandoned-read")
        )
        try await closingOnExit({ await handle.close() }) {
            let generation = handle.access.generation
            await fixture.adapter.setFault(
                FakeStageFault(
                    error: TrailError(code: .timeout, message: "Injected slow read.")
                        .abandonedRunnerRead()
                ),
                at: .screen
            )

            let error = await Self.captureTrailError {
                try await handle.access.screenGeometry()
            }
            #expect(error.code == .timeout)
            #expect(error.isAbandonedRunnerRead)
            #expect(!error.isContainedToRunner)

            let preserved = try #require((await fixture.runtime.sessionSnapshots()).first)
            #expect(preserved.generation == generation)
            #expect(preserved.state == .ready)
            #expect(preserved.lastFailure == nil)

            await fixture.adapter.setFault(nil, at: .screen)
            #expect(try await handle.access.screenGeometry().generation == generation)
            await handle.close()
        }
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("A result completed after invalidation is fenced and never published")
    func lateOutputIsFenced() async throws {
        let fixture = try Self.makeFixture(withOutput: true)
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("late-output")
        )
        try await closingOnExit({ await handle.close() }) {
            let retiredSessionID = handle.access.sessionID
            let retiredGeneration = handle.access.generation
            let screenshot = await fixture.adapter.barrier(for: .screenshot)
            let shutdown = await fixture.adapter.barrier(for: .shutdown)
            await screenshot.close()
            await shutdown.close()

            let lateCapture = Task {
                await Self.captureTrailError {
                    try await handle.access.captureScreenshot()
                }
            }
            await screenshot.waitForArrivals(1)
            await fixture.runtime.invalidateSession(
                deviceID: fixture.device.deviceID,
                reason: TrailError(code: .deviceChanged, message: "Device generation changed.")
            )
            await shutdown.waitForArrivals(1)
            await screenshot.open()

            let error = await lateCapture.value
            #expect(error.code == .sessionStale)
            let retiring = try #require((await fixture.runtime.sessionSnapshots()).first)
            #expect(retiring.sessionID == retiredSessionID)
            #expect(retiring.generation == retiredGeneration)
            #expect(retiring.state == .retiring)
            #expect(retiring.refcount == 0)
            #expect(retiring.owners.isEmpty)

            await shutdown.open()
            let replacement = try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("after-late-output")
            )
            try await closingOnExit({ await replacement.close() }) {
                let replacementCapture = try await replacement.access.captureScreenshot()
                #expect(replacementCapture.generation == retiredGeneration + 1)
                #expect(replacementCapture.sessionID == replacement.access.sessionID)

                await handle.close()
                await replacement.close()
            }
        }
        await Self.shutdownAndExpectDrained(fixture)
    }

    private static let applicationID = "app.vivaz.sample"
    private static let png = pngHeader(width: 200, height: 400)

    private struct Fixture: Sendable {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let clock: FakeRuntimeClock
        let runtime: RuntimeCoordinator
    }

    @Test("An explicit snapshot carries the device's screen reader")
    func snapshotCarriesScreenReader() async throws {
        let reader = ScreenReaderState(enabled: true, reader: .voiceOver)
        let fixture = try Self.makeFixture(withOutput: true, screenReader: reader)
        let snapshot = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("reader-snapshot")
        ) { access in
            try await access.capturePerceptionSnapshot(try PerceptionRequest(applicationID: Self.applicationID))
        }
        #expect(snapshot.screenReader == reader)
        #expect(await fixture.runtime.screenReaderStates() == [fixture.device.deviceID: reader])
        await Self.shutdownAndExpectDrained(fixture)
        #expect(await fixture.runtime.screenReaderStates().isEmpty)
    }

    @Test("A snapshot of a device without a reader leaves the field out")
    func snapshotWithoutScreenReader() async throws {
        let fixture = try Self.makeFixture(withOutput: true)
        let snapshot = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("no-reader-snapshot")
        ) { access in
            try await access.capturePerceptionSnapshot(try PerceptionRequest(applicationID: Self.applicationID))
        }
        #expect(snapshot.screenReader == nil)
        #expect(await fixture.runtime.screenReaderStates().isEmpty)
        await Self.shutdownAndExpectDrained(fixture)
    }

    private static func makeFixture(
        withOutput: Bool,
        screenReader: ScreenReaderState? = nil
    ) throws -> Fixture {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "output-device"),
            platform: .iOS,
            environment: .simulator,
            name: "Output Device",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-output",
            observedMonotonicNanoseconds: 1
        )
        let adapter = FakeSessionAdapter(
            devices: [device],
            outputFixture: withOutput ? try outputFixture() : nil,
            inputFixture: try screenReader.map(readerInputFixture)
        )
        let clock = FakeRuntimeClock(now: 100)
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-output",
            adapters: [adapter],
            clock: clock,
            idGenerator: FakeIDGenerator()
        )
        return Fixture(device: device, adapter: adapter, clock: clock, runtime: runtime)
    }

    /// An input fixture only so the fake connection reports `reader`.
    private static func readerInputFixture(_ reader: ScreenReaderState) throws -> FakeInputFixture {
        let point = try NormalizedPoint(x: 0.5, y: 0.5)
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400),
            scale: 2
        )
        var input = FakeInputFixture(
            result: PlatformActionResult(
                resolution: InputResolution(method: .explicitPoint, point: point, geometry: geometry),
                resolutionNanoseconds: 10,
                dispatchNanoseconds: 20
            )
        )
        input.screenReader = reader
        return input
    }

    private static func outputFixture() throws -> FakeOutputFixture {
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400),
            scale: 2,
            devicePhysicalOrientation: .portrait
        )
        let screenshot = try PlatformScreenshot(
            png: png,
            geometry: geometry,
            sha256: String(repeating: "a", count: 64)
        )
        let observation = PlatformPerceptionObservation(
            applicationID: applicationID,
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
                PlatformPerceptionNode(
                    index: 1,
                    parentIndex: 0,
                    role: .button,
                    platformRole: "Button",
                    accessibilityIdentifier: "continue",
                    label: "Continue",
                    frameInScreenPoints: try ScreenRect(x: 10, y: 20, width: 80, height: 44),
                    enabled: true,
                    focused: false,
                    selected: false
                ),
            ]
        )
        return FakeOutputFixture(
            screen: geometry,
            screenshot: screenshot,
            perceptionByApplicationID: [applicationID: observation]
        )
    }

    private static func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "output-\(suffix)",
            operation: "output.test",
            correlationID: "correlation-\(suffix)"
        )
    }

    private static func captureTrailError<Result: Sendable>(
        _ operation: @Sendable () async throws -> Result
    ) async -> TrailError {
        do {
            _ = try await operation()
            Issue.record("The operation should have failed with TrailError.")
            return TrailError(code: .internal, message: "Expected failure did not occur.")
        } catch let error as TrailError {
            return error
        } catch {
            Issue.record("Expected TrailError, got \(type(of: error)).")
            return TrailError(code: .internal, message: "Unexpected error type.")
        }
    }

    private static func shutdownAndExpectDrained(_ fixture: Fixture) async {
        let report = await fixture.runtime.shutdown()
        let snapshots = await fixture.runtime.sessionSnapshots()
        let ledger = await fixture.adapter.resourceLedger()

        #expect(report.cleanupFailures.isEmpty)
        #expect(snapshots.isEmpty)
        #expect(await fixture.adapter.activeSetupResourceCount() == 0)
        #expect(fixture.clock.pendingSleeps == 0)
        #expect(ledger.isEmpty)
    }

    private static func pngHeader(width: UInt32, height: UInt32) -> Data {
        var pngBytes: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
        pngBytes += [0, 0, 0, 13]
        pngBytes += Array("IHDR".utf8)
        pngBytes += Self.bytes(of: width)
        pngBytes += Self.bytes(of: height)
        return Data(pngBytes)
    }

    private static func bytes(of value: UInt32) -> [UInt8] {
        [
            UInt8((value >> 24) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff),
        ]
    }
}
