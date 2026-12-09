import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
import TrailAPITypes
@testable import TrailDaemon

@Suite("Daemon R3 Input slice")
struct DaemonInputTests {
    @Test("REST Input uses one finite Session mutation and returns its complete receipt")
    func finiteInput() async throws {
        let fixture = try makeFixture()
        let handler = DaemonOpenAPIHandler(
            application: fixture.application,
            correlationGenerator: FixedInputCorrelationID()
        )

        let output = try await handler.performInputAction(inputRequest(
            deviceID: fixture.device.deviceID.rawValue,
            protocolVersion: DaemonWireProtocol.currentText
        ))
        let response = try #require(ok(output))
        let body = try response.body.json

        #expect(response.headers.xTrailProtocolVersion == DaemonWireProtocol.currentText)
        #expect(body.receipt.actionId == inputActionID)
        #expect(body.receipt.deviceId == fixture.device.deviceID.rawValue)
        #expect(body.receipt.kind == .tap)
        #expect(body.receipt.scope == .physical)
        #expect(body.receipt.outcome == .performed)
        #expect(body.receipt.action.point == .init(x: 0.25, y: 0.75))
        #expect(body.receipt.resolution?.method == .explicitPoint)
        #expect(body.receipt.resolution?.point == .init(x: 0.25, y: 0.75))
        #expect(body.receipt.sequence == 1)
        #expect(body.metadata.correlationId == "corr-daemon-input")

        let idle = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(idle.refcount == 0)
        #expect(idle.owners.isEmpty)
        #expect(await fixture.adapter.recordedEvents().filter { $0.stage == .input }.count == 1)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Semantic target failures preserve the typed HTTP boundary and ready Session")
    func semanticFailure() async throws {
        let fixture = try makeFixture(inputFixture: FakeInputFixture(operation: { _ in
            throw TrailError(
                code: .targetNotFound,
                message: "No exact target matched.",
                details: [.init(key: "actionId", value: inputActionID)]
            )
        }))
        let handler = DaemonOpenAPIHandler(application: fixture.application)

        let output = try await handler.performInputAction(inputRequest(
            deviceID: fixture.device.deviceID.rawValue,
            protocolVersion: DaemonWireProtocol.currentText
        ))
        let failure = try #require(defaultOutput(output))

        #expect(failure.statusCode == 404)
        let error = try failure.response.body.json.error
        #expect(error.code == .targetNotFound)
        #expect(error.details == [.init(key: "actionId", value: inputActionID)])
        let idle = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(idle.state == .ready)
        #expect(idle.refcount == 0)
        #expect(idle.lastFailure == nil)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Synchronized Input receipt and explicit wait cross the same boundary")
    func synchronizationBoundary() async throws {
        let baseline = try synchronizationObservation(label: "Before")
        let changed = try synchronizationObservation(label: "After")
        let outputFixture = try synchronizationOutputFixture(baseline: baseline)
        let fixture = try makeFixture(outputFixture: outputFixture)
        let handler = DaemonOpenAPIHandler(
            application: fixture.application,
            correlationGenerator: FixedInputCorrelationID()
        )
        await fixture.adapter.setPerceptionSequence(
            [baseline, changed],
            applicationID: synchronizationApplicationID
        )

        let actionOutput = try await handler.performInputAction(inputRequest(
            deviceID: fixture.device.deviceID.rawValue,
            protocolVersion: DaemonWireProtocol.currentText,
            completionMode: .change,
            applicationID: synchronizationApplicationID
        ))
        let actionResponse = try #require(ok(actionOutput))
        let receipt = try actionResponse.body.json.receipt
        #expect(receipt.synchronization?.terminal == .changed)
        #expect(receipt.synchronization?.signal == .semantic)
        #expect(receipt.synchronization?.baseline?.deviceId == fixture.device.deviceID.rawValue)
        #expect(
            receipt.synchronization?.terminalSnapshot?.semanticFingerprint
                != receipt.synchronization?.baseline?.semanticFingerprint
        )

        await fixture.adapter.setPerceptionSequence(
            [changed, baseline],
            applicationID: synchronizationApplicationID
        )
        let waitOutput = try await handler.waitForSynchronization(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(
                deviceId: fixture.device.deviceID.rawValue,
                clientKind: .test,
                clientInstanceId: "daemon-sync-tests",
                applicationId: synchronizationApplicationID,
                policy: .init(
                    mode: .change,
                    applicationId: synchronizationApplicationID,
                    timeoutMilliseconds: 500,
                    pollIntervalMilliseconds: 10,
                    quietWindowMilliseconds: 20
                )
            ))
        ))
        guard case let .ok(waitResponse) = waitOutput else {
            Issue.record("Expected a successful synchronization wait")
            return
        }
        let result = try waitResponse.body.json.result
        #expect(result.terminal == .changed)
        #expect(result.signal == .semantic)
        #expect(result.changed)
        #expect(result.observationCount == 1)
        #expect(waitResponse.headers.xTrailProtocolVersion == DaemonWireProtocol.currentText)

        let idle = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(idle.refcount == 0)
        #expect(idle.owners.isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Maps visual-only policy, baseline, and result without semantic evidence")
    func visualSynchronizationMapping() throws {
        let deviceID = try DeviceID(
            namespace: .iOSSimulator,
            nativeIdentifier: "daemon-visual-device"
        )
        let baselineFingerprint = String(repeating: "b", count: 64)
        let wireRequest = Components.Schemas.SynchronizationWaitRequest(
            deviceId: deviceID.rawValue,
            clientKind: .test,
            clientInstanceId: "daemon-visual-tests",
            policy: .init(
                mode: .settled,
                signal: .visual,
                timeoutMilliseconds: 500,
                pollIntervalMilliseconds: 10,
                quietWindowMilliseconds: 20,
                visualDifferenceThresholdPermille: 37
            ),
            visualBaseline: .init(
                deviceId: deviceID.rawValue,
                sessionId: "session-r5",
                generation: 3,
                mutationSequence: 8,
                epoch: 2,
                sequence: 4,
                fingerprint: baselineFingerprint
            )
        )

        let request = try DaemonWireMapper.synchronizationWaitRequest(wireRequest)
        #expect(request.applicationID == nil)
        #expect(request.policy.signal == .visual)
        #expect(request.policy.visualDifferenceThresholdPermille == 37)
        #expect(request.baseline == nil)
        #expect(request.visualBaseline?.sequence == 4)

        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 320, height: 640),
            pixelSize: ScreenPixelSize(width: 320, height: 640),
            scale: 1
        )
        let terminalVisual = VisualObservation(
            sample: try PlatformVisualSample(
                epoch: ScreenStreamEpoch(rawValue: 2),
                sequence: 5,
                capturedAtMonotonicNanoseconds: 100,
                geometry: geometry,
                luma: Data(repeating: 0xCC, count: VisualObservationLimits.sampleByteCount)
            ),
            deviceID: deviceID,
            sessionID: "session-r5",
            generation: 3,
            mutationSequence: 9
        )
        let response = try DaemonWireMapper.synchronizationWaitResponse(
            SynchronizationResult(
                mode: .settled,
                signal: .visual,
                terminal: .settled,
                changed: true,
                observationCount: 3,
                visualBaseline: request.visualBaseline,
                terminalVisualObservation: terminalVisual,
                timing: .init(
                    firstChangeNanoseconds: 100,
                    settleNanoseconds: 300,
                    totalNanoseconds: 300
                )
            ),
            correlationID: "corr-visual",
            protocolVersion: .current
        )

        #expect(response.result.signal == .visual)
        #expect(response.result.baseline == nil)
        #expect(response.result.terminalSnapshot == nil)
        #expect(response.result.visualBaseline?.fingerprint == baselineFingerprint)
        #expect(response.result.terminalVisualObservation?.sequence == 5)
    }

    @Test("An acknowledged action whose settle was interrupted maps without evidence; a settled one still needs it")
    func interruptedSettleMapsWithoutEvidence() throws {
        let timing = SynchronizationTiming(
            firstChangeNanoseconds: nil,
            settleNanoseconds: nil,
            totalNanoseconds: 10
        )
        // What `SessionSlot.interruptedSynchronization` returns when the generation retired after
        // dispatch and before any baseline or terminal read: the action happened, nothing observed.
        let interrupted = SynchronizationResult(
            mode: .settled,
            signal: .semantic,
            terminal: .failed,
            changed: false,
            observationCount: 0,
            timing: timing,
            failureCode: .sessionStale
        )
        let response = try DaemonWireMapper.synchronizationWaitResponse(
            interrupted,
            correlationID: "corr-interrupted",
            protocolVersion: .current
        )
        #expect(response.result.terminal == .failed)
        #expect(response.result.baseline == nil)
        #expect(response.result.terminalSnapshot == nil)

        // The guarantee for a result that claims to have settled stays.
        let unproven = SynchronizationResult(
            mode: .settled,
            signal: .semantic,
            terminal: .settled,
            changed: true,
            observationCount: 2,
            timing: timing
        )
        #expect(throws: TrailError.self) {
            _ = try DaemonWireMapper.synchronizationWaitResponse(
                unproven,
                correlationID: "corr-unproven",
                protocolVersion: .current
            )
        }
    }
}

private let inputActionID = "11111111-2222-4333-8444-555555555555"
private let synchronizationApplicationID = "app.trail.sync"

private struct DaemonInputFixture {
    let device: DeviceDescriptor
    let adapter: FakeSessionAdapter
    let application: DaemonApplication
}

private func makeFixture(
    inputFixture: FakeInputFixture? = nil,
    outputFixture: FakeOutputFixture? = nil
) throws -> DaemonInputFixture {
    let device = try DeviceDescriptor(
        deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "daemon-input-device"),
        platform: .iOS,
        environment: .simulator,
        name: "Input iPhone",
        runtime: "iOS Test",
        observedState: .started,
        bootIdentity: "daemon-input-boot",
        observedMonotonicNanoseconds: 100
    )
    let point = try NormalizedPoint(x: 0.25, y: 0.75)
    let geometry = try ScreenGeometry(
        viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 390, height: 844),
        pixelSize: ScreenPixelSize(width: 1170, height: 2532),
        scale: 3
    )
    let fixture = inputFixture ?? FakeInputFixture(result: PlatformActionResult(
        resolution: InputResolution(
            method: .explicitPoint,
            point: point,
            geometry: geometry
        ),
        resolutionNanoseconds: 20,
        dispatchNanoseconds: 30
    ))
    let adapter = FakeSessionAdapter(
        devices: [device],
        outputFixture: outputFixture,
        inputFixture: fixture
    )
    let service = try DaemonRuntimeService(
        daemonBootID: "daemon-input",
        adapters: [adapter]
    )
    return DaemonInputFixture(
        device: device,
        adapter: adapter,
        application: DaemonApplication(runtimeService: service)
    )
}

private func inputRequest(
    deviceID: String,
    protocolVersion: String,
    completionMode: Components.Schemas.SynchronizationMode = .dispatch,
    applicationID: String? = nil
) -> Operations.PerformInputAction.Input {
    .init(
        headers: .init(xTrailProtocolVersion: protocolVersion),
        body: .json(.init(
            deviceId: deviceID,
            clientKind: .test,
            clientInstanceId: "daemon-input-tests",
            actionId: inputActionID,
            action: .PhysicalTapAction(.init(
                scope: .physical,
                kind: .tap,
                point: .init(x: 0.25, y: 0.75)
            )),
            completion: .init(
                mode: completionMode,
                applicationId: applicationID,
                timeoutMilliseconds: 10_000,
                pollIntervalMilliseconds: 100,
                quietWindowMilliseconds: 300
            )
        ))
    )
}

private func synchronizationObservation(
    label: String
) throws -> PlatformPerceptionObservation {
    let geometry = try ScreenGeometry(
        viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 390, height: 844),
        pixelSize: ScreenPixelSize(width: 1170, height: 2532),
        scale: 3
    )
    return PlatformPerceptionObservation(
        applicationID: synchronizationApplicationID,
        geometry: geometry,
        nodes: [
            PlatformPerceptionNode(
                index: 0,
                parentIndex: nil,
                role: .application,
                platformRole: "Application",
                label: label,
                frameInScreenPoints: geometry.viewportInScreenPoints,
                enabled: true
            ),
        ]
    )
}

private func synchronizationOutputFixture(
    baseline: PlatformPerceptionObservation
) throws -> FakeOutputFixture {
    FakeOutputFixture(
        screen: baseline.geometry,
        screenshot: try PlatformScreenshot(
            png: synchronizationPNGHeader(width: 1170, height: 2532),
            geometry: baseline.geometry,
            sha256: String(repeating: "a", count: 64)
        ),
        perceptionByApplicationID: [synchronizationApplicationID: baseline]
    )
}

private func synchronizationPNGHeader(width: UInt32, height: UInt32) -> Data {
    var bytes: [UInt8] = [
        137, 80, 78, 71, 13, 10, 26, 10,
        0, 0, 0, 13,
        73, 72, 68, 82,
    ]
    bytes.append(contentsOf: [
        UInt8((width >> 24) & 0xff), UInt8((width >> 16) & 0xff),
        UInt8((width >> 8) & 0xff), UInt8(width & 0xff),
        UInt8((height >> 24) & 0xff), UInt8((height >> 16) & 0xff),
        UInt8((height >> 8) & 0xff), UInt8(height & 0xff),
    ])
    return Data(bytes)
}

private func ok(
    _ output: Operations.PerformInputAction.Output
) -> Operations.PerformInputAction.Output.Ok? {
    if case let .ok(value) = output { value } else { nil }
}

private func defaultOutput(
    _ output: Operations.PerformInputAction.Output
) -> (statusCode: Int, response: Components.Responses.ErrorResponse)? {
    if case let .default(statusCode, response) = output {
        (statusCode, response)
    } else {
        nil
    }
}

private struct FixedInputCorrelationID: DaemonCorrelationIDGenerating {
    func makeCorrelationID() -> String { "corr-daemon-input" }
}
