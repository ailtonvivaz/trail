import Foundation
import MCP
import TrailClient

enum AppTool {
    fileprivate enum Operation: String, Decodable, Sendable, CaseIterable {
        case list
        case context
        case select
        case install
        case uninstall
        case launch
        case activate
        case terminate
        case reset
        case clearData = "clear_data"
        case openURL = "open_url"
        case icon
        case info
        case export
    }

    private struct Arguments: Decodable, Sendable {
        let operation: Operation
        let deviceID: String?
        let applicationID: String?
        let path: String?
        let relaunch: Bool?
        let launch: Bool?
        let arguments: [String]?
        let url: String?
        let includeDataSize: Bool?
        let destination: String?

        private enum CodingKeys: String, CodingKey {
            case operation
            case deviceID = "deviceId"
            case applicationID = "applicationId"
            case path
            case relaunch
            case launch
            case arguments
            case url
            case includeDataSize
            case destination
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
                    name: "list_apps",
                    title: "List applications",
                    description: "Lists the applications installed on a Trail device and which one is selected. Read one application with get_app; change them with launch_app, terminate_app, install_app, open_url and select_app.",
                    operations: ["list"],
                    outputSchema: AppSchemas.listOutput
                ),
                .readOnly(
                    name: "get_app",
                    title: "Get an application",
                    description: "Reads one application: context (the focused application, every application on screen, and the selected application's presence; the default view of the front), icon (its icon) or info (its details; includeDataSize also measures its data). icon and info need applicationId; info uses the selected application when it is omitted.",
                    operations: ["context", "icon", "info"],
                    outputSchema: AppSchemas.getOutput
                ),
                .mutating(
                    name: "launch_app",
                    title: "Launch or activate an application",
                    description: "Launches an application (relaunch restarts it) or brings a running one to the front (operation activate). Both act on the selected application when applicationId is omitted.",
                    operations: ["launch", "activate"],
                    destructive: false,
                    idempotent: false,
                    outputSchema: AppSchemas.manageOutput
                ),
                .mutating(
                    name: "terminate_app",
                    title: "Terminate an application",
                    description: "Quits an application; it acts on the selected application when applicationId is omitted. To also clear its data use erase_app.",
                    operations: ["terminate"],
                    destructive: false,
                    idempotent: true,
                    outputSchema: AppSchemas.manageOutput
                ),
                .mutating(
                    name: "install_app",
                    title: "Install an application",
                    description: "Installs a local .app, .ipa or .apk on the device (launch: true also launches it). Remove one with erase_app.",
                    operations: ["install"],
                    destructive: false,
                    idempotent: false,
                    outputSchema: AppSchemas.manageOutput
                ),
                .mutating(
                    name: "open_url",
                    title: "Open a URL",
                    description: "Opens an absolute URL (deep link or web address) on the device.",
                    operations: ["open_url"],
                    destructive: false,
                    idempotent: false,
                    outputSchema: AppSchemas.manageOutput
                ),
                .mutating(
                    name: "select_app",
                    title: "Select an application",
                    description: "Selects the application that launch_app, terminate_app and the other tools act on when applicationId is omitted.",
                    operations: ["select"],
                    destructive: false,
                    idempotent: true,
                    outputSchema: AppSchemas.manageOutput
                ),
                .mutating(
                    name: "erase_app",
                    title: "Erase an application",
                    description: "Erases an application's state on the device: uninstall removes it with its data; reset clears its data and opens it again; clear_data quits it and clears its data, leaving it installed and closed (reset and clear_data act on the selected application when applicationId is omitted). What is erased does not come back: do it only when the user asked for it or for a clean application.",
                    operations: ["uninstall", "reset", "clear_data"],
                    destructive: true,
                    idempotent: true,
                    outputSchema: AppSchemas.receiptOnlyOutput
                ),
                .mutating(
                    name: "export_app",
                    title: "Export an application",
                    description: "Copies an installed application to a folder on this Mac: the .app on iOS, the base and split APKs on Android. Never overwrites a file; system applications cannot be exported.",
                    operations: ["export"],
                    destructive: false,
                    idempotent: false,
                    outputSchema: AppSchemas.exportOnlyOutput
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
                    name: "launch_app",
                    title: "Manage applications",
                    description:
                        "Lists installed applications, reads what is on screen (the focused application, every application on screen, and the selected application's presence) or an application's icon, and selects, installs, uninstalls, launches, relaunches, activates, terminates, or resets an application, or opens a URL on the device. launch, activate, terminate, and reset act on the selected application when applicationId is omitted.",
                    inputSchema: AppSchemas.input,
                    annotations: nil,
                    outputSchema: AppSchemas.output
                ),
                handler: { arguments in
                    let decoded = try decode(arguments)
                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )
                    return try await perform(
                        decoded,
                        deviceID: deviceID,
                        client: client
                    )
                }
            )
        ]
    }

    private static func perform(
        _ decoded: Arguments,
        deviceID: String,
        client: any TrailMCPClient
    ) async throws -> CallTool.Result {
        switch decoded.operation {
        case .list:
            let output = try await client.listApplications(deviceID: deviceID)
            let selected = output.selectedApplicationID.map { "; selected \($0)" } ?? ""
            let text = "Listed \(output.applications.count) applications\(selected)."
            return try TrailMCPResult.success(text: text, output: ApplicationListBrief(output))
        case .context:
            let output = try await client.applicationContext(deviceID: deviceID)
            return try TrailMCPResult.success(
                text: contextText(output),
                output: ApplicationFrontBrief(output)
            )
        case .select:
            return try receipt(
                await client.selectApplication(
                    deviceID: deviceID,
                    applicationID: try required(decoded.applicationID, "applicationId", decoded)
                ),
            )
        case .install:
            let bundleURL = try artifactURL(decoded.path)
            guard decoded.launch == true else {
                return try receipt(
                    await client.installApplication(deviceID: deviceID, bundleURL: bundleURL),
                    )
            }
            let result = try await ApplicationInstallLaunch.perform(
                install: { try await client.installApplication(deviceID: deviceID, bundleURL: bundleURL) },
                launch: { applicationID in
                    try await client.launchApplication(
                        deviceID: deviceID,
                        applicationID: applicationID,
                        options: ApplicationLaunchOptions()
                    )
                }
            )
            let target = result.launch.applicationID.map { " for \($0)" } ?? ""
            let text = "Application install and launch completed\(target)."
            // The install has no brief of its own: a launch that came back means it completed,
            // and the launch names the application.
            return try TrailMCPResult.success(text: text, output: ApplicationBrief(result.launch))
        case .uninstall:
            return try receipt(
                await client.uninstallApplication(
                    deviceID: deviceID,
                    applicationID: try required(decoded.applicationID, "applicationId", decoded)
                ),
                brief: false  // erase_app answers the whole receipt
            )
        case .launch:
            return try receipt(
                await client.launchApplication(
                    deviceID: deviceID,
                    applicationID: decoded.applicationID,
                    options: ApplicationLaunchOptions(
                        relaunch: decoded.relaunch ?? false,
                        arguments: decoded.arguments ?? []
                    )
                ),
            )
        case .activate:
            return try receipt(
                await client.activateApplication(
                    deviceID: deviceID,
                    applicationID: decoded.applicationID
                ),
            )
        case .terminate:
            return try receipt(
                await client.terminateApplication(
                    deviceID: deviceID,
                    applicationID: decoded.applicationID
                ),
            )
        case .reset:
            return try receipt(
                await client.resetApplication(
                    deviceID: deviceID,
                    applicationID: decoded.applicationID
                ),
                brief: false
            )
        case .clearData:
            return try receipt(
                await client.clearApplicationData(
                    deviceID: deviceID,
                    applicationID: decoded.applicationID
                ),
                brief: false
            )
        case .info:
            let output = try await client.applicationDetails(
                deviceID: deviceID,
                applicationID: decoded.applicationID,
                includeDataSize: decoded.includeDataSize ?? false
            )
            let text = "Details of \(output.application.applicationID)."
            return try TrailMCPResult.success(
                text: text,
                output: try TrailMCPResult.isoDated(ApplicationInfoBrief(output))
            )
        case .export:
            let applicationID = try required(decoded.applicationID, "applicationId", decoded)
            guard let destination = decoded.destination, destination.hasPrefix("/") else {
                throw TrailMCPArgumentError(message: "Application export requires an absolute destination folder.")
            }
            let output = try await client.exportApplication(
                deviceID: deviceID,
                applicationID: applicationID,
                destination: URL(fileURLWithPath: destination, isDirectory: true).standardizedFileURL
            )
            return try TrailMCPResult.success(
                text: "Exported \(applicationID) to \(output.files.joined(separator: ", ")).",
                output: output
            )
        case .openURL:
            return try receipt(
                await client.openURL(deviceID: deviceID, url: try absoluteURL(decoded.url)),
            )
        case .icon:
            let applicationID = try required(decoded.applicationID, "applicationId", decoded)
            let result = try await client.applicationIconImage(
                deviceID: deviceID,
                applicationID: applicationID
            )
            let summary = ApplicationIconSummary(result.descriptor)
            guard let data = result.data, let mediaType = summary.mediaType else {
                let reason = summary.unavailableReason?.rawValue ?? "unknown"
                return try TrailMCPResult.success(
                    text: "\(applicationID) has no icon: \(reason).",
                    output: summary
                )
            }
            return try TrailMCPResult.image(
                text: "Icon of \(applicationID).",
                data: data,
                mimeType: mediaType,
                output: summary
            )
        }
    }

    private static func receipt(
        _ output: ApplicationOperationReceipt,
        brief: Bool = true
    ) throws -> CallTool.Result {
        let target = output.applicationID.map { " for \($0)" } ?? ""
        let text = "Application \(output.operation.rawValue) completed\(target)."
        guard brief else { return try TrailMCPResult.success(text: text, output: output) }
        return try TrailMCPResult.success(text: text, output: ApplicationBrief(output))
    }

    private static func contextText(_ context: ApplicationContextSnapshot) -> String {
        var parts: [String] =
            switch context.surface {
            case .application: ["Focused: \(context.surfaceApplicationID ?? "unknown application")"]
            case .home: ["Focused: Home Screen"]
            case .systemUI: ["Focused: system UI"]
            case .unknown: ["Focused: unknown"]
            }
        if let visible = context.visibleApplicationIDs, !visible.isEmpty {
            parts.append("on screen: \(visible.joined(separator: ", "))")
        }
        if let selected = context.selectedApplicationID {
            let presence = context.applicationPresence?.presence.rawValue ?? "unknown"
            parts.append("selected: \(selected) (\(presence))")
        }
        return parts.joined(separator: "; ") + "."
    }

    private static func required(
        _ value: String?,
        _ field: String,
        _ decoded: Arguments
    ) throws -> String {
        guard let value else {
            throw TrailMCPArgumentError(
                message: "Application \(decoded.operation.rawValue) requires \(field)."
            )
        }
        return value
    }

    /// The MCP server's working directory is not the agent's, so only an absolute path names
    /// the artifact the agent meant.
    private static func artifactURL(_ path: String?) throws -> URL {
        guard let path else {
            throw TrailMCPArgumentError(message: "Application install requires path.")
        }
        guard path.hasPrefix("/") else {
            throw TrailMCPArgumentError(message: "Application install path must be absolute.")
        }
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    private static func absoluteURL(_ value: String?) throws -> URL {
        guard let value else {
            throw TrailMCPArgumentError(message: "Application open_url requires url.")
        }
        guard let url = URL(string: value), url.scheme?.isEmpty == false else {
            throw TrailMCPArgumentError(
                message: "Application open_url url must be absolute and include a scheme."
            )
        }
        return url
    }

    private static func decode(_ arguments: [String: Value]) throws -> Arguments {
        let operation = try operation(in: arguments)
        let allowedKeys: Set<String> =
            switch operation {
            case .list, .context:
                ["operation", "deviceId"]
            case .select, .activate, .terminate:
                ["operation", "deviceId", "applicationId"]
            case .uninstall, .reset, .clearData, .icon:
                ["operation", "deviceId", "applicationId"]
            case .info:
                ["operation", "deviceId", "applicationId", "includeDataSize"]
            case .export:
                ["operation", "deviceId", "applicationId", "destination"]
            case .install:
                ["operation", "deviceId", "path", "launch"]
            case .launch:
                ["operation", "deviceId", "applicationId", "relaunch", "arguments"]
            case .openURL:
                ["operation", "deviceId", "url"]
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
            let names = Operation.allCases.map(\.rawValue).joined(separator: ", ")
            throw TrailMCPArgumentError(message: "Application operation must be one of: \(names).")
        }
        return operation
    }
}

private enum AppSchemas {
    static let input = TrailMCPSchema.rootOneOf([
        operationInput(.list),
        operationInput(.context),
        operationInput(
            .select, properties: ["applicationId": applicationID], required: ["applicationId"]),
        operationInput(
            .install,
            properties: [
                "path": TrailMCPSchema.string(
                    description:
                        "Absolute path to a local application artifact: .app or .ipa for iOS, .apk for Android."
                ),
                "launch": TrailMCPSchema.boolean(
                    description: "Launch the installed application right after installing it."
                ),
            ],
            required: ["path"],
        ),
        operationInput(.uninstall, properties: ["applicationId": applicationID], required: ["applicationId"]),
        operationInput(
            .launch,
            properties: [
                "applicationId": optionalApplicationID,
                "relaunch": TrailMCPSchema.boolean(),
                "arguments": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            ],
        ),
        operationInput(.activate, properties: ["applicationId": optionalApplicationID]),
        operationInput(.terminate, properties: ["applicationId": optionalApplicationID]),
        operationInput(.reset, properties: ["applicationId": optionalApplicationID]),
        operationInput(.clearData, properties: ["applicationId": optionalApplicationID]),
        operationInput(
            .openURL,
            properties: [
                "url": TrailMCPSchema.string(description: "Absolute URL, including its scheme.")
            ],
            required: ["url"],
        ),
        operationInput(.icon, properties: ["applicationId": applicationID], required: ["applicationId"]),
        operationInput(
            .info,
            properties: [
                "applicationId": optionalApplicationID,
                "includeDataSize": TrailMCPSchema.boolean(
                    description: "Also measure the data."
                ),
            ],
        ),
        operationInput(
            .export,
            properties: [
                "applicationId": applicationID,
                "destination": TrailMCPSchema.string(
                    description: "Absolute folder on this Mac."
                ),
            ],
            required: ["applicationId", "destination"]
        ),
    ])

    static let output = TrailMCPSchema.rootAnyOf([
        listBrief, frontBrief, receiptBrief, receiptOutput, iconOutput, detailsBrief, exportOutput,
    ])

    /// What `list` returns.
    static let listOutput = TrailMCPSchema.asRoot(listBrief)

    /// What `context`, `icon` and `info` return: the brief of each.
    static let getOutput = TrailMCPSchema.rootAnyOf([frontBrief, iconOutput, detailsBrief])

    /// What the lifecycle tools return: the brief receipt (`install` with `launch: true` answers the
    /// brief of its launch).
    static let manageOutput = TrailMCPSchema.asRoot(receiptBrief)

    /// What `export_app` returns: the files written.
    static var exportOnlyOutput: Value {
        guard case .object(var fields) = exportOutput else { return exportOutput }
        fields["$schema"] = .string(TrailMCPSchema.dialect)
        return .object(fields)
    }

    /// What `erase_app` returns: one receipt.
    static var receiptOnlyOutput: Value {
        guard case .object(var fields) = receiptOutput else { return receiptOutput }
        fields["$schema"] = .string(TrailMCPSchema.dialect)
        return .object(fields)
    }

    private static let applicationID = TrailMCPSchema.string(
        description: "Application identifier (bundle ID on iOS, package name on Android)."
    )

    private static let optionalApplicationID = TrailMCPSchema.string(
        description: "Application identifier. Uses the selected application when omitted."
    )

    private static let listBrief = TrailMCPSchema.object(
        properties: [
            "applications": TrailMCPSchema.array(
                items: TrailMCPSchema.object(
                    properties: [
                        "applicationID": TrailMCPSchema.string(),
                        "name": TrailMCPSchema.string(),
                        "isSystem": TrailMCPSchema.boolean(),
                        "version": TrailMCPSchema.string(),
                        "build": TrailMCPSchema.string(),
                    ],
                    required: ["applicationID", "name", "isSystem"]
                )
            ),
            "selectedApplicationId": TrailMCPSchema.string(),
        ],
        required: ["applications"]
    )

    private static let frontBrief = TrailMCPSchema.object(
        properties: [
            "app": TrailMCPSchema.string(),
            "deviceId": TrailMCPSchema.string(),
            "selectedApplicationId": TrailMCPSchema.string(),
            "surface": surface,
            "visible": TrailMCPSchema.array(items: TrailMCPSchema.string()),
        ],
        required: ["surface"]
    )

    private static let receiptBrief = TrailMCPSchema.object(
        properties: [
            "operation": receiptOperation,
            "app": TrailMCPSchema.string(),
            "completed": TrailMCPSchema.boolean(),
        ],
        required: ["operation", "completed"]
    )

    private static let receiptOperation = TrailMCPSchema.string(
        enum: AppTool.Operation.allCases.map(\.rawValue)
            .filter { !["list", "context", "icon", "info", "export"].contains($0) }
    )

    private static let installedApplication = TrailMCPSchema.object(
        properties: [
            "applicationID": TrailMCPSchema.string(),
            "name": TrailMCPSchema.string(),
            "isSystem": TrailMCPSchema.boolean(),
            "bundlePath": TrailMCPSchema.string(),
            "version": TrailMCPSchema.string(),
            "build": TrailMCPSchema.string(),
        ],
        required: ["applicationID", "name", "isSystem"]
    )

    /// `urlSchemes` and `linkDomains` only when not empty.
    private static let detailsBrief = TrailMCPSchema.object(
        properties: detailsProperties,
        required: ["application"]
    )

    private static let detailsProperties: [String: Value] = [
            "application": installedApplication,
            "installedAt": TrailMCPSchema.string(),
            "updatedAt": TrailMCPSchema.string(),
            "minimumOSVersion": TrailMCPSchema.string(),
            "targetSDKVersion": TrailMCPSchema.string(),
            "compileSDKVersion": TrailMCPSchema.string(),
            "xcodeVersion": TrailMCPSchema.string(),
            "xcodeBuild": TrailMCPSchema.string(),
            "buildType": TrailMCPSchema.string(enum: ApplicationBuildType.allCases.map(\.rawValue)),
            "urlSchemes": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "linkDomains": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "bundleSizeBytes": TrailMCPSchema.integer(minimum: 0),
            "dataSizeBytes": TrailMCPSchema.integer(minimum: 0),
            "dataContainerPath": TrailMCPSchema.string(),
            "dataAccess": TrailMCPSchema.string(enum: ApplicationDataAccess.allCases.map(\.rawValue)),
            "distribution": TrailMCPSchema.string(enum: ApplicationDistribution.allCases.map(\.rawValue)),
    ]

    private static let exportOutput = TrailMCPSchema.object(
        properties: [
            "applicationID": TrailMCPSchema.string(),
            "files": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "metadata": TrailMCPCommonSchemas.responseMetadata,
        ],
        required: ["applicationID", "files", "metadata"]
    )

    private static let receiptOutput = TrailMCPSchema.object(
        properties: [
            "operation": receiptOperation,
            "deviceID": TrailMCPSchema.string(),
            "applicationID": TrailMCPSchema.string(),
            "selectedApplicationID": TrailMCPSchema.string(),
            "sessionID": TrailMCPSchema.string(),
            "generation": TrailMCPSchema.integer(minimum: 0),
            "sequence": TrailMCPSchema.integer(minimum: 0),
            "metadata": TrailMCPCommonSchemas.responseMetadata,
        ],
        required: ["operation", "deviceID", "sessionID", "generation", "sequence", "metadata"]
    )

    private static let iconOutput = TrailMCPSchema.object(
        properties: [
            "applicationId": TrailMCPSchema.string(),
            "available": TrailMCPSchema.boolean(),
            "unavailableReason": TrailMCPSchema.string(
                enum: ApplicationIconUnavailableReason.allCases.map(\.rawValue)
            ),
            "mediaType": TrailMCPSchema.string(),
            "byteCount": TrailMCPSchema.integer(minimum: 0),
            "sha256": TrailMCPSchema.string(),
            "revision": TrailMCPSchema.string(),
        ],
        required: ["applicationId", "available", "byteCount"]
    )

    private static let surface = TrailMCPSchema.string(
        enum: ApplicationContextSurface.allCases.map(\.rawValue)
    )

    private static func operationInput(
        _ operation: AppTool.Operation,
        properties: [String: Value] = [:],
        required: [String] = []
    ) -> Value {
        let fields = ["operation": TrailMCPSchema.constantString(operation.rawValue)]
            .merging(properties) { _, replacement in replacement }
        return TrailMCPSchema.object(
            properties: TrailMCPToolSupport.inputProperties(fields),
            required: ["operation"] + required
        )
    }
}
