import Foundation
import MCP
import TrailClient
import TrailToolCalls

/// `run_batch` (several known steps in one call), `get_batch` (a batch's full answer by id) and
/// `assert_element` (does an element condition hold: passed or not).
enum BatchTool {
    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?,
        observations: TrailMCPObservationMemory,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [TrailMCPToolDefinition] {
        let lastBatch = LastBatch()
        return [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "run_batch",
                    title: "Run a batch of steps",
                    description: runDescription,
                    inputSchema: BatchSchemas.runInput,
                    annotations: .init(
                        title: "Run a batch of steps",
                        readOnlyHint: false,
                        destructiveHint: true,
                        idempotentHint: false,
                        openWorldHint: false
                    ),
                    outputSchema: TrailMCPSchema.asRoot(BatchSchemas.batchBrief)
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        RunArguments.self,
                        from: arguments,
                        allowedKeys: ["deviceId", "steps", "format"]
                    )
                    let steps = try decoded.steps.map(toolCallStep)
                    let secrets = try TrailActionBatchVariables.resolve(steps: steps, environment: environment)
                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )
                    let batchID = UUID().uuidString.lowercased()
                    // Kept before the call: a cancelled call gets no answer, and get_batch reads it then.
                    await lastBatch.set(batchID)
                    let result = try await client.runActionBatch(
                        deviceID: deviceID,
                        steps: steps,
                        secrets: secrets,
                        batchID: batchID,
                        agentEvidence: true
                    )
                    if let synchronization = result.synchronization {
                        await observations.record(synchronization, deviceSelector: deviceID)
                    }
                    return try TrailMCPResult.success(
                        text: summary(result),
                        output: TrailMCPResult.isoDated(ActionBatchBrief(result, format: decoded.format ?? .compact))
                    )
                }
            ),
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "get_batch",
                    title: "Get a batch",
                    description: "Reads a run_batch from the last hour: the full answer of each step that ran. Without batchId, this server's last batch (also one you cancelled).",
                    inputSchema: TrailMCPSchema.rootObject(
                        properties: ["batchId": TrailMCPSchema.string(description: "From run_batch.")],
                        required: []
                    ),
                    annotations: .init(
                        title: "Get a batch",
                        readOnlyHint: true,
                        destructiveHint: false,
                        idempotentHint: true,
                        openWorldHint: false
                    ),
                    outputSchema: BatchSchemas.detailOutput
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        ReadArguments.self,
                        from: arguments,
                        allowedKeys: ["batchId"]
                    )
                    let lastBatchID = await lastBatch.value
                    guard let batchID = decoded.batchId ?? lastBatchID else {
                        throw TrailMCPArgumentError(message: "No batch ran on this server yet; pass batchId.")
                    }
                    let detail = try await client.readActionBatch(batchID: batchID)
                    return try TrailMCPResult.success(
                        text: summary(detail.result),
                        output: TrailMCPResult.isoDated(detail)
                    )
                }
            ),
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "assert_element",
                    title: "Assert an element",
                    description: "Checks one element condition and answers passed: true or false (appears, disappears, actionable, or hasText with text), waiting up to timeoutMilliseconds. A screen that cannot be read is an error, not a failed assertion.",
                    inputSchema: BatchSchemas.assertInput,
                    annotations: .init(
                        title: "Assert an element",
                        readOnlyHint: true,
                        destructiveHint: false,
                        idempotentHint: true,
                        openWorldHint: false
                    ),
                    outputSchema: TrailMCPSchema.asRoot(BatchSchemas.assertionBrief)
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        AssertArguments.self,
                        from: try queryAsObject(arguments),
                        allowedKeys: [
                            "deviceId", "applicationId", "query", "until", "text",
                            "timeoutMilliseconds", "pollIntervalMilliseconds", "format",
                        ]
                    )
                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )
                    let element = SynchronizationTool.ElementArguments(
                        query: decoded.query,
                        until: decoded.until,
                        text: decoded.text
                    )
                    let assertion = try await client.assertElement(
                        deviceID: deviceID,
                        applicationID: decoded.applicationID,
                        condition: try element.makeCondition(),
                        timeoutMilliseconds: decoded.timeoutMilliseconds ?? 5_000,
                        pollIntervalMilliseconds: decoded.pollIntervalMilliseconds,
                        agentEvidence: true
                    )
                    await observations.record(assertion.synchronization, deviceSelector: deviceID)
                    let state = assertion.synchronization.element.map { ", state \($0.state.rawValue)" } ?? ""
                    return try TrailMCPResult.success(
                        text: "Assertion \(assertion.passed ? "passed" : "failed")\(state).",
                        output: TrailMCPResult.isoDated(
                            ElementAssertionBrief(assertion, format: decoded.format ?? .compact)
                        )
                    )
                }
            ),
        ]
    }

    static let runDescription = """
    Runs up to 20 steps you already know in one call, each through its own tool; stops at the first failure. Answers a line per step and the screen after the last. A step is {"<tool>": {args}}, optional id, title, timeout ("5s"). Tools: \(ToolCallTools.names.joined(separator: ", ")). query: @e3, a label or an object. ${NAME} reads TRAIL_VAR_NAME on this server. Act step by step when the next step depends on the screen.
    """

    /// One line per step that ran, for the model to read before the JSON.
    static func summary(_ result: TrailActionBatchResult) -> String {
        var lines = ["Batch \(result.verdict.rawValue) (\(result.batchID))"]
        for step in result.steps where step.verdict != .skipped && step.verdict != .pending {
            var line = "\(step.index + 1). [\(step.verdict.rawValue)] \(step.title ?? step.summary)"
            if let code = step.code { line += " — \(code)" }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    /// `query` as text reads like the CLI's positional query: `@e3` is a reference, anything else a value.
    static func queryAsObject(_ arguments: [String: Value]) throws -> [String: Value] {
        var arguments = arguments
        switch arguments["query"] {
        case let .string(text)?:
            arguments["query"] = ToolCallVariables.isElementReference(text)
                ? .object(["elementId": .string(String(text.dropFirst()))])
                : .object(["value": .string(text)])
        case let .object(object)?:
            _ = try TrailMCPArgumentDecoder.object(
                .object(object),
                field: "query",
                allowedKeys: ["value", "accessibilityIdentifier", "role", "index", "elementId"]
            )
        default:
            break
        }
        return arguments
    }

    /// The MCP's JSON value as the batch's own JSON value: the same bytes.
    static func toolCallStep(_ value: Value) throws -> TrailActionBatchStep {
        guard case .object = value else {
            throw TrailMCPArgumentError(message: #"Each step is an object such as {"tap": {"query": "@e3"}}."#)
        }
        return try JSONDecoder().decode(TrailActionBatchStep.self, from: JSONEncoder().encode(value))
    }

    private struct RunArguments: Decodable {
        let deviceID: String?
        let steps: [Value]
        let format: PerceptionFormat?

        private enum CodingKeys: String, CodingKey {
            case deviceID = "deviceId"
            case steps, format
        }
    }

    private struct ReadArguments: Decodable {
        let batchId: String?
    }

    /// The id of the last batch this server started.
    private actor LastBatch {
        private(set) var value: String?
        func set(_ id: String) { value = id }
    }

    private struct AssertArguments: Decodable {
        let deviceID: String?
        let applicationID: String?
        let query: SynchronizationTool.QueryArguments
        let until: ElementWaitUntil
        let text: String?
        let timeoutMilliseconds: UInt64?
        let pollIntervalMilliseconds: UInt64?
        let format: PerceptionFormat?

        private enum CodingKeys: String, CodingKey {
            case deviceID = "deviceId"
            case applicationID = "applicationId"
            case query, until, text, timeoutMilliseconds, pollIntervalMilliseconds, format
        }
    }
}

private enum BatchSchemas {
    static let runInput: Value = TrailMCPSchema.rootObject(
        properties: [
            "deviceId": deviceID,
            "steps": .object([
                "type": "array",
                "minItems": 1,
                "maxItems": 20,
                // Open on purpose: a step's key is the tool's name; ToolCallDecoder rejects unknown keys.
                "items": .object([
                    "type": "object",
                    "properties": .object([
                        "id": TrailMCPSchema.string(),
                        "title": TrailMCPSchema.string(),
                        "timeout": TrailMCPSchema.string(),
                    ]),
                    "minProperties": 1,
                    "maxProperties": 4,
                ]),
            ]),
            "format": TrailMCPPerceptionFormat.inputSchema,
        ],
        required: ["steps"]
    )

    static let assertInput: Value = {
        guard case let .object(fields) = ElementWaitSchemas.condition,
              case let .object(condition)? = fields["properties"]
        else { preconditionFailure("ElementWaitSchemas.condition is an object schema") }
        var properties = condition
        // Text or the wait_for_element object; the handler checks the object's keys.
        properties["query"] = .object([
            "type": .array([.string("string"), .string("object")]),
            "description": "@e3 from your last screen, a label, or wait_for_element's query object.",
        ])
        properties["deviceId"] = deviceID
        properties["applicationId"] = TrailMCPSchema.string(
            description: "Defaults to the selected app in focus or the focused app."
        )
        properties["timeoutMilliseconds"] = TrailMCPSchema.integer(minimum: 1, maximum: 60_000)
        properties["pollIntervalMilliseconds"] = TrailMCPSchema.integer(minimum: 10, maximum: 5_000)
        properties["format"] = TrailMCPPerceptionFormat.inputSchema
        return TrailMCPSchema.rootObject(properties: properties, required: ["query", "until"])
    }()

    private static let deviceID = TrailMCPSchema.string(
        description: "Device selector: ID, short reference, exact name or unique platform. Falls back to TRAIL_DEVICE, then automatic selection."
    )

    private static let stepVerdicts = ["pending", "running", "passed", "failed", "skipped"]

    /// `ActionBatchBrief`.
    static let batchBrief = TrailMCPSchema.object(
        properties: [
            "batchId": TrailMCPSchema.string(),
            "verdict": TrailMCPSchema.string(enum: ["running", "passed", "failed", "cancelled"]),
            "steps": TrailMCPSchema.array(items: TrailMCPSchema.object(
                properties: [
                    "summary": TrailMCPSchema.string(),
                    "verdict": TrailMCPSchema.string(enum: stepVerdicts),
                    "id": TrailMCPSchema.string(),
                    "title": TrailMCPSchema.string(),
                    "code": TrailMCPSchema.string(),
                    "message": TrailMCPSchema.string(),
                    "effectUncertain": TrailMCPSchema.boolean(),
                    "note": TrailMCPSchema.string(),
                ],
                required: ["summary", "verdict"]
            )),
            "stoppedAt": TrailMCPSchema.integer(minimum: 1),
            "skipped": TrailMCPSchema.integer(minimum: 1),
            "screen": TrailMCPPerceptionFormat.briefScreenSchema,
        ],
        required: ["batchId", "verdict", "steps"]
    )

    /// `TrailActionBatchDetail`: the result and each step's full answer.
    static let detailOutput: Value = TrailMCPSchema.rootObject(
        properties: [
            "result": .object(["type": "object"]),
            "steps": TrailMCPSchema.array(items: .object(["type": "object"])),
        ],
        required: ["result", "steps"]
    )

    /// `ElementAssertionBrief`.
    static let assertionBrief = TrailMCPSchema.object(
        properties: [
            "passed": TrailMCPSchema.boolean(),
            "element": TrailMCPSchema.object(
                properties: ["state": TrailMCPSchema.string(enum: ElementWaitState.allCases.map(\.rawValue))],
                required: ["state"]
            ),
            "screen": TrailMCPPerceptionFormat.briefScreenSchema,
        ],
        required: ["passed"]
    )
}
