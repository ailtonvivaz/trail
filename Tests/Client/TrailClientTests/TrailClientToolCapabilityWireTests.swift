import Foundation
import Testing
import TrailAPITypes
@testable import TrailClient

private let currentToolProtocolText = TrailProtocolVersion.current.description
private let currentToolWireProtocol = Components.Schemas.ProtocolVersion(
    major: Int(TrailProtocolVersion.current.major),
    minor: Int(TrailProtocolVersion.current.minor)
)

@Suite("TrailClient Tool capability wire")
struct TrailClientToolCapabilityWireTests {
    @Test("A device selector resolves to the canonical Tool response identity")
    func selectorResolvesToCanonicalDevice() async throws {
        let api = ToolCapabilityAPIStub(output: sampleToolOutput(deviceID: "ios-simulator:canonical"))
        let client = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let report = try await client.toolCapabilities(
            deviceID: "@started",
            clientKind: .test,
            clientInstanceID: "test-tools-selector"
        )

        #expect(report.deviceID == "ios-simulator:canonical")
        let input = try #require(await api.recordedInput())
        guard case let .json(body) = input.body else { return }
        #expect(body.deviceId == "@started")
    }

    @Test("Tool capability discovery maps the current protocol and request identity")
    func mapsReport() async throws {
        let api = ToolCapabilityAPIStub(output: sampleToolOutput())
        let client = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let report = try await client.toolCapabilities(
            deviceID: "ios-simulator:device-1",
            clientKind: .test,
            clientInstanceID: "test-tools-wire"
        )

        let input = try #require(await api.recordedInput())
        #expect(input.headers.xTrailProtocolVersion == currentToolProtocolText)
        let body: Components.Schemas.ToolCapabilitiesRequest = switch input.body {
        case let .json(body): body
        }
        #expect(body.deviceId == "ios-simulator:device-1")
        #expect(body.clientKind == .test)
        #expect(body.clientInstanceId == "test-tools-wire")
        #expect(report.providerID == "ios-simulator-tools")
        #expect(report.generation == 3)
        #expect(report.capabilities.map(\.capabilityID) == [.logs, .performance])
        #expect(report.capabilities.first?.operations.map(\.operationID) == ["backfill", "follow"])
        let performance = try #require(report.capabilities.last)
        #expect(performance.operations.first?.operationID == "sample")
        #expect(performance.operations.first?.status == .degraded)
        #expect(performance.operations.first?.diagnostic?.code == "metrics_limited_operation")
    }

    @Test("Non-canonical Tool capability payload is rejected")
    func rejectsNonCanonicalPayload() async {
        let api = ToolCapabilityAPIStub(output: sampleToolOutput(
            operations: ["follow", "backfill"]
        ))
        let client = OpenAPIWireClient(api: api, requestedProtocol: .current)

        do {
            _ = try await client.toolCapabilities(
                deviceID: "ios-simulator:device-1",
                clientKind: .test,
                clientInstanceID: "test-tools-wire"
            )
            Issue.record("Expected non-canonical operations to be rejected")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Duplicate operation IDs are rejected")
    func rejectsDuplicateOperations() async {
        let api = ToolCapabilityAPIStub(output: sampleToolOutput(
            operations: ["backfill", "backfill"]
        ))
        let client = OpenAPIWireClient(api: api, requestedProtocol: .current)

        do {
            _ = try await client.toolCapabilities(
                deviceID: "ios-simulator:device-1",
                clientKind: .test,
                clientInstanceID: "test-tools-wire"
            )
            Issue.record("Expected duplicate operation IDs to be rejected")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Empty operation IDs are rejected")
    func rejectsEmptyOperationID() async {
        let api = ToolCapabilityAPIStub(output: sampleToolOutput(operations: [""]))
        let client = OpenAPIWireClient(api: api, requestedProtocol: .current)

        do {
            _ = try await client.toolCapabilities(
                deviceID: "ios-simulator:device-1",
                clientKind: .test,
                clientInstanceID: "test-tools-wire"
            )
            Issue.record("Expected an empty operation ID to be rejected")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Empty operation arrays are rejected")
    func rejectsEmptyOperations() async {
        let api = ToolCapabilityAPIStub(output: sampleToolOutput(operations: []))
        let client = OpenAPIWireClient(api: api, requestedProtocol: .current)

        do {
            _ = try await client.toolCapabilities(
                deviceID: "ios-simulator:device-1",
                clientKind: .test,
                clientInstanceID: "test-tools-wire"
            )
            Issue.record("Expected an empty operation array to be rejected")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Degraded operations require a diagnostic")
    func rejectsDegradedOperationWithoutDiagnostic() async {
        let api = ToolCapabilityAPIStub(output: sampleToolOutput(
            operationStatus: .degraded
        ))
        let client = OpenAPIWireClient(api: api, requestedProtocol: .current)

        do {
            _ = try await client.toolCapabilities(
                deviceID: "ios-simulator:device-1",
                clientKind: .test,
                clientInstanceID: "test-tools-wire"
            )
            Issue.record("Expected a degraded operation without diagnostic to be rejected")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Capability status must match its operation aggregate")
    func rejectsCapabilityAggregateMismatch() async {
        let api = ToolCapabilityAPIStub(output: sampleToolOutput(
            capabilityStatus: .degraded
        ))
        let client = OpenAPIWireClient(api: api, requestedProtocol: .current)

        do {
            _ = try await client.toolCapabilities(
                deviceID: "ios-simulator:device-1",
                clientKind: .test,
                clientInstanceID: "test-tools-wire"
            )
            Issue.record("Expected a capability aggregate mismatch to be rejected")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Unavailable capabilities require a domain diagnostic")
    func rejectsUnavailableCapabilityWithoutDiagnostic() async {
        let operationDiagnostic = Components.Schemas.SafeDiagnostic(
            code: "operation_unavailable",
            message: "The operation is unavailable.",
            fields: []
        )
        let api = ToolCapabilityAPIStub(output: sampleToolOutput(
            capabilityStatus: .unavailable,
            operationStatus: .unavailable,
            operationDiagnostic: operationDiagnostic
        ))
        let client = OpenAPIWireClient(api: api, requestedProtocol: .current)

        do {
            _ = try await client.toolCapabilities(
                deviceID: "ios-simulator:device-1",
                clientKind: .test,
                clientInstanceID: "test-tools-wire"
            )
            Issue.record("Expected an unavailable capability without diagnostic to be rejected")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Whitespace-padded provider identities are rejected")
    func rejectsWhitespaceProviderID() async {
        let api = ToolCapabilityAPIStub(output: sampleToolOutput(
            providerID: " ios-simulator-tools"
        ))
        let client = OpenAPIWireClient(api: api, requestedProtocol: .current)

        do {
            _ = try await client.toolCapabilities(
                deviceID: "ios-simulator:device-1",
                clientKind: .test,
                clientInstanceID: "test-tools-wire"
            )
            Issue.record("Expected a whitespace-padded provider ID to be rejected")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Whitespace-padded operation identities are rejected")
    func rejectsWhitespaceOperationID() async {
        let api = ToolCapabilityAPIStub(output: sampleToolOutput(
            operations: [" backfill", "follow"]
        ))
        let client = OpenAPIWireClient(api: api, requestedProtocol: .current)

        do {
            _ = try await client.toolCapabilities(
                deviceID: "ios-simulator:device-1",
                clientKind: .test,
                clientInstanceID: "test-tools-wire"
            )
            Issue.record("Expected a whitespace-padded operation ID to be rejected")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Tool metadata protocol must match the selected response header")
    func rejectsMetadataProtocolMismatchPrecisely() async {
        #expect(currentToolProtocolText != "0.2")
        let api = ToolCapabilityAPIStub(output: sampleToolOutput(
            metadataProtocol: .init(major: 0, minor: 2)
        ))
        let client = OpenAPIWireClient(api: api, requestedProtocol: .current)

        do {
            _ = try await client.toolCapabilities(
                deviceID: "ios-simulator:device-1",
                clientKind: .test,
                clientInstanceID: "test-tools-wire"
            )
            Issue.record("Expected metadata protocol mismatch to be rejected")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
            #expect(error.message == "The daemon response metadata selected an incompatible protocol version.")
            #expect(error.details == [
                .init(key: "requested", value: currentToolProtocolText),
                .init(key: "received", value: "0.2"),
            ])
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }
}

@Suite("TrailClient Application wire")
struct TrailClientApplicationWireTests {
    @Test("A device selector resolves to the canonical Application receipt identity")
    func selectorResolvesToCanonicalDevice() async throws {
        let canonicalDeviceID = "ios-simulator:canonical"
        let api = ToolCapabilityAPIStub(
            output: sampleToolOutput(),
            applicationOutput: .ok(.init(
                headers: .init(xTrailProtocolVersion: currentToolProtocolText),
                body: .json(.init(
                    operation: .launch,
                    deviceId: canonicalDeviceID,
                    applicationId: "com.example.Sample",
                    selectedApplicationId: "com.example.Sample",
                    sessionId: "session-application",
                    generation: 4,
                    sequence: 2,
                    metadata: .init(
                        protocolVersion: currentToolWireProtocol,
                        correlationId: "corr-application"
                    )
                ))
            ))
        )
        let client = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let receipt = try await client.performApplicationOperation(
            deviceID: "@started",
            operation: .launch("com.example.Sample", .init()),
            clientKind: .test,
            clientInstanceID: "test-application-selector"
        )

        #expect(receipt.deviceID == canonicalDeviceID)
        let input = try #require(await api.recordedApplicationInput())
        guard case let .json(body) = input.body else { return }
        #expect(body.deviceId == "@started")
    }

    @Test("App details keep a known push restriction and allow an unknown status")
    func pushAvailability() throws {
        for reason: String? in ["push_requires_firebase", nil] {
            let details = try GeneratedModelMapper.applicationDetails(.init(
                application: .init(applicationId: "com.example.Sample", name: "Sample", system: false),
                pushUnavailableReason: reason,
                urlSchemes: [],
                linkDomains: [],
                metadata: .init(protocolVersion: currentToolWireProtocol, correlationId: "corr-details")
            ))
            #expect(details.pushUnavailableReason == reason)
        }
    }

    @Test("A push preserves the JSON types and returns the resolved target and known permission")
    func pushDocument() async throws {
        let api = ToolCapabilityAPIStub(output: sampleToolOutput(), pushApplicationID: "com.example.app")
        let client = OpenAPIWireClient(api: api, requestedProtocol: .current)
        let payload = Data(#"{"aps":{"alert":"Ready","mutable-content":1},"order":[42,true,null,"42"]}"#.utf8)
        let receipt = try await client.sendPush(
            deviceID: "@started",
            applicationID: "com.example.app",
            payload: payload,
            clientKind: .test,
            clientInstanceID: "test-push"
        )
        #expect(receipt.deviceID == "ios-simulator:canonical")
        #expect(receipt.applicationID == "com.example.app")
        #expect(receipt.notificationsAllowed == false)
        let input = try #require(await api.recordedPushInput())
        guard case let .json(body) = input.body else {
            Issue.record("Expected a push document")
            return
        }
        #expect(body.deviceId == "@started")
        #expect(body.applicationId == "com.example.app")
        #expect(body.clientInstanceId == "test-push")
        #expect(body.operation == .sendPush)
        #expect(body.title == nil && body.body == nil && body.data == nil)
        let forwarded = try JSONEncoder().encode(#require(body.payload))
        let expected = try #require(JSONSerialization.jsonObject(with: payload) as? NSDictionary)
        let actual = try #require(JSONSerialization.jsonObject(with: forwarded) as? NSDictionary)
        #expect(actual == expected)
    }

    @Test("A push cannot be acknowledged on behalf of another app")
    func wrongPushTarget() async throws {
        let api = ToolCapabilityAPIStub(output: sampleToolOutput(), pushApplicationID: "com.example.other")
        let client = OpenAPIWireClient(api: api, requestedProtocol: .current)
        do {
            _ = try await client.sendPush(
                deviceID: "@started", applicationID: "com.example.app",
                payload: Data(#"{"aps":{"alert":"Ready"}}"#.utf8), clientKind: .test, clientInstanceID: "test-push"
            )
            Issue.record("Expected the mismatched push receipt to fail")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
        }
    }

    @Test("A non-object document never reaches the daemon")
    func malformedPushDocument() async throws {
        let api = ToolCapabilityAPIStub(output: sampleToolOutput())
        let client = OpenAPIWireClient(api: api, requestedProtocol: .current)
        do {
            _ = try await client.sendPush(
                deviceID: "@started", applicationID: "com.example.app",
                payload: Data("[]".utf8), clientKind: .test, clientInstanceID: "test-push"
            )
            Issue.record("Expected a push object")
        } catch let error as TrailClientError {
            #expect(error.code == .invalidArgument)
        }
        let recorded = await api.recordedPushInput()
        #expect(recorded == nil)
    }
}

private actor ToolCapabilityAPIStub: APIProtocol {
    private let output: Operations.ListToolCapabilities.Output
    private let applicationOutput: Operations.PerformApplicationOperation.Output?
    private var input: Operations.ListToolCapabilities.Input?
    private var applicationInput: Operations.PerformApplicationOperation.Input?
    private let pushApplicationID: String?
    private var pushInput: Operations.PerformNotificationOperation.Input?

    init(
        output: Operations.ListToolCapabilities.Output,
        applicationOutput: Operations.PerformApplicationOperation.Output? = nil,
        pushApplicationID: String? = nil
    ) {
        self.output = output
        self.applicationOutput = applicationOutput
        self.pushApplicationID = pushApplicationID
    }

    func listToolCapabilities(
        _ input: Operations.ListToolCapabilities.Input
    ) async throws -> Operations.ListToolCapabilities.Output {
        self.input = input
        return output
    }

    func recordedInput() -> Operations.ListToolCapabilities.Input? { input }

    func performNotificationOperation(
        _ input: Operations.PerformNotificationOperation.Input
    ) async throws -> Operations.PerformNotificationOperation.Output {
        pushInput = input
        guard let pushApplicationID else { throw UnexpectedToolAPICall() }
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: currentToolProtocolText),
            body: .json(.init(
                operation: .sendPush,
                deviceId: "ios-simulator:canonical",
                applicationId: pushApplicationID,
                notificationsAllowed: false,
                metadata: .init(protocolVersion: currentToolWireProtocol, correlationId: "corr-push")
            ))
        ))
    }

    func recordedPushInput() -> Operations.PerformNotificationOperation.Input? { pushInput }

    func performApplicationOperation(
        _ input: Operations.PerformApplicationOperation.Input
    ) async throws -> Operations.PerformApplicationOperation.Output {
        applicationInput = input
        guard let applicationOutput else { throw UnexpectedToolAPICall() }
        return applicationOutput
    }

    func recordedApplicationInput() -> Operations.PerformApplicationOperation.Input? {
        applicationInput
    }

    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        _ = input
        throw UnexpectedToolAPICall()
    }

    func listDevices(_ input: Operations.ListDevices.Input) async throws -> Operations.ListDevices.Output {
        _ = input
        throw UnexpectedToolAPICall()
    }

    func listSessions(_ input: Operations.ListSessions.Input) async throws -> Operations.ListSessions.Output {
        _ = input
        throw UnexpectedToolAPICall()
    }

    func probeSession(_ input: Operations.ProbeSession.Input) async throws -> Operations.ProbeSession.Output {
        _ = input
        throw UnexpectedToolAPICall()
    }

    func getScreenInfo(_ input: Operations.GetScreenInfo.Input) async throws -> Operations.GetScreenInfo.Output {
        _ = input
        throw UnexpectedToolAPICall()
    }

    func captureScreenImage(_ input: Operations.CaptureScreenImage.Input) async throws -> Operations.CaptureScreenImage.Output {
        _ = input
        throw UnexpectedToolAPICall()
    }

    func capturePerceptionSnapshot(
        _ input: Operations.CapturePerceptionSnapshot.Input
    ) async throws -> Operations.CapturePerceptionSnapshot.Output {
        _ = input
        throw UnexpectedToolAPICall()
    }

    func performInputAction(
        _ input: Operations.PerformInputAction.Input
    ) async throws -> Operations.PerformInputAction.Output {
        _ = input
        throw UnexpectedToolAPICall()
    }

    func waitForSynchronization(
        _ input: Operations.WaitForSynchronization.Input
    ) async throws -> Operations.WaitForSynchronization.Output {
        _ = input
        throw UnexpectedToolAPICall()
    }

    func shutdownDaemon(
        _ input: Operations.ShutdownDaemon.Input
    ) async throws -> Operations.ShutdownDaemon.Output {
        _ = input
        throw UnexpectedToolAPICall()
    }
}

private struct UnexpectedToolAPICall: Error {}

private func sampleToolOutput(
    deviceID: String = "ios-simulator:device-1",
    operations: [String] = ["backfill", "follow"],
    providerID: String = "ios-simulator-tools",
    capabilityStatus: Components.Schemas.ToolCapabilityStatus = .ready,
    capabilityDiagnostic: Components.Schemas.SafeDiagnostic? = nil,
    operationStatus: Components.Schemas.ToolCapabilityStatus = .ready,
    operationDiagnostic: Components.Schemas.SafeDiagnostic? = nil,
    metadataProtocol: Components.Schemas.ProtocolVersion = currentToolWireProtocol
) -> Operations.ListToolCapabilities.Output {
    .ok(.init(
        headers: .init(xTrailProtocolVersion: currentToolProtocolText),
        body: .json(.init(
            providerId: providerID,
            deviceId: deviceID,
            sessionId: "session-tools",
            generation: 3,
            capabilities: [
                .init(
                    capabilityId: .logs,
                    status: capabilityStatus,
                    operations: wireOperations(
                        operations,
                        status: operationStatus,
                        diagnostic: operationDiagnostic
                    ),
                    diagnostic: capabilityDiagnostic
                ),
                .init(
                    capabilityId: .performance,
                    status: .degraded,
                    operations: wireOperations(
                        ["sample"],
                        status: .degraded,
                        diagnostic: .init(
                            code: "metrics_limited_operation",
                            message: "Only process metrics are available for this operation.",
                            fields: []
                        )
                    ),
                    diagnostic: .init(
                        code: "metrics_limited",
                        message: "Only process metrics are available.",
                        fields: []
                    )
                ),
            ],
            metadata: .init(
                protocolVersion: metadataProtocol,
                correlationId: "corr-tools"
            )
        ))
    ))
}

private func wireOperations(
    _ operationIDs: [String],
    status: Components.Schemas.ToolCapabilityStatus = .ready,
    diagnostic: Components.Schemas.SafeDiagnostic? = nil
) -> [Components.Schemas.ToolOperationAvailability] {
    operationIDs.map { operationID in
        .init(operationId: operationID, status: status, diagnostic: diagnostic)
    }
}
