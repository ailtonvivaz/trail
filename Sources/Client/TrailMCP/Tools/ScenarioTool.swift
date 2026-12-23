import Foundation
import MCP
import TrailClient

/// Scenario files (`.trail`) over MCP, the same calls the CLI makes:
/// the daemon validates and runs; this tool only reads the file and gathers variables.
enum ScenarioTool {
    fileprivate enum Operation: String, Decodable, Sendable {
        case validate
        case schema
        case read
        case run
        case cancel
    }

    private struct EnvEntry: Decodable, Sendable {
        let name: String
        let value: String
    }

    private struct Arguments: Decodable, Sendable {
        let operation: Operation
        let deviceID: String?
        let path: String?
        let source: String?
        let fileName: String?
        let env: [EnvEntry]?
        let runID: String?
        let waitSeconds: Int?

        private enum CodingKeys: String, CodingKey {
            case operation
            case deviceID = "deviceId"
            case path
            case source
            case fileName
            case env
            case runID = "runId"
            case waitSeconds
        }
    }

    /// How long `run` follows the Run before answering with it still running (then `read` it).
    static let defaultWaitSeconds = 300
    static let maximumWaitSeconds = 1800

    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        TrailMCPToolSplitter.split(
            only: unsplitDefinitions(client: client, environmentDeviceID: environmentDeviceID),
            into: [
                .readOnly(
                    name: "get_scenario",
                    title: "Get a Scenario or a Run",
                    description: "Validates a Scenario file (.trail, YAML) with line:column errors, reads a Run by runId or the one on a device, or returns the Scenario JSON Schema. Run one with run_scenario.",
                    operations: ["validate", "read", "schema"]
                ),
                .mutating(
                    name: "run_scenario",
                    title: "Run a Scenario",
                    description: "Runs a Scenario and returns step verdicts and evidence. erase_app steps erase app data; on a physical device Trail asks the person first, so pass confirm: true only if they already agreed.",
                    operations: ["run"],
                    destructive: true,
                    idempotent: false
                ),
                .mutating(
                    name: "cancel_scenario",
                    title: "Cancel a Scenario Run",
                    description: "Cancels the Scenario Run on a device, whoever started it, or a Run by runId.",
                    operations: ["cancel"],
                    destructive: false,
                    idempotent: true
                ),
            ]
        )
    }

    static func unsplitDefinitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "trail_scenario",
                    title: "Scenario",
                    description: "Validates, runs and reads Scenario files (.trail).",
                    inputSchema: ScenarioSchemas.input,
                    annotations: nil,
                    outputSchema: ScenarioSchemas.output
                ),
                handler: { arguments in
                    let decoded = try decode(arguments)
                    switch decoded.operation {
                    case .schema:
                        let data = try await client.scenarioSchema()
                        return try TrailMCPResult.success(
                            text: "The Scenario JSON Schema (draft 2020-12) is in `schemaJSON`.",
                            output: ScenarioSchemaOutput(schemaJSON: String(decoding: data, as: UTF8.self))
                        )
                    case .validate:
                        let (source, fileName) = try sourceAndName(decoded)
                        let result = try await client.validateScenario(source: source, fileName: fileName)
                        let text = result.valid
                            ? "\(fileName) is a valid Scenario (\(result.summary?.steps ?? 0) steps)." + result.erasureWarning
                            : result.diagnostics.map { $0.formatted(fileName: fileName) }.joined(separator: "\n")
                        return try TrailMCPResult.success(text: text, output: result.brief)
                    case .read:
                        let result = try await client.readScenarioRun(try selector(decoded, environmentDeviceID: environmentDeviceID, client: client))
                        return try TrailMCPResult.success(text: summary(result), output: result.brief)
                    case .cancel:
                        let result = try await client.cancelScenarioRun(try selector(decoded, environmentDeviceID: environmentDeviceID, client: client))
                        return try TrailMCPResult.success(text: summary(result), output: result.brief)
                    case .run:
                        let (source, fileName) = try sourceAndName(decoded)
                        let validation = try await client.validateScenario(source: source, fileName: fileName)
                        guard validation.valid, let scenario = validation.summary else {
                            return try TrailMCPResult.success(
                                text: validation.diagnostics.map { $0.formatted(fileName: fileName) }.joined(separator: "\n"),
                                output: validation.brief
                            )
                        }
                        let deviceID = try TrailMCPToolSupport.selectedDevice(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID,
                            client: client
                        )
                        // Only what the agent passed: the MCP process environment is the user's
                        // (tokens, keys) and a Scenario could name any of it and type it into an app.
                        let values = try TrailScenarioEnvironment.gather(
                            variables: scenario.variables,
                            explicit: Dictionary(
                                (decoded.env ?? []).map { ($0.name, $0.value) },
                                uniquingKeysWith: { _, last in last }
                            ),
                            process: [:]
                        )
                        let started = try await client.startScenarioRun(
                            deviceID: deviceID,
                            source: source,
                            fileName: fileName,
                            environment: values
                        )
                        guard let run = started.run else {
                            return try TrailMCPResult.success(
                                text: started.diagnostics.map { $0.formatted(fileName: fileName) }.joined(separator: "\n"),
                                output: started
                            )
                        }
                        let wait = min(decoded.waitSeconds ?? defaultWaitSeconds, maximumWaitSeconds)
                        let result = try await client.followScenarioRun(
                            deviceID: run.device.id,
                            runID: run.id,
                            deadline: .now + .seconds(wait),
                            progress: { _ in }
                        )
                        var text = summary(result)
                        if !result.run.isFinished {
                            text += "\nStill running after \(wait) s: read it with get_scenario operation=read runId=\(run.id)."
                        }
                        return try TrailMCPResult.success(text: text, output: result.brief)
                    }
                }
            )
        ]
    }

    /// One line per finished step and the verdict, for the model to read before the JSON.
    static func summary(_ result: TrailScenarioRunResult) -> String {
        let run = result.run
        var lines = ["\(run.verdict) \(run.scenario.name) on \(run.device.name ?? run.device.id) — run \(run.id)"]
        for step in run.steps where step.verdict != "pending" {
            var line = "\(step.index + 1). [\(step.verdict)] \(step.title ?? step.summary)"
            if let code = step.code { line += " — \(code): \(step.message ?? "")" }
            lines.append(line)
        }
        if let error = run.error { lines.append("\(error.code): \(error.message)") }
        if let directory = result.runDirectory { lines.append("Evidence: \(directory)") }
        return lines.joined(separator: "\n")
    }

    /// Pin the bytes before elicitation. A file at the same path can change while the user decides.
    static func pinSource(_ arguments: [String: Value]) throws -> [String: Value] {
        guard arguments["path"] != nil else { return arguments }
        var input = arguments
        input.removeValue(forKey: "confirm")
        guard input["operation"] == nil || input["operation"] == .string("run") else {
            throw TrailMCPArgumentError(message: "Expected a run operation.")
        }
        input["operation"] = .string("run")
        let (source, name) = try sourceAndName(decode(input))
        var pinned = arguments
        pinned.removeValue(forKey: "path")
        pinned["fileName"] = .string(name)
        pinned["source"] = .string(source)
        return pinned
    }

    static func confirmedDevice(_ error: TrailClientError) throws -> String {
        let ids = error.details.filter { $0.key == "deviceId" }.map(\.value)
        guard ids.count == 1, let id = ids.first,
              id.wholeMatch(of: #/(?:ios-simulator|ios-device|android-emulator|android-device):(?:[a-zA-Z0-9._~-]|%[0-9A-F]{2})+/#) != nil
        else { throw error }
        return id
    }

    private static func sourceAndName(_ arguments: Arguments) throws -> (String, String) {
        switch (arguments.path, arguments.source) {
        case let (path?, nil):
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).resolvingSymlinksInPath()
            return (try readScenarioFile(url, requested: path), arguments.fileName ?? url.lastPathComponent)
        case let (nil, source?):
            return (source, arguments.fileName ?? "scenario.trail")
        default:
            throw TrailMCPArgumentError(message: "Pass exactly one of path or source.")
        }
    }

    static let readableExtensions: Set<String> = ["trail"]

    /// A Scenario file only: its extension (after symlinks), then the shared small-text-file checks.
    /// The tool never reads other files on the machine, whose text could come back in diagnostics.
    private static func readScenarioFile(_ url: URL, requested: String) throws -> String {
        guard readableExtensions.contains(url.pathExtension.lowercased()) else {
            throw TrailMCPArgumentError(message: "path must be a .trail Scenario file; pass JSON text as source.")
        }
        do {
            return try TrailTextFile.read(url, label: requested)
        } catch let failure as TrailTextFile.Failure {
            throw TrailMCPArgumentError(message: failure.message)
        }
    }

    /// The Run a call names: its id, else the one on the given or selected device.
    private static func selector(
        _ arguments: Arguments,
        environmentDeviceID: String?,
        client: any TrailMCPClient
    ) throws -> TrailScenarioRunSelector {
        if let runID = arguments.runID, !runID.isEmpty {
            guard arguments.deviceID == nil else {
                throw TrailMCPArgumentError(message: "Pass runId or deviceId, not both.")
            }
            return .run(runID)
        }
        return .device(try TrailMCPToolSupport.selectedDevice(
            explicitDeviceID: arguments.deviceID,
            environmentDeviceID: environmentDeviceID,
            client: client
        ))
    }

    private static func decode(_ arguments: [String: Value]) throws -> Arguments {
        guard case .string(let rawValue)? = arguments["operation"],
              let operation = Operation(rawValue: rawValue)
        else {
            throw TrailMCPArgumentError(message: "Scenario operation must be validate, schema, read, run or cancel.")
        }
        let allowedKeys: Set<String> = switch operation {
        case .schema: ["operation"]
        case .validate: ["operation", "path", "source", "fileName"]
        case .read, .cancel: ["operation", "runId", "deviceId"]
        case .run: ["operation", "deviceId", "path", "source", "fileName", "env", "waitSeconds"]
        }
        return try TrailMCPArgumentDecoder.decode(Arguments.self, from: arguments, allowedKeys: allowedKeys)
    }
}

private struct ScenarioSchemaOutput: Codable, Sendable {
    let schemaJSON: String
}

private enum ScenarioSchemas {
    static let file: [String: Value] = [
        "path": TrailMCPSchema.string(description: "Path of a .trail file on this machine, at most 1 MiB."),
        "source": TrailMCPSchema.string(description: "The Scenario text itself (YAML or JSON), instead of path."),
        "fileName": TrailMCPSchema.string(description: "Name shown in diagnostics; defaults to the path's name."),
    ]

    static let runSelector: [String: Value] = [
        "runId": TrailMCPSchema.string(description: "Without it, the device's Run."),
        "deviceId": TrailMCPSchema.string(),
    ]

    static let input = TrailMCPSchema.rootOneOf([
        operationInput(.validate, properties: file),
        operationInput(.read, properties: runSelector),
        operationInput(.schema),
        operationInput(
            .run,
            properties: file.merging([
                "deviceId": TrailMCPSchema.string(),
                "env": TrailMCPSchema.array(
                    items: TrailMCPSchema.object(
                        properties: ["name": TrailMCPSchema.string(), "value": TrailMCPSchema.string()],
                        required: ["name", "value"]
                    ),
                    description: "Values of the Scenario's declared variables. Only these are sent: the MCP process environment is never read."
                ),
                "waitSeconds": TrailMCPSchema.integer(minimum: 1, maximum: ScenarioTool.maximumWaitSeconds),
            ]) { _, replacement in replacement }
        ),
        operationInput(.cancel, properties: runSelector),
    ])

    static let diagnostic = TrailMCPSchema.object(
        properties: [
            "line": TrailMCPSchema.integer(minimum: 1),
            "column": TrailMCPSchema.integer(minimum: 1),
            "path": TrailMCPSchema.string(),
            "code": TrailMCPSchema.string(),
            "message": TrailMCPSchema.string(),
        ],
        required: ["line", "column", "path", "code", "message"]
    )

    static let diagnostics = TrailMCPSchema.array(items: diagnostic)

    static let summary = TrailMCPSchema.object(
        properties: [
            "name": TrailMCPSchema.string(),
            "app": TrailMCPSchema.string(),
            "platform": TrailMCPSchema.string(),
            "steps": TrailMCPSchema.integer(minimum: 1),
            "erasesDataFor": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "variables": TrailMCPSchema.array(items: TrailMCPSchema.object(
                properties: [
                    "name": TrailMCPSchema.string(),
                    "required": TrailMCPSchema.boolean(),
                    "secret": TrailMCPSchema.boolean(),
                    "hasDefault": TrailMCPSchema.boolean(),
                    "defaultValue": TrailMCPSchema.string(),
                ],
                required: ["name", "required", "secret"]
            )),
        ],
        required: ["name", "app", "steps", "variables"]
    )

    static let point = TrailMCPSchema.object(
        properties: ["x": TrailMCPSchema.number(), "y": TrailMCPSchema.number()],
        required: ["x", "y"]
    )

    static let rect = TrailMCPSchema.object(
        properties: [
            "x": TrailMCPSchema.number(), "y": TrailMCPSchema.number(),
            "width": TrailMCPSchema.number(), "height": TrailMCPSchema.number(),
        ],
        required: ["x", "y", "width", "height"]
    )

    static let step = TrailMCPSchema.object(
        properties: [
            "index": TrailMCPSchema.integer(minimum: 0),
            "title": TrailMCPSchema.string(),
            "tool": TrailMCPSchema.string(),
            "summary": TrailMCPSchema.string(),
            "line": TrailMCPSchema.integer(minimum: 1),
            "column": TrailMCPSchema.integer(minimum: 1),
            "verdict": TrailMCPSchema.string(enum: ["pending", "running", "passed", "failed", "skipped"]),
            "code": TrailMCPSchema.string(),
            "message": TrailMCPSchema.string(),
            "durationMilliseconds": TrailMCPSchema.integer(minimum: 0),
            "effectUncertain": TrailMCPSchema.boolean(),
            "resolved": TrailMCPSchema.object(properties: ["point": point, "frameInScreenPoints": rect]),
            "evidence": TrailMCPSchema.object(properties: [
                "screenshot": TrailMCPSchema.string(),
                "snapshot": TrailMCPSchema.string(),
                "error": TrailMCPSchema.string(),
            ]),
        ],
        required: ["index", "tool", "summary", "verdict"]
    )

    static let run = TrailMCPSchema.object(
        properties: [
            "id": TrailMCPSchema.string(),
            "scenario": TrailMCPSchema.object(
                properties: [
                    "name": TrailMCPSchema.string(),
                    "fileName": TrailMCPSchema.string(),
                    "sha256": TrailMCPSchema.string(),
                ],
                required: ["name", "fileName", "sha256"]
            ),
            "device": TrailMCPSchema.object(
                properties: [
                    "id": TrailMCPSchema.string(),
                    "platform": TrailMCPSchema.string(),
                    "name": TrailMCPSchema.string(),
                ],
                required: ["id", "platform"]
            ),
            "app": TrailMCPSchema.string(),
            "startedBy": TrailMCPSchema.object(
                properties: ["clientKind": TrailMCPSchema.string(), "clientName": TrailMCPSchema.string()],
                required: ["clientKind"]
            ),
            "startedAt": TrailMCPSchema.string(),
            "finishedAt": TrailMCPSchema.string(),
            "verdict": TrailMCPSchema.string(enum: ["running", "passed", "failed", "cancelled"]),
            "error": TrailMCPSchema.object(
                properties: ["code": TrailMCPSchema.string(), "message": TrailMCPSchema.string()],
                required: ["code", "message"]
            ),
            "steps": TrailMCPSchema.array(items: step),
        ],
        required: ["id", "scenario", "device", "app", "startedAt", "verdict", "steps"]
    )

    static let output = TrailMCPSchema.rootAnyOf([
        // validate (and run of an invalid file)
        TrailMCPSchema.object(
            properties: ["valid": TrailMCPSchema.boolean(), "diagnostics": diagnostics, "summary": summary],
            required: ["valid", "diagnostics"]
        ),
        // run, read, cancel
        TrailMCPSchema.object(
            properties: ["run": run, "runDirectory": TrailMCPSchema.string()],
            required: ["run", "runDirectory"]
        ),
        // run refused by the daemon's validation
        TrailMCPSchema.object(
            properties: ["diagnostics": diagnostics, "run": run, "runDirectory": TrailMCPSchema.string()],
            required: ["diagnostics"]
        ),
        // schema
        TrailMCPSchema.object(
            properties: ["schemaJSON": TrailMCPSchema.string()],
            required: ["schemaJSON"]
        ),
    ])

    private static func operationInput(
        _ operation: ScenarioTool.Operation,
        properties: [String: Value] = [:],
        required: [String] = []
    ) -> Value {
        TrailMCPSchema.object(
            properties: [
                "operation": TrailMCPSchema.constantString(operation.rawValue),
            ].merging(properties) { _, replacement in replacement },
            required: ["operation"] + required
        )
    }
}
