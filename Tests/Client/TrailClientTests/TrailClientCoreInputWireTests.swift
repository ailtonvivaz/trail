import Foundation
import Testing
import TrailCoreAPI

@testable import TrailClient

/// The Input operation of the core slice, through `CoreOpenAPIWire` over a stub of the core client.
@Suite("TrailClient R3 Input wire (core)")
struct TrailClientCoreInputWireTests {
    @Test("scrollIntoView is sent only when asked")
    func inputScrollIntoViewFlag() async throws {
        let api = InputCoreAPIStub()
        let wire = CoreOpenAPIWire(api: api)
        let action = InputAction.element(.tap(
            application: try ApplicationTarget(identifier: inputApplicationID),
            query: try ElementQuery(accessibilityIdentifier: "continue")
        ))

        for scrollIntoView in [false, true] {
            _ = try await wire.performInput(
                deviceID: inputDeviceID,
                clientKind: .cli,
                clientInstanceID: "cli-r3",
                actionID: inputActionID,
                action: action,
                completion: .dispatch,
                scrollIntoView: scrollIntoView
            )
        }

        let inputs = await api.inputs()
        let flags = try inputs.map { input -> Bool? in
            guard case let .json(body) = input.body else { throw InputAPIUnexpectedCall() }
            return body.scrollIntoView
        }
        #expect(flags == [nil, true])
    }

    @Test("Input uses the current protocol and publishes a validated receipt")
    func requestAndReceipt() async throws {
        let api = InputCoreAPIStub()
        let wire = CoreOpenAPIWire(api: api)
        let action = InputAction.element(.tap(
            application: try ApplicationTarget(identifier: inputApplicationID),
            query: try ElementQuery(accessibilityIdentifier: "continue")
        ))

        let receipt = try await wire.performInput(
            deviceID: inputDeviceID,
            clientKind: .cli,
            clientInstanceID: "cli-r3",
            actionID: inputActionID,
            action: action,
            completion: .dispatch
        )

        #expect(receipt.actionID == inputActionID)
        #expect(receipt.deviceID == inputDeviceID)
        #expect(receipt.kind == .tap)
        #expect(receipt.scope == .element)
        #expect(receipt.resolution?.method == .liveResolvedPoint)
        #expect(receipt.metadata.protocolVersion == .current)

        let input = try #require(await api.inputs().first)
        #expect(input.headers.xTrailProtocolVersion == currentInputProtocolText)
        switch input.body {
        case let .json(body):
            #expect(body.deviceId == inputDeviceID)
            #expect(body.clientKind == .cli)
            #expect(body.clientInstanceId == "cli-r3")
            #expect(body.actionId == inputActionID)
            #expect(body.completion.mode == .dispatch)
            guard case let .ElementTapAction(value) = body.action else {
                Issue.record("Expected an element tap wire case")
                return
            }
            #expect(value.application.kind == .identifier)
            #expect(value.application.identifier == inputApplicationID)
            #expect(value.query.accessibilityIdentifier == "continue")
        }
    }

    @Test("A fill crosses the wire with its text, even empty, and returns its verification")
    func fillRoundTrip() async throws {
        let api = InputCoreAPIStub(output: sampleFillOutput(fillVerification: .init(
            outcome: .transformed,
            observedValue: "123.456.789-09"
        )))
        let wire = CoreOpenAPIWire(api: api)
        let receipt = try await wire.performInput(
            deviceID: inputDeviceID,
            clientKind: .mcp,
            clientInstanceID: "mcp-fill",
            actionID: inputActionID,
            action: .element(.fill(
                application: try ApplicationTarget(identifier: inputApplicationID),
                query: try ElementQuery(accessibilityIdentifier: "cpf"),
                text: ""
            )),
            completion: .dispatch
        )
        #expect(receipt.kind == .fill)
        #expect(receipt.action.textUTF8ByteCount == 11)
        #expect(receipt.fillVerification == FillVerification(
            outcome: .transformed,
            observedValue: "123.456.789-09"
        ))
        let input = try #require(await api.inputs().first)
        guard case let .json(body) = input.body, case let .ElementFillAction(value) = body.action
        else {
            Issue.record("Expected an element fill wire case")
            return
        }
        #expect(value.text == "")
        #expect(value.query.accessibilityIdentifier == "cpf")
    }

    @Test("An unverifiable fill keeps its reason and a malformed verification is refused")
    func fillVerificationShape() async throws {
        let unverifiable = try await CoreOpenAPIWire(api: InputCoreAPIStub(
            output: sampleFillOutput(fillVerification: .init(
                outcome: .unverifiable,
                unverifiableReason: .secureField
            ))
        )).performInput(
            deviceID: inputDeviceID,
            clientKind: .cli,
            clientInstanceID: "cli-fill",
            actionID: inputActionID,
            action: .element(.fill(
                application: try ApplicationTarget(identifier: inputApplicationID),
                query: try ElementQuery(accessibilityIdentifier: "cpf"),
                text: "secret"
            )),
            completion: .dispatch
        )
        #expect(unverifiable.fillVerification?.unverifiableReason == .secureField)
        #expect(unverifiable.fillVerification?.observedValue == nil)

        let invalid = await #expect(throws: TrailClientError.self) {
            try await CoreOpenAPIWire(api: InputCoreAPIStub(
                output: sampleFillOutput(fillVerification: .init(
                    outcome: .matched,
                    unverifiableReason: .unreadable
                ))
            )).performInput(
                deviceID: inputDeviceID,
                clientKind: .cli,
                clientInstanceID: "cli-fill",
                actionID: inputActionID,
                action: .element(.fill(
                    application: try ApplicationTarget(identifier: inputApplicationID),
                    query: try ElementQuery(accessibilityIdentifier: "cpf"),
                    text: "x"
                )),
                completion: .dispatch
            )
        }
        #expect(invalid?.code == .protocolMismatch)
    }

    @Test("A human device selector may resolve to a canonical receipt identity")
    func selectorResolvesToCanonicalDevice() async throws {
        let canonicalDeviceID = "ios-simulator:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let api = InputCoreAPIStub(output: sampleInputOutput(deviceID: canonicalDeviceID))
        let wire = CoreOpenAPIWire(api: api)

        let receipt = try await wire.performInput(
            deviceID: "7219",
            clientKind: .cli,
            clientInstanceID: "cli-selector-test",
            actionID: inputActionID,
            action: .element(.tap(
                application: .foreground,
                query: try ElementQuery(value: "Continue")
            )),
            completion: .dispatch
        )

        #expect(receipt.deviceID == canonicalDeviceID)
        let input = try #require(await api.inputs().first)
        guard case let .json(body) = input.body else { return }
        #expect(body.deviceId == "7219")
    }

    @Test("Unknown action outcome remains typed and is never converted to success")
    func unknownOutcomeError() async {
        let api = InputCoreAPIStub(output: .default(
            statusCode: 502,
            .init(
                headers: .init(xTrailProtocolVersion: currentInputProtocolText),
                body: .json(.init(
                    ok: false,
                    error: .init(
                        code: .actionOutcomeUnknown,
                        message: "The acknowledgement was lost.",
                        retryable: false,
                        correlationId: "corr-unknown",
                        details: [.init(key: "actionId", value: inputActionID)],
                        causes: []
                    )
                ))
            )
        ))
        let wire = CoreOpenAPIWire(api: api)

        do {
            _ = try await wire.performInput(
                deviceID: inputDeviceID,
                clientKind: .test,
                clientInstanceID: "test-r3",
                actionID: inputActionID,
                action: .physical(.home),
                completion: .dispatch
            )
            Issue.record("Expected action_outcome_unknown")
        } catch let error as TrailClientError {
            #expect(error.code == .actionOutcomeUnknown)
            #expect(error.correlationID == "corr-unknown")
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        #expect(await api.inputs().count == 1)
    }
}

actor InputCoreAPIStub: TrailCoreAPI.APIProtocol {
    private let output: Operations.PerformInputAction.Output
    private var recordedInputs: [Operations.PerformInputAction.Input] = []

    init(output: Operations.PerformInputAction.Output = sampleInputOutput()) {
        self.output = output
    }

    func performInputAction(
        _ input: Operations.PerformInputAction.Input
    ) async throws -> Operations.PerformInputAction.Output {
        recordedInputs.append(input)
        return output
    }

    func inputs() -> [Operations.PerformInputAction.Input] { recordedInputs }
}

func sampleFillOutput(
    fillVerification: Components.Schemas.FillVerification
) -> Operations.PerformInputAction.Output {
    .ok(.init(
        headers: .init(xTrailProtocolVersion: currentInputProtocolText),
        body: .json(.init(
            receipt: .init(
                actionId: inputActionID,
                deviceId: inputDeviceID,
                sessionId: "session-r3",
                generation: 3,
                sequence: 9,
                kind: .fill,
                scope: .element,
                outcome: .performed,
                action: .init(
                    kind: .fill,
                    scope: .element,
                    application: .init(kind: .identifier, identifier: inputApplicationID),
                    query: .init(accessibilityIdentifier: "cpf"),
                    textUTF8ByteCount: 11
                ),
                timing: .init(
                    queueNanoseconds: 10,
                    resolutionNanoseconds: 20,
                    dispatchNanoseconds: 30,
                    totalNanoseconds: 60
                ),
                fillVerification: fillVerification
            ),
            metadata: .init(
                protocolVersion: currentInputWireProtocol,
                correlationId: "corr-fill"
            )
        ))
    ))
}

func sampleInputOutput(
    deviceID: String = inputDeviceID,
    synchronization: Components.Schemas.SynchronizationResult? = nil
) -> Operations.PerformInputAction.Output {
    .ok(.init(
        headers: .init(xTrailProtocolVersion: currentInputProtocolText),
        body: .json(.init(
            receipt: .init(
                actionId: inputActionID,
                deviceId: deviceID,
                sessionId: "session-r3",
                generation: 3,
                sequence: 9,
                kind: .tap,
                scope: .element,
                outcome: .performed,
                action: .init(
                    kind: .tap,
                    scope: .element,
                    application: .init(kind: .identifier, identifier: inputApplicationID),
                    query: .init(accessibilityIdentifier: "continue")
                ),
                resolution: .init(
                    method: .liveResolvedPoint,
                    point: .init(x: 0.5, y: 0.5),
                    frameInScreenPoints: .init(x: 20, y: 40, width: 120, height: 44),
                    geometry: .init(
                        viewportInScreenPoints: .init(x: 0, y: 0, width: 390, height: 844),
                        pixelSize: .init(width: 1170, height: 2532),
                        scale: 3,
                        orientation: .portrait
                    )
                ),
                timing: .init(
                    queueNanoseconds: 10,
                    resolutionNanoseconds: 20,
                    dispatchNanoseconds: 30,
                    totalNanoseconds: 60
                ),
                synchronization: synchronization
            ),
            metadata: .init(
                protocolVersion: currentInputWireProtocol,
                correlationId: "corr-input"
            )
        ))
    ))
}
