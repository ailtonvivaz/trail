import Foundation
import Testing
@testable import TrailDesktop

@Suite("Desktop Network flow accumulator")
struct NetworkFlowAccumulatorTests {
    @Test("Request, response, timing, and failure fold into one stable flow")
    func foldsAllEventKinds() async throws {
        let accumulator = NetworkFlowAccumulator(capacity: 200)
        _ = await accumulator.ingest(request("flow-1", method: "POST"))
        _ = await accumulator.ingest(.response(
            flowID: "flow-1",
            observedAt: "2026-08-04T10:00:01Z",
            monotonicNanoseconds: 2,
            status: 503,
            statusText: "Unavailable",
            headers: ["content-type": ["application/json"]],
            body: DesktopNetworkBodySummary(
                byteCount: 128,
                capturedByteCount: 64,
                truncated: true,
                contentType: "application/json"
            )
        ))
        _ = await accumulator.ingest(.timing(
            flowID: "flow-1",
            observedAt: "2026-08-04T10:00:02Z",
            monotonicNanoseconds: 3,
            timing: DesktopNetworkTiming(
                totalMilliseconds: 42,
                phases: [DesktopNetworkTimingPhase(
                    kind: .wait,
                    startMilliseconds: 2,
                    durationMilliseconds: 40
                )]
            )
        ))
        let snapshot = await accumulator.ingest(.failure(
            flowID: "flow-1",
            observedAt: "2026-08-04T10:00:03Z",
            monotonicNanoseconds: 4,
            stage: .response,
            kind: .timeout,
            code: "ETIMEDOUT",
            message: "Timed out"
        ))

        let flow = try #require(snapshot.flows.first)
        #expect(snapshot.flows.count == 1)
        #expect(flow.id == "flow-1")
        #expect(flow.method == "POST")
        #expect(flow.status == 503)
        #expect(flow.timing?.totalMilliseconds == 42)
        #expect(flow.failure?.kind == .timeout)
        #expect(flow.responseBody?.truncated == true)
        #expect(flow.host == "api.example.com")
        #expect(flow.endpoint == "/v1/items?limit=2")
    }

    @Test("The accumulator retains exactly the newest two hundred flow identities")
    func boundsNewestFlows() async {
        let accumulator = NetworkFlowAccumulator(capacity: 200)
        for index in 0..<205 {
            _ = await accumulator.ingest(request("flow-\(index)"))
        }

        let snapshot = await accumulator.currentSnapshot()
        #expect(snapshot.flows.count == 200)
        #expect(snapshot.flows.first?.id == "flow-204")
        #expect(snapshot.flows.last?.id == "flow-5")
        #expect(!snapshot.flows.contains { $0.id == "flow-0" })
    }

    @Test("A reconnect's replay does not bring back cleared or evicted flows (B6)")
    func replayKeepsDismissedFlowsGone() async {
        let accumulator = NetworkFlowAccumulator(capacity: 2)
        for index in 0..<3 { _ = await accumulator.ingest(request("flow-\(index)")) }
        _ = await accumulator.dismissAll()
        _ = await accumulator.ingest(request("flow-3"))

        // The new subscription replays everything the daemon retained, then the live tail.
        for index in 0..<4 { _ = await accumulator.ingest(request("flow-\(index)")) }
        let replayed = await accumulator.ingest(request("flow-4"))
        #expect(replayed.flows.map(\.id) == ["flow-4", "flow-3"])

        // A later event of an evicted or cleared flow still arrives (a slow download finishing).
        let finished = await accumulator.ingest(.response(
            flowID: "flow-0",
            observedAt: "2026-08-04T10:00:09Z",
            monotonicNanoseconds: 9,
            status: 200,
            statusText: nil,
            headers: [:],
            body: nil
        ))
        #expect(finished.flows.first?.id == "flow-0")
        #expect(finished.flows.first?.status == 200)

        // A new traffic starts clean: the same ids are new flows there.
        _ = await accumulator.clear()
        let fresh = await accumulator.ingest(request("flow-0"))
        #expect(fresh.flows.map(\.id) == ["flow-0"])
    }

    @Test("Updates preserve row position and dropped count remains explicit")
    func preservesIdentityAndRecordsDrops() async {
        let accumulator = NetworkFlowAccumulator(capacity: 3)
        _ = await accumulator.ingest(request("one"))
        _ = await accumulator.ingest(request("two"))
        _ = await accumulator.ingest(.response(
            flowID: "one",
            observedAt: "later",
            monotonicNanoseconds: nil,
            status: 200,
            statusText: nil,
            headers: [:],
            body: nil
        ))
        let snapshot = await accumulator.recordDropped(7)

        #expect(snapshot.flows.map(\.id) == ["two", "one"])
        #expect(snapshot.flows.last?.status == 200)
        #expect(snapshot.droppedEventCount == 7)
    }

    @Test("Clear affects only presentation state and resets loss diagnostics")
    func clearResetsAccumulator() async {
        let accumulator = NetworkFlowAccumulator(capacity: 2)
        _ = await accumulator.ingest(request("one"))
        _ = await accumulator.recordDropped(3)
        let cleared = await accumulator.clear()

        #expect(cleared.flows.isEmpty)
        #expect(cleared.droppedEventCount == 0)
    }

    @Test("Flow search covers method, URL, status, and errors")
    func searchesAllVisibleFields() async {
        let accumulator = NetworkFlowAccumulator(capacity: 2)
        _ = await accumulator.ingest(request("one", method: "PATCH"))
        let snapshot = await accumulator.ingest(.failure(
            flowID: "one",
            observedAt: "later",
            monotonicNanoseconds: nil,
            stage: .tls,
            kind: .tls,
            code: "CERT_INVALID",
            message: "Certificate rejected"
        ))
        let flow = snapshot.flows[0]

        #expect(flow.matches(query: "patch"))
        #expect(flow.matches(query: "api.example"))
        #expect(flow.matches(query: "certificate"))
        #expect(flow.matches(query: "cert_invalid"))
        #expect(!flow.matches(query: "unrelated"))
    }

    @Test("Qualified filters AND fields and OR repeated values in the same field")
    func qualifiedFilterBooleanSemantics() {
        let flow = populatedFlow(method: "POST", status: 201)

        #expect(flow.matches(query: "method:GET method:POST host:api.example status:2xx type:json"))
        #expect(!flow.matches(query: "method:GET host:api.example"))
        #expect(!flow.matches(query: "method:POST host:other.example"))
        #expect(flow.matches(query: "status:200-204"))
        #expect(!flow.matches(query: "status:4xx"))
    }

    @Test("Quoted qualified values remain one removable filter chip")
    func quotedFilterValues() {
        let query = DesktopNetworkFilterQuery("method:POST host:\"api example\" free")

        #expect(query.tokens.map(\.displayValue) == ["method:POST", "host:api example", "free"])
        #expect(query.removing(tokenID: 1) == "method:POST free")
        #expect(query.appending("status:2xx") == "method:POST host:\"api example\" free status:2xx")
    }

    @Test("Copy helpers preserve public request metadata but never invent a body")
    func copyHelpersAndCurl() throws {
        var flow = populatedFlow(method: "POST", status: 201)
        flow.url = "https://api.example.com/v1/people/o'hara"
        flow.requestHeaders = [
            "x-zeta": ["last"],
            "accept": ["application/json", "text/plain"],
        ]
        flow.requestBody = DesktopNetworkBodySummary(
            byteCount: 512,
            capturedByteCount: 128,
            truncated: true,
            contentType: "application/json"
        )

        #expect(flow.requestHeadersText == "accept: application/json\naccept: text/plain\nx-zeta: last")
        let command = try #require(flow.cURLCommandWithoutBody)
        #expect(command == "curl --request 'POST' --url 'https://api.example.com/v1/people/o'\"'\"'hara' --header 'accept: application/json' --header 'accept: text/plain' --header 'x-zeta: last'")
        #expect(!command.contains("--data"))
        #expect(!command.contains("512"))
        #expect(!command.contains("128"))
    }
}

private func populatedFlow(method: String, status: Int) -> DesktopNetworkFlow {
    DesktopNetworkFlow(
        id: "flow",
        firstObservedAt: "2026-08-04T10:00:00Z",
        lastObservedAt: "2026-08-04T10:00:01Z",
        method: method,
        url: "https://api.example.com/v1/items",
        status: status,
        statusText: "Created",
        requestHeaders: [:],
        responseHeaders: ["content-type": ["application/json; charset=utf-8"]],
        requestBody: nil,
        responseBody: DesktopNetworkBodySummary(
            byteCount: 64,
            capturedByteCount: 64,
            truncated: false,
            contentType: "application/json; charset=utf-8"
        ),
        timing: nil,
        failure: nil
    )
}

private func request(
    _ flowID: String,
    method: String = "GET"
) -> DesktopNetworkEvent {
    .request(
        flowID: flowID,
        observedAt: "2026-08-04T10:00:00Z",
        monotonicNanoseconds: 1,
        method: method,
        url: "https://api.example.com/v1/items?limit=2",
        headers: ["accept": ["application/json"]],
        body: nil
    )
}
