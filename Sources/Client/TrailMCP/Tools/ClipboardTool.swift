import MCP
import TrailClient

enum ClipboardTool {
    fileprivate enum Operation: String, Decodable, Sendable {
        case read
        case write
    }

    private struct Arguments: Decodable, Sendable {
        let operation: Operation
        let deviceID: String?
        let text: String?

        private enum CodingKeys: String, CodingKey {
            case operation
            case deviceID = "deviceId"
            case text
        }
    }

    /// Published as separate tools so each one's annotations hold for every operation it accepts.
    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        TrailMCPToolSplitter.split(
            only: unsplitDefinitions(client: client, environmentDeviceID: environmentDeviceID),
            into: [
                .readOnly(
                    name: "get_clipboard",
                    title: "Get clipboard",
                    description: "Reads the text clipboard of a device. Write it with set_clipboard.",
                    operations: ["read"],
                    // text
                    outputSchema: TrailMCPToolSplitter.outputBranches(ClipboardSchemas.output, [0])
                ),
                .mutating(
                    name: "set_clipboard",
                    title: "Set clipboard",
                    description: "Writes text to the clipboard of a Trail device, replacing what it held.",
                    operations: ["write"],
                    // Replaces what the device held and the change stays on the device (a physical
                    // device restores it only at the end of the Session).
                    destructive: true,
                    idempotent: true,
                    // byte count written
                    outputSchema: TrailMCPToolSplitter.outputBranches(ClipboardSchemas.output, [1])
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
                    name: "trail_clipboard",
                    title: "Manage clipboard",
                    description: "Reads or writes the text clipboard of a Trail device.",
                    inputSchema: ClipboardSchemas.input,
                    annotations: nil,
                    outputSchema: ClipboardSchemas.output
                ),
                handler: { arguments in
                    let decoded = try decode(arguments)
                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )

                    switch decoded.operation {
                    case .read:
                        let output = try await client.readClipboard(deviceID: deviceID)
                        return try TrailMCPResult.success(
                            text: "Read clipboard text from \(output.deviceID).",
                            output: output
                        )
                    case .write:
                        guard let text = decoded.text else {
                            throw TrailMCPArgumentError(
                                message: "Clipboard write requires text."
                            )
                        }
                        let output = try await client.writeClipboard(
                            deviceID: deviceID,
                            text: text
                        )
                        return try TrailMCPResult.success(
                            text: "Wrote \(output.byteCount) UTF-8 bytes to \(output.deviceID).",
                            output: output
                        )
                    }
                }
            )
        ]
    }

    private static func decode(_ arguments: [String: Value]) throws -> Arguments {
        let operation = try operation(in: arguments)
        let allowedKeys: Set<String> =
            switch operation {
            case .read:
                ["operation", "deviceId"]
            case .write:
                ["operation", "deviceId", "text"]
            }

        return try TrailMCPArgumentDecoder.decode(
            Arguments.self,
            from: arguments,
            allowedKeys: allowedKeys
        )
    }

    private static func operation(in arguments: [String: Value]) throws -> Operation {
        guard case .string(let rawValue)? = arguments["operation"],
            let operation = Operation(rawValue: rawValue)
        else {
            throw TrailMCPArgumentError(
                message: "Clipboard operation must be read or write."
            )
        }
        return operation
    }
}

private enum ClipboardSchemas {
    static let input = TrailMCPSchema.rootOneOf([
        operationInput(.read),
        operationInput(
            .write,
            properties: ["text": TrailMCPSchema.string(maximumLength: 256 * 1_024)],
            required: ["text"]
        ),
    ])

    static let output = TrailMCPSchema.rootAnyOf([
        TrailMCPSchema.object(
            properties: baseProperties.merging([
                "text": TrailMCPSchema.string(maximumLength: 256 * 1_024)
            ]) { _, replacement in replacement },
            required: baseRequired + ["text"]
        ),
        TrailMCPSchema.object(
            properties: baseProperties.merging([
                "byteCount": TrailMCPSchema.integer(minimum: 0)
            ]) { _, replacement in replacement },
            required: baseRequired + ["byteCount"]
        ),
    ])

    private static let baseProperties: [String: Value] = [
        // Clipboard result models use synthesized CodingKeys for these properties.
        "deviceID": TrailMCPSchema.string(),
        "sessionID": TrailMCPSchema.string(),
        "generation": TrailMCPSchema.integer(minimum: 0),
        "metadata": TrailMCPCommonSchemas.responseMetadata,
    ]

    private static let baseRequired = ["deviceID", "sessionID", "generation", "metadata"]

    private static func operationInput(
        _ operation: ClipboardTool.Operation,
        properties: [String: Value] = [:],
        required: [String] = []
    ) -> Value {
        TrailMCPSchema.object(
            properties: TrailMCPToolSupport.inputProperties(
                [
                    "operation": TrailMCPSchema.constantString(operation.rawValue)
                ].merging(properties) { _, replacement in replacement }),
            required: ["operation"] + required
        )
    }
}
