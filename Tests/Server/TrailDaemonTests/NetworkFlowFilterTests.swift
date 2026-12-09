import Testing
import TrailRuntime
import TrailTools
@testable import TrailDaemon

@Suite("Network flow filter")
struct NetworkFlowFilterTests {
    @Test("status parses codes and classes and rejects anything else")
    func status() throws {
        #expect(try NetworkFlowFilter.parseStatus("404") == 404 ... 404)
        #expect(try NetworkFlowFilter.parseStatus("4xx") == 400 ... 499)
        #expect(try NetworkFlowFilter.parseStatus("5XX") == 500 ... 599)
        for bad in ["", "40", "6xx", "4x4", "99", "abc", "4040"] {
            #expect(throws: TrailError.self) { try NetworkFlowFilter.parseStatus(bad) }
        }
    }

    @Test("an empty criterion is rejected, an absent one is not")
    func emptyCriterion() throws {
        #expect(throws: TrailError.self) {
            try NetworkFlowFilter(host: "", method: nil, status: nil, route: nil)
        }
        #expect(try NetworkFlowFilter(host: nil, method: nil, status: nil, route: nil).isEmpty)
    }

    @Test("host is a case-insensitive substring, method exact, route case-sensitive, all ANDed")
    func matching() throws {
        let flow = [
            event(.request, method: "POST", url: "https://Api.Example.com/v2/orders?x=1"),
            event(.response, status: 503),
        ]
        #expect(try filter(host: "example.com").matches(events: flow))
        #expect(try !filter(host: "fullstory").matches(events: flow))
        #expect(try filter(method: "post").matches(events: flow))
        #expect(try !filter(method: "PO").matches(events: flow))
        #expect(try filter(status: "5xx").matches(events: flow))
        #expect(try filter(status: "503").matches(events: flow))
        #expect(try !filter(status: "4xx").matches(events: flow))
        #expect(try filter(route: "/v2/ord").matches(events: flow))
        #expect(try !filter(route: "/V2").matches(events: flow))
        #expect(try filter(host: "example", method: "POST", status: "5xx", route: "orders").matches(events: flow))
        #expect(try !filter(host: "example", method: "GET").matches(events: flow))
    }

    @Test("a flow without a response never matches a status filter")
    func pendingFlow() throws {
        let flow = [event(.request, method: "GET", url: "https://a.test/")]
        #expect(try !filter(status: "2xx").matches(events: flow))
        #expect(try filter(method: "GET").matches(events: flow))
    }

    @Test("the mapper filters the whole ring before the limit keeps the newest matches")
    func filterBeatsLimit() throws {
        var events: [NetworkEvent] = [
            event(.request, flowID: "api", method: "GET", url: "https://api.test/orders"),
            event(.response, flowID: "api", status: 200),
        ]
        for index in 0 ..< 30 {
            events.append(event(.request, flowID: "t\(index)", method: "POST", url: "https://telemetry.test/e"))
            events.append(event(.response, flowID: "t\(index)", status: 204))
        }
        let response = try DaemonWireMapper.networkFlowQueryResponse(
            deviceID: DeviceID(rawValue: "ios-simulator:a")!,
            trafficID: "traffic",
            operation: .list,
            flowID: nil,
            limit: 5,
            filter: try filter(host: "api.test"),
            retained: (events, 0, true),
            correlationID: "corr",
            protocolVersion: .current
        )
        #expect(response.flows.map { $0.flowId } == ["api"])
        let unfiltered = try DaemonWireMapper.networkFlowQueryResponse(
            deviceID: DeviceID(rawValue: "ios-simulator:a")!,
            trafficID: "traffic",
            operation: .list,
            flowID: nil,
            limit: 5,
            retained: (events, 0, true),
            correlationID: "corr",
            protocolVersion: .current
        )
        #expect(!unfiltered.flows.map { $0.flowId }.contains("api"))
    }

    private func filter(
        host: String? = nil,
        method: String? = nil,
        status: String? = nil,
        route: String? = nil
    ) throws -> NetworkFlowFilter {
        try NetworkFlowFilter(host: host, method: method, status: status, route: route)
    }

    private func event(
        _ kind: NetworkEventKind,
        flowID: String = "flow",
        method: String? = nil,
        url: String? = nil,
        status: Int? = nil
    ) -> NetworkEvent {
        let at = "2026-11-08T12:00:00Z"
        if kind == .request {
            return try! NetworkEvent.request(
                flowID: flowID, observedAt: at, method: method ?? "GET", url: url ?? "https://x.test/",
                headers: [:]
            )
        }
        return try! NetworkEvent.response(flowID: flowID, observedAt: at, status: status ?? 200, headers: [:])
    }
}
