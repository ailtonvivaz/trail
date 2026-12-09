import Foundation
import MCP
import TrailClient

enum AccessibilityTool {
    private static let toolName = "trail_accessibility"

    /// Published as separate tools so each one's annotations hold for every operation it accepts.
    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        TrailMCPToolSplitter.split(
            only: unsplitDefinitions(client: client, environmentDeviceID: environmentDeviceID),
            into: [
                .readOnly(
                    name: "get_accessibility_tree",
                    title: "Get Accessibility Tree",
                    description: "Reads the canonical accessibility tree of one device, for accessibility work (use snapshot to drive the app). operation tree: detail standard (default) or full, applicationId keeps one app's elements; a tree too large to return is written to a JSON file in Trail's temporary folder and the result says where. operation hit_test: the element at a point.",
                    operations: ["tree", "hit_test"],
                    // tree, hit test, tree written to a file
                    outputSchema: TrailMCPToolSplitter.outputBranches(outputSchema, [0, 1, 4])
                ),
                .readOnly(
                    name: "get_accessibility_settings",
                    title: "Get Accessibility Settings",
                    description: "Reads the accessibility settings catalog and current values of one device. The catalog lists only what the platform has, with its own raw steps (iOS text size XS…AX5; Android text size 0.85x…2x, display size in dpi). Change them with set_accessibility_settings.",
                    operations: ["settings"],
                    outputSchema: TrailMCPToolSplitter.outputBranches(outputSchema, [2])
                ),
                .mutating(
                    name: "set_accessibility_settings",
                    title: "Set Accessibility Settings",
                    description: "Changes accessibility settings on one device. operation apply_setting sets key to a value from the steps get_accessibility_settings lists; restore_settings writes back settings read earlier. Ask the person first: the device's setting changes.",
                    operations: ["apply_setting", "restore_settings"],
                    destructive: true,
                    idempotent: false,
                    // setting mutation; restore answers with the settings
                    outputSchema: TrailMCPToolSplitter.outputBranches(outputSchema, [3, 2])
                ),
                .mutating(
                    name: "restart_accessibility_service",
                    title: "Restart Accessibility Service",
                    description: "Restarts a physical iPhone's silent accessibility service and answers recovered and elapsedMilliseconds. It kills the iPhone's axauditd (accessibility_service_unresponsive), the screen may be unreadable for a few seconds, and it needs the person's yes (confirm: true).",
                    operations: ["restart_service"],
                    // kills a service on every call
                    destructive: true,
                    idempotent: false,
                    outputSchema: TrailMCPToolSplitter.outputBranches(outputSchema, [5])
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
                    title: "Inspect and Configure Accessibility",
                    description:
                        "Reads accessibility trees, hit-tests points, and manages accessibility settings on one Trail device. "
                        + "The settings catalog lists only what the device's platform has, with the platform's own raw steps "
                        + "(iOS text size XS…AX5; Android text size 0.85x…2x, display size in dpi); set a value from those steps.",
                    inputSchema: inputSchema,
                    annotations: nil,
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let decoded = try decode(arguments)
                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )

                    switch decoded.operation {
                    case .tree:
                        let result = try await client.captureAccessibilityTree(
                            deviceID: deviceID,
                            detail: decoded.detail ?? .standard,
                            applicationID: decoded.applicationID,
                            include: Set(decoded.include ?? [])
                        )
                        return try treeResult(result)
                    case .hitTest:
                        let point = try required(
                            decoded.point,
                            field: "point"
                        ).makePoint()
                        let result = try await client.accessibilityHitTest(
                            deviceID: deviceID,
                            point: point
                        )
                        return try TrailMCPResult.success(
                            text: "Accessibility hit test completed.",
                            output: result
                        )
                    case .settings:
                        let result = try await client.accessibilitySettings(
                            deviceID: deviceID,
                            mode: decoded.mode ?? .full
                        )
                        return try TrailMCPResult.success(
                            text: "Accessibility settings read.",
                            output: result
                        )
                    case .applySetting:
                        let result = try await client.applyAccessibilitySetting(
                            deviceID: deviceID,
                            key: try required(decoded.key, field: "key"),
                            value: try required(decoded.value, field: "value")
                        )
                        return try TrailMCPResult.success(
                            text: "Accessibility setting applied.",
                            output: result
                        )
                    case .restartService:
                        let result = try await client.restartAccessibilityService(deviceID: deviceID)
                        return try TrailMCPResult.success(
                            text: result.recovered
                                ? "Accessibility service restarted and answering again."
                                : "Accessibility service restarted but did not answer again within the wait.",
                            output: result
                        )
                    case .restoreSettings:
                        let result = try await client.restoreAccessibilitySettings(
                            deviceID: deviceID,
                            settings: try required(decoded.settings, field: "settings")
                        )
                        return try TrailMCPResult.success(
                            text: "Accessibility settings restored.",
                            output: result
                        )
                    }
                }
            )
        ]
    }
}

extension AccessibilityTool {
    fileprivate enum Operation: String, Decodable, Sendable {
        case tree
        case hitTest = "hit_test"
        case settings
        case applySetting = "apply_setting"
        case restoreSettings = "restore_settings"
        case restartService = "restart_service"
    }

    fileprivate struct Arguments: Decodable, Sendable {
        let operation: Operation
        let deviceID: String?
        let point: PointArguments?
        let mode: AccessibilitySettingsReadMode?
        let key: AccessibilitySettingKey?
        let value: String?
        let settings: [AccessibilitySettingState]?
        let detail: AccessibilityTreeDetail?
        let applicationID: String?
        let include: [AccessibilityTreeLayer]?

        private enum CodingKeys: String, CodingKey {
            case operation, point, mode, key, value, settings, detail, include
            case deviceID = "deviceId"
            case applicationID = "applicationId"
        }
    }

    fileprivate struct PointArguments: Decodable, Sendable {
        let x: Double
        let y: Double

        func makePoint() throws -> NormalizedPoint {
            try NormalizedPoint(x: x, y: y)
        }
    }

    fileprivate static func decode(_ arguments: [String: Value]) throws -> Arguments {
        try TrailMCPArgumentDecoder.decode(
            Arguments.self,
            from: arguments,
            allowedKeys: [
                "operation", "deviceId", "point", "mode", "key", "value", "settings",
                "detail", "applicationId", "include",
            ],
            validate: validateArguments
        )
    }

    fileprivate static func validateArguments(_ arguments: [String: Value]) throws {
        let operation = try operation(in: arguments)
        let allowedKeys: Set<String> =
            switch operation {
            case .tree: ["operation", "deviceId", "detail", "applicationId", "include"]
            case .hitTest: ["operation", "deviceId", "point"]
            case .settings: ["operation", "deviceId", "mode"]
            case .applySetting: ["operation", "deviceId", "key", "value"]
            case .restoreSettings: ["operation", "deviceId", "settings"]
            case .restartService: ["operation", "deviceId"]
            }
        try TrailMCPArgumentDecoder.rejectUnknownKeys(
            in: arguments,
            allowedKeys: allowedKeys
        )

        switch operation {
        case .hitTest:
            _ = try TrailMCPArgumentDecoder.object(
                arguments["point"],
                field: "point",
                allowedKeys: ["x", "y"]
            )
        case .restoreSettings:
            try validateSettings(arguments["settings"])
        case .tree, .settings, .applySetting, .restartService:
            break
        }
    }

    fileprivate static func operation(in arguments: [String: Value]) throws -> Operation {
        guard case .string(let rawValue) = arguments["operation"],
            let operation = Operation(rawValue: rawValue)
        else {
            throw TrailMCPArgumentError(message: "Accessibility operation is invalid.")
        }
        return operation
    }

    fileprivate static func validateSettings(_ value: Value?) throws {
        guard let value else {
            throw TrailMCPArgumentError(message: "Missing required argument: settings.")
        }
        guard case .array(let settings) = value else {
            throw TrailMCPArgumentError(message: "Argument settings must be an array.")
        }
        for (index, setting) in settings.enumerated() {
            _ = try TrailMCPArgumentDecoder.object(
                setting,
                field: "settings[\(index)]",
                allowedKeys: ["key", "value", "supported", "reason"]
            )
        }
    }

    /// The tree inline while it fits the structured-content budget; otherwise the full document
    /// goes to a JSON file and the result is its summary. Never cut: an agent either reads the
    /// whole tree or knows where it is.
    ///
    /// The tool is read-only, so the caller never chooses where Trail writes: the file lives in
    /// Trail's own temporary folder under a name Trail builds (exporting to a chosen path is the
    /// CLI's `--output`, run by the user).
    fileprivate static func treeResult(_ result: AccessibilityTreeResult) throws -> CallTool.Result {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(result)
        if data.count <= TrailMCPResult.maximumStructuredContentBytes {
            return try TrailMCPResult.success(
                text: "\(result.elementCount) accessibility elements on \(result.applicationID ?? result.platform).",
                output: result
            )
        }
        let url = try treeFileURL(result)
        do {
            // Atomic: written beside and renamed over, so a pre-placed link is replaced, not followed.
            try data.write(to: url, options: .atomic)
        } catch {
            throw TrailClientError(
                code: .internal,
                message: "Trail could not write the accessibility tree file.",
                details: [.init(key: "path", value: url.path)]
            )
        }
        return try TrailMCPResult.success(
            text: "Wrote \(result.elementCount) accessibility elements (\(data.count) bytes) to \(url.path).",
            output: TreeFileOutput(result: result, path: url.path, byteCount: data.count, reason: .tooLarge)
        )
    }

    /// `$TMPDIR/trail-accessibility-trees/<device>-g<generation>-<detail>.json`: one file per device
    /// generation, so a repeated read replaces its own file. Only letters and digits of the device
    /// identifier reach the name.
    fileprivate static func treeFileURL(_ result: AccessibilityTreeResult) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-accessibility-trees", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: folder,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw TrailClientError(
                code: .internal,
                message: "Trail could not create the folder for the accessibility tree file.",
                details: [.init(key: "path", value: folder.path)]
            )
        }
        let safeDevice = String(result.deviceID.map { $0.isLetter || $0.isNumber ? $0 : "-" })
        return folder.appendingPathComponent(
            "\(safeDevice)-g\(result.generation)-\(result.detail.rawValue).json"
        )
    }

    /// Summary of a tree written to a file: enough to decide whether to open it.
    fileprivate struct TreeFileOutput: Codable, Sendable {
        enum Reason: String, Codable, Sendable {
            case tooLarge = "too_large"
        }

        let deviceID: String
        let sessionID: String
        let generation: UInt64
        let schemaVersion: Int
        let platform: String
        let applicationID: String?
        let detail: AccessibilityTreeDetail
        let elementCount: Int
        let truncation: String?
        let path: String
        let byteCount: Int
        let reason: Reason
        let metadata: ResponseMetadata

        init(result: AccessibilityTreeResult, path: String, byteCount: Int, reason: Reason) {
            deviceID = result.deviceID
            sessionID = result.sessionID
            generation = result.generation
            schemaVersion = result.schemaVersion
            platform = result.platform
            applicationID = result.applicationID
            detail = result.detail
            elementCount = result.elementCount
            truncation = result.truncation
            self.path = path
            self.byteCount = byteCount
            self.reason = reason
            metadata = result.metadata
        }

        private enum CodingKeys: String, CodingKey {
            case deviceID = "deviceId"
            case sessionID = "sessionId"
            case applicationID = "applicationId"
            case generation, schemaVersion, platform, detail, elementCount, truncation, path
            case byteCount, reason, metadata
        }
    }

    fileprivate static func required<Value>(_ value: Value?, field: String) throws -> Value {
        guard let value else {
            throw TrailMCPArgumentError(message: "Missing required argument: \(field).")
        }
        return value
    }
}

extension AccessibilityTool {
    fileprivate static var inputSchema: Value {
        TrailMCPSchema.rootOneOf([
            TrailMCPSchema.object(
                properties: TrailMCPToolSupport.inputProperties([
                    "operation": TrailMCPSchema.constantString(Operation.tree.rawValue),
                    "detail": TrailMCPSchema.string(
                        description: "standard (default): empty wrapper groups collapsed, no platform names. full: whole hierarchy and platform names.",
                        enum: AccessibilityTreeDetail.allCases.map(\.rawValue)
                    ),
                    "applicationId": TrailMCPSchema.string(
                        description: "Keep only elements of this bundle identifier or package. Omit for the whole screen.",
                        maximumLength: 255
                    ),
                    "include": TrailMCPSchema.array(
                        items: TrailMCPSchema.string(enum: AccessibilityTreeLayer.allCases.map(\.rawValue)),
                        description: "Layers to keep beside the lean default (rarely needed): keyboard, offscreen (each says which side), system (status bar)."
                    ),
                ]),
                required: ["operation"]
            ),
            TrailMCPSchema.object(
                properties: TrailMCPToolSupport.inputProperties([
                    "operation": TrailMCPSchema.constantString(Operation.hitTest.rawValue),
                    "point": pointSchema,
                ]),
                required: ["operation", "point"]
            ),
            TrailMCPSchema.object(
                properties: TrailMCPToolSupport.inputProperties([
                    "operation": TrailMCPSchema.constantString(Operation.settings.rawValue),
                    "mode": TrailMCPSchema.string(
                        description: "Settings read mode. Defaults to full when omitted.",
                        enum: AccessibilitySettingsReadMode.allCases.map(\.rawValue)
                    ),
                ]),
                required: ["operation"]
            ),
            TrailMCPSchema.object(
                properties: TrailMCPToolSupport.inputProperties([
                    "operation": TrailMCPSchema.constantString(Operation.applySetting.rawValue),
                    "key": accessibilitySettingKeySchema,
                    "value": TrailMCPSchema.string(
                        description: "One of the setting's acceptedValues from the settings catalog."
                    ),
                ]),
                required: ["operation", "key", "value"]
            ),
            TrailMCPSchema.object(
                properties: TrailMCPToolSupport.inputProperties([
                    "operation": TrailMCPSchema.constantString(Operation.restoreSettings.rawValue),
                    "settings": TrailMCPSchema.array(items: accessibilitySettingStateSchema),
                ]),
                required: ["operation", "settings"]
            ),
            TrailMCPSchema.object(
                properties: TrailMCPToolSupport.inputProperties([
                    "operation": TrailMCPSchema.constantString(Operation.restartService.rawValue),
                ]),
                required: ["operation"]
            ),
        ])
    }

    fileprivate static var outputSchema: Value {
        TrailMCPSchema.rootAnyOf([
            accessibilityTreeResultSchema,
            accessibilityHitTestResultSchema,
            accessibilitySettingsResultSchema,
            accessibilitySettingMutationResultSchema,
            accessibilityTreeFileResultSchema,
            accessibilityServiceRestartResultSchema,
        ])
    }

    fileprivate static var accessibilityTreeResultSchema: Value {
        TrailMCPSchema.object(
            properties: operationResultProperties.merging([
                "schemaVersion": TrailMCPSchema.integer(minimum: 1, maximum: 1),
                "platform": TrailMCPSchema.string(enum: ["ios", "android"]),
                "applicationId": TrailMCPSchema.string(),
                "detail": treeDetailSchema,
                "screen": TrailMCPSchema.object(
                    properties: ["width": TrailMCPSchema.number(), "height": TrailMCPSchema.number()],
                    required: ["width", "height"]
                ),
                "observedTraits": TrailMCPSchema.array(items: TrailMCPSchema.string()),
                "elementCount": TrailMCPSchema.integer(minimum: 0),
                "collapsedElements": TrailMCPSchema.integer(minimum: 1),
                "offscreenElements": TrailMCPSchema.integer(minimum: 1),
                "keyboardElements": TrailMCPSchema.integer(minimum: 1),
                "systemElements": TrailMCPSchema.integer(minimum: 1),
                "layers": TrailMCPSchema.array(
                    items: TrailMCPSchema.string(enum: AccessibilityTreeLayer.allCases.map(\.rawValue))
                ),
                "filter": TrailMCPSchema.object(
                    properties: [
                        "applicationId": TrailMCPSchema.string(),
                        "excludedElements": TrailMCPSchema.integer(minimum: 0),
                    ],
                    required: ["applicationId", "excludedElements"]
                ),
                "truncation": TrailMCPSchema.string(enum: ["node_limit", "depth_limit", "probe_limit"]),
                "geometry": screenGeometrySchema,
                "elements": TrailMCPSchema.array(items: accessibilityTreeElementSchema),
            ]) { _, replacement in replacement },
            required: operationResultRequired + [
                "schemaVersion", "platform", "detail", "screen", "observedTraits", "elementCount",
                "elements",
            ]
        )
    }

    fileprivate static var accessibilityTreeFileResultSchema: Value {
        TrailMCPSchema.object(
            properties: operationResultProperties.merging([
                "schemaVersion": TrailMCPSchema.integer(minimum: 1, maximum: 1),
                "platform": TrailMCPSchema.string(enum: ["ios", "android"]),
                "applicationId": TrailMCPSchema.string(),
                "detail": treeDetailSchema,
                "elementCount": TrailMCPSchema.integer(minimum: 0),
                "truncation": TrailMCPSchema.string(enum: ["node_limit", "depth_limit", "probe_limit"]),
                "path": TrailMCPSchema.string(description: "JSON file holding the whole tree."),
                "byteCount": TrailMCPSchema.integer(minimum: 0),
                "reason": TrailMCPSchema.string(enum: ["too_large"]),
            ]) { _, replacement in replacement },
            required: operationResultRequired + [
                "schemaVersion", "platform", "detail", "elementCount", "path", "byteCount", "reason",
            ]
        )
    }

    fileprivate static var treeDetailSchema: Value {
        TrailMCPSchema.string(enum: AccessibilityTreeDetail.allCases.map(\.rawValue))
    }

    /// Where the element schema sits in the tool's output schema: the tree is branch 0 of the root
    /// `anyOf`, both in the full union and in `get_accessibility_tree`'s projection. `children`
    /// points back here, so the recursive shape stays closed without repeating it.
    static let treeElementSchemaPointer = "#/anyOf/0/properties/elements/items"

    /// One element. `children` holds elements of this same shape (a `$ref` to it). `traits` lists only
    /// true traits; `observedTraits` says which were observable.
    fileprivate static var accessibilityTreeElementSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "id": TrailMCPSchema.string(),
                "role": TrailMCPSchema.string(enum: AccessibilityElementRole.allCases.map(\.rawValue)),
                "label": TrailMCPSchema.string(),
                "value": TrailMCPSchema.string(),
                "hint": TrailMCPSchema.string(),
                "placeholder": TrailMCPSchema.string(),
                "roleDescription": TrailMCPSchema.string(),
                "identifier": TrailMCPSchema.string(),
                "frame": TrailMCPSchema.object(
                    properties: [
                        "x": TrailMCPSchema.number(),
                        "y": TrailMCPSchema.number(),
                        "width": TrailMCPSchema.number(minimum: 0),
                        "height": TrailMCPSchema.number(minimum: 0),
                    ],
                    required: ["x", "y", "width", "height"]
                ),
                "traits": TrailMCPSchema.array(items: TrailMCPSchema.string()),
                "readingOrder": TrailMCPSchema.integer(minimum: 1),
                "applicationId": TrailMCPSchema.string(),
                "nativeRole": TrailMCPSchema.string(),
                "coveredBy": TrailMCPSchema.string(),
                "offscreen": TrailMCPSchema.string(enum: ["above", "below", "left", "right"]),
                "children": TrailMCPSchema.array(items: .object(["$ref": .string(treeElementSchemaPointer)])),
            ],
            required: ["id", "role"]
        )
    }

    fileprivate static var accessibilityHitTestResultSchema: Value {
        TrailMCPSchema.object(
            properties: operationResultProperties.merging([
                "point": pointSchema,
                "geometry": screenGeometrySchema,
                "node": accessibilityNodeSchema,
            ]) { _, replacement in replacement },
            required: operationResultRequired + ["point", "geometry"]
        )
    }

    fileprivate static var accessibilitySettingsResultSchema: Value {
        TrailMCPSchema.object(
            properties: operationResultProperties.merging([
                "mode": TrailMCPSchema.string(
                    enum: AccessibilitySettingsReadMode.allCases.map(\.rawValue)
                ),
                "catalog": TrailMCPSchema.array(items: accessibilitySettingDescriptorSchema),
                "settings": TrailMCPSchema.array(items: accessibilitySettingStateSchema),
            ]) { _, replacement in replacement },
            required: operationResultRequired + ["mode", "catalog", "settings"]
        )
    }

    fileprivate static var accessibilitySettingMutationResultSchema: Value {
        TrailMCPSchema.object(
            properties: operationResultProperties.merging([
                "previous": accessibilitySettingStateSchema,
                "current": accessibilitySettingStateSchema,
            ]) { _, replacement in replacement },
            required: operationResultRequired + ["previous", "current"]
        )
    }

    fileprivate static var accessibilityServiceRestartResultSchema: Value {
        TrailMCPSchema.object(
            properties: operationResultProperties.merging([
                "recovered": TrailMCPSchema.boolean(
                    description: "Whether the accessibility service answered again within the wait."
                ),
                "elapsedMilliseconds": TrailMCPSchema.integer(minimum: 0),
            ]) { _, replacement in replacement },
            required: operationResultRequired + ["recovered", "elapsedMilliseconds"]
        )
    }

    fileprivate static let operationResultProperties: [String: Value] = [
        "deviceId": TrailMCPSchema.string(),
        "sessionId": TrailMCPSchema.string(),
        "generation": TrailMCPSchema.integer(minimum: 0),
        "metadata": TrailMCPCommonSchemas.responseMetadata,
    ]

    fileprivate static let operationResultRequired = [
        "deviceId", "sessionId", "generation", "metadata",
    ]

    fileprivate static var accessibilityNodeSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "index": TrailMCPSchema.integer(minimum: 0),
                "parentIndex": TrailMCPSchema.integer(minimum: 0),
                "depth": TrailMCPSchema.integer(minimum: 0),
                "role": TrailMCPSchema.string(),
                "subrole": TrailMCPSchema.string(),
                "label": TrailMCPSchema.string(),
                "identifier": TrailMCPSchema.string(),
                "value": TrailMCPSchema.string(),
                "help": TrailMCPSchema.string(),
                "placeholder": TrailMCPSchema.string(),
                "roleDescription": TrailMCPSchema.string(),
                "frameInScreenPoints": screenRectSchema,
                "enabled": TrailMCPSchema.boolean(),
                "focused": TrailMCPSchema.boolean(),
                "selected": TrailMCPSchema.boolean(),
                "traitsRaw": TrailMCPSchema.integer(minimum: 0),
                "secure": TrailMCPSchema.boolean(),
                "heading": TrailMCPSchema.boolean(),
                "checkable": TrailMCPSchema.boolean(),
                "checked": TrailMCPSchema.boolean(),
            ],
            required: ["index", "depth", "secure"]
        )
    }

    fileprivate static var accessibilitySettingDescriptorSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "key": accessibilitySettingKeySchema,
                "kind": TrailMCPSchema.string(enum: ["toggle", "choice"]),
                "acceptedValues": TrailMCPSchema.array(items: TrailMCPSchema.string()),
                "note": TrailMCPSchema.string(),
            ],
            required: ["key", "kind", "acceptedValues"]
        )
    }

    fileprivate static var accessibilitySettingStateSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "key": accessibilitySettingKeySchema,
                "value": TrailMCPSchema.string(),
                "supported": TrailMCPSchema.boolean(),
                "reason": TrailMCPSchema.string(),
            ],
            required: ["key", "supported"]
        )
    }

    fileprivate static var accessibilitySettingKeySchema: Value {
        TrailMCPSchema.string(enum: AccessibilitySettingKey.catalogOrder.map(\.rawValue))
    }

    fileprivate static var pointSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "x": TrailMCPSchema.number(),
                "y": TrailMCPSchema.number(),
            ],
            required: ["x", "y"]
        )
    }

    fileprivate static var screenGeometrySchema: Value {
        TrailMCPSchema.object(
            properties: [
                "viewportInScreenPoints": screenRectSchema,
                "pixelSize": TrailMCPSchema.object(
                    properties: [
                        "width": TrailMCPSchema.integer(minimum: 0),
                        "height": TrailMCPSchema.integer(minimum: 0),
                    ],
                    required: ["width", "height"]
                ),
                "scale": TrailMCPSchema.number(minimum: 0),
                "orientation": TrailMCPSchema.string(
                    enum: ScreenOrientation.allCases.map(\.rawValue)
                ),
                "devicePhysicalOrientation": TrailMCPSchema.string(
                    enum: DevicePhysicalOrientation.allCases.map(\.rawValue)
                ),
                "display": TrailMCPCommonSchemas.screenDisplay,
                "cornerRadii": TrailMCPCommonSchemas.screenCornerRadii,
            ],
            required: ["viewportInScreenPoints", "scale", "orientation"]
        )
    }

    fileprivate static var screenRectSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "x": TrailMCPSchema.number(),
                "y": TrailMCPSchema.number(),
                "width": TrailMCPSchema.number(minimum: 0),
                "height": TrailMCPSchema.number(minimum: 0),
            ],
            required: ["x", "y", "width", "height"]
        )
    }
}
