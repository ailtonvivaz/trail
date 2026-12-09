import Foundation
import Testing
import TrailTools
@testable import TrailDaemon

/// CDP payloads as the RN 0.86 sample app sent them (Android: OkHttp under fetch).
private enum LiveCDP {
    static let requestWillBeSent = Data(#"""
    {"requestId":"65986342","loaderId":"","documentURL":"mobile","timestamp":1793453674.445297,
     "wallTime":1793453674.445297,"type":"Other","initiator":{"type":"script"},
     "request":{"url":"https://httpbin.org/json","method":"GET",
       "headers":{"User-Agent":"okhttp/4.12.0","Accept-Encoding":"zstd, br, gzip"}}}
    """#.utf8)

    static let responseReceived = Data(#"""
    {"requestId":"65986342","timestamp":1793453675.403212,"type":"Other","hasExtraInfo":false,
     "response":{"url":"https://httpbin.org/json","status":200,"statusText":"",
       "headers":{"Content-Type":"application/json","Content-Length":429,"Set-Cookie":"a=1\nb=2"},
       "mimeType":"application/json","encodedDataLength":429}}
    """#.utf8)

    static let loadingFinished = Data(#"{"requestId":"65986342","timestamp":1793453675.133297,"encodedDataLength":429}"#.utf8)

    static let body = CDPResponseBody(body: #"{"slideshow":{"author":"Yours Truly"}}"#, base64Encoded: false)

    static let loadingFailed = Data(#"{"requestId":"7","timestamp":1.0,"type":"Other","errorText":"Network request failed","canceled":false}"#.utf8)
}

@Suite("React Native network mapper")
struct ReactNativeNetworkMapperTests {
    @Test("A fetch becomes request, response with body, and timing, like the proxy emits")
    func fetchBecomesAFlow() throws {
        var mapper = ReactNativeNetworkMapper(generation: 1)
        let request = try #require(try mapper.request(LiveCDP.requestWillBeSent))
        #expect(request.event.kind == .request)
        #expect(request.event.flowID == "rn-1-65986342")
        #expect(request.event.method == "GET")
        #expect(request.event.url == "https://httpbin.org/json")
        #expect(request.event.headers?["user-agent"] == ["okhttp/4.12.0"])

        try mapper.response(LiveCDP.responseReceived)
        let finished = try #require(try mapper.finished(LiveCDP.loadingFinished))
        #expect(finished.requestID == "65986342")

        let completion = try mapper.completion(
            requestID: finished.requestID, finishedAt: finished.finishedAt, body: LiveCDP.body
        )
        #expect(completion.map(\.event.kind) == [.response, .timing])
        let response = completion[0]
        #expect(response.event.status == 200)
        #expect(response.event.statusText == nil)
        #expect(response.event.headers?["content-length"] == ["429"])
        #expect(response.event.headers?["set-cookie"] == ["a=1", "b=2"])
        #expect(response.capturedBody?.data == Data(#"{"slideshow":{"author":"Yours Truly"}}"#.utf8))
        #expect(response.capturedBody?.mediaType == "application/json")
        #expect(response.event.body?.byteCount == 38)
        let total = try #require(completion[1].event.timing?.totalMilliseconds)
        #expect(abs(total - 688) < 1)
    }

    @Test("A base64 body is decoded before capture")
    func base64Body() throws {
        var mapper = ReactNativeNetworkMapper(generation: 2)
        _ = try mapper.request(LiveCDP.requestWillBeSent)
        try mapper.response(LiveCDP.responseReceived)
        let completion = try mapper.completion(
            requestID: "65986342", finishedAt: 0,
            body: CDPResponseBody(body: Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString(), base64Encoded: true)
        )
        #expect(completion[0].capturedBody?.data == Data([0x89, 0x50, 0x4E, 0x47]))
        // No usable timestamps: no timing event rather than a negative duration.
        #expect(completion.count == 1)
    }

    @Test("A body the target cannot give still closes the flow")
    func missingBody() throws {
        var mapper = ReactNativeNetworkMapper(generation: 1)
        _ = try mapper.request(LiveCDP.requestWillBeSent)
        try mapper.response(LiveCDP.responseReceived)
        let completion = try mapper.completion(requestID: "65986342", finishedAt: 1793453675.133297, body: nil)
        #expect(completion[0].event.kind == .response)
        #expect(completion[0].capturedBody == nil)
    }

    @Test("A failed load is an error event; finishing without a response fetches nothing")
    func failure() throws {
        var mapper = ReactNativeNetworkMapper(generation: 1)
        let failed = try #require(try mapper.failed(LiveCDP.loadingFailed))
        #expect(failed.event.kind == .error)
        #expect(failed.event.errorMessage == "Network request failed")
        #expect(failed.event.failureKind == .unknown)
        #expect(try mapper.finished(Data(#"{"requestId":"9","timestamp":1}"#.utf8)) == nil)
    }

    @Test("Copies of the same event (one per debugger session) make one flow")
    func repeatsAreDropped() throws {
        var mapper = ReactNativeNetworkMapper(generation: 1)
        #expect(try mapper.request(LiveCDP.requestWillBeSent) != nil)
        #expect(try mapper.request(LiveCDP.requestWillBeSent) == nil)
        try mapper.response(LiveCDP.responseReceived)
        try mapper.response(LiveCDP.responseReceived)
        let finished = try #require(try mapper.finished(LiveCDP.loadingFinished))
        #expect(try mapper.completion(requestID: finished.requestID, finishedAt: finished.finishedAt, body: nil).count == 2)
        // Late copies after the flow closed change nothing.
        #expect(try mapper.finished(LiveCDP.loadingFinished) == nil)
        #expect(try mapper.request(LiveCDP.requestWillBeSent) == nil)
        try mapper.response(LiveCDP.responseReceived)
        #expect(try mapper.finished(LiveCDP.loadingFinished) == nil)
    }

    @Test("Request ids restart after a JS reload, so flow ids carry the generation")
    func generationSeparatesReloads() {
        #expect(ReactNativeNetworkMapper(generation: 1).flowID("2") != ReactNativeNetworkMapper(generation: 2).flowID("2"))
    }
}
