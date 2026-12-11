import MCP
import TrailHost
import TrailClient
import TrailInstallation

/// `use_device`, `release_device`, `take_over_device`: asks Trail to keep one physical device open for the user
/// (`trail devices use <device>`), to stop (`trail devices release <device>`) or to take it over from
/// another Trail on this Mac (`trail devices take-over <device>`). The device is named explicitly:
/// none of them falls back to a default device. release and take_over interrupt other clients, so
/// they are in `TrailMCPHumanInput.confirmedTools`: the server asks the person (or answers
/// `confirmation_required` until the call carries `confirm: true`) before the handler runs, and the
/// handler never sees `confirm`.
enum DeviceUseTool {
    static let name = "use_device"

    private enum Operation: String, Decodable, Sendable, CaseIterable {
        case use
        case release
        case takeOver = "take_over"
    }

    private struct Arguments: Decodable, Sendable {
        let operation: Operation
        let deviceID: String

        private enum CodingKeys: String, CodingKey {
            case operation
            case deviceID = "deviceId"
        }
    }

    static func definitions(client: any TrailMCPClient) -> [TrailMCPToolDefinition] {
        TrailMCPToolSplitter.split(
            only: unsplitDefinitions(client: client),
            into: [
                .mutating(
                    name: "use_device",
                    title: "Use a device",
                    description: "Keeps a connected physical device open (usage.state inUse) until release_device, also across a lost cable or network. A directed command opens and releases the device by itself, so use this only to keep it open. Simulators and emulators use start_device.",
                    operations: ["use"],
                    destructive: false,
                    idempotent: true
                ),
                .mutating(
                    name: "release_device",
                    title: "Release a device",
                    description: "Stops using a physical device and interrupts every other client of the device (their commands fail with device_not_ready, reason use_stopped). Needs the user's yes: pass confirm: true only after they agreed.",
                    operations: ["release"],
                    destructive: true,
                    idempotent: true
                ),
                .mutating(
                    name: "take_over_device",
                    title: "Take over a device",
                    description: "Asks the other Trail on \(TrailHostWording.thisHost) that holds the device (device_in_use) to let it go: that Trail's Session ends and Trail opens the device here; previousHolder says who had it, absent when it was free. Needs the user's yes: pass confirm: true only after they agreed.",
                    operations: ["take_over"],
                    destructive: true,
                    idempotent: false
                ),
            ]
        )
    }

    private static func unsplitDefinitions(client: any TrailMCPClient) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: name,
                    title: "Use, release or take over a device",
                    description: "use keeps a connected physical device open (usage.state inUse) until release, also across a lost cable or network; a directed command opens and releases the device by itself, so use this only to keep it open. release stops using it and interrupts every other client of the device (their commands fail with device_not_ready, reason use_stopped). take_over asks the other Trail on \(TrailHostWording.thisHost) that holds the device (device_in_use) to let it go: that Trail's Session ends and Trail opens the device here; previousHolder says who had it, absent when it was free. release and take_over need the user's yes: pass confirm: true only after they agreed. Simulators and emulators use start_device and stop_device.",
                    inputSchema: TrailMCPSchema.rootObject(
                        properties: [
                            "operation": TrailMCPSchema.string(enum: Operation.allCases.map(\.rawValue)),
                            "deviceId": TrailMCPToolSupport.deviceIDSchema,
                        ],
                        required: ["operation", "deviceId"]
                    ),
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Use, release or take over a device",
                        // release ends the Session and interrupts every other client, take_over ends another
                        // Trail's Session; the tool cannot claim less than its most conservative operation.
                        destructive: true,
                        idempotent: false
                    ),
                    outputSchema: TrailMCPSchema.rootObject(
                        properties: [
                            "deviceID": TrailMCPSchema.string(),
                            "usage": TrailMCPCommonSchemas.deviceUsage,
                            "released": TrailMCPSchema.boolean(),
                            "previousHolder": TrailMCPSchema.object(
                                properties: [
                                    "processID": TrailMCPSchema.integer(),
                                    "dataHome": TrailMCPSchema.string(),
                                    "executable": TrailMCPSchema.string(),
                                    "buildIdentity": TrailMCPSchema.string(),
                                    "sinceMilliseconds": TrailMCPSchema.integer(),
                                ],
                                required: ["processID", "dataHome", "sinceMilliseconds"]
                            ),
                            "metadata": TrailMCPCommonSchemas.responseMetadata,
                        ],
                        required: ["deviceID", "metadata"]
                    )
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        Arguments.self,
                        from: arguments,
                        allowedKeys: ["operation", "deviceId"]
                    )
                    switch decoded.operation {
                    case .use:
                        let receipt = try await client.useDevice(deviceID: decoded.deviceID)
                        if let failure = receipt.failure { throw failure }
                        return try TrailMCPResult.success(
                            text: "\(receipt.deviceID) is in use.",
                            output: receipt
                        )
                    case .release:
                        let receipt = try await client.releaseDevice(deviceID: decoded.deviceID)
                        return try TrailMCPResult.success(
                            text: receipt.released
                                ? "Stopped using \(receipt.deviceID)."
                                : "\(receipt.deviceID) was not in use.",
                            output: receipt
                        )
                    case .takeOver:
                        let receipt = try await client.takeOverDevice(deviceID: decoded.deviceID)
                        return try TrailMCPResult.success(
                            text: receipt.previousHolder.map {
                                "\(receipt.deviceID) is yours now; the Trail at \($0.dataHome) let it go."
                            } ?? "\(receipt.deviceID) was free; nothing to take over.",
                            output: receipt
                        )
                    }
                }
            )
        ]
    }
}

extension TrailMCPCommonSchemas {
    /// A device's use axis: what Trail was asked and what its Session does about it.
    static let deviceUsage = TrailMCPSchema.object(
        properties: [
            "state": TrailMCPSchema.string(enum: DeviceUsageState.allCases.map(\.rawValue)),
            "requested": TrailMCPSchema.boolean(),
            "activeOperations": TrailMCPSchema.integer(minimum: 0),
            "failureCode": TrailMCPSchema.string(),
            "clients": TrailMCPSchema.array(
                items: TrailMCPSchema.object(
                    properties: [
                        "kind": TrailMCPSchema.string(),
                        "instanceId": TrailMCPSchema.string(),
                        "name": TrailMCPSchema.string(),
                        "active": TrailMCPSchema.boolean(),
                    ],
                    required: ["kind", "instanceId", "active"]
                )
            ),
        ],
        required: ["state", "requested", "activeOperations", "clients"]
    )
}
