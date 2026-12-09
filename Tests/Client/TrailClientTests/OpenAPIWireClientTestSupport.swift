import TrailAPITypes
@testable import TrailClient

extension OpenAPIWireClient {
    /// A full wire over a stub of the full client, for a test of an operation outside the core slice;
    /// the core operations stay unreachable (`UnusedCoreAPI`). A test of a core operation builds a
    /// `CoreOpenAPIWire` over a core stub instead.
    init(api: any APIProtocol, requestedProtocol: TrailProtocolVersion = .current) {
        self.init(api: api, core: CoreOpenAPIWire(api: UnusedCoreAPI(), requestedProtocol: requestedProtocol), requestedProtocol: requestedProtocol)
    }
}

extension TrailClientCoreWire {
    /// Input without a screen reader expectation or agent evidence: the call most wire tests make.
    func performInput(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        actionID: String,
        action: InputAction,
        completion: InputCompletionPolicy,
        scrollIntoView: Bool = false
    ) async throws -> ActionReceipt {
        try await performInput(
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
            actionID: actionID,
            action: action,
            completion: completion,
            scrollIntoView: scrollIntoView,
            expectScreenReader: nil,
            agentEvidence: false
        )
    }
}
