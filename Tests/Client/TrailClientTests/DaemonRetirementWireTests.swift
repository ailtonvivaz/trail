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

    private func makeWire(transport: RetirementTransport, version: TrailProtocolVersion) throws -> OpenAPIWireClient {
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
