import Foundation
import Testing
@testable import TrailAndroidShared
import TrailRuntime

@Suite("Android Runner pointer private protocol")
struct AndroidRunnerPointerPrivateProtocolTests {
    @Test("Encodes the bounded pointer request schema")
    func requestSchema() throws {
        let event = try InteractivePointerEvent(
            gestureID: "gesture-request",
            sequence: 7,
            phase: .moved,
            point: NormalizedPoint(x: 0.25, y: 0.75),
        )
        let body = try AndroidRunnerPrivateProtocol.interactivePointerBody(
            requestID: "pointer-7",
            event: event,
        )
        let envelope = try JSONDecoder().decode(
            AndroidRunnerEnvelope<AndroidRunnerPointerRequestPayload>.self,
            from: body,
        )

        #expect(envelope.version == ProtocolVersion(major: 0, minor: 1))
        #expect(envelope.type == AndroidRunnerMessageType.pointerPerform)
        #expect(envelope.requestID == "pointer-7")
        #expect(envelope.payload.gestureID == event.gestureID)
        #expect(envelope.payload.sequence == event.sequence)
        #expect(envelope.payload.phase == event.phase.rawValue)
        #expect(envelope.payload.point == .init(x: 0.25, y: 0.75))
    }

    @Test("Accepts only an exactly correlated pointer acknowledgement")
    func acknowledgementCorrelation() throws {
        let event = try InteractivePointerEvent(
            gestureID: "gesture-ack",
            sequence: 2,
            phase: .ended,
            point: NormalizedPoint(x: 0.5, y: 0.5),
        )
        let valid = try response(
            requestID: "pointer-2",
            runnerInstanceID: "runner-1",
            event: event,
        )
        try AndroidRunnerPrivateProtocol.validateInteractivePointerResult(
            from: valid,
            requestID: "pointer-2",
            runnerInstanceID: "runner-1",
            expectedEvent: event,
        )

        let mismatched = try response(
            requestID: "pointer-2",
            runnerInstanceID: "runner-1",
            event: event,
            sequence: 3,
        )
        do {
            try AndroidRunnerPrivateProtocol.validateInteractivePointerResult(
                from: mismatched,
                requestID: "pointer-2",
                runnerInstanceID: "runner-1",
                expectedEvent: event,
            )
            Issue.record("Expected pointer acknowledgement correlation to fail.")
        } catch let error as AndroidRunnerPrivateProtocolError {
            #expect(error == .fieldMismatch(field: "pointer.response"))
        }
    }

    @Test("Rejects a sequence that Kotlin cannot represent before dispatch")
    func rejectsSequenceBeyondSignedLong() throws {
        let event = try InteractivePointerEvent(
            gestureID: "gesture-overflow",
            sequence: UInt64(Int64.max) + 1,
            phase: .began,
            point: NormalizedPoint(x: 0.5, y: 0.5),
        )
        do {
            _ = try AndroidRunnerPrivateProtocol.interactivePointerBody(
                requestID: "pointer-overflow",
                event: event,
            )
            Issue.record("Expected the private protocol sequence bound to fail.")
        } catch let error as TrailError {
            #expect(error.code == .invalidArgument)
        }
    }

    private func response(
        requestID: String,
        runnerInstanceID: String,
        event: InteractivePointerEvent,
        sequence: UInt64? = nil,
    ) throws -> Data {
        try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.pointerPerformed,
                requestID: requestID,
                payload: AndroidRunnerPointerPerformedPayload(
                    runnerInstanceID: runnerInstanceID,
                    gestureID: event.gestureID,
                    sequence: sequence ?? event.sequence,
                    phase: event.phase.rawValue,
                ),
            ),
        )
    }
}
