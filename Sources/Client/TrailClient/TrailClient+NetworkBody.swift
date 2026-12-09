import Foundation

extension NetworkEventBackfillResult {
    /// The retained body of one flow's request or response; the latest event wins.
    public func bodyReference(
        flowID: String,
        direction: NetworkBodyDirection
    ) -> NetworkBodyReference? {
        let kind: NetworkEventKind = direction == .request ? .request : .response
        return events.last(where: { $0.flowID == flowID && $0.kind == kind })?.body?.reference
    }
}

extension TrailClient {
    /// Reads the retained request or response body of one flow. Flow queries are redacted, so
    /// the body reference comes from the traffic's event backfill.
    public func readNetworkFlowBody(
        trafficID: String,
        flowID: String,
        direction: NetworkBodyDirection
    ) async throws -> NetworkBodyReadResult {
        let backfill = try await readNetworkEventBackfill(trafficID: trafficID, limit: 5_000)
        guard let reference = backfill.bodyReference(flowID: flowID, direction: direction) else {
            throw TrailClientError(
                code: .targetNotFound,
                message: "The traffic retained no \(direction.rawValue) body for this flow.",
                details: [
                    .init(key: "trafficId", value: trafficID),
                    .init(key: "flowId", value: flowID),
                    .init(key: "direction", value: direction.rawValue),
                ]
            )
        }
        return try await readNetworkBody(trafficID: trafficID, reference: reference)
    }
}
