import Foundation

struct NetworkHARHeader: Codable, Equatable, Sendable {
    let name: String
    let value: String
}

struct NetworkHARQueryItem: Codable, Equatable, Sendable {
    let name: String
    let value: String
}

struct NetworkHARCookie: Codable, Equatable, Sendable {
    let name: String
    let value: String
    let path: String?
    let domain: String?
    let expires: String?
    let httpOnly: Bool?
    let secure: Bool?
}

struct NetworkHARBody: Equatable, Sendable {
    let data: Data
    let mediaType: String
    let charset: String?
    let contentEncoding: String?
    let filename: String?

    init(
        data: Data,
        mediaType: String,
        charset: String? = nil,
        contentEncoding: String? = nil,
        filename: String? = nil
    ) {
        self.data = data
        self.mediaType = mediaType
        self.charset = charset
        self.contentEncoding = contentEncoding
        self.filename = filename
    }
}

struct NetworkHARRequest: Equatable, Sendable {
    let method: String
    let url: String
    let httpVersion: String
    let headers: [NetworkHARHeader]
    let queryString: [NetworkHARQueryItem]
    let cookies: [NetworkHARCookie]
    let body: NetworkHARBody?
    let headersSize: Int
    let bodySize: Int

    init(
        method: String,
        url: String,
        httpVersion: String,
        headers: [NetworkHARHeader],
        queryString: [NetworkHARQueryItem] = [],
        cookies: [NetworkHARCookie] = [],
        body: NetworkHARBody? = nil,
        headersSize: Int = -1,
        bodySize: Int? = nil
    ) {
        self.method = method
        self.url = url
        self.httpVersion = httpVersion
        self.headers = headers
        self.queryString = queryString
        self.cookies = cookies
        self.body = body
        self.headersSize = headersSize
        self.bodySize = bodySize ?? body?.data.count ?? 0
    }
}

struct NetworkHARResponse: Equatable, Sendable {
    let status: Int
    let statusText: String
    let httpVersion: String
    let headers: [NetworkHARHeader]
    let cookies: [NetworkHARCookie]
    let body: NetworkHARBody
    let redirectURL: String
    let headersSize: Int
    let bodySize: Int
    let compression: Int?

    init(
        status: Int,
        statusText: String,
        httpVersion: String,
        headers: [NetworkHARHeader],
        cookies: [NetworkHARCookie] = [],
        body: NetworkHARBody,
        redirectURL: String = "",
        headersSize: Int = -1,
        bodySize: Int? = nil,
        compression: Int? = nil
    ) {
        self.status = status
        self.statusText = statusText
        self.httpVersion = httpVersion
        self.headers = headers
        self.cookies = cookies
        self.body = body
        self.redirectURL = redirectURL
        self.headersSize = headersSize
        self.bodySize = bodySize ?? body.data.count
        self.compression = compression
    }
}

struct NetworkHARTimings: Equatable, Sendable {
    let blocked: Double?
    let dns: Double?
    let connect: Double?
    let send: Double
    let wait: Double
    let receive: Double
    let ssl: Double?

    init(
        blocked: Double? = nil,
        dns: Double? = nil,
        connect: Double? = nil,
        send: Double,
        wait: Double,
        receive: Double,
        ssl: Double? = nil
    ) {
        self.blocked = blocked
        self.dns = dns
        self.connect = connect
        self.send = send
        self.wait = wait
        self.receive = receive
        self.ssl = ssl
    }
}

struct NetworkHARFlow: Equatable, Sendable {
    let flowID: String
    let startedDateTime: String
    let totalMilliseconds: Double
    let request: NetworkHARRequest
    let response: NetworkHARResponse
    let timings: NetworkHARTimings
    let serverIPAddress: String?
    let connection: String?
    let comment: String?

    init(
        flowID: String,
        startedDateTime: String,
        totalMilliseconds: Double,
        request: NetworkHARRequest,
        response: NetworkHARResponse,
        timings: NetworkHARTimings,
        serverIPAddress: String? = nil,
        connection: String? = nil,
        comment: String? = nil
    ) {
        self.flowID = flowID
        self.startedDateTime = startedDateTime
        self.totalMilliseconds = totalMilliseconds
        self.request = request
        self.response = response
        self.timings = timings
        self.serverIPAddress = serverIPAddress
        self.connection = connection
        self.comment = comment
    }
}

enum NetworkHARExporterError: Error, Equatable, Sendable {
    case invalidFlow(flowID: String, field: String)
    case encodingFailed(description: String)
}

/// A deterministic, side-effect-free HAR 1.2 encoder.
enum NetworkHARExporter {
    static func export(
        flows: [NetworkHARFlow],
        creatorName: String = "Trail",
        creatorVersion: String = "1"
    ) throws -> Data {
        for flow in flows {
            try validate(flow)
        }
        let archive = Archive(log: Log(
            version: "1.2",
            creator: Creator(name: creatorName, version: creatorVersion),
            entries: flows.map(Entry.init)
        ))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            return try encoder.encode(archive)
        } catch {
            throw NetworkHARExporterError.encodingFailed(description: String(describing: error))
        }
    }

    private static func validate(_ flow: NetworkHARFlow) throws {
        guard !flow.flowID.isEmpty else { throw invalid(flow, "flowID") }
        guard !flow.startedDateTime.isEmpty else { throw invalid(flow, "startedDateTime") }
        guard flow.totalMilliseconds.isFinite, flow.totalMilliseconds >= 0 else {
            throw invalid(flow, "totalMilliseconds")
        }
        guard !flow.request.method.isEmpty else { throw invalid(flow, "request.method") }
        guard URL(string: flow.request.url) != nil else { throw invalid(flow, "request.url") }
        guard !flow.request.httpVersion.isEmpty else { throw invalid(flow, "request.httpVersion") }
        guard (0 ... 999).contains(flow.response.status) else {
            throw invalid(flow, "response.status")
        }
        guard !flow.response.httpVersion.isEmpty else {
            throw invalid(flow, "response.httpVersion")
        }
        guard flow.request.headersSize >= -1, flow.request.bodySize >= -1,
              flow.response.headersSize >= -1, flow.response.bodySize >= -1
        else {
            throw invalid(flow, "sizes")
        }
        let phases: [(String, Double?)] = [
            ("blocked", flow.timings.blocked),
            ("dns", flow.timings.dns),
            ("connect", flow.timings.connect),
            ("send", flow.timings.send),
            ("wait", flow.timings.wait),
            ("receive", flow.timings.receive),
            ("ssl", flow.timings.ssl),
        ]
        for (name, value) in phases {
            guard let value else { continue }
            guard value.isFinite, value >= 0 else { throw invalid(flow, "timings.\(name)") }
        }
    }

    private static func invalid(_ flow: NetworkHARFlow, _ field: String) -> NetworkHARExporterError {
        .invalidFlow(flowID: flow.flowID, field: field)
    }
}

private extension NetworkHARExporter {
    struct Archive: Encodable {
        let log: Log
    }

    struct Log: Encodable {
        let version: String
        let creator: Creator
        let entries: [Entry]
    }

    struct Creator: Encodable {
        let name: String
        let version: String
    }

    struct Entry: Encodable {
        let startedDateTime: String
        let time: Double
        let request: Request
        let response: Response
        let cache: [String: String]
        let timings: Timings
        let serverIPAddress: String?
        let connection: String?
        let comment: String?
        let trailFlowID: String

        init(_ flow: NetworkHARFlow) {
            startedDateTime = flow.startedDateTime
            time = flow.totalMilliseconds
            request = Request(flow.request)
            response = Response(flow.response)
            cache = [:]
            timings = Timings(flow.timings)
            serverIPAddress = flow.serverIPAddress
            connection = flow.connection
            comment = flow.comment
            trailFlowID = flow.flowID
        }

        enum CodingKeys: String, CodingKey {
            case startedDateTime, time, request, response, cache, timings
            case serverIPAddress, connection, comment
            case trailFlowID = "_trailFlowId"
        }
    }

    struct Request: Encodable {
        let method: String
        let url: String
        let httpVersion: String
        let cookies: [NetworkHARCookie]
        let headers: [NetworkHARHeader]
        let queryString: [NetworkHARQueryItem]
        let postData: PostData?
        let headersSize: Int
        let bodySize: Int

        init(_ source: NetworkHARRequest) {
            method = source.method
            url = source.url
            httpVersion = source.httpVersion
            cookies = source.cookies
            headers = source.headers
            queryString = source.queryString
            postData = source.body.map(PostData.init)
            headersSize = source.headersSize
            bodySize = source.bodySize
        }
    }

    struct PostData: Encodable {
        let mimeType: String
        let text: String
        let encoding: String
        let charset: String?
        let contentEncoding: String?
        let filename: String?

        init(_ body: NetworkHARBody) {
            mimeType = body.mediaType
            text = body.data.base64EncodedString()
            encoding = "base64"
            charset = body.charset
            contentEncoding = body.contentEncoding
            filename = body.filename
        }

        enum CodingKeys: String, CodingKey {
            case mimeType, text
            case encoding = "_encoding"
            case charset = "_charset"
            case contentEncoding = "_contentEncoding"
            case filename = "_filename"
        }
    }

    struct Response: Encodable {
        let status: Int
        let statusText: String
        let httpVersion: String
        let cookies: [NetworkHARCookie]
        let headers: [NetworkHARHeader]
        let content: Content
        let redirectURL: String
        let headersSize: Int
        let bodySize: Int

        init(_ source: NetworkHARResponse) {
            status = source.status
            statusText = source.statusText
            httpVersion = source.httpVersion
            cookies = source.cookies
            headers = source.headers
            content = Content(source.body, compression: source.compression)
            redirectURL = source.redirectURL
            headersSize = source.headersSize
            bodySize = source.bodySize
        }
    }

    struct Content: Encodable {
        let size: Int
        let compression: Int?
        let mimeType: String
        let text: String
        let encoding: String
        let charset: String?
        let contentEncoding: String?
        let filename: String?

        init(_ body: NetworkHARBody, compression: Int?) {
            size = body.data.count
            self.compression = compression
            mimeType = body.mediaType
            text = body.data.base64EncodedString()
            encoding = "base64"
            charset = body.charset
            contentEncoding = body.contentEncoding
            filename = body.filename
        }

        enum CodingKeys: String, CodingKey {
            case size, compression, mimeType, text, encoding
            case charset = "_charset"
            case contentEncoding = "_contentEncoding"
            case filename = "_filename"
        }
    }

    struct Timings: Encodable {
        let blocked: Double
        let dns: Double
        let connect: Double
        let send: Double
        let wait: Double
        let receive: Double
        let ssl: Double

        init(_ source: NetworkHARTimings) {
            blocked = source.blocked ?? -1
            dns = source.dns ?? -1
            connect = source.connect ?? -1
            send = source.send
            wait = source.wait
            receive = source.receive
            ssl = source.ssl ?? -1
        }
    }
}
