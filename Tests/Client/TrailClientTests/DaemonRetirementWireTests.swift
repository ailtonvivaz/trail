import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("Daemon retirement wire")
struct DaemonRetirementWireTests {
    @Test("a missing retirement route leaves the registered protocol available for explicit stop")
    func explicitStopUsesSeparateRoute() async throws {
        let current = TrailProtocolVersion.current
        let previous = TrailProtocolVersion(major: current.major, minor: current.minor - 1)
        let transport = RetirementTransport(version: previous, reply: .unsupported)
        let wire = try makeWire(transport: transport, version: previous)

        let error = await #expect(throws: TrailClientError.self) { try await wire.retireDaemon(bootID: "registered") }
        #expect(error?.code == .capabilityUnavailable)
        #expect(await transport.paths == ["/v0/daemon/retire"])

        let result = try await wire.shutdown()
        #expect(result.accepted)
        #expect(result.daemonBootID == "registered")
        #expect(await transport.paths == ["/v0/daemon/retire", "/v0/daemon/shutdown"])
    }

    @Test("retirement requires confirmation from the registered boot and preserves a busy refusal")
    func validatesReply() async throws {
        for reply in [RetirementTransport.Reply.accepted, .otherBoot, .declined, .busy] {
            let transport = RetirementTransport(version: .current, reply: reply)
            let wire = try makeWire(transport: transport, version: .current)
            if reply == .accepted {
                try await wire.retireDaemon(bootID: "registered")
            } else {
                let error = await #expect(throws: TrailClientError.self) {
                    try await wire.retireDaemon(bootID: "registered")
                }
                if reply == .busy {
                    #expect(error?.code == .daemonUnavailable)
                    #expect(error?.details.contains(.init(key: "reason", value: "daemon_busy")) == true)
                } else {
                    #expect(error?.code == .protocolMismatch)
                }
            }
            #expect(await transport.paths == ["/v0/daemon/retire"])
        }
    }

    @Test("a daemon that predates retirement is stopped only when nothing uses it", arguments: PublishedActivity.allCases)
    func publishedDaemon(activity: PublishedActivity) async throws {
        let transport = PublishedDaemonTransport(activity: activity)
        let wire = try makeWire(transport: transport, version: PublishedDaemonTransport.version)
        let reads = ["/v0/sessions", "/v0/platform-setup"]
        switch activity {
        case .none, .passiveReaders, .finishedDownload:
            try await wire.retireIfIdle(bootID: "registered")
            #expect(await transport.paths == reads + ["/v0/daemon/shutdown"])
        case .recording, .deviceInUse, .scenarioClaim, .download:
            let error = await #expect(throws: TrailClientError.self) { try await wire.retireIfIdle(bootID: "registered") }
            #expect(error?.code == .daemonUnavailable)
            #expect(error?.details == [.init(key: "reason", value: "daemon_busy")])
            #expect(await transport.paths == reads)
        case .unreadable:
            let error = await #expect(throws: TrailClientError.self) { try await wire.retireIfIdle(bootID: "registered") }
            #expect(error?.code == .internal)
            #expect(await transport.paths == ["/v0/sessions"])
        }
    }

    @Test("a daemon with the retirement route decides by itself")
    func currentDaemonDecides() async throws {
        let transport = RetirementTransport(version: .current, reply: .accepted)
        try await makeWire(transport: transport, version: .current).retireIfIdle(bootID: "registered")
        #expect(await transport.paths == ["/v0/daemon/retire"])
    }

    private func makeWire(transport: any ClientTransport, version: TrailProtocolVersion) throws -> OpenAPIWireClient {
        let endpoint = DaemonEndpoint(
            baseURL: try #require(URL(string: "http://127.0.0.1:1")), canonicalHost: "127.0.0.1:1",
            bearerToken: "registered-token", daemonBootID: "registered", processID: 1, protocolVersion: version
        )
        let api = Client(
            serverURL: endpoint.baseURL, transport: transport, middlewares: endpoint.clientMiddlewares
        )
        return OpenAPIWireClient(api: api, requestedProtocol: version)
    }
}

private actor RetirementTransport: ClientTransport {
    enum Reply: Sendable, Equatable {
        case accepted, otherBoot, declined, busy, unsupported
    }

    private let version: TrailProtocolVersion
    private let reply: Reply
    private(set) var paths: [String] = []

    init(version: TrailProtocolVersion, reply: Reply) {
        self.version = version
        self.reply = reply
    }

    func send(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let header = try #require(HTTPField.Name("X-Trail-Protocol-Version"))
        paths.append(request.path ?? "")
        #expect(request.method == .post)
        #expect(request.headerFields[header] == version.description)
        #expect(request.headerFields[.authorization] == "Bearer registered-token")
        let intent = try #require(HTTPField.Name("X-Trail-Shutdown-Intent"))
        #expect(request.headerFields[intent] == (operationID == "shutdownDaemon" ? "stop" : nil))
        let payload: String
        var response = HTTPResponse(status: .accepted)
        if operationID == "retireDaemon" && (reply == .busy || reply == .unsupported) {
            let code = reply == .busy ? "daemon_unavailable" : "capability_unavailable"
            let details = reply == .busy ? #"[{"key":"reason","value":"daemon_busy"}]"# : "[]"
            response.status = reply == .busy ? .serviceUnavailable : .notFound
            payload = """
            {"ok":false,"error":{"code":"\(code)","message":"Refused","retryable":false,
            "correlationId":"corr-refused","details":\(details),"causes":[]}}
            """
        } else {
            let boot = reply == .otherBoot ? "another" : "registered"
            payload = """
            {"accepted":\(reply != .declined),"daemonBootId":"\(boot)","metadata":{
            "protocolVersion":{"major":\(version.major),"minor":\(version.minor)},"correlationId":"corr-stop"}}
            """
        }
        response.headerFields[.contentType] = "application/json"
        response.headerFields[header] = version.description
        return (response, HTTPBody(Data(payload.utf8)))
    }
}

enum PublishedActivity: CaseIterable, Sendable {
    case none, passiveReaders, finishedDownload
    case recording, deviceInUse, scenarioClaim, download
    case unreadable
}

/// A daemon of the last protocol without the retirement route, doing `activity`.
private actor PublishedDaemonTransport: ClientTransport {
    static let version = TrailProtocolVersion(major: 0, minor: 6)

    private let activity: PublishedActivity
    private(set) var paths: [String] = []

    init(activity: PublishedActivity) {
        self.activity = activity
    }

    func send(
        _ request: HTTPRequest, body _: HTTPBody?, baseURL _: URL, operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let header = try #require(HTTPField.Name("X-Trail-Protocol-Version"))
        paths.append(request.path ?? "")
        #expect(request.headerFields[header] == Self.version.description)
        let metadata = #""metadata":{"protocolVersion":{"major":0,"minor":6},"correlationId":"corr-published"}"#
        var response = HTTPResponse(status: operationID == "shutdownDaemon" ? .accepted : .ok)
        let payload: String
        switch operationID {
        case _ where activity == .unreadable:
            response.status = .internalServerError
            payload = """
            {"ok":false,"error":{"code":"internal","message":"Failed","retryable":false,
            "correlationId":"corr-failed","details":[],"causes":[]}}
            """
        case "listSessions":
            payload = "{\"sessions\":[\(session)],\(metadata)}"
        case "getPlatformSetup":
            payload = """
            {"platforms":[{"platform":"ios","status":"ready","plan":[]\(job)}],
            "disk":{"freeBytes":1,"volume":"Data"},\(metadata)}
            """
        default:
            payload = "{\"accepted\":true,\"daemonBootId\":\"registered\",\(metadata)}"
        }
        response.headerFields[.contentType] = "application/json"
        response.headerFields[header] = Self.version.description
        return (response, HTTPBody(Data(payload.utf8)))
    }

    private var session: String {
        let owners = switch activity {
        case .recording: [owner("cli", "cli-1", "capture.video")]
        case .deviceInUse: [owner("daemon", "daemon-registered", "device.use")]
        case .passiveReaders: [
            owner("daemon", "traild-observations", "applications.observe-changes"),
            owner("daemon", "traild-crash-capture", "crash-capture.applications"),
        ]
        default: [String]()
        }
        let claims = activity == .scenarioClaim ? #"{"claimId":"claim-1","kind":"scenarioRun","ownerId":"owner-1"}"# : ""
        return """
        {"deviceId":"ios-simulator:11111111-2222-3333-4444-555555555555","sessionId":"session-1",
        "daemonBootId":"registered","generation":1,"state":"ready","readiness":"ready",
        "owners":[\(owners.joined(separator: ","))],"claims":[\(claims)],"refcount":\(owners.count),
        "health":"healthy","createdMonotonicNanoseconds":1,"staleReleaseCount":0}
        """
    }

    private var job: String {
        guard activity == .download || activity == .finishedDownload else { return "" }
        let outcome = activity == .finishedDownload ? #","outcome":"succeeded""# : ""
        return """
        ,"job":{"id":"job-1","platform":"ios","steps":["download"],"phase":"downloading","consecutiveFailures":0,
        "startedAtMilliseconds":1,"updatedAtMilliseconds":2\(outcome)}
        """
    }

    private func owner(_ kind: String, _ instance: String, _ operation: String) -> String {
        """
        {"ownerId":"owner-1","clientKind":"\(kind)","clientInstanceId":"\(instance)","operation":"\(operation)",
        "correlationId":"corr-owner","acquiredMonotonicNanoseconds":1}
        """
    }
}
