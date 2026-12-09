import Foundation
import Testing

@testable import TrailDaemon

@Suite("Network HAR exporter")
struct NetworkHARExporterTests {
    @Test("preserves ordered repeated headers, complete bodies, and every timing phase")
    func preservesCompleteFlow() throws {
        let requestBody = Data([0x00, 0x01, 0xfe, 0xff])
        let responseBody = Data("{\"ok\":true}".utf8)
        let flow = NetworkHARFlow(
            flowID: "flow-01",
            startedDateTime: "2026-08-04T12:34:56.789Z",
            totalMilliseconds: 30.5,
            request: NetworkHARRequest(
                method: "POST",
                url: "https://example.test/v1/items?a=1&a=2",
                httpVersion: "HTTP/2",
                headers: [
                    .init(name: "X-Trace", value: "one"),
                    .init(name: "X-Trace", value: "two"),
                    .init(name: "Content-Type", value: "application/octet-stream"),
                ],
                queryString: [
                    .init(name: "a", value: "1"),
                    .init(name: "a", value: "2"),
                ],
                body: NetworkHARBody(
                    data: requestBody,
                    mediaType: "application/octet-stream",
                    contentEncoding: "identity",
                    filename: "request.bin"
                ),
                headersSize: 91,
                bodySize: requestBody.count
            ),
            response: NetworkHARResponse(
                status: 201,
                statusText: "Created",
                httpVersion: "HTTP/2",
                headers: [
                    .init(name: "Set-Cookie", value: "a=1"),
                    .init(name: "Set-Cookie", value: "b=2"),
                ],
                body: NetworkHARBody(
                    data: responseBody,
                    mediaType: "application/json",
                    charset: "utf-8",
                    contentEncoding: "br"
                ),
                headersSize: 82,
                bodySize: 24,
                compression: 12
            ),
            timings: NetworkHARTimings(
                blocked: 1.25,
                dns: 2.5,
                connect: 3.75,
                send: 4,
                wait: 11,
                receive: 8,
                ssl: 2.75
            ),
            serverIPAddress: "203.0.113.42",
            connection: "7",
            comment: "complete"
        )

        let data = try NetworkHARExporter.export(
            flows: [flow],
            creatorName: "Trail Tests",
            creatorVersion: "2026.8"
        )
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let log = try #require(root["log"] as? [String: Any])
        #expect(log["version"] as? String == "1.2")
        let creator = try #require(log["creator"] as? [String: Any])
        #expect(creator["name"] as? String == "Trail Tests")
        #expect(creator["version"] as? String == "2026.8")
        let entries = try #require(log["entries"] as? [[String: Any]])
        let entry = try #require(entries.first)
        #expect(entry["_trailFlowId"] as? String == "flow-01")
        #expect(entry["startedDateTime"] as? String == "2026-08-04T12:34:56.789Z")
        #expect(entry["time"] as? Double == 30.5)

        let request = try #require(entry["request"] as? [String: Any])
        let requestHeaders = try #require(request["headers"] as? [[String: Any]])
        #expect(requestHeaders.map { $0["name"] as? String } == [
            "X-Trace", "X-Trace", "Content-Type",
        ])
        #expect(requestHeaders.map { $0["value"] as? String } == ["one", "two", "application/octet-stream"])
        let query = try #require(request["queryString"] as? [[String: Any]])
        #expect(query.map { $0["value"] as? String } == ["1", "2"])
        let postData = try #require(request["postData"] as? [String: Any])
        #expect(postData["_encoding"] as? String == "base64")
        #expect(Data(base64Encoded: try #require(postData["text"] as? String)) == requestBody)
        #expect(postData["_contentEncoding"] as? String == "identity")
        #expect(postData["_filename"] as? String == "request.bin")

        let response = try #require(entry["response"] as? [String: Any])
        #expect(response["bodySize"] as? Int == 24)
        let responseHeaders = try #require(response["headers"] as? [[String: Any]])
        #expect(responseHeaders.map { $0["value"] as? String } == ["a=1", "b=2"])
        let content = try #require(response["content"] as? [String: Any])
        #expect(content["encoding"] as? String == "base64")
        #expect(content["size"] as? Int == responseBody.count)
        #expect(content["compression"] as? Int == 12)
        #expect(content["_charset"] as? String == "utf-8")
        #expect(content["_contentEncoding"] as? String == "br")
        #expect(Data(base64Encoded: try #require(content["text"] as? String)) == responseBody)

        let timings = try #require(entry["timings"] as? [String: Any])
        #expect(timings["blocked"] as? Double == 1.25)
        #expect(timings["dns"] as? Double == 2.5)
        #expect(timings["connect"] as? Double == 3.75)
        #expect(timings["send"] as? Double == 4)
        #expect(timings["wait"] as? Double == 11)
        #expect(timings["receive"] as? Double == 8)
        #expect(timings["ssl"] as? Double == 2.75)
    }

    @Test("unknown optional timing phases use HAR minus one without changing measured phases")
    func encodesUnknownTimings() throws {
        let data = try NetworkHARExporter.export(flows: [makeHARFlow(
            timings: NetworkHARTimings(send: 1, wait: 2, receive: 3)
        )])
        let timings = try timingsJSONObject(data)

        #expect(timings["blocked"] as? Double == -1)
        #expect(timings["dns"] as? Double == -1)
        #expect(timings["connect"] as? Double == -1)
        #expect(timings["send"] as? Double == 1)
        #expect(timings["wait"] as? Double == 2)
        #expect(timings["receive"] as? Double == 3)
        #expect(timings["ssl"] as? Double == -1)
    }

    @Test("encoding is deterministic")
    func deterministicEncoding() throws {
        let flow = makeHARFlow(timings: NetworkHARTimings(send: 1, wait: 2, receive: 3))
        #expect(try NetworkHARExporter.export(flows: [flow]) == NetworkHARExporter.export(flows: [flow]))
    }

    @Test("invalid timing is rejected with the flow identity")
    func rejectsInvalidTiming() {
        let flow = makeHARFlow(
            timings: NetworkHARTimings(send: 1, wait: -.infinity, receive: 3)
        )

        #expect(throws: NetworkHARExporterError.invalidFlow(
            flowID: "flow-validation",
            field: "timings.wait"
        )) {
            try NetworkHARExporter.export(flows: [flow])
        }
    }
}

private func makeHARFlow(timings: NetworkHARTimings) -> NetworkHARFlow {
    NetworkHARFlow(
        flowID: "flow-validation",
        startedDateTime: "2026-08-04T12:00:00Z",
        totalMilliseconds: 6,
        request: NetworkHARRequest(
            method: "GET",
            url: "https://example.test/",
            httpVersion: "HTTP/1.1",
            headers: []
        ),
        response: NetworkHARResponse(
            status: 200,
            statusText: "OK",
            httpVersion: "HTTP/1.1",
            headers: [],
            body: NetworkHARBody(data: Data(), mediaType: "application/octet-stream")
        ),
        timings: timings
    )
}

private func timingsJSONObject(_ data: Data) throws -> [String: Any] {
    let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let log = try #require(root["log"] as? [String: Any])
    let entries = try #require(log["entries"] as? [[String: Any]])
    let entry = try #require(entries.first)
    return try #require(entry["timings"] as? [String: Any])
}
