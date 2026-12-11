import Foundation
import TrailHost
import MCP
import TrailClient
import TrailInstallation

enum CameraTool {
    private static let toolName = "set_camera_source"

    fileprivate enum Operation: String, Decodable, Sendable, CaseIterable {
        case describe
        case setSource = "set_source"
        case clear
        case runtimeHealth = "runtime_health"
        case restartRuntime = "restart_runtime"
        case releaseRuntime = "release_runtime"
        case confirmActive = "confirm_active"
        case preview
        case codes
        case hostCameras = "host_cameras"
    }

    private struct Arguments: Decodable, Sendable {
        let operation: Operation
        let deviceID: String?
        let selection: SelectionArguments?
        let maxWidth: Int?
        let format: CameraPreviewFormat?

        private enum CodingKeys: String, CodingKey {
            case operation, selection, maxWidth, format
            case deviceID = "deviceId"
        }
    }

    private struct SelectionArguments: Decodable, Sendable {
        let source: SourceArguments
        let applicationID: String

        func makeSelection() throws -> CameraSourceSelection {
            try CameraSourceSelection(
                source: source.makeSource(),
                applicationID: applicationID
            )
        }

        private enum CodingKeys: String, CodingKey {
            case source
            case applicationID = "applicationId"
        }
    }

    private struct SourceArguments: Decodable, Sendable {
        let kind: CameraSourceKind
        let path: String?
        let webcamID: String?
        let fit: CameraSourceFit?
        let mirror: Bool?

        func makeSource() throws -> CameraSource {
            try CameraSource(
                kind: kind,
                path: path,
                webcamID: webcamID,
                fit: fit ?? .contain,
                mirror: mirror
            )
        }

        private enum CodingKeys: String, CodingKey {
            case kind, path, fit, mirror
            case webcamID = "webcamId"
        }
    }

    private struct PreviewOutput: Codable, Sendable {
        let deviceID: String
        let sessionID: String
        let generation: UInt64
        let frame: PreviewFrameOutput?
        let metadata: ResponseMetadata

        init(result: CameraPreviewResult) {
            deviceID = result.deviceID
            sessionID = result.sessionID
            generation = result.generation
            frame = result.frame.map(PreviewFrameOutput.init)
            metadata = result.metadata
        }

        private enum CodingKeys: String, CodingKey {
            case generation, frame, metadata
            case deviceID = "deviceId"
            case sessionID = "sessionId"
        }
    }

    private struct PreviewFrameOutput: Codable, Sendable {
        let format: CameraPreviewFormat
        let width: Int
        let height: Int
        let origin: CameraPreviewOrigin
        let safeArea: CameraFrameRect

        init(frame: CameraPreviewFrame) {
            format = frame.format
            width = frame.width
            height = frame.height
            origin = frame.origin
            safeArea = frame.safeArea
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
                    name: "get_camera",
                    title: "Get camera",
                    description: "Reads the Trail camera of one device without opening source files: describe (camera support and the current source), runtime_health, preview (the current camera frame), codes (codes the camera reads) or host_cameras (the cameras of \(TrailHostWording.thisHost) to use as a source). Change it with set_camera_source.",
                    operations: ["describe", "runtime_health", "preview", "codes", "host_cameras"],
                    // description, runtime health, preview, codes, host cameras
                    outputSchema: TrailMCPToolSplitter.outputBranches(outputSchema, [0, 2, 4, 5, 6])
                ),
                .mutating(
                    name: "set_camera_source",
                    title: "Set camera source",
                    description: "Picks what the device's camera shows: set_source chooses the source (selection.source.mirror flips it horizontally, on by default for a webcam, off for an image or video); clear removes it. Read it with get_camera.",
                    operations: ["set_source", "clear"],
                    destructive: false,
                    idempotent: false,
                    // mutation (source, clear)
                    outputSchema: TrailMCPToolSplitter.outputBranches(outputSchema, [1])
                ),
                .mutating(
                    name: "reset_camera_runtime",
                    title: "Reset camera runtime",
                    description: "Restarts or releases the camera runtime of one device (restart_runtime, release_runtime); the app's camera drops its frames meanwhile. Use when get_camera reports an unhealthy runtime.",
                    operations: ["restart_runtime", "release_runtime"],
                    destructive: true,
                    idempotent: false,
                    // mutation (runtime restart/release)
                    outputSchema: TrailMCPToolSplitter.outputBranches(outputSchema, [1])
                ),
                .mutating(
                    name: "confirm_camera_active",
                    title: "Confirm camera active",
                    description: "Confirms the camera of one device is active, after the app opened it.",
                    operations: ["confirm_active"],
                    destructive: false,
                    idempotent: false,
                    // activation confirmation
                    outputSchema: TrailMCPToolSplitter.outputBranches(outputSchema, [3])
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
                    name: toolName,
                    title: "Control camera",
                    description:
                        "Describes and controls finite Trail camera operations without opening source files or retaining runtime state in MCP.",
                    inputSchema: inputSchema,
                    annotations: nil,
                    outputSchema: outputSchema
                )
            ) { arguments in
                let decoded = try decode(arguments)
                let deviceID = try TrailMCPToolSupport.selectedDevice(
                    explicitDeviceID: decoded.deviceID,
                    environmentDeviceID: environmentDeviceID,
                    client: client
                )

                switch decoded.operation {
                case .describe:
                    let result = try await client.describeCamera(deviceID: deviceID)
                    return try TrailMCPResult.success(
                        text: "Described camera support for \(result.deviceID).",
                        output: result
                    )
                case .setSource:
                    guard let selection = decoded.selection else {
                        throw TrailMCPArgumentError(
                            message: "Missing required argument: selection."
                        )
                    }
                    let result = try await client.setCameraSource(
                        deviceID: deviceID,
                        selection: try selection.makeSelection()
                    )
                    return try TrailMCPResult.success(
                        text: "Set the camera source for \(result.deviceID).",
                        output: result
                    )
                case .clear:
                    let result = try await client.clearCamera(deviceID: deviceID)
                    return try TrailMCPResult.success(
                        text: "Cleared the camera source for \(result.deviceID).",
                        output: result
                    )
                case .runtimeHealth:
                    let result = try await client.cameraRuntimeHealth(deviceID: deviceID)
                    return try TrailMCPResult.success(
                        text: "Read camera runtime health for \(result.deviceID).",
                        output: result
                    )
                case .restartRuntime:
                    let result = try await client.restartCameraRuntime(deviceID: deviceID)
                    return try TrailMCPResult.success(
                        text: "Restarted the camera runtime for \(result.deviceID).",
                        output: result
                    )
                case .releaseRuntime:
                    let result = try await client.releaseCameraRuntime(deviceID: deviceID)
                    return try TrailMCPResult.success(
                        text: "Released the camera runtime for \(result.deviceID).",
                        output: result
                    )
                case .confirmActive:
                    let result = try await client.confirmCameraActive(deviceID: deviceID)
                    return try TrailMCPResult.success(
                        text: "Confirmed camera activation for \(result.deviceID).",
                        output: result
                    )
                case .preview:
                    let result = try await client.captureCameraPreview(
                        deviceID: deviceID,
                        maxWidth: decoded.maxWidth,
                        format: decoded.format ?? .png
                    )
                    return try previewResult(result)
                case .codes:
                    let result = try await client.readCameraCodes(deviceID: deviceID)
                    return try TrailMCPResult.success(
                        text: "Read camera codes for \(result.deviceID).",
                        output: result
                    )
                case .hostCameras:
                    let result = try await client.hostCameras(deviceID: deviceID)
                    return try TrailMCPResult.success(
                        text: "Found \(result.catalog.devices.count) Mac cameras for \(result.deviceID).",
                        output: result
                    )
                }
            }
        ]
    }

    private static func previewResult(_ result: CameraPreviewResult) throws -> CallTool.Result {
        let output = PreviewOutput(result: result)
        guard let frame = result.frame else {
            return try TrailMCPResult.success(
                text: "No camera preview frame is available for \(result.deviceID).",
                output: output
            )
        }

        let mimeType =
            switch frame.format {
            case .png: "image/png"
            case .jpeg: "image/jpeg"
            }
        return try TrailMCPResult.image(
            text: "Captured a camera preview from \(result.deviceID).",
            data: frame.data,
            mimeType: mimeType,
            output: output
        )
    }

    private static func decode(_ arguments: [String: Value]) throws -> Arguments {
        let operation = try operation(in: arguments)
        if operation == .setSource {
            try validateSelection(in: arguments)
        }
        return try TrailMCPArgumentDecoder.decode(
            Arguments.self,
            from: arguments,
            allowedKeys: allowedKeys(for: operation)
        )
    }

    private static func operation(in arguments: [String: Value]) throws -> Operation {
        guard case .string(let rawOperation) = arguments["operation"],
            let operation = Operation(rawValue: rawOperation)
        else {
            throw TrailMCPArgumentError(message: "Camera operation is invalid.")
        }
        return operation
    }

    private static func allowedKeys(for operation: Operation) -> Set<String> {
        let common: Set<String> = ["operation", "deviceId"]
        return switch operation {
        case .setSource: common.union(["selection"])
        case .preview: common.union(["maxWidth", "format"])
        default: common
        }
    }

    private static func validateSelection(in arguments: [String: Value]) throws {
        let selection = try TrailMCPArgumentDecoder.object(
            arguments["selection"],
            field: "selection",
            allowedKeys: ["source", "applicationId"]
        )
        let source = try TrailMCPArgumentDecoder.object(
            selection["source"],
            field: "selection.source",
            allowedKeys: sourceKeys(for: selection["source"])
        )
        guard source["kind"] != nil else {
            throw TrailMCPArgumentError(
                message: "Missing required argument: selection.source.kind."
            )
        }
    }

    private static func sourceKeys(for value: Value?) throws -> Set<String> {
        guard case .object(let source) = value,
            case .string(let rawKind) = source["kind"],
            let kind = CameraSourceKind(rawValue: rawKind)
        else {
            throw TrailMCPArgumentError(
                message: "Camera source requires a valid kind discriminator."
            )
        }
        let common: Set<String> = ["kind", "fit", "mirror"]
        return switch kind {
        case .image, .video: common.union(["path"])
        case .webcam: common.union(["webcamId"])
        }
    }
}

extension CameraTool {
    fileprivate static var inputSchema: Value {
        TrailMCPSchema.rootOneOf([
            operationInputSchema(.describe),
            operationInputSchema(
                .setSource,
                properties: ["selection": selectionInputSchema],
                required: ["selection"]
            ),
            operationInputSchema(.clear),
            operationInputSchema(.runtimeHealth),
            operationInputSchema(.restartRuntime),
            operationInputSchema(.releaseRuntime),
            operationInputSchema(.confirmActive),
            operationInputSchema(
                .preview,
                properties: [
                    "maxWidth": TrailMCPSchema.integer(minimum: 1),
                    "format": TrailMCPSchema.string(
                        enum: CameraPreviewFormat.allCases.map(\.rawValue)
                    ),
                ]
            ),
            operationInputSchema(.codes),
            operationInputSchema(.hostCameras),
        ])
    }

    fileprivate static func operationInputSchema(
        _ operation: Operation,
        properties: [String: Value] = [:],
        required: [String] = []
    ) -> Value {
        TrailMCPSchema.object(
            properties: TrailMCPToolSupport.inputProperties([
                "operation": TrailMCPSchema.constantString(operation.rawValue)
            ]).merging(properties) { _, replacement in replacement },
            required: ["operation"] + required
        )
    }

    fileprivate static var selectionInputSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "source": TrailMCPSchema.oneOf([
                    sourceInputSchema(.image, fileBacked: true),
                    sourceInputSchema(.video, fileBacked: true),
                    sourceInputSchema(.webcam, fileBacked: false),
                ]),
                "applicationId": TrailMCPSchema.string(),
            ],
            required: ["source", "applicationId"]
        )
    }

    fileprivate static func sourceInputSchema(
        _ kind: CameraSourceKind,
        fileBacked: Bool
    ) -> Value {
        var properties: [String: Value] = [
            "kind": TrailMCPSchema.constantString(kind.rawValue),
            "fit": TrailMCPSchema.string(
                description: "contain or cover. Changes what the app sees only for the kinds in "
                    + "describe's fitSources; another kind reports the fit the platform gives it.",
                enum: CameraSourceFit.allCases.map(\.rawValue)
            ),
            "mirror": TrailMCPSchema.boolean(
                description: "Flips the picture horizontally, like a selfie camera. Defaults to true "
                    + "for a webcam and false for an image or video. Changes what the app sees only "
                    + "for the kinds in describe's mirrorSources; another kind reports mirror false."
            ),
        ]
        if fileBacked {
            properties["path"] = TrailMCPSchema.string(
                description: "Local media path consumed by the Trail daemon; MCP does not open it."
            )
        } else {
            properties["webcamId"] = TrailMCPSchema.string()
        }
        return TrailMCPSchema.object(
            properties: properties,
            required: fileBacked ? ["kind", "path"] : ["kind"]
        )
    }

    fileprivate static var outputSchema: Value {
        TrailMCPSchema.rootAnyOf([
            descriptionOutputSchema,
            mutationOutputSchema,
            runtimeHealthOutputSchema,
            activationConfirmationOutputSchema,
            previewOutputSchema,
            codesOutputSchema,
            hostCamerasOutputSchema,
        ])
    }

    fileprivate static var hostCamerasOutputSchema: Value {
        let diagnostics = TrailMCPCommonSchemas.diagnostics
        return TrailMCPSchema.object(
            properties: resultIdentityProperties.merging([
                "catalog": TrailMCPSchema.object(
                    properties: [
                        "authorization": TrailMCPSchema.string(
                            enum: HostCameraAuthorizationState.allCases.map(\.rawValue)
                        ),
                        "devices": TrailMCPSchema.array(
                            items: TrailMCPSchema.object(
                                properties: [
                                    "id": TrailMCPSchema.string(),
                                    "name": TrailMCPSchema.string(),
                                    "kind": TrailMCPSchema.string(
                                        enum: HostCameraKind.allCases.map(\.rawValue)
                                    ),
                                    "supported": TrailMCPSchema.boolean(),
                                    "selected": TrailMCPSchema.boolean(),
                                    "isDefault": TrailMCPSchema.boolean(),
                                    "diagnostics": diagnostics,
                                ],
                                required: ["id", "name", "kind", "supported", "diagnostics"]
                            )
                        ),
                        "diagnostics": diagnostics,
                    ],
                    required: ["authorization", "devices", "diagnostics"]
                ),
                "metadata": TrailMCPCommonSchemas.responseMetadata,
            ]) { _, replacement in replacement },
            required: ["deviceId", "sessionId", "generation", "catalog", "metadata"]
        )
    }

    fileprivate static var resultIdentityProperties: [String: Value] {
        [
            "deviceId": TrailMCPSchema.string(),
            "sessionId": TrailMCPSchema.string(),
            "generation": TrailMCPSchema.integer(minimum: 0),
        ]
    }

    fileprivate static var resultIdentityRequired: [String] {
        ["deviceId", "sessionId", "generation"]
    }

    fileprivate static var descriptionOutputSchema: Value {
        resultSchema(
            properties: ["description": capabilityDescriptionSchema],
            required: ["description"]
        )
    }

    fileprivate static var mutationOutputSchema: Value {
        resultSchema(
            properties: ["report": transactionReportSchema],
            required: ["report"]
        )
    }

    fileprivate static var runtimeHealthOutputSchema: Value {
        resultSchema(
            properties: [
                "healthy": TrailMCPSchema.boolean(),
                "runtime": runtimeSnapshotSchema,
            ],
            required: ["healthy", "runtime"]
        )
    }

    fileprivate static var activationConfirmationOutputSchema: Value {
        resultSchema(
            properties: [
                "confirmed": TrailMCPSchema.boolean(),
                "runtime": runtimeSnapshotSchema,
            ],
            required: ["confirmed", "runtime"]
        )
    }

    fileprivate static var previewOutputSchema: Value {
        resultSchema(
            properties: ["frame": previewFrameOutputSchema]
        )
    }

    fileprivate static var codesOutputSchema: Value {
        resultSchema(
            properties: [
                "codes": TrailMCPSchema.array(items: frameCodeSchema)
            ]
        )
    }

    fileprivate static func resultSchema(
        properties: [String: Value],
        required: [String] = []
    ) -> Value {
        TrailMCPSchema.object(
            properties: resultIdentityProperties.merging(properties) { _, replacement in replacement
            }
            .merging(["metadata": TrailMCPCommonSchemas.responseMetadata]) {
                _, replacement in replacement
            },
            required: resultIdentityRequired + required + ["metadata"]
        )
    }

    fileprivate static var capabilityDescriptionSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "supportedSources": TrailMCPSchema.array(
                    items: TrailMCPSchema.string(enum: CameraSourceKind.allCases.map(\.rawValue))
                ),
                "requiresColdBoot": TrailMCPSchema.array(
                    items: TrailMCPSchema.string(enum: CameraSourceKind.allCases.map(\.rawValue))
                ),
                "fitSources": TrailMCPSchema.array(
                    items: TrailMCPSchema.string(enum: CameraSourceKind.allCases.map(\.rawValue))
                ),
                "mirrorSources": TrailMCPSchema.array(
                    items: TrailMCPSchema.string(enum: CameraSourceKind.allCases.map(\.rawValue))
                ),
                "coldBootPolicy": TrailMCPSchema.string(enum: ["unsupported"]),
                "appliesOn": TrailMCPSchema.string(enum: ["immediate"]),
                "surfaces": TrailMCPSchema.array(items: surfaceCoverageSchema),
                "previewOrigin": TrailMCPSchema.string(enum: ["device-frame"]),
                "frame": frameGeometrySchema,
                "runtime": runtimeSnapshotSchema,
                "warnings": TrailMCPSchema.array(items: safeDiagnosticSchema),
            ],
            required: [
                "supportedSources", "requiresColdBoot", "coldBootPolicy", "appliesOn",
                "surfaces", "runtime", "warnings",
            ]
        )
    }

    fileprivate static var sourceOutputSchema: Value {
        TrailMCPSchema.oneOf([
            sourceOutputSchema(.image, fileBacked: true),
            sourceOutputSchema(.video, fileBacked: true),
            sourceOutputSchema(.webcam, fileBacked: false),
        ])
    }

    fileprivate static func sourceOutputSchema(
        _ kind: CameraSourceKind,
        fileBacked: Bool
    ) -> Value {
        var properties: [String: Value] = [
            "kind": TrailMCPSchema.constantString(kind.rawValue),
            "fit": TrailMCPSchema.string(
                description: "contain or cover. Changes what the app sees only for the kinds in "
                    + "describe's fitSources; another kind reports the fit the platform gives it.",
                enum: CameraSourceFit.allCases.map(\.rawValue)
            ),
            "mirror": TrailMCPSchema.boolean(
                description: "Whether the picture is flipped horizontally. Only the kinds in "
                    + "describe's mirrorSources can be mirrored."
            ),
        ]
        if fileBacked {
            properties["path"] = TrailMCPSchema.string()
        } else {
            properties["webcamId"] = TrailMCPSchema.string()
        }
        return TrailMCPSchema.object(
            properties: properties,
            required: fileBacked ? ["kind", "path", "fit"] : ["kind", "fit"]
        )
    }

    fileprivate static var runtimeSnapshotSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "state": TrailMCPSchema.string(
                    enum: CameraRuntimeState.allCases.map(\.rawValue)
                ),
                "captureState": TrailMCPSchema.string(
                    enum: CameraAppCaptureState.allCases.map(\.rawValue)
                ),
                "activeSource": sourceOutputSchema,
                "pendingSource": sourceOutputSchema,
                "applicationId": TrailMCPSchema.string(),
                "processId": TrailMCPSchema.integer(),
                "diagnostic": safeDiagnosticSchema,
            ],
            required: ["state"]
        )
    }

    fileprivate static var transactionReportSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "operation": TrailMCPSchema.string(
                    enum: ["set_source", "clear", "restart_runtime", "release_runtime"]
                ),
                "disposition": TrailMCPSchema.string(
                    enum: ["committed", "unchanged", "rolled_back", "rollback_failed"]
                ),
                "previous": runtimeSnapshotSchema,
                "current": runtimeSnapshotSchema,
                "failure": safeDiagnosticSchema,
                "rollbackFailure": safeDiagnosticSchema,
            ],
            required: ["operation", "disposition", "previous", "current"]
        )
    }

    fileprivate static var safeDiagnosticSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "code": TrailMCPSchema.string(),
                "message": TrailMCPSchema.string(),
                "fields": TrailMCPSchema.array(items: diagnosticFieldSchema),
            ],
            required: ["code", "message", "fields"]
        )
    }

    fileprivate static var diagnosticFieldSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "key": TrailMCPSchema.string(),
                "value": TrailMCPSchema.string(),
            ],
            required: ["key", "value"]
        )
    }

    fileprivate static var surfaceCoverageSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "id": TrailMCPSchema.string(),
                "supported": TrailMCPSchema.boolean(),
                "note": TrailMCPSchema.string(),
            ],
            required: ["id", "supported"]
        )
    }

    fileprivate static var frameRectSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "x": TrailMCPSchema.integer(),
                "y": TrailMCPSchema.integer(),
                "width": TrailMCPSchema.integer(),
                "height": TrailMCPSchema.integer(),
            ],
            required: ["x", "y", "width", "height"]
        )
    }

    fileprivate static var frameGeometrySchema: Value {
        TrailMCPSchema.object(
            properties: [
                "width": TrailMCPSchema.integer(),
                "height": TrailMCPSchema.integer(),
                "safeArea": frameRectSchema,
                "source": TrailMCPSchema.string(
                    enum: ["trail-canonical", "platform-dictated"]
                ),
            ],
            required: ["width", "height", "source"]
        )
    }

    fileprivate static var previewFrameOutputSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "format": TrailMCPSchema.string(
                    enum: CameraPreviewFormat.allCases.map(\.rawValue)
                ),
                "width": TrailMCPSchema.integer(),
                "height": TrailMCPSchema.integer(),
                "origin": TrailMCPSchema.string(enum: ["device-frame"]),
                "safeArea": frameRectSchema,
            ],
            required: ["format", "width", "height", "origin", "safeArea"]
        )
    }

    fileprivate static var frameCodeSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "payload": TrailMCPSchema.string(),
                "symbology": TrailMCPSchema.string(enum: ["qr"]),
            ],
            required: ["payload", "symbology"]
        )
    }
}
