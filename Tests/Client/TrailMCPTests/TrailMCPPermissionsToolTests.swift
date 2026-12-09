import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP permissions tool")
struct TrailMCPPermissionsToolTests {
    @Test("dispatches each permissions operation exactly once", arguments: PermissionCase.allCases)
    fileprivate func dispatchesEachOperation(_ operation: PermissionCase) async throws {
        let client = makePermissionsClient()
        let definition = try #require(
            PermissionsTool.definitions(
                client: client,
                environmentDeviceID: "ios-simulator:environment"
            ).routed
        )

        let result = try await definition.handler(operation.arguments)

        let expectedOutput = try Value(permissionResult)

        #expect(result.isError == false)
        #expect(result.structuredContent == expectedOutput)
        #expect(await client.invocations == [operation.invocation])
    }

    @Test("every output conforms to the closed output schema", arguments: PermissionCase.allCases)
    fileprivate func outputConformsToSchema(_ operation: PermissionCase) async throws {
        let definition = try #require(
            PermissionsTool.definitions(
                client: makePermissionsClient(),
                environmentDeviceID: permissionDeviceID
            ).routed
        )

        let output = try #require(try await definition.handler(operation.arguments).structuredContent)

        #expect(
            TrailMCPSchemaConformance.violations(
                of: output,
                against: try #require(definition.tool.outputSchema)
            ) == []
        )
    }

    @Test("applicationId names the app like every other tool; bundleId still works")
    func applicationIDAlias() async throws {
        for arguments: [String: Value] in [
            ["operation": "list", "applicationId": .string(permissionBundleID)],
            ["operation": "list", "bundleId": .string(permissionBundleID)],
            ["operation": "list", "applicationId": .string(permissionBundleID), "bundleId": .string(permissionBundleID)],
        ] {
            let client = makePermissionsClient()
            let definition = try #require(
                PermissionsTool.definitions(client: client, environmentDeviceID: nil).routed
            )
            _ = try await definition.handler(arguments)
            #expect(await client.invocations == [
                .listAppPermissions(deviceID: "@started", bundleID: permissionBundleID),
            ])
        }
        let definition = try #require(
            PermissionsTool.definitions(client: makePermissionsClient(), environmentDeviceID: nil).routed
        )
        for arguments: [String: Value] in [
            ["operation": "list"],
            ["operation": "list", "applicationId": "com.a", "bundleId": "com.b"],
        ] {
            let result = try? await definition.handler(arguments)
            #expect(result == nil || result?.isError == true)
        }
    }

    @Test("uses automatic selection without a preflight")
    func automaticSelection() async throws {
        let client = makePermissionsClient()
        let definition = try #require(
            PermissionsTool.definitions(client: client, environmentDeviceID: nil).routed
        )

        _ = try await definition.handler([
            "operation": "list",
            "bundleId": .string(permissionBundleID),
        ])

        #expect(
            await client.invocations == [
                .listAppPermissions(deviceID: "@started", bundleID: permissionBundleID)
            ])
    }

    @Test("delegates semantic bundle validation to TrailClient")
    func semanticValidationRemainsInClient() async throws {
        let client = makePermissionsClient()
        let definition = try #require(
            PermissionsTool.definitions(
                client: client,
                environmentDeviceID: permissionDeviceID
            ).routed
        )

        _ = try await definition.handler([
            "operation": "list",
            "bundleId": "not a canonical bundle identifier",
        ])

        #expect(
            await client.invocations == [
                .listAppPermissions(
                    deviceID: permissionDeviceID,
                    bundleID: "not a canonical bundle identifier"
                )
            ])
    }

    @Test("lets typed client errors flow after one exact dispatch")
    func typedClientErrorFlows() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.listAppPermissions = { _, _ in
            throw TrailClientError(
                code: .capabilityUnavailable,
                message: "Permissions are unavailable in this fixture."
            )
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try #require(
            PermissionsTool.definitions(
                client: client,
                environmentDeviceID: permissionDeviceID
            ).routed
        )

        await #expect(throws: TrailClientError.self) {
            _ = try await definition.handler([
                "operation": "list",
                "bundleId": .string(permissionBundleID),
            ])
        }
        #expect(
            await client.invocations == [
                .listAppPermissions(deviceID: permissionDeviceID, bundleID: permissionBundleID)
            ])
    }

    @Test(
        "rejects invalid permissions shapes before dispatch",
        arguments: InvalidPermissionCase.allCases
    )
    fileprivate func rejectsInvalidShapes(_ invalid: InvalidPermissionCase) async throws {
        let client = makePermissionsClient()
        let definition = try #require(
            PermissionsTool.definitions(
                client: client,
                environmentDeviceID: permissionDeviceID
            ).routed
        )

        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await definition.handler(invalid.arguments)
        }
        #expect(await client.invocations.isEmpty)
    }

    @Test("advertises exact enums, closed variants, output, and conservative annotations")
    func schemaAndAnnotations() throws {
        let definition = try #require(
            PermissionsTool.unsplitDefinitions(
                client: makePermissionsClient(),
                environmentDeviceID: nil
            ).first
        )
        let input = try #require(definition.tool.inputSchema.objectValue)
        let branches = try #require(input["oneOf"]?.arrayValue)
        let setBranch = try #require(
            branches.first { branch in
                branch.objectValue?["properties"]?.objectValue?["operation"]?
                    .objectValue?["const"] == "set"
            }?.objectValue)
        let setProperties = try #require(setBranch["properties"]?.objectValue)
        let output = try #require(definition.tool.outputSchema?.objectValue)
        let outputProperties = try #require(output["properties"]?.objectValue)
        let permission = try #require(
            outputProperties["permissions"]?.objectValue?["items"]?.objectValue
        )
        let permissionProperties = try #require(permission["properties"]?.objectValue)
        let impact = try #require(
            permissionProperties["impacts"]?.objectValue?["items"]?.objectValue
        )
        let impactProperties = try #require(impact["properties"]?.objectValue)

        #expect(input["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(branches.count == 3)
        #expect(branches.allSatisfy { $0.objectValue?["additionalProperties"] == false })
        #expect(operationConstants(in: branches) == ["list", "reset", "set"])
        #expect(
            enumValues(setProperties["kind"]) == Set(PermissionKind.allCases.map(\.rawValue))
        )
        #expect(
            enumValues(setProperties["status"])
                == Set(PermissionStatus.allCases.map(\.rawValue))
        )
        #expect(output["additionalProperties"] == false)
        #expect(
            Set(outputProperties.keys) == [
                "deviceID", "sessionID", "generation", "bundleID", "permissions", "note",
                "metadata",
            ])
        #expect(permission["additionalProperties"] == false)
        #expect(
            Set(permissionProperties.keys) == [
                "kind", "label", "status", "settableStatuses", "nativeIdentifiers", "impacts",
                "note",
            ])
        #expect(impact["additionalProperties"] == false)
        #expect(Set(impactProperties.keys) == ["status", "impact"])
        #expect(
            enumValues(impactProperties["impact"])
                == [
                    PermissionChangeImpact.none.rawValue,
                    PermissionChangeImpact.appRestart.rawValue,
                    PermissionChangeImpact.springboardRestart.rawValue,
                ]
        )
    }
}

private enum PermissionCase: CaseIterable, Sendable {
    case list
    case set
    case reset

    var arguments: [String: Value] {
        var arguments: [String: Value] = [
            "operation": .string(operation),
            "deviceId": .string(permissionDeviceID),
            "bundleId": .string(permissionBundleID),
        ]
        if case .set = self {
            arguments["kind"] = .string(PermissionKind.camera.rawValue)
            arguments["status"] = .string(PermissionStatus.granted.rawValue)
        }
        return arguments
    }

    var invocation: FakeTrailMCPClient.Invocation {
        switch self {
        case .list:
            .listAppPermissions(deviceID: permissionDeviceID, bundleID: permissionBundleID)
        case .set:
            .setAppPermission(
                deviceID: permissionDeviceID,
                bundleID: permissionBundleID,
                kind: .camera,
                status: .granted
            )
        case .reset:
            .resetAppPermissions(deviceID: permissionDeviceID, bundleID: permissionBundleID)
        }
    }

    private var operation: String {
        switch self {
        case .list: "list"
        case .set: "set"
        case .reset: "reset"
        }
    }
}

private enum InvalidPermissionCase: CaseIterable, Sendable {
    case missingOperation
    case unknownOperation
    case wrongOperationType
    case extraField
    case crossVariantField
    case missingBundleID
    case invalidKind
    case invalidStatus

    var arguments: [String: Value] {
        let base: [String: Value] = [
            "operation": .string("list"),
            "bundleId": .string(permissionBundleID),
        ]
        switch self {
        case .missingOperation:
            return ["bundleId": .string(permissionBundleID)]
        case .unknownOperation:
            return [
                "operation": .string("grant"),
                "bundleId": .string(permissionBundleID),
            ]
        case .wrongOperationType:
            return [
                "operation": .int(1),
                "bundleId": .string(permissionBundleID),
            ]
        case .extraField:
            return base.merging(["token": .string("must-not-pass")]) { _, replacement in
                replacement
            }
        case .crossVariantField:
            return base.merging(["status": .string("granted")]) { _, replacement in
                replacement
            }
        case .missingBundleID:
            return ["operation": .string("reset")]
        case .invalidKind:
            return [
                "operation": .string("set"),
                "bundleId": .string(permissionBundleID),
                "kind": .string("filesystem"),
                "status": .string("granted"),
            ]
        case .invalidStatus:
            return [
                "operation": .string("set"),
                "bundleId": .string(permissionBundleID),
                "kind": .string("camera"),
                "status": .string("allowed"),
            ]
        }
    }
}

private func makePermissionsClient() -> FakeTrailMCPClient {
    var handlers = FakeTrailMCPClient.Handlers()
    handlers.listAppPermissions = { _, _ in permissionResult }
    handlers.setAppPermission = { _, _, _, _ in permissionResult }
    handlers.resetAppPermissions = { _, _ in permissionResult }
    return FakeTrailMCPClient(handlers: handlers)
}

private func operationConstants(in branches: [Value]) -> Set<String> {
    Set(
        branches.compactMap { branch in
            branch.objectValue?["properties"]?.objectValue?["operation"]?
                .objectValue?["const"]?.stringValue
        })
}

private func enumValues(_ schema: Value?) -> Set<String> {
    Set(schema?.objectValue?["enum"]?.arrayValue?.compactMap(\.stringValue) ?? [])
}

private let permissionDeviceID = "ios-simulator:permissions"
private let permissionBundleID = "dev.trail.Sample"
private let permissionMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "permissions-correlation"
)
private let permissionResult = AppPermissionsResult(
    deviceID: permissionDeviceID,
    sessionID: "session-permissions",
    generation: 3,
    bundleID: permissionBundleID,
    permissions: [
        AppPermission(
            kind: .camera,
            status: .granted,
            settableStatuses: [.notDetermined, .denied, .granted],
            nativeIdentifiers: ["kTCCServiceCamera"],
            impacts: [.granted: .appRestart],
            note: "Restarts the app when changed."
        )
    ],
    note: "Permissions read through TCC.",
    metadata: permissionMetadata
)
