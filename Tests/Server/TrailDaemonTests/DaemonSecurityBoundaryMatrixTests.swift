import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
import TrailAPITypes
@testable import TrailDaemon

@Suite("Daemon security boundary matrix")
struct DaemonSecurityBoundaryMatrixTests {
    @Test(
        "REST middleware and WebSocket upgrade reject the same hostile request",
        arguments: rejectedRequestCases
    )
    fileprivate func restAndWebSocketSharePolicy(
        testCase: RejectedRequestCase
    ) async throws {
        let token = try DaemonBearerToken(rawValue: String(repeating: "a", count: 64))
        let requestGuard = DaemonRequestGuard(
            policy: DaemonRequestSecurityPolicy(
                expectedHost: securityExpectedHost,
                bearerToken: token
            ),
            correlationGenerator: FixedSecurityCorrelationIDGenerator()
        )
        let request = makeRequest(testCase: testCase, token: token)

        let (restResponse, restBody) = try await requestGuard.intercept(
            request,
            body: nil,
            metadata: .init(),
            operationID: "security.matrix"
        ) { _, _, _ in
            Issue.record("A rejected REST request crossed the authorization boundary")
            return (HTTPResponse(status: .noContent), nil)
        }

        #expect(restResponse.status.code == testCase.expectedHTTPStatus)
        let encodedBody = try #require(restBody)
        let data = try await Data(collecting: encodedBody, upTo: 16_384)
        let envelope = try JSONDecoder().decode(SecurityErrorEnvelope.self, from: data)
        #expect(envelope.error.code == testCase.expectedCode.rawValue)
        #expect(envelope.error.correlationID == securityCorrelationID)

        do {
            _ = try await requestGuard.authorize(request: request)
            Issue.record("A rejected WebSocket upgrade crossed the authorization boundary")
        } catch let error as TrailError {
            #expect(error.code == testCase.expectedCode)
        } catch {
            Issue.record("Expected TrailError, received \(String(reflecting: type(of: error)))")
        }
    }

    @Test("authorized REST and WebSocket requests negotiate through the same guard")
    func authorizedRequestsSharePolicy() async throws {
        let token = try DaemonBearerToken(rawValue: String(repeating: "b", count: 64))
        let requestGuard = DaemonRequestGuard(
            policy: DaemonRequestSecurityPolicy(
                expectedHost: securityExpectedHost,
                bearerToken: token
            )
        )
        let request = makeAuthorizedRequest(token: token)

        let (restResponse, restBody) = try await requestGuard.intercept(
            request,
            body: nil,
            metadata: .init(),
            operationID: "security.authorized"
        ) { _, _, _ in
            (HTTPResponse(status: .noContent), nil)
        }
        #expect(restResponse.status == .noContent)
        #expect(restBody == nil)

        let selectedVersion = try await requestGuard.authorize(request: request)
        #expect(selectedVersion == .init(major: 0, minor: 1))
    }

    @Test("an authenticated hold cannot inject server-owned owner fields")
    func sessionHoldRejectsOwnerIdentityInjection() async throws {
        let fixture = try SecurityFixture.make()
        let token = try DaemonBearerToken(rawValue: String(repeating: "c", count: 64))
        let requestGuard = DaemonRequestGuard(
            policy: DaemonRequestSecurityPolicy(
                expectedHost: securityExpectedHost,
                bearerToken: token
            )
        )
        _ = try await requestGuard.authorize(request: makeAuthorizedRequest(token: token))

        let wire = try DaemonSessionHoldWireSession(
            application: fixture.application,
            connectionID: "security-owner-connection",
            selectedProtocolVersion: .current
        )
        let response = try #require(try await wire.receiveText(
            """
            {
              "type":"session.acquire",
              "requestId":"security-owner-request",
              "deviceId":"\(fixture.device.deviceID.rawValue)",
              "clientKind":"test",
              "clientInstanceId":"attacker-diagnostic",
              "ownerId":"attacker-owner",
              "operation":"attacker-operation",
              "claims":["runnerMaintenance"]
            }
            """
        ))
        #expect(response.terminal)
        let rejection = try JSONDecoder().decode(
            Components.Schemas.SessionErrorEvent.self,
            from: Data(response.text.utf8)
        )
        #expect(rejection.error.code == .invalidArgument)
        let snapshots = try await fixture.application.sessionSnapshots()
        #expect(snapshots.isEmpty)

        _ = await wire.disconnect()
        _ = await (await fixture.application.beginShutdown()).value
    }

#if canImport(Darwin) || canImport(Glibc)
    @Test("registry and credential reads refuse symlink substitution")
    func stateFilesRefuseSymlinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-security-symlink-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            do {
                try FileManager.default.removeItem(at: root)
            } catch {
                Issue.record("Failed to remove security fixture: \(error)")
            }
        }

        let paths = DaemonStatePaths(rootDirectory: root)
        try DaemonSecureFile.prepareDirectory(paths.credentialsDirectory)
        let attackerFile = root.appendingPathComponent("attacker-state", isDirectory: false)
        try DaemonSecureFile.writeAtomically(
            Data(String(repeating: "d", count: 64).utf8),
            to: attackerFile
        )

        let tokenURL = try paths.tokenURL(daemonBootID: "security-symlink")
        try FileManager.default.createSymbolicLink(at: tokenURL, withDestinationURL: attackerFile)
        try FileManager.default.createSymbolicLink(
            at: paths.registryURL,
            withDestinationURL: attackerFile
        )

        #expect(throws: DaemonInfrastructureError.self) {
            _ = try DaemonTokenStore(tokenURL: tokenURL).read()
        }
        #expect(throws: DaemonInfrastructureError.self) {
            _ = try DaemonRegistryStore(paths: paths).read()
        }
    }
#endif
}

private struct RejectedRequestCase: Sendable, CustomTestStringConvertible {
    let name: String
    let host: String?
    let origin: String?
    let authorization: AuthorizationValue
    let expectedCode: TrailErrorCode
    let expectedHTTPStatus: Int

    var testDescription: String { name }
}

private enum AuthorizationValue: Sendable {
    case absent
    case valid
    case literal(String)
}

private let rejectedRequestCases: [RejectedRequestCase] = [
    .init(
        name: "missing credential",
        host: securityExpectedHost,
        origin: nil,
        authorization: .absent,
        expectedCode: .unauthenticated,
        expectedHTTPStatus: 401
    ),
    .init(
        name: "wrong credential",
        host: securityExpectedHost,
        origin: nil,
        authorization: .literal("Bearer \(String(repeating: "e", count: 64))"),
        expectedCode: .unauthenticated,
        expectedHTTPStatus: 401
    ),
    .init(
        name: "missing Host",
        host: nil,
        origin: nil,
        authorization: .valid,
        expectedCode: .forbidden,
        expectedHTTPStatus: 403
    ),
    .init(
        name: "Host alias",
        host: "localhost:49152",
        origin: nil,
        authorization: .valid,
        expectedCode: .forbidden,
        expectedHTTPStatus: 403
    ),
    .init(
        name: "Host suffix attack",
        host: "127.0.0.1:49152.attacker.invalid",
        origin: nil,
        authorization: .valid,
        expectedCode: .forbidden,
        expectedHTTPStatus: 403
    ),
    .init(
        name: "browser Origin",
        host: securityExpectedHost,
        origin: "https://attacker.invalid",
        authorization: .valid,
        expectedCode: .forbidden,
        expectedHTTPStatus: 403
    ),
]

private let securityExpectedHost = "127.0.0.1:49152"
private let securityCorrelationID = "corr-security-matrix"

private func makeRequest(
    testCase: RejectedRequestCase,
    token: DaemonBearerToken
) -> HTTPRequest {
    var headers: HTTPFields = [:]
    headers[DaemonWireHeaders.protocolVersion] = DaemonWireProtocol.currentText
    if let origin = testCase.origin {
        headers[.origin] = origin
    }
    switch testCase.authorization {
    case .absent:
        break
    case .valid:
        headers[.authorization] = "Bearer \(token.rawValue)"
    case let .literal(value):
        headers[.authorization] = value
    }
    return HTTPRequest(
        method: .post,
        scheme: "http",
        authority: testCase.host,
        path: "/v0/session-probes",
        headerFields: headers
    )
}

private func makeAuthorizedRequest(token: DaemonBearerToken) -> HTTPRequest {
    makeRequest(
        testCase: .init(
            name: "authorized",
            host: securityExpectedHost,
            origin: nil,
            authorization: .valid,
            expectedCode: .internal,
            expectedHTTPStatus: 204
        ),
        token: token
    )
}

private struct SecurityErrorEnvelope: Decodable {
    struct EncodedError: Decodable {
        let code: String
        let correlationID: String

        private enum CodingKeys: String, CodingKey {
            case code
            case correlationID = "correlationId"
        }
    }

    let error: EncodedError
}

private struct FixedSecurityCorrelationIDGenerator: DaemonCorrelationIDGenerating {
    func makeCorrelationID() -> String { securityCorrelationID }
}

private struct SecurityFixture {
    let device: TrailRuntime.DeviceDescriptor
    let application: DaemonApplication

    static func make() throws -> SecurityFixture {
        let device = try TrailRuntime.DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "security-device"),
            platform: .iOS,
            environment: .simulator,
            name: "Security iPhone",
            runtime: "iOS Test",
            observedState: .started,
            bootIdentity: "security-boot",
            observedMonotonicNanoseconds: 1
        )
        let adapter = FakeSessionAdapter(devices: [device])
        let service = try DaemonRuntimeService(
            daemonBootID: "daemon-security-boot",
            adapters: [adapter],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator()
        )
        return SecurityFixture(
            device: device,
            application: DaemonApplication(runtimeService: service)
        )
    }
}
