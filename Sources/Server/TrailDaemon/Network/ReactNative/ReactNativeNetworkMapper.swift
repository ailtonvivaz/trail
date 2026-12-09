import Foundation
import NIOCore
import TrailTools

/// Turns React Native's CDP `Network.*` events into the same observations the MITM proxy emits,
/// so everything downstream (artifact store, flows, bodies, HAR, live stream) stays unchanged.
///
/// Order mirrors the proxy: the request when it is sent, then on completion the response with
/// its body followed by a timing event. `requestId`s restart on every JS reload, so flow ids carry
/// the session's connection generation.
///
/// React Native 0.86 hands every debugger session a copy of each Network event once several
/// sessions enabled the domain (seen live: three sessions, three `requestWillBeSent` per fetch),
/// so repeats of a request id are dropped. Times are the host's clock, like the proxy's; the
/// device clock (`wallTime`) can be off on an emulator and would invert the flow's order.
struct ReactNativeNetworkMapper {
    private struct PendingRequest {
        let startedAt: Double
        let url: String
    }

    private struct PendingResponse {
        let status: Int
        let statusText: String?
        let headers: [String: [String]]
        let mimeType: String?
    }

    private let generation: Int
    private var requests: [String: PendingRequest] = [:]
    private var responses: [String: PendingResponse] = [:]
    /// Closed request ids, bounded, so late repeats of a finished flow are dropped too.
    private var closed: Set<String> = []
    private var closedOrder: [String] = []
    private static let closedLimit = 2_048

    init(generation: Int) {
        self.generation = generation
    }

    func flowID(_ requestID: String) -> String { "rn-\(generation)-\(requestID)" }

    // MARK: CDP → observations

    /// nil for a repeat of a request already seen.
    mutating func request(_ params: Data) throws -> NetworkProxyObservation? {
        let event = try JSONDecoder().decode(CDPRequestWillBeSent.self, from: params)
        guard requests[event.requestId] == nil, !closed.contains(event.requestId) else { return nil }
        requests[event.requestId] = PendingRequest(startedAt: event.timestamp ?? 0, url: event.request.url)
        let headers = Self.headers(event.request.headers)
        let body = event.request.postData.map { Self.capture(Data($0.utf8), headers: headers, url: event.request.url) } ?? nil
        let observation = try NetworkEvent.request(
            flowID: flowID(event.requestId),
            observedAt: Self.wallClock(nil),
            monotonicNanoseconds: DispatchTime.now().uptimeNanoseconds,
            method: event.request.method,
            url: event.request.url,
            headers: headers,
            body: try body?.summary()
        )
        return NetworkProxyObservation(event: observation, capturedBody: body)
    }

    mutating func response(_ params: Data) throws {
        let event = try JSONDecoder().decode(CDPResponseReceived.self, from: params)
        guard responses[event.requestId] == nil, !closed.contains(event.requestId) else { return }
        responses[event.requestId] = PendingResponse(
            status: event.response.status,
            statusText: event.response.statusText?.isEmpty == false ? event.response.statusText : nil,
            headers: Self.headers(event.response.headers),
            mimeType: event.response.mimeType
        )
    }

    /// The request id whose body should be fetched now, or nil when the response never arrived.
    func finished(_ params: Data) throws -> (requestID: String, finishedAt: Double)? {
        let event = try JSONDecoder().decode(CDPLoadingFinished.self, from: params)
        guard responses[event.requestId] != nil, !closed.contains(event.requestId) else { return nil }
        return (event.requestId, event.timestamp ?? 0)
    }

    /// Response (with body when the target gave one) and timing, closing the flow.
    mutating func completion(requestID: String, finishedAt: Double, body: CDPResponseBody?) throws -> [NetworkProxyObservation] {
        guard let response = responses.removeValue(forKey: requestID) else { return [] }
        let request = requests.removeValue(forKey: requestID)
        close(requestID)
        let contentType = response.headers["content-type"]?.first ?? response.mimeType
        let captured = body.flatMap { $0.bytes }.flatMap {
            Self.capture($0, headers: response.headers, contentType: contentType, url: request?.url)
        }
        let now = DispatchTime.now().uptimeNanoseconds
        let responseEvent = try NetworkEvent.response(
            flowID: flowID(requestID),
            observedAt: Self.wallClock(nil),
            monotonicNanoseconds: now,
            status: response.status,
            statusText: response.statusText,
            headers: response.headers,
            body: try captured?.summary()
        )
        var observations = [NetworkProxyObservation(event: responseEvent, capturedBody: captured)]
        if let request, finishedAt >= request.startedAt, request.startedAt > 0 {
            let timing = try NetworkEvent.timing(
                flowID: flowID(requestID),
                observedAt: Self.wallClock(nil),
                monotonicNanoseconds: now,
                timing: try NetworkTiming(totalMilliseconds: (finishedAt - request.startedAt) * 1_000, phases: [])
            )
            observations.append(NetworkProxyObservation(event: timing))
        }
        return observations
    }

    /// nil for a repeat of a flow already closed.
    mutating func failed(_ params: Data) throws -> NetworkProxyObservation? {
        let event = try JSONDecoder().decode(CDPLoadingFailed.self, from: params)
        guard !closed.contains(event.requestId) else { return nil }
        requests.removeValue(forKey: event.requestId)
        responses.removeValue(forKey: event.requestId)
        close(event.requestId)
        let failure = try NetworkEvent.failure(
            flowID: flowID(event.requestId),
            observedAt: Self.wallClock(nil),
            monotonicNanoseconds: DispatchTime.now().uptimeNanoseconds,
            stage: .response,
            failureKind: event.canceled == true ? .cancelled : .unknown,
            code: event.canceled == true ? "cancelled" : "loading_failed",
            message: event.errorText.isEmpty ? "Request failed" : String(event.errorText.prefix(1_024))
        )
        return NetworkProxyObservation(event: failure)
    }

    // MARK: Helpers

    private mutating func close(_ requestID: String) {
        guard closed.insert(requestID).inserted else { return }
        closedOrder.append(requestID)
        if closedOrder.count > Self.closedLimit {
            closed.remove(closedOrder.removeFirst())
        }
    }

    private static func headers(_ raw: [String: CDPHeaderValue]?) -> [String: [String]] {
        var result: [String: [String]] = [:]
        for (name, value) in raw ?? [:] {
            // CDP joins repeated headers with "\n".
            result[name.lowercased(), default: []].append(contentsOf: value.text.split(separator: "\n").map(String.init))
        }
        return result
    }

    private static func capture(
        _ data: Data, headers: [String: [String]], contentType: String? = nil, url: String?
    ) -> NetworkTrafficdBody? {
        var capture = NetworkBodyCapture()
        capture.observe(ByteBuffer(bytes: data))
        return capture.capturedBody(
            contentType: contentType ?? headers["content-type"]?.first,
            contentEncoding: nil, // CDP hands the body already decoded
            contentDisposition: headers["content-disposition"]?.first,
            url: url
        )
    }

    private static func wallClock(_ seconds: Double?) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: seconds.map { Date(timeIntervalSince1970: $0) } ?? Date())
    }
}

// MARK: - CDP payloads (only the fields Trail reads)

/// Header values are strings in CDP, but some targets send numbers; accept both.
struct CDPHeaderValue: Decodable {
    let text: String

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let string = try? container.decode(String.self) {
            text = string
        } else if let number = try? container.decode(Double.self) {
            text = number.rounded() == number ? String(Int(number)) : String(number)
        } else {
            text = ""
        }
    }
}

struct CDPRequestWillBeSent: Decodable {
    struct Request: Decodable {
        let url: String
        let method: String
        let headers: [String: CDPHeaderValue]?
        let postData: String?
    }

    let requestId: String
    let timestamp: Double?
    let wallTime: Double?
    let request: Request
}

struct CDPResponseReceived: Decodable {
    struct Response: Decodable {
        let status: Int
        let statusText: String?
        let headers: [String: CDPHeaderValue]?
        let mimeType: String?
    }

    let requestId: String
    let response: Response
}

struct CDPLoadingFinished: Decodable {
    let requestId: String
    let timestamp: Double?
}

struct CDPLoadingFailed: Decodable {
    let requestId: String
    let errorText: String
    let canceled: Bool?
}

/// `Network.getResponseBody` result.
struct CDPResponseBody: Decodable, Sendable {
    let body: String
    let base64Encoded: Bool

    var bytes: Data? {
        base64Encoded ? Data(base64Encoded: body) : Data(body.utf8)
    }
}
