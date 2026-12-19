import Foundation
import Testing
import TrailAPITypes
@testable import TrailClient

let currentInputProtocolText = TrailProtocolVersion.current.description
let currentInputWireProtocol = Components.Schemas.ProtocolVersion(
    major: Int(TrailProtocolVersion.current.major),
    minor: Int(TrailProtocolVersion.current.minor)
)

@Suite("TrailClient R3 Input wire")
struct TrailClientInputWireTests {
    @Test("Public Codable value types revalidate invariants while decoding")
    func publicModelDecoding() {
        let decoder = JSONDecoder()
        #expect(throws: TrailClientError.self) {
            try decoder.decode(
                NormalizedPoint.self,
                from: Data(#"{"x":1.1,"y":0.5}"#.utf8)
            )
        }
        #expect(throws: TrailClientError.self) {
            try decoder.decode(
                InputDuration.self,
                from: Data(#"{"milliseconds":10001}"#.utf8)
            )
        }
        #expect(throws: TrailClientError.self) {
            try decoder.decode(ElementQuery.self, from: Data(#"{"index":0}"#.utf8))
        }
        do {
            let legacyPolicy = try decoder.decode(
                InputCompletionPolicy.self,
                from: Data(#"{"mode":"change","timeoutMilliseconds":500,"pollIntervalMilliseconds":10,"quietWindowMilliseconds":20}"#.utf8)
            )
            #expect(legacyPolicy.signal == .semantic)
            #expect(legacyPolicy.visualDifferenceThresholdPermille == 20)
        } catch {
            Issue.record("Unexpected legacy policy decoding error: \(error)")
        }
    }

    @Test("Every public Input variant maps to one exact wire union case", arguments: InputVariant.allCases)
    fileprivate func actionUnion(variant: InputVariant) throws {
        let wire = GeneratedModelMapper.inputAction(try variant.action())
        #expect(variant.matches(wire))
    }

    @Test("A key's modifiers ride the wire in stable order; a bare key omits them")
    func pressKeyModifiersOnTheWire() {
        guard case let .PhysicalPressKeyAction(chord) = GeneratedModelMapper.inputAction(
            .physical(.pressKey(.return, modifiers: [.command, .shift]))
        ) else {
            Issue.record("Expected a pressKey wire action")
            return
        }
        #expect(chord.modifiers == [.shift, .command])
        guard case let .PhysicalPressKeyAction(bare) = GeneratedModelMapper.inputAction(
            .physical(.pressKey(.return))
        ) else {
            Issue.record("Expected a pressKey wire action")
            return
        }
        #expect(bare.modifiers == nil)
    }

    @Test("Scroll sends the whole request on the current protocol and publishes the outcome")
    func scrollRequestAndResult() async throws {
        let api = InputAPIStub()
        let wire = OpenAPIWireClient(api: api)
        let request = try ScrollRequest(
            applicationID: inputApplicationID,
            until: ElementWaitCondition(query: ElementQuery(value: "Pagar"), until: .actionable),
            direction: .down,
            within: ElementQuery(accessibilityIdentifier: "list"),
            maxSwipes: 7,
            timeoutMilliseconds: 5_000
        )

        let result = try await wire.scroll(
            deviceID: inputDeviceID,
            request: request,
            clientKind: .mcp,
            clientInstanceID: "mcp-scroll",
            agentEvidence: false
        )

        #expect(result.scroll.swipes == 4)
        #expect(result.scroll.direction == .down)
        #expect(result.scroll.containerID == "node-5")
        #expect(result.element?.state == .actionable)
        #expect(result.element?.satisfied == true)
        #expect(result.applicationID == inputApplicationID)

        let sent = try #require(await api.scrolls().first)
        #expect(sent.headers.xTrailProtocolVersion == TrailProtocolVersion.current.description)
        guard case let .json(body) = sent.body else {
            Issue.record("Expected a JSON body")
            return
        }
        #expect(body.deviceId == inputDeviceID)
        #expect(body.clientKind == .mcp)
        #expect(body.clientInstanceId == "mcp-scroll")
        #expect(body.applicationId == inputApplicationID)
        #expect(body.until?.until == .actionable)
        #expect(body.until?.query.value == "Pagar")
        #expect(body.direction == .down)
        #expect(body.within?.accessibilityIdentifier == "list")
        #expect(body.maxSwipes == 7)
        #expect(body.timeoutMs == 5_000)
        #expect(body.perceptionProjection == nil)
    }

    @Test("The agent scroll asks for the agent projection")
    func scrollAgentProjection() async throws {
        let api = InputAPIStub()
        let wire = OpenAPIWireClient(api: api)

        _ = try await wire.scroll(
            deviceID: inputDeviceID,
            request: ScrollRequest(),
            clientKind: .mcp,
            clientInstanceID: "mcp-scroll",
            agentEvidence: true
        )

        let sent = try #require(await api.scrolls().first)
        guard case let .json(body) = sent.body else {
            Issue.record("Expected a JSON body")
            return
        }
        #expect(body.perceptionProjection == .agent)
        #expect(body.until == nil)
    }

    @Test("A typed field echo maps, and a secure echo carrying a value is refused (D3)")
    func typedFieldShape() throws {
        let echo = try GeneratedModelMapper.typedFieldReading(.init(
            value: "GRU",
            secure: false,
            clipped: false
        ))
        #expect(echo == TypedFieldReading(value: "GRU", secure: false))
        let secure = try GeneratedModelMapper.typedFieldReading(.init(secure: true, clipped: false))
        #expect(secure.secure)
        #expect(secure.value == nil)
        #expect(throws: TrailClientError.self) {
            try GeneratedModelMapper.typedFieldReading(.init(value: "hunter2", secure: true, clipped: false))
        }
        #expect(throws: TrailClientError.self) {
            try GeneratedModelMapper.typedFieldReading(.init(secure: false, clipped: true))
        }
    }

    @Test("A wait without a completed read keeps provenance but shows no previous screen or frame")
    func noReadDuringWait() throws {
        var result = sampleSynchronizationResult(terminal: .timedOut)
        result.changed = false
        result.timing.firstChangeNanoseconds = nil
        result.observationCount = 0
        result.signal = .semanticAndVisual
        result.visualBaseline = sampleWireVisualReference(sequence: 4, fingerprint: String(repeating: "b", count: 64))
        result.visualBaseline?.sessionId = try #require(result.baseline?.sessionId)
        result.terminalVisualObservation = result.visualBaseline
        let wait = try GeneratedModelMapper.synchronizationResult(result)
        #expect(wait.baseline != nil)
        #expect(wait.visualBaseline != nil)
        #expect(wait.terminalSnapshot == nil)
        #expect(wait.terminalVisualObservation == nil)
        #expect(SynchronizationBrief(wait).screen == nil)

        result.observationCount = 1
        let read = try GeneratedModelMapper.synchronizationResult(result)
        #expect(read.terminalSnapshot != nil)
        #expect(read.terminalVisualObservation != nil)

        result.observationCount = 0
        result.terminalSnapshot?.generation = 4
        #expect(throws: TrailClientError.self) { try GeneratedModelMapper.synchronizationResult(result) }
    }

    @Test("A directed tap can dismiss a system surface without relaxing wait provenance")
    func dismissedSurface() throws {
        var result = sampleSynchronizationResult(terminal: .settled)
        result.terminalSnapshot?.applicationId = "com.example.returned"
        let output = sampleInputOutput(synchronization: result)
        guard case let .ok(ok) = output, case let .json(response) = ok.body else {
            Issue.record("Expected a tap receipt")
            return
        }
        let receipt = try GeneratedModelMapper.actionReceipt(response)
        #expect(receipt.synchronization?.terminalSnapshot?.applicationID == "com.example.returned")
        #expect(throws: TrailClientError.self) { try GeneratedModelMapper.synchronizationResult(result) }
        #expect(throws: TrailClientError.self) {
            try GeneratedModelMapper.synchronizationResult(result, afterTapOn: "com.example.other")
        }
        result.terminalSnapshot?.generation = 4
        #expect(throws: TrailClientError.self) {
            try GeneratedModelMapper.synchronizationResult(result, afterTapOn: inputApplicationID)
        }
    }

    @Test("Synchronized Input and explicit wait carry the same typed policy and result")
    func synchronizationWire() async throws {
        let inputAPI = InputCoreAPIStub(output: sampleInputOutput(
            synchronization: sampleSynchronizationResult(terminal: .settled)
        ))
        let api = InputAPIStub()
        let wire = OpenAPIWireClient(api: api, core: CoreOpenAPIWire(api: inputAPI))
        let policy = try InputCompletionPolicy(
            mode: .settled,
            applicationID: inputApplicationID,
            timeoutMilliseconds: 2_000,
            pollIntervalMilliseconds: 50,
            quietWindowMilliseconds: 200
        )
        let action = InputAction.element(.tap(
            application: try ApplicationTarget(identifier: inputApplicationID),
            query: try ElementQuery(value: "Continue")
        ))

        let receipt = try await wire.performInput(
            deviceID: inputDeviceID,
            clientKind: .test,
            clientInstanceID: "test-r4",
            actionID: inputActionID,
            action: action,
            completion: policy
        )
        #expect(receipt.synchronization?.terminal == .settled)
        #expect(receipt.synchronization?.observationCount == 3)

        let wait = try await wire.waitForSynchronization(
            deviceID: inputDeviceID,
            applicationID: inputApplicationID,
            clientKind: .test,
            clientInstanceID: "test-r4",
            policy: policy,
            baseline: receipt.synchronization?.baseline,
            visualBaseline: nil
        )
        #expect(wait.synchronization.terminal == .changed)
        #expect(try #require(wait.synchronization.terminalSnapshot).semanticFingerprint == inputChangedFingerprint)

        let input = try #require(await inputAPI.inputs().first)
        guard case let .json(inputBody) = input.body else { return }
        #expect(inputBody.completion.mode == .settled)
        #expect(inputBody.completion.signal == .semantic)
        #expect(inputBody.completion.visualDifferenceThresholdPermille == 20)
        #expect(inputBody.completion.timeoutMilliseconds == 2_000)
        #expect(inputBody.completion.quietWindowMilliseconds == 200)

        let waitInput = try #require(await api.waitInputs().first)
        guard case let .json(waitBody) = waitInput.body else { return }
        #expect(waitBody.policy.mode == .settled)
        #expect(waitBody.baseline?.semanticFingerprint == inputBaselineFingerprint)
        #expect(waitInput.headers.xTrailProtocolVersion == currentInputProtocolText)
    }

    @Test("A settled wait with no baseline on an already still screen decodes as unchanged (D2)")
    func settledWithoutChange() async throws {
        var still = sampleSynchronizationResult(terminal: .settled)
        still.changed = false
        still.timing = .init(settleNanoseconds: 300, totalNanoseconds: 300)
        let api = InputAPIStub(waitOutput: .ok(.init(
            headers: .init(xTrailProtocolVersion: currentInputProtocolText),
            body: .json(.init(result: still, metadata: inputWireMetadata()))
        )))
        let wire = OpenAPIWireClient(api: api)

        let wait = try await wire.waitForSynchronization(
            deviceID: inputDeviceID,
            applicationID: inputApplicationID,
            clientKind: .test,
            clientInstanceID: "test-d2",
            policy: try InputCompletionPolicy(mode: .settled, applicationID: inputApplicationID),
            baseline: nil,
            visualBaseline: nil
        )

        #expect(wait.synchronization.terminal == .settled)
        #expect(!wait.synchronization.changed)
    }

    @Test("Visual wait crosses the current protocol without semantic application or evidence")
    func visualSynchronizationWire() async throws {
        let baseline = sampleVisualReference(sequence: 4, fingerprint: String(repeating: "b", count: 64))
        let api = InputAPIStub(waitOutput: sampleVisualWaitOutput())
        let wire = OpenAPIWireClient(api: api)
        let policy = try InputCompletionPolicy(
            mode: .settled,
            signal: .visual,
            timeoutMilliseconds: 2_000,
            pollIntervalMilliseconds: 50,
            quietWindowMilliseconds: 200,
            visualDifferenceThresholdPermille: 42
        )

        let wait = try await wire.waitForSynchronization(
            deviceID: inputDeviceID,
            applicationID: nil,
            clientKind: .test,
            clientInstanceID: "test-r5",
            policy: policy,
            baseline: nil,
            visualBaseline: baseline
        )

        #expect(wait.synchronization.signal == .visual)
        #expect(wait.synchronization.baseline == nil)
        #expect(wait.synchronization.terminalSnapshot == nil)
        #expect(wait.synchronization.visualBaseline == baseline)
        #expect(wait.synchronization.terminalVisualObservation?.sequence == 5)

        let input = try #require(await api.waitInputs().first)
        guard case let .json(body) = input.body else { return }
        #expect(input.headers.xTrailProtocolVersion == currentInputProtocolText)
        #expect(body.applicationId == nil)
        #expect(body.policy.signal == .visual)
        #expect(body.policy.visualDifferenceThresholdPermille == 42)
        #expect(body.baseline == nil)
        #expect(body.visualBaseline?.sequence == 4)
    }
}

private enum InputVariant: CaseIterable, Sendable {
    case physicalTap, elementTap, physicalDoubleTap, elementDoubleTap
    case physicalLongPress, elementLongPress, swipe, drag
    case focusedType, elementType, elementFill, elementClear, key, home, back

    func action() throws -> InputAction {
        let point = try NormalizedPoint(x: 0.25, y: 0.75)
        let end = try NormalizedPoint(x: 0.75, y: 0.25)
        let short = try InputDuration(milliseconds: 300)
        let long = try InputDuration(milliseconds: 650)
        let query = try ElementQuery(accessibilityIdentifier: "continue")
        let application = try ApplicationTarget(identifier: inputApplicationID)
        return switch self {
        case .physicalTap: .physical(.tap(point: point))
        case .elementTap: .element(.tap(application: application, query: query))
        case .physicalDoubleTap: .physical(.doubleTap(point: point))
        case .elementDoubleTap:
            .element(.doubleTap(application: application, query: query))
        case .physicalLongPress: .physical(.longPress(point: point, duration: long))
        case .elementLongPress:
            .element(.longPress(
                application: application,
                query: query,
                duration: long
            ))
        case .swipe: .physical(.swipe(from: point, to: end, duration: short))
        case .drag:
            .physical(.drag(
                from: point,
                to: end,
                holdDuration: short,
                moveDuration: short
            ))
        case .focusedType: .physical(.typeFocused(text: "Trail 👣"))
        case .elementType:
            .element(.type(
                application: application,
                query: query,
                text: "Trail 👣"
            ))
        case .elementFill:
            .element(.fill(application: application, query: query, text: "Trail 👣"))
        case .elementClear:
            .element(.fill(application: application, query: query, text: ""))
        case .key: .physical(.pressKey(.return))
        case .home: .physical(.home)
        case .back: .physical(.back(bestEffort: false))
        }
    }

    func matches(_ source: Components.Schemas.InputAction) -> Bool {
        switch (self, source) {
        case (.physicalTap, .PhysicalTapAction),
             (.elementTap, .ElementTapAction),
             (.physicalDoubleTap, .PhysicalDoubleTapAction),
             (.elementDoubleTap, .ElementDoubleTapAction),
             (.physicalLongPress, .PhysicalLongPressAction),
             (.elementLongPress, .ElementLongPressAction),
             (.swipe, .PhysicalSwipeAction),
             (.drag, .PhysicalDragAction),
             (.focusedType, .PhysicalTypeAction),
             (.elementType, .ElementTypeAction),
             (.elementFill, .ElementFillAction),
             (.elementClear, .ElementFillAction),
             (.key, .PhysicalPressKeyAction),
             (.home, .PhysicalHomeAction),
             (.back, .PhysicalBackAction):
            true
        default:
            false
        }
    }
}

let inputDeviceID = "ios-simulator:11111111-2222-3333-4444-555555555555"
let inputApplicationID = "com.example.Sample"
let inputActionID = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
private let inputStableID = "stable-" + String(repeating: "1", count: 64)
private let inputBaselineFingerprint = String(repeating: "a", count: 64)
private let inputChangedFingerprint = String(repeating: "b", count: 64)

private actor InputAPIStub: APIProtocol {
    private let waitOutput: Operations.WaitForSynchronization.Output
    private var recordedScrolls: [Operations.ScrollUntil.Input] = []
    private var recordedWaitInputs: [Operations.WaitForSynchronization.Input] = []

    init(waitOutput: Operations.WaitForSynchronization.Output = sampleWaitOutput()) {
        self.waitOutput = waitOutput
    }

    /// Input is a core operation: its tests go through `InputCoreAPIStub`.
    func performInputAction(
        _ input: Operations.PerformInputAction.Input
    ) async throws -> Operations.PerformInputAction.Output {
        throw InputAPIUnexpectedCall()
    }

    func scrolls() -> [Operations.ScrollUntil.Input] { recordedScrolls }

    func scrollUntil(
        _ input: Operations.ScrollUntil.Input
    ) async throws -> Operations.ScrollUntil.Output {
        recordedScrolls.append(input)
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: currentInputProtocolText),
            body: .json(.init(
                deviceId: inputDeviceID,
                applicationId: inputApplicationID,
                scroll: .init(swipes: 4, direction: .down, containerId: "node-5", reachedEnd: false),
                element: .init(
                    until: .actionable,
                    satisfied: true,
                    state: .actionable,
                    candidateCount: 1
                ),
                metadata: inputWireMetadata()
            ))
        ))
    }
    func waitInputs() -> [Operations.WaitForSynchronization.Input] { recordedWaitInputs }

    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        throw InputAPIUnexpectedCall()
    }

    func listDevices(_ input: Operations.ListDevices.Input) async throws -> Operations.ListDevices.Output {
        throw InputAPIUnexpectedCall()
    }

    func listSessions(_ input: Operations.ListSessions.Input) async throws -> Operations.ListSessions.Output {
        throw InputAPIUnexpectedCall()
    }

    func probeSession(_ input: Operations.ProbeSession.Input) async throws -> Operations.ProbeSession.Output {
        throw InputAPIUnexpectedCall()
    }

    func getScreenInfo(_ input: Operations.GetScreenInfo.Input) async throws -> Operations.GetScreenInfo.Output {
        throw InputAPIUnexpectedCall()
    }

    func captureScreenImage(_ input: Operations.CaptureScreenImage.Input) async throws -> Operations.CaptureScreenImage.Output {
        throw InputAPIUnexpectedCall()
    }

    func capturePerceptionSnapshot(
        _ input: Operations.CapturePerceptionSnapshot.Input
    ) async throws -> Operations.CapturePerceptionSnapshot.Output {
        throw InputAPIUnexpectedCall()
    }

    func waitForSynchronization(
        _ input: Operations.WaitForSynchronization.Input
    ) async throws -> Operations.WaitForSynchronization.Output {
        recordedWaitInputs.append(input)
        return waitOutput
    }

    func shutdownDaemon(
        _ input: Operations.ShutdownDaemon.Input
    ) async throws -> Operations.ShutdownDaemon.Output {
        throw InputAPIUnexpectedCall()
    }
}

struct InputAPIUnexpectedCall: Error {}

private func sampleWaitOutput() -> Operations.WaitForSynchronization.Output {
    .ok(.init(
        headers: .init(xTrailProtocolVersion: currentInputProtocolText),
        body: .json(.init(
            result: sampleSynchronizationResult(terminal: .changed),
            metadata: inputWireMetadata()
        ))
    ))
}

private func sampleSynchronizationResult(
    terminal: Components.Schemas.SynchronizationTerminal
) -> Components.Schemas.SynchronizationResult {
    .init(
        mode: terminal == .settled ? .settled : .change,
        terminal: terminal,
        changed: true,
        observationCount: 3,
        baseline: .init(
            snapshotId: "snapshot-baseline",
            deviceId: inputDeviceID,
            applicationId: inputApplicationID,
            sessionId: "session-r3",
            generation: 3,
            mutationSequence: 8,
            semanticFingerprint: inputBaselineFingerprint
        ),
        terminalSnapshot: sampleSynchronizationSnapshot(),
        timing: .init(
            firstChangeNanoseconds: 100,
            settleNanoseconds: terminal == .settled ? 300 : nil,
            totalNanoseconds: terminal == .settled ? 300 : 100
        )
    )
}

private func sampleVisualWaitOutput() -> Operations.WaitForSynchronization.Output {
    .ok(.init(
        headers: .init(xTrailProtocolVersion: currentInputProtocolText),
        body: .json(.init(
            result: .init(
                mode: .settled,
                signal: .visual,
                terminal: .settled,
                changed: true,
                observationCount: 3,
                visualBaseline: sampleWireVisualReference(
                    sequence: 4,
                    fingerprint: String(repeating: "b", count: 64)
                ),
                terminalVisualObservation: sampleWireVisualReference(
                    sequence: 5,
                    fingerprint: String(repeating: "c", count: 64)
                ),
                timing: .init(
                    firstChangeNanoseconds: 100,
                    settleNanoseconds: 300,
                    totalNanoseconds: 300
                )
            ),
            metadata: inputWireMetadata()
        ))
    ))
}

private func sampleVisualReference(
    sequence: UInt64,
    fingerprint: String
) -> VisualObservationReference {
    .init(
        deviceID: inputDeviceID,
        sessionID: "session-r5",
        generation: 3,
        mutationSequence: 8,
        epoch: 2,
        sequence: sequence,
        fingerprint: fingerprint
    )
}

private func sampleWireVisualReference(
    sequence: Int,
    fingerprint: String
) -> Components.Schemas.VisualObservationReference {
    .init(
        deviceId: inputDeviceID,
        sessionId: "session-r5",
        generation: 3,
        mutationSequence: 8,
        epoch: 2,
        sequence: sequence,
        fingerprint: fingerprint
    )
}

private func sampleSynchronizationSnapshot() -> Components.Schemas.PerceptionSnapshotResponse {
    .init(
        snapshotId: "snapshot-changed",
        projection: .canonical,
        deviceId: inputDeviceID,
        applicationId: inputApplicationID,
        geometry: .init(
            viewportInScreenPoints: .init(x: 0, y: 0, width: 390, height: 844),
            pixelSize: .init(width: 1170, height: 2532),
            scale: 3,
            orientation: .portrait
        ),
        quality: .complete,
        truncated: false,
        elements: [
            .init(
                elementId: "node-0",
                stableId: inputStableID,
                index: 0,
                depth: 0,
                role: .application,
                platformRole: "Application",
                frameInScreenPoints: .init(x: 0, y: 0, width: 390, height: 844),
                enabled: true
            ),
        ],
        sessionId: "session-r3",
        generation: 3,
        mutationSequence: 9,
        capturedAtMonotonicNanoseconds: 500,
        semanticFingerprint: inputChangedFingerprint,
        metadata: inputWireMetadata()
    )
}

private func inputWireMetadata() -> Components.Schemas.ResponseMetadata {
    .init(
        protocolVersion: currentInputWireProtocol,
        correlationId: "corr-input"
    )
}
