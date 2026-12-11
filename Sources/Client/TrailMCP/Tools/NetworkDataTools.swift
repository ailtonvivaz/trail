import Foundation
import TrailHost
import MCP
import TrailClient
import TrailInstallation

/// The network conditioner of one traffic, and its retained bodies and HAR export.
enum NetworkDataTools {
    static func definitions(client: any TrailMCPClient) -> [TrailMCPToolDefinition] {
        TrailMCPToolSplitter.split(
            conditionDefinition(client: client),
            into: [
                .readOnly(
                    name: "get_network_condition",
                    title: "Get Network condition",
                    description:
                        "Reads the bandwidth, latency, loss, or offline condition of one Network traffic. Change it with set_network_condition.",
                    operations: ["status"]
                ),
                .mutating(
                    name: "set_network_condition",
                    title: "Set Network condition",
                    description:
                        "Applies, clears, or reconciles the bandwidth, latency, loss, or offline condition of one Network traffic. Presets: wifi, 4g, 3g, edge, offline, unlimited; custom takes explicit values.",
                    operations: ["apply", "clear", "reconcile"],
                    destructive: false,
                    idempotent: true
                ),
            ]
        ) + [exportDefinition(client: client)]
    }

    /// Bodies up to this size come back inline; larger ones need a destination path.
    static let maximumInlineBodyBytes = 128 * 1_024

    // MARK: - set_network_condition

    private enum ConditionOperation: String, Decodable, Sendable, CaseIterable {
        case status
        case apply
        case clear
        case reconcile
    }

    private struct ConditionArguments: Decodable, Sendable {
        let operation: ConditionOperation
        let trafficID: String
        let profile: NetworkConditionProfile?
        let downKbps: Int?
        let upKbps: Int?
        let latencyMilliseconds: Int?
        let loss: Double?

        private enum CodingKeys: String, CodingKey {
            case operation, profile, downKbps, upKbps, loss
            case trafficID = "trafficId"
            case latencyMilliseconds = "latencyMs"
        }
    }

    private static func conditionDefinition(client: any TrailMCPClient) -> TrailMCPToolDefinition {
        TrailMCPToolDefinition(
            tool: Tool(
                name: "set_network_condition",
                title: "Set Network condition",
                description:
                    "Reads, applies, clears, or reconciles the bandwidth, latency, loss, or offline condition of one Network traffic. Presets: wifi, 4g, 3g, edge, offline, unlimited; custom takes explicit values.",
                inputSchema: conditionInput,
                // Published through the split in definitions(client:).
                annotations: nil,
                outputSchema: conditionOutput
            ),
            handler: { arguments in
                let operation = try operation(
                    ConditionOperation.self,
                    in: arguments,
                    tool: "Network condition"
                )
                let allowed: Set<String> =
                    switch operation {
                    case .status, .clear, .reconcile: ["operation", "trafficId"]
                    case .apply:
                        [
                            "operation", "trafficId", "profile", "downKbps", "upKbps",
                            "latencyMs", "loss",
                        ]
                    }
                let decoded = try TrailMCPArgumentDecoder.decode(
                    ConditionArguments.self,
                    from: arguments,
                    allowedKeys: allowed
                )
                let state: NetworkConditionState
                switch decoded.operation {
                case .status:
                    state = try await client.networkConditionState(trafficID: decoded.trafficID)
                case .apply:
                    state = try await client.applyNetworkCondition(
                        trafficID: decoded.trafficID,
                        condition: try condition(decoded)
                    )
                case .clear:
                    state = try await client.clearNetworkCondition(trafficID: decoded.trafficID)
                case .reconcile:
                    state = try await client.reconcileNetworkCondition(trafficID: decoded.trafficID)
                }
                return try TrailMCPResult.success(
                    text: "Network condition is \(state.condition.profile.rawValue).",
                    output: state
                )
            }
        )
    }

    private static func condition(_ decoded: ConditionArguments) throws -> NetworkCondition {
        guard let profile = decoded.profile else {
            throw TrailMCPArgumentError(message: "Network condition apply requires profile.")
        }
        let values = [decoded.downKbps, decoded.upKbps, decoded.latencyMilliseconds]
        guard profile == .custom else {
            guard values.allSatisfy({ $0 == nil }), decoded.loss == nil else {
                throw TrailMCPArgumentError(
                    message: "Only the custom profile takes downKbps, upKbps, latencyMs, or loss."
                )
            }
            return try NetworkCondition.preset(profile)
        }
        return try NetworkCondition(
            profile: .custom,
            downKbps: decoded.downKbps ?? 0,
            upKbps: decoded.upKbps ?? 0,
            latencyMilliseconds: decoded.latencyMilliseconds ?? 0,
            loss: decoded.loss ?? 0
        )
    }

    private static let conditionInput: Value = {
        func branch(_ operation: ConditionOperation, _ properties: [String: Value] = [:]) -> Value {
            TrailMCPSchema.object(
                properties: [
                    "operation": TrailMCPSchema.constantString(operation.rawValue),
                    "trafficId": TrailMCPSchema.string(),
                ].merging(properties) { _, replacement in replacement },
                required: ["operation", "trafficId"] + (operation == .apply ? ["profile"] : [])
            )
        }
        return TrailMCPSchema.rootOneOf([
            branch(.status),
            branch(
                .apply,
                [
                    "profile": TrailMCPSchema.string(
                        enum: NetworkConditionProfile.allCases.map(\.rawValue)
                    ),
                    "downKbps": TrailMCPSchema.integer(minimum: 0, maximum: 100_000_000),
                    "upKbps": TrailMCPSchema.integer(minimum: 0, maximum: 100_000_000),
                    "latencyMs": TrailMCPSchema.integer(minimum: 0, maximum: 600_000),
                    "loss": TrailMCPSchema.number(minimum: 0, maximum: 1),
                ]
            ),
            branch(.clear),
            branch(.reconcile),
        ])
    }()

    private static let conditionOutput = TrailMCPSchema.rootObject(
        properties: [
            "trafficId": TrailMCPSchema.string(),
            "condition": TrailMCPSchema.object(
                properties: [
                    "profile": TrailMCPSchema.string(
                        enum: NetworkConditionProfile.allCases.map(\.rawValue)
                    ),
                    "downKbps": TrailMCPSchema.integer(minimum: 0),
                    "upKbps": TrailMCPSchema.integer(minimum: 0),
                    "latencyMs": TrailMCPSchema.integer(minimum: 0),
                    "loss": TrailMCPSchema.number(minimum: 0, maximum: 1),
                    "offline": TrailMCPSchema.boolean(),
                ],
                required: ["profile", "downKbps", "upKbps", "latencyMs", "loss", "offline"]
            ),
            "generation": TrailMCPSchema.integer(minimum: 0),
            "metadata": TrailMCPCommonSchemas.responseMetadata,
        ],
        required: ["trafficId", "condition", "generation", "metadata"]
    )

    // MARK: - export_network_flows

    private enum ExportOperation: String, Decodable, Sendable, CaseIterable {
        case body
        case har
    }

    private struct ExportArguments: Decodable, Sendable {
        let operation: ExportOperation
        let trafficID: String
        let flowID: String?
        let direction: NetworkBodyDirection?
        let path: String?
        let overwrite: Bool?
        let raw: Bool?

        private enum CodingKeys: String, CodingKey {
            case operation, direction, path, overwrite, raw
            case trafficID = "trafficId"
            case flowID = "flowId"
        }
    }

    private struct BodyOutput: Codable {
        let trafficID: String
        let flowID: String
        let direction: NetworkBodyDirection
        let reference: NetworkBodyReference
        let text: String?
        let base64: String?
        let path: String?
        let decodedEncodings: [String]
        let undecodedEncoding: String?

        private enum CodingKeys: String, CodingKey {
            case direction, reference, text, base64, path, decodedEncodings, undecodedEncoding
            case trafficID = "trafficId"
            case flowID = "flowId"
        }
    }

    private struct HAROutput: Codable {
        let trafficID: String
        let path: String
        let byteCount: Int

        private enum CodingKeys: String, CodingKey {
            case path, byteCount
            case trafficID = "trafficId"
        }
    }

    private static func exportDefinition(client: any TrailMCPClient) -> TrailMCPToolDefinition {
        TrailMCPToolDefinition(
            tool: Tool(
                name: "export_network_flows",
                title: "Export Network flows",
                description:
                    "Reads the retained request or response body of one flow (inline as text or base64 up to 128 KB, or written to an absolute path), or writes the traffic as a HAR file to an absolute path.",
                inputSchema: exportInput,
                // Writes a body or HAR file on this Mac: repeating the same export rewrites the same file.
                annotations: TrailMCPToolSupport.mutatingAnnotations(
                    title: "Export Network flows",
                    destructive: false,
                    idempotent: true
                ),
                outputSchema: exportOutput
            ),
            handler: { arguments in
                let operation = try operation(
                    ExportOperation.self,
                    in: arguments,
                    tool: "Network export"
                )
                let allowed: Set<String> =
                    switch operation {
                    case .body:
                        ["operation", "trafficId", "flowId", "direction", "path", "overwrite", "raw"]
                    case .har: ["operation", "trafficId", "path", "overwrite"]
                    }
                let decoded = try TrailMCPArgumentDecoder.decode(
                    ExportArguments.self,
                    from: arguments,
                    allowedKeys: allowed
                )
                let destination = try decoded.path.map(absoluteFileURL)
                let overwrite = decoded.overwrite ?? false
                switch decoded.operation {
                case .body:
                    guard let flowID = decoded.flowID else {
                        throw TrailMCPArgumentError(message: "Network body requires flowId.")
                    }
                    let direction = decoded.direction ?? .response
                    let result = try await client.readNetworkFlowBody(
                        trafficID: decoded.trafficID,
                        flowID: flowID,
                        direction: direction
                    )
                    return try bodyResult(
                        result,
                        flowID: flowID,
                        direction: direction,
                        destination: destination,
                        overwrite: overwrite,
                        raw: decoded.raw ?? false
                    )
                case .har:
                    guard let destination else {
                        throw TrailMCPArgumentError(message: "Network har requires path.")
                    }
                    let result = try await client.exportNetworkHAR(trafficID: decoded.trafficID)
                    try write(result.data, to: destination, overwrite: overwrite)
                    return try TrailMCPResult.success(
                        text: "Wrote the HAR (\(result.data.count) bytes) to \(destination.path).",
                        output: HAROutput(
                            trafficID: decoded.trafficID,
                            path: destination.path,
                            byteCount: result.data.count
                        )
                    )
                }
            }
        )
    }

    private static func bodyResult(
        _ result: NetworkBodyReadResult,
        flowID: String,
        direction: NetworkBodyDirection,
        destination: URL?,
        overwrite: Bool,
        raw: Bool
    ) throws -> CallTool.Result {
        let decoded = raw ? nil : result.decodedBody()
        let data = decoded?.data ?? result.data
        let decodedEncodings = decoded?.decodedEncodings ?? []
        let undecodedEncoding = decoded?.undecodedEncoding
        if let destination {
            try write(data, to: destination, overwrite: overwrite)
            return try TrailMCPResult.success(
                text: "Wrote the \(direction.rawValue) body (\(data.count) bytes) to \(destination.path).",
                output: BodyOutput(
                    trafficID: result.trafficID,
                    flowID: flowID,
                    direction: direction,
                    reference: result.reference,
                    text: nil,
                    base64: nil,
                    path: destination.path,
                    decodedEncodings: decodedEncodings,
                    undecodedEncoding: undecodedEncoding
                )
            )
        }
        guard data.count <= maximumInlineBodyBytes else {
            throw TrailMCPArgumentError(
                message:
                    "The body has \(data.count) bytes, more than the 128 KB returned inline; pass path to write it to a file."
            )
        }
        let text = String(data: data, encoding: .utf8)
        return try TrailMCPResult.success(
            text: "Read the \(direction.rawValue) body (\(data.count) bytes).",
            output: BodyOutput(
                trafficID: result.trafficID,
                flowID: flowID,
                direction: direction,
                reference: result.reference,
                text: text,
                base64: text == nil ? data.base64EncodedString() : nil,
                path: nil,
                decodedEncodings: decodedEncodings,
                undecodedEncoding: undecodedEncoding
            )
        )
    }

    /// The MCP server's working directory is not the agent's: only an absolute path names
    /// the file the agent meant.
    private static func absoluteFileURL(_ path: String) throws -> URL {
        guard path.hasPrefix("/") else {
            throw TrailMCPArgumentError(message: "Network export path must be absolute.")
        }
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    private static func write(_ data: Data, to url: URL, overwrite: Bool) throws {
        do {
            try data.write(to: url, options: overwrite ? .atomic : .withoutOverwriting)
        } catch {
            throw TrailClientError(
                code: .invalidArgument,
                message: overwrite
                    ? "Trail could not write the file."
                    : "Trail could not write the file; it may exist (pass overwrite).",
                details: [.init(key: "path", value: url.path)]
            )
        }
    }

    private static let exportInput: Value = {
        let path = TrailMCPSchema.string(description: "Absolute destination path on \(TrailHostWording.thisHost).")
        return TrailMCPSchema.rootOneOf([
            TrailMCPSchema.object(
                properties: [
                    "operation": TrailMCPSchema.constantString(ExportOperation.body.rawValue),
                    "trafficId": TrailMCPSchema.string(),
                    "flowId": TrailMCPSchema.string(),
                    "direction": TrailMCPSchema.string(
                        enum: NetworkBodyDirection.allCases.map(\.rawValue)
                    ),
                    "path": path,
                    "overwrite": TrailMCPSchema.boolean(),
                    "raw": TrailMCPSchema.boolean(
                        description: "Keep the bytes as captured instead of decoding gzip, deflate or br."
                    ),
                ],
                required: ["operation", "trafficId", "flowId"]
            ),
            TrailMCPSchema.object(
                properties: [
                    "operation": TrailMCPSchema.constantString(ExportOperation.har.rawValue),
                    "trafficId": TrailMCPSchema.string(),
                    "path": path,
                    "overwrite": TrailMCPSchema.boolean(),
                ],
                required: ["operation", "trafficId", "path"]
            ),
        ])
    }()

    private static let exportOutput = TrailMCPSchema.rootAnyOf([
        TrailMCPSchema.object(
            properties: [
                "trafficId": TrailMCPSchema.string(),
                "flowId": TrailMCPSchema.string(),
                "direction": TrailMCPSchema.string(
                    enum: NetworkBodyDirection.allCases.map(\.rawValue)
                ),
                "reference": TrailMCPSchema.object(
                    properties: [
                        "sha256": TrailMCPSchema.string(),
                        "byteCount": TrailMCPSchema.integer(minimum: 0),
                        "capturedCount": TrailMCPSchema.integer(minimum: 0),
                        "mediaType": TrailMCPSchema.string(),
                        "charset": TrailMCPSchema.string(),
                        "contentEncoding": TrailMCPSchema.string(),
                        "filename": TrailMCPSchema.string(),
                        "truncated": TrailMCPSchema.boolean(),
                    ],
                    required: ["sha256", "byteCount", "capturedCount", "truncated"]
                ),
                "text": TrailMCPSchema.string(),
                "base64": TrailMCPSchema.string(),
                "path": TrailMCPSchema.string(),
                "decodedEncodings": TrailMCPSchema.array(
                    items: TrailMCPSchema.string(),
                    maximumItems: 8
                ),
                "undecodedEncoding": TrailMCPSchema.string(),
            ],
            required: ["trafficId", "flowId", "direction", "reference", "decodedEncodings"]
        ),
        TrailMCPSchema.object(
            properties: [
                "trafficId": TrailMCPSchema.string(),
                "path": TrailMCPSchema.string(),
                "byteCount": TrailMCPSchema.integer(minimum: 0),
            ],
            required: ["trafficId", "path", "byteCount"]
        ),
    ])

    private static func operation<Operation: RawRepresentable & CaseIterable>(
        _: Operation.Type,
        in arguments: [String: Value],
        tool: String
    ) throws -> Operation where Operation.RawValue == String {
        guard case .string(let rawValue)? = arguments["operation"],
            let operation = Operation(rawValue: rawValue)
        else {
            let names = Operation.allCases.map(\.rawValue).joined(separator: ", ")
            throw TrailMCPArgumentError(message: "\(tool) operation must be one of: \(names).")
        }
        return operation
    }
}
