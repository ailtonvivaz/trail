import Foundation
import Testing
@testable import TrailDaemon
import TrailRuntime

@Suite("An action that was not sent, on the wire")
struct DaemonNotDispatchedWireTests {
    @Test("A timeout before dispatch keeps its reason, so a client can say nothing was sent")
    func reasonCrossesTheWire() {
        let error = TrailError(
            code: .timeout,
            message: "The screen could not be sampled in time, so nothing was sent to the device.",
            retryable: true,
            details: [.init(key: "reason", value: "action_not_dispatched")]
        )

        let mapped = DaemonWireMapper.wireError(error, correlationID: "corr-not-dispatched")

        let details = mapped.envelope.error.details.map { "\($0.key)=\($0.value)" }
        #expect(details == ["reason=action_not_dispatched"])
        #expect(mapped.envelope.error.retryable)
    }
}
