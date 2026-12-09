import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient finite Network flow wire")
struct TrailClientNetworkFlowWireTests {
    @Test("query maps exact request identity and bounded response")
    func query() async throws {
        let api = NetworkFlowAPIStub()
        let wire = OpenAPIWireClient(api: api)

        let result = try await wire.queryNetworkFlows(
            deviceID: "ios-simulator:flow-device",
            trafficID: "traffic-flow",
            operation: .detail,
            flowID: "flow-1",
            limit: 20,
            filter: .none,
            clientKind: .mcp,
            clientInstanceID: "mcp-flow"
        )

        #expect(result.operation == .detail)
        #expect(result.flows.first?.method == "GET")
        #expect(result.flows.first?.status == 200)
        let input = try #require(await api.recordedInput())
        switch input.body {
        case let .json(body):
            #expect(body.trafficId == "traffic-flow")
            #expect(body.operation == .detail)
            #expect(body.flowId == "flow-1")
            #expect(body.limit == 20)
            #expect(body.clientKind == .mcp)
            #expect(body.host == nil && body.status == nil)
        }
    }

    @Test("list sends the filters and omits the device when only the traffic is known")
    func filteredListWithoutDevice() async throws {
        let api = NetworkFlowAPIStub()
        let wire = OpenAPIWireClient(api: api)

        _ = try await wire.queryNetworkFlows(
            deviceID: nil,
            trafficID: "traffic-flow",
            operation: .detail,
            flowID: nil,
            limit: 5,
            filter: NetworkFlowQueryFilter(host: "api.example.com", method: "POST", status: "5xx", route: "/v1"),
            clientKind: .cli,
            clientInstanceID: "cli-flow"
        )

        let input = try #require(await api.recordedInput())
        switch input.body {
        case let .json(body):
            #expect(body.deviceId == nil)
            #expect(body.host == "api.example.com")
            #expect(body.method == "POST")
            #expect(body.status == "5xx")
            #expect(body.route == "/v1")
        }
    }

    @Test("filter validation rejects a malformed status and empty criteria")
    func filterValidation() throws {
        try NetworkFlowQueryFilter(status: "404").validate()
        try NetworkFlowQueryFilter(status: "4XX").validate()
        #expect(throws: TrailClientError.self) { try NetworkFlowQueryFilter(status: "6xx").validate() }
        #expect(throws: TrailClientError.self) { try NetworkFlowQueryFilter(status: "40").validate() }
        #expect(throws: TrailClientError.self) { try NetworkFlowQueryFilter(host: "").validate() }
    }
}

private actor NetworkFlowAPIStub: APIProtocol {
    private var input: Operations.QueryNetworkFlows.Input?

    func queryNetworkFlows(
        _ input: Operations.QueryNetworkFlows.Input
    ) async throws -> Operations.QueryNetworkFlows.Output {
        self.input = input
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(.init(
                deviceId: "ios-simulator:flow-device",
                trafficId: "traffic-flow",
                operation: .detail,
                active: false,
                droppedEventCount: 0,
                flows: [.init(
                    flowId: "flow-1",
                    observedAt: "2026-08-03T12:00:00Z",
                    method: "GET",
                    url: "https://example.test/flow",
                    status: 200,
                    eventKinds: [.request, .response]
                )],
                events: [],
                schemas: [],
                metadata: .init(
                    protocolVersion: .init(
                        major: Int(TrailProtocolVersion.current.major),
                        minor: Int(TrailProtocolVersion.current.minor)
                    ),
                    correlationId: "corr-flow"
                )
            ))
        ))
    }

    func recordedInput() -> Operations.QueryNetworkFlows.Input? { input }

    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output { throw StubError.unimplemented }
    func listDevices(_ input: Operations.ListDevices.Input) async throws -> Operations.ListDevices.Output { throw StubError.unimplemented }
    func listSessions(_ input: Operations.ListSessions.Input) async throws -> Operations.ListSessions.Output { throw StubError.unimplemented }
    func probeSession(_ input: Operations.ProbeSession.Input) async throws -> Operations.ProbeSession.Output { throw StubError.unimplemented }
    func getScreenInfo(_ input: Operations.GetScreenInfo.Input) async throws -> Operations.GetScreenInfo.Output { throw StubError.unimplemented }
    func captureScreenImage(_ input: Operations.CaptureScreenImage.Input) async throws -> Operations.CaptureScreenImage.Output { throw StubError.unimplemented }
    func capturePerceptionSnapshot(_ input: Operations.CapturePerceptionSnapshot.Input) async throws -> Operations.CapturePerceptionSnapshot.Output { throw StubError.unimplemented }
    func performInputAction(_ input: Operations.PerformInputAction.Input) async throws -> Operations.PerformInputAction.Output { throw StubError.unimplemented }
    func waitForSynchronization(_ input: Operations.WaitForSynchronization.Input) async throws -> Operations.WaitForSynchronization.Output { throw StubError.unimplemented }
    func shutdownDaemon(_ input: Operations.ShutdownDaemon.Input) async throws -> Operations.ShutdownDaemon.Output { throw StubError.unimplemented }
}

private enum StubError: Error { case unimplemented }
