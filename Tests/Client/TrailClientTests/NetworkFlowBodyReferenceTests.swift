import Foundation
import Testing
@testable import TrailClient

@Suite("Network flow body reference")
struct NetworkFlowBodyReferenceTests {
    @Test("A flow's body reference is the latest event of the asked direction")
    func picksLatestEventOfDirection() throws {
        let requestBody = try reference("a")
        let firstResponse = try reference("b")
        let latestResponse = try reference("c")
        let backfill = try NetworkEventBackfillResult(
            trafficID: "traffic-one",
            events: [
                .request(
                    flowID: "flow-1",
                    observedAt: "2026-10-28T12:00:00Z",
                    method: "POST",
                    url: "https://example.test/login",
                    headers: [:],
                    body: summary(requestBody)
                ),
                .response(flowID: "flow-1", observedAt: "2026-10-28T12:00:01Z", status: 500, headers: [:], body: summary(firstResponse)),
                .response(flowID: "flow-2", observedAt: "2026-10-28T12:00:02Z", status: 200, headers: [:], body: summary(try reference("d"))),
                .response(flowID: "flow-1", observedAt: "2026-10-28T12:00:03Z", status: 200, headers: [:], body: summary(latestResponse)),
            ],
            metadata: .init(protocolVersion: .current, correlationID: "backfill")
        )

        #expect(backfill.bodyReference(flowID: "flow-1", direction: .request) == requestBody)
        #expect(backfill.bodyReference(flowID: "flow-1", direction: .response) == latestResponse)
        #expect(backfill.bodyReference(flowID: "flow-3", direction: .response) == nil)
    }
}

private func reference(_ digit: Character) throws -> NetworkBodyReference {
    try NetworkBodyReference(
        sha256: String(repeating: digit, count: 64),
        byteCount: 10,
        capturedCount: 10,
        mediaType: "application/json",
        truncated: false
    )
}

private func summary(_ reference: NetworkBodyReference) throws -> NetworkBodySummary {
    try NetworkBodySummary(
        byteCount: reference.byteCount,
        capturedByteCount: reference.capturedCount,
        truncated: false,
        contentType: "application/json",
        reference: reference
    )
}
