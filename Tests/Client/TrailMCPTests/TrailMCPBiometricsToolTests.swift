import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP biometrics tool")
struct TrailMCPBiometricsToolTests {
    @Test("dispatches each biometrics operation exactly once", arguments: BiometricsCase.allCases)
    fileprivate func dispatchesEachOperation(_ operation: BiometricsCase) async throws {
        let client = makeBiometricsClient()
        let definition = try #require(
            BiometricsTool.definitions(
                client: client,
                environmentDeviceID: "ios-simulator:environment"
            ).routed
        )

        let result = try await definition.handler(operation.arguments)

        let expectedOutput = try operation.expectedOutput()

        #expect(result.isError == false)
        #expect(result.structuredContent == expectedOutput)
        #expect(await client.invocations == [operation.invocation])
    }

    @Test(
        "every output conforms to the closed output schema",
        arguments: BiometricsCase.allCases
    )
    fileprivate func outputConformsToSchema(_ operation: BiometricsCase) async throws {
        let definition = try #require(
            BiometricsTool.definitions(
                client: makeBiometricsClient(),
                environmentDeviceID: biometricsDeviceID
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

    @Test(
        "rejects invalid biometrics shapes before dispatch",
        arguments: InvalidBiometricsCase.allCases
    )
    fileprivate func rejectsInvalidShapes(_ invalid: InvalidBiometricsCase) async throws {
        let client = makeBiometricsClient()
        let definition = try #require(
            BiometricsTool.definitions(
                client: client,
                environmentDeviceID: biometricsDeviceID
            ).routed
        )

        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await definition.handler(invalid.arguments)
        }
        #expect(await client.invocations.isEmpty)
    }

    @Test("advertises exact enums, closed variants, outputs, and conservative annotations")
    func schemaAndAnnotations() throws {
        let definition = try #require(
            BiometricsTool.unsplitDefinitions(
                client: makeBiometricsClient(),
                environmentDeviceID: nil
            ).first
        )
        let input = try #require(definition.tool.inputSchema.objectValue)
        let branches = try #require(input["oneOf"]?.arrayValue)
        let respondBranch = try #require(
            branches.first { branch in
                branch.objectValue?["properties"]?.objectValue?["operation"]?
                    .objectValue?["const"] == "respond"
            }?.objectValue)
        let respondProperties = try #require(respondBranch["properties"]?.objectValue)
        let output = try #require(definition.tool.outputSchema?.objectValue)
        let outputBranches = try #require(output["anyOf"]?.arrayValue)
        let outputPropertySets = Set(
            outputBranches.compactMap { branch in
                branch.objectValue?["properties"]?.objectValue.map { Set($0.keys) }
            })
        let promptOutput = try #require(
            outputBranches.first { branch in
                branch.objectValue?["properties"]?.objectValue?["active"] != nil
            }?.objectValue)
        let promptProperties = try #require(promptOutput["properties"]?.objectValue)

        #expect(input["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(branches.count == 4)
        #expect(branches.allSatisfy { $0.objectValue?["additionalProperties"] == false })
        #expect(
            operationConstants(in: branches)
                == ["enrollment", "prompt", "respond", "set_enrollment"]
        )
        #expect(enumValues(respondProperties["outcome"]) == ["match", "non-match"])
        #expect(output["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(outputBranches.count == 3)
        #expect(
            outputBranches.allSatisfy {
                $0.objectValue?["additionalProperties"] == false
            })
        #expect(
            outputPropertySets == [
                [
                    "deviceID", "sessionID", "generation", "metadata", "active", "modality",
                    "anchor", "purpose",
                ],
                ["deviceID", "sessionID", "generation", "metadata", "enrolled", "sensor"],
                ["deviceID", "sessionID", "generation", "metadata", "outcome"],
            ])
        #expect(
            enumValues(promptProperties["modality"])
                == Set(BiometricModality.allCases.map(\.rawValue))
        )
        #expect(
            enumValues(promptProperties["purpose"])
                == Set(BiometricPromptPurpose.allCases.map(\.rawValue))
        )
    }
}

private enum BiometricsCase: CaseIterable, Sendable {
    case prompt
    case enrollment
    case setEnrollment
    case respond

    var arguments: [String: Value] {
        var arguments: [String: Value] = [
            "operation": .string(operation),
            "deviceId": .string(biometricsDeviceID),
        ]
        switch self {
        case .setEnrollment:
            arguments["enrolled"] = true
        case .respond:
            arguments["outcome"] = .string(BiometricMatchOutcome.nonMatch.rawValue)
        case .prompt, .enrollment:
            break
        }
        return arguments
    }

    var invocation: FakeTrailMCPClient.Invocation {
        switch self {
        case .prompt:
            .detectBiometricPrompt(deviceID: biometricsDeviceID)
        case .enrollment:
            .biometricEnrollment(deviceID: biometricsDeviceID)
        case .setEnrollment:
            .setBiometricEnrollment(deviceID: biometricsDeviceID, enrolled: true)
        case .respond:
            .respondToBiometricPrompt(deviceID: biometricsDeviceID, outcome: .nonMatch)
        }
    }

    func expectedOutput() throws -> Value {
        switch self {
        case .prompt:
            try Value(biometricsPromptResult)
        case .enrollment, .setEnrollment:
            try Value(biometricsEnrollmentResult)
        case .respond:
            try Value(biometricsMatchResult)
        }
    }

    private var operation: String {
        switch self {
        case .prompt: "prompt"
        case .enrollment: "enrollment"
        case .setEnrollment: "set_enrollment"
        case .respond: "respond"
        }
    }
}

private enum InvalidBiometricsCase: CaseIterable, Sendable {
    case missingOperation
    case unknownOperation
    case extraField
    case crossVariantField
    case missingEnrollment
    case wrongEnrollmentType
    case missingOutcome
    case invalidOutcome

    var arguments: [String: Value] {
        switch self {
        case .missingOperation:
            return [:]
        case .unknownOperation:
            return ["operation": .string("scan")]
        case .extraField:
            return [
                "operation": .string("prompt"),
                "endpoint": .string("must-not-pass"),
            ]
        case .crossVariantField:
            return [
                "operation": .string("enrollment"),
                "outcome": .string("match"),
            ]
        case .missingEnrollment:
            return ["operation": .string("set_enrollment")]
        case .wrongEnrollmentType:
            return [
                "operation": .string("set_enrollment"),
                "enrolled": .string("yes"),
            ]
        case .missingOutcome:
            return ["operation": .string("respond")]
        case .invalidOutcome:
            return [
                "operation": .string("respond"),
                "outcome": .string("cancel"),
            ]
        }
    }
}

private func makeBiometricsClient() -> FakeTrailMCPClient {
    var handlers = FakeTrailMCPClient.Handlers()
    handlers.detectBiometricPrompt = { _ in biometricsPromptResult }
    handlers.biometricEnrollment = { _ in biometricsEnrollmentResult }
    handlers.setBiometricEnrollment = { _, _ in biometricsEnrollmentResult }
    handlers.respondToBiometricPrompt = { _, _ in biometricsMatchResult }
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

private let biometricsDeviceID = "ios-simulator:biometrics"
private let biometricsMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "biometrics-correlation"
)
private let biometricsPromptResult = BiometricPromptResult(
    deviceID: biometricsDeviceID,
    sessionID: "session-biometrics",
    generation: 4,
    active: true,
    modality: .face,
    anchor: NormalizedRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4),
    metadata: biometricsMetadata
)
private let biometricsEnrollmentResult = BiometricEnrollmentResult(
    deviceID: biometricsDeviceID,
    sessionID: "session-biometrics",
    generation: 4,
    enrolled: true,
    sensor: .face,
    metadata: biometricsMetadata
)
private let biometricsMatchResult = BiometricMatchResult(
    deviceID: biometricsDeviceID,
    sessionID: "session-biometrics",
    generation: 4,
    outcome: .nonMatch,
    metadata: biometricsMetadata
)
