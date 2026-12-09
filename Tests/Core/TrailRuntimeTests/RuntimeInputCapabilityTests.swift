import Foundation
import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

@Suite("Runtime Input capability")
struct RuntimeInputCapabilityTests {
    @Test("All input actions share one Session and receive FIFO receipts")
    func happyInputSlice() async throws {
        let fixture = try Self.makeFixture(withInput: true)
        let requests = try Self.requests()
        let result = try await RuntimeConformanceHarness.exerciseInputSlice(
            runtime: fixture.runtime,
            deviceID: fixture.device.deviceID,
            requests: requests
        )

        #expect(result.receipts.count == requests.count)
        #expect(result.receipts.map(\.sequence) == Array(1 ... UInt64(requests.count)))
        #expect(Set(result.receipts.map(\.sessionID)).count == 1)
        #expect(Set(result.receipts.map(\.generation)) == Set([UInt64(1)]))
        #expect(result.receipts.allSatisfy { $0.outcome == .performed })
        #expect(result.receipts.map(\.kind) == requests.map { $0.action.summary.kind })

        let idle = try #require(result.finalSnapshots.first)
        #expect(idle.refcount == 0)
        #expect(idle.owners.isEmpty)
        #expect(idle.claims.isEmpty)
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("Absent Input refinement fails typed and preserves the Session")
    func capabilityAbsent() async throws {
        let fixture = try Self.makeFixture(withInput: false)
        let error = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("missing")
            ) { access in
                try await access.performInput(try Self.requests()[0])
            }
        }
        #expect(error.code == .capabilityUnavailable)
        #expect(error.details == [.init(key: "capability", value: "input")])

        let healthy = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("healthy")
        ) { try await $0.ping() }
        #expect(healthy.generation == 1)
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("A better route retires an idle Session as deviceChanged; the next lease opens a new generation")
    func preferredRouteRetiresIdleSession() async throws {
        let fixture = try Self.makeFixture(withInput: true)
        let deviceID = fixture.device.deviceID
        let handle = try await fixture.runtime.openSession(deviceID: deviceID, owner: try Self.owner("route-idle"))
        try await closingOnExit({ await handle.close() }) {
            await fixture.adapter.setLivePowerState(.started, of: deviceID)
            // The default adapter answer (no better route) never retires.
            #expect(await fixture.runtime.retireSessionsOfStoppedDevices().isEmpty)
            _ = try await handle.access.ping()

            await fixture.adapter.setPreferredRouteAvailable(true, of: deviceID)
            await fixture.runtime.retireSessionsOfStoppedDevices()
            do {
                _ = try await handle.access.ping()
                Issue.record("The Session should have moved to the preferred route")
            } catch let error as TrailError {
                #expect(error.code == .sessionStale)
            }
            await handle.close()
            await fixture.adapter.setPreferredRouteAvailable(false, of: deviceID)
            let next = try await fixture.runtime.openSession(deviceID: deviceID, owner: try Self.owner("route-next"))
            try await closingOnExit({ await next.close() }) {
                #expect(next.access.generation > handle.access.generation)
                await next.close()
            }
        }
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("A better route waits for the running and queued actions, then retires the Session")
    func preferredRouteWaitsForMutations() async throws {
        let fixture = try Self.makeFixture(withInput: true)
        let deviceID = fixture.device.deviceID
        let handle = try await fixture.runtime.openSession(deviceID: deviceID, owner: try Self.owner("route-busy"))
        try await closingOnExit({ await handle.close() }) {
            await fixture.adapter.setLivePowerState(.started, of: deviceID)
            let input = await fixture.adapter.barrier(for: .input)
            await input.close()
            let requests = try Self.requests()
            let first = Task { try await handle.access.performInput(requests[0]) }
            await input.waitForArrivals(1)
            let second = Task { try await handle.access.performInput(requests[1]) }
            await Task.yield()

            await fixture.adapter.setPreferredRouteAvailable(true, of: deviceID)
            await fixture.runtime.retireSessionsOfStoppedDevices()
            // Still alive: the action in flight is not cut.
            #expect(await fixture.runtime.sessionSnapshots().first?.state == .ready)

            await input.open()
            // Both actions complete successfully, then the Session retires.
            _ = try await first.value
            _ = try await second.value
            do {
                _ = try await handle.access.ping()
                Issue.record("The Session should retire once the actions drained")
            } catch let error as TrailError {
                #expect(error.code == .sessionStale)
            }
            await handle.close()
        }
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("A better route waits for a finite operation in flight (a read), then retires the Session", .timeLimit(.minutes(1)))
    func preferredRouteWaitsForFiniteOperation() async throws {
        let fixture = try Self.makeFixture(withInput: true)
        let deviceID = fixture.device.deviceID
        await fixture.adapter.setLivePowerState(.started, of: deviceID)
        let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        let operation = Task {
            try await fixture.runtime.withSession(deviceID: deviceID, owner: try Self.owner("route-read")) { access in
                enteredContinuation.yield()
                for await _ in release { break }
                // The read after the route showed up still runs on its own generation.
                return try await access.ping().generation
            }
        }
        for await _ in entered { break }

        await fixture.adapter.setPreferredRouteAvailable(true, of: deviceID)
        await fixture.runtime.retireSessionsOfStoppedDevices()
        #expect(await fixture.runtime.sessionSnapshots().first?.state == .ready)

        releaseContinuation.yield()
        #expect(try await operation.value == 1)
        // Released: the deferred move ran, so the next operation opens a new generation.
        await fixture.adapter.setPreferredRouteAvailable(false, of: deviceID)
        let next = try await fixture.runtime.withSession(deviceID: deviceID, owner: try Self.owner("route-after")) {
            try await $0.ping().generation
        }
        #expect(next > 1)
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("Concurrent mutations execute FIFO")
    func fifo() async throws {
        let fixture = try Self.makeFixture(withInput: true)
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("fifo")
        )
        try await closingOnExit({ await handle.close() }) {
            let input = await fixture.adapter.barrier(for: .input)
            await input.close()
            let requests = try Self.requests()

            let first = Task { try await handle.access.performInput(requests[0]) }
            await input.waitForArrivals(1)
            let second = Task { try await handle.access.performInput(requests[1]) }
            await Task.yield()
            #expect(await fixture.adapter.recordedEvents().filter { $0.stage == .input }.count == 1)

            await input.open()
            let (firstReceipt, secondReceipt) = try await (first.value, second.value)
            #expect([firstReceipt.sequence, secondReceipt.sequence] == [1, 2])
            #expect(
                await fixture.adapter.recordedEvents().filter { $0.stage == .input }.map(\.detail)
                    == ["physical:tap", "physical:doubleTap"]
            )

            await handle.close()
        }
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("Cancelling a running action does not admit the next action before terminal")
    func runningCancellationWaitsForTerminal() async throws {
        let fixture = try Self.makeFixture(withInput: true)
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("cancel")
        )
        try await closingOnExit({ await handle.close() }) {
            let input = await fixture.adapter.barrier(for: .input)
            await input.close()
            let requests = try Self.requests()

            let first = Task { try await handle.access.performInput(requests[0]) }
            await input.waitForArrivals(1)
            let second = Task { try await handle.access.performInput(requests[1]) }
            first.cancel()
            await Task.yield()
            #expect(await fixture.adapter.recordedEvents().filter { $0.stage == .input }.count == 1)

            await input.open()
            do {
                _ = try await first.value
                Issue.record("The cancelled running action should not publish its receipt.")
            } catch is CancellationError {
                // Expected after the platform operation reaches a known terminal.
            }
            let secondReceipt = try await second.value
            #expect(secondReceipt.sequence == 2)

            await handle.close()
        }
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("Known semantic input failure preserves the generation")
    func semanticFailurePreservesSession() async throws {
        let fixture = try Self.makeFixture(withInput: true)
        await fixture.adapter.setFault(
            FakeStageFault(error: TrailError(
                code: .targetNotFound,
                message: "Target is absent."
            )),
            at: .input
        )
        let error = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("semantic")
            ) { access in
                try await access.performInput(try Self.requests()[0])
            }
        }
        #expect(error.code == .targetNotFound)
        await fixture.adapter.setFault(nil, at: .input)

        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("after-semantic")
        ) { access in
            try await access.performInput(try Self.requests()[1])
        }
        #expect(receipt.generation == 1)
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("Unknown action outcome retires the generation without retry")
    func unknownOutcomeRetires() async throws {
        let fixture = try Self.makeFixture(withInput: true)
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("unknown")
        )
        try await closingOnExit({ await handle.close() }) {
            let shutdown = await fixture.adapter.barrier(for: .shutdown)
            await shutdown.close()
            await fixture.adapter.setFault(
                FakeStageFault(error: TrailError(
                    code: .actionOutcomeUnknown,
                    message: "The action ACK was lost."
                )),
                at: .input
            )

            let error = await Self.captureTrailError {
                try await handle.access.performInput(try Self.requests()[0])
            }
            #expect(error.code == .actionOutcomeUnknown)
            #expect(error.retryable == false)
            await shutdown.waitForArrivals(1)
            let retiring = try #require((await fixture.runtime.sessionSnapshots()).first)
            #expect(retiring.state == .retiring)
            #expect(retiring.generation == 1)
            #expect(retiring.lastFailure == .actionOutcomeUnknown)
            #expect(await fixture.adapter.recordedEvents().filter { $0.stage == .input }.count == 1)

            await fixture.adapter.setFault(nil, at: .input)
            await shutdown.open()
            let replacement = try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("replacement")
            )
            try await closingOnExit({ await replacement.close() }) {
                #expect(replacement.access.generation == 2)
                await handle.close()
                await replacement.close()
            }
        }
        await Self.shutdownAndExpectDrained(fixture)
    }

    private struct Fixture: Sendable {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let runtime: RuntimeCoordinator
    }

    private static func makeFixture(withInput: Bool) throws -> Fixture {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "input-device"),
            platform: .iOS,
            environment: .simulator,
            name: "Input Device",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-input",
            observedMonotonicNanoseconds: 1
        )
        let point = try NormalizedPoint(x: 0.5, y: 0.5)
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400),
            scale: 2
        )
        let inputFixture = withInput ? FakeInputFixture(
            result: PlatformActionResult(
                resolution: InputResolution(
                    method: .explicitPoint,
                    point: point,
                    geometry: geometry
                ),
                resolutionNanoseconds: 10,
                dispatchNanoseconds: 20
            )
        ) : nil
        let applicationID = "app.vivaz.sample"
        let perception = PlatformPerceptionObservation(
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
                    role: .textField,
                    platformRole: "TextField",
                    accessibilityIdentifier: "field",
                    frameInScreenPoints: try ScreenRect(x: 10, y: 20, width: 80, height: 44),
                    enabled: true
                ),
            ]
        )
        let outputFixture = try FakeOutputFixture(
            screen: geometry,
            screenshot: PlatformScreenshot(
                png: Self.pngHeader(width: 200, height: 400),
                geometry: geometry,
                sha256: String(repeating: "a", count: 64)
            ),
            perceptionByApplicationID: [applicationID: perception]
        )
        let adapter = FakeSessionAdapter(
            devices: [device],
            outputFixture: outputFixture,
            inputFixture: inputFixture
        )
        return Fixture(
            device: device,
            adapter: adapter,
            runtime: try RuntimeCoordinator(
                daemonBootID: "daemon-input",
                adapters: [adapter],
                idGenerator: FakeIDGenerator()
            )
        )
    }

    private static func requests() throws -> [InputActionRequest] {
        let point = try NormalizedPoint(x: 0.25, y: 0.75)
        let end = try NormalizedPoint(x: 0.75, y: 0.25)
        let query = try ElementQuery(accessibilityIdentifier: "field")
        let duration = try InputDuration(milliseconds: 650)
        return try [
            InputActionRequest(actionID: actionID(1), action: .physical(.tap(point: point))),
            InputActionRequest(
                actionID: actionID(2),
                action: .physical(.doubleTap(point: point))
            ),
            InputActionRequest(
                actionID: actionID(3),
                action: .physical(.swipe(
                    from: point,
                    to: end,
                    duration: try InputDuration(milliseconds: 300)
                ))
            ),
            InputActionRequest(
                actionID: actionID(4),
                action: .physical(.pressKey(.return))
            ),
            InputActionRequest(
                actionID: actionID(5),
                action: .element(.longPress(
                    application: try ApplicationTarget(identifier: "app.vivaz.sample"),
                    query: query,
                    duration: duration
                ))
            ),
        ]
    }

    private static func actionID(_ suffix: Int) -> String {
        String(format: "00000000-0000-0000-0000-%012d", suffix)
    }

    private static func pngHeader(width: UInt32, height: UInt32) -> Data {
        var bytes: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
        bytes += [0, 0, 0, 13]
        bytes += Array("IHDR".utf8)
        bytes += uint32Bytes(width)
        bytes += uint32Bytes(height)
        return Data(bytes)
    }

    private static func uint32Bytes(_ value: UInt32) -> [UInt8] {
        [
            UInt8((value >> 24) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff),
        ]
    }

    private static func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "input-\(suffix)",
            operation: "input.test",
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
        #expect(report.cleanupFailures.isEmpty)
        #expect((await fixture.runtime.sessionSnapshots()).isEmpty)
        #expect((await fixture.adapter.resourceLedger()).isEmpty)
    }
}

extension RuntimeInputCapabilityTests {
    @Test("Device presentation is refused by adapters without a host UI")
    func presentationAbsent() async throws {
        let fixture = try Self.makeFixture(withInput: true)
        let error = await Self.captureTrailError {
            try await fixture.runtime.presentDevice(deviceID: fixture.device.deviceID)
        }
        #expect(error.code == .capabilityUnavailable)
        await Self.shutdownAndExpectDrained(fixture)
    }
}
