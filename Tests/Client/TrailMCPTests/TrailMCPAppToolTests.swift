import Foundation
import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP app tool")
struct TrailMCPAppToolTests {
    @Test("each application operation dispatches once and matches both schemas", arguments: AppCase.allCases)
    fileprivate func dispatchesEachOperation(_ operation: AppCase) async throws {
        let client = makeAppClient()
        let definition = try appDefinition(client: client)
        let arguments = operation.arguments
        #expect(TrailMCPSchemaConformance.violations(of: .object(arguments), against: definition.tool.inputSchema) == [])

        let result = try await definition.handler(arguments)

        #expect(result.isError == false)
        let output = try #require(result.structuredContent)
        #expect(output == (try operation.expectedOutput()))
        let schema = try #require(definition.tool.outputSchema)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [])
        #expect(await client.invocations == [operation.invocation])
    }

    @Test("MCP clients in one process bind independently")
    func sessionDefaults() throws {
        let first = TrailClient(clientKind: .mcp)
        let second = TrailClient(clientKind: .mcp)
        let original = try first.deviceSelector(explicitDeviceID: nil, environmentDeviceID: nil)
        #expect(original == "@session:\(first.clientInstanceID):@started")
        #expect(try second.deviceSelector(explicitDeviceID: nil, environmentDeviceID: nil) != original)
        #expect(try first.deviceSelector(explicitDeviceID: "B", environmentDeviceID: nil) == "B")
        #expect(try first.deviceSelector(explicitDeviceID: nil, environmentDeviceID: nil) == original)
    }

    @Test("the brief receipt is operation, app and completed; no metadata, ids or counters")
    func briefReceiptContent() async throws {
        let definition = try appDefinition(client: makeAppClient())

        let launch = try await definition.handler(["operation": "launch", "applicationId": "com.example.Sample"])
        #expect(
            launch.structuredContent
                == ["operation": "launch", "app": "com.example.Sample", "completed": true])

        let front = try await definition.handler(["operation": "context"])
        // The split screen lists the focused application first.
        #expect(
            front.structuredContent
                == [
                    "deviceId": .string(appCanonicalDeviceID), "selectedApplicationId": .string(appApplicationID),
                    "app": "com.example.Other", "surface": "application",
                    "visible": ["com.example.Other", "com.example.Sample"],
                ])

        let list = try await definition.handler(["operation": "list"])
        let wire = String(decoding: try JSONEncoder().encode(try #require(list.structuredContent)), as: UTF8.self)
        for forbidden in ["metadata", "bundlePath", "/tmp/Sample.app", "correlation"] {
            #expect(!wire.contains(forbidden), "\(forbidden) in \(wire)")
        }

        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await definition.handler(["operation": "launch", "detail": "full"])
        }
        // detail is gone from every operation.
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await definition.handler([
                "operation": "reset", "applicationId": "com.example.Sample", "detail": "full",
            ])
        }
    }

    @Test("erase operations keep answering the whole receipt")
    func eraseStaysFull() async throws {
        let definition = try appDefinition(client: makeAppClient())

        for operation in ["uninstall", "reset"] {
            let result = try await definition.handler([
                "operation": .string(operation), "applicationId": .string(appApplicationID),
            ])
            let expected = operation == "reset" ? ApplicationOperation.reset : .uninstall
            #expect(result.structuredContent == (try Value(appReceipt(expected))))
        }
    }

    @Test("omitted applicationId and launch options act on the selected application")
    func selectedApplicationDefaults() async throws {
        let client = makeAppClient()
        let definition = try appDefinition(client: client)

        _ = try await definition.handler(["operation": "launch"])
        _ = try await definition.handler(["operation": "terminate"])

        #expect(
            await client.invocations == [
                .launchApplication(
                    deviceID: environmentDeviceID,
                    applicationID: nil,
                    options: ApplicationLaunchOptions()
                ),
                .terminateApplication(deviceID: environmentDeviceID, applicationID: nil),
            ])
    }

    @Test("install with launch installs, then launches the installed application, and returns the brief of the launch")
    func installWithLaunch() async throws {
        let client = makeAppClient()
        let definition = try appDefinition(client: client)

        let result = try await definition.handler([
            "operation": "install", "deviceId": .string(appDeviceSelector),
            "path": "/tmp/Sample.app", "launch": true,
        ])

        #expect(result.isError == false)
        #expect(await client.invocations == [
            .installApplication(deviceID: appDeviceSelector, bundleURL: URL(fileURLWithPath: "/tmp/Sample.app")),
            .launchApplication(
                deviceID: appDeviceSelector,
                applicationID: appApplicationID,
                options: ApplicationLaunchOptions()
            ),
        ])
        let output = try #require(result.structuredContent)
        // The brief is the launch: it came back, so the install completed too.
        #expect(output == (try Value(ApplicationBrief(appReceipt(.launch)))))
        let schema = try #require(definition.tool.outputSchema)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [])
    }

    @Test("launch is only accepted on install")
    func launchFlagOnlyOnInstall() async throws {
        let client = makeAppClient()
        let definition = try appDefinition(client: client)

        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await definition.handler([
                "operation": "terminate", "deviceId": .string(appDeviceSelector), "launch": true,
            ])
        }
        #expect(await client.invocations.isEmpty)
    }

    @Test("rejects invalid application shapes before dispatch", arguments: InvalidAppCase.allCases)
    fileprivate func rejectsInvalidShapes(_ invalid: InvalidAppCase) async throws {
        let client = makeAppClient()
        let definition = try appDefinition(client: client)

        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await definition.handler(invalid.arguments)
        }
        #expect(await client.invocations.isEmpty)
    }

    @Test("advertises closed variants and conservative annotations")
    func schemaAndAnnotations() throws {
        let definition = try appSourceDefinition(client: makeAppClient())
        let input = try #require(definition.tool.inputSchema.objectValue)
        let branches = try #require(input["oneOf"]?.arrayValue)
        let output = try #require(definition.tool.outputSchema?.objectValue)
        let outputBranches = try #require(output["anyOf"]?.arrayValue)

        #expect(input["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(branches.count == 14)
        #expect(branches.allSatisfy { $0.objectValue?["additionalProperties"] == false })
        #expect(output["$schema"] == .string(TrailMCPSchema.dialect))
        // The briefs and the erase receipt, the icon and the export (no detail).
        #expect(outputBranches.count == 7)
        #expect(outputBranches.allSatisfy { $0.objectValue?["additionalProperties"] == false })
    }

    @Test("the brief info drops metadata and empty lists, and conforms to the schema")
    func infoBriefConformsToSchema() throws {
        let definition = try appDefinition(client: makeAppClient())
        let schema = try #require(definition.tool.outputSchema)
        let details = ApplicationDetails(
            application: InstalledApplication(applicationID: appApplicationID, name: "Sample", isSystem: false),
            installedAt: Date(timeIntervalSince1970: 1_700_000_000), updatedAt: nil, minimumOSVersion: "17.0",
            buildType: .debug, urlSchemes: [], linkDomains: [], bundleSizeBytes: nil,
            dataSizeBytes: nil, dataContainerPath: nil, metadata: appMetadata
        )

        let brief = try #require(
            try TrailMCPResult.isoDated(ApplicationInfoBrief(details)).objectValue
        )

        #expect(brief["metadata"] == nil)
        #expect(brief["urlSchemes"] == nil)
        #expect(brief["installedAt"]?.stringValue != nil)
        #expect(TrailMCPSchemaConformance.violations(of: .object(brief), against: schema) == [])
    }

    @Test("info output with dataAccess and distribution conforms to the closed schema")
    func detailsWithDataAccessConformsToSchema() throws {
        let definition = try appDefinition(client: makeAppClient())
        let schema = try #require(definition.tool.outputSchema)
        let details = ApplicationDetails(
            application: InstalledApplication(applicationID: appApplicationID, name: "Sample", isSystem: false),
            installedAt: nil,
            updatedAt: nil,
            minimumOSVersion: nil,
            buildType: .debug,
            urlSchemes: [],
            linkDomains: [],
            bundleSizeBytes: nil,
            dataSizeBytes: nil,
            dataContainerPath: nil,
            dataAccess: .documents,
            distribution: .adHoc,
            metadata: appMetadata
        )
        let output = try TrailMCPResult.isoDated(ApplicationInfoBrief(details))

        #expect(output.objectValue?["dataAccess"] == .string("documents"))
        #expect(output.objectValue?["distribution"] == .string("adHoc"))
        #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [])
    }
}

private enum AppCase: CaseIterable, Sendable {
    case list
    case context
    case select
    case install
    case uninstall
    case launch
    case relaunch
    case activate
    case terminate
    case reset
    case openURL
    case icon

    var arguments: [String: Value] {
        var arguments: [String: Value] = [
            "operation": .string(operation),
            "deviceId": .string(appDeviceSelector),
        ]
        switch self {
        case .select, .uninstall, .activate, .terminate, .reset, .icon:
            arguments["applicationId"] = .string(appApplicationID)
        case .install:
            arguments["path"] = "/tmp/Sample.app"
        case .launch:
            arguments["applicationId"] = .string(appApplicationID)
        case .relaunch:
            arguments["applicationId"] = .string(appApplicationID)
            arguments["relaunch"] = true
            arguments["arguments"] = ["-UITests", "1"]
        case .openURL:
            arguments["url"] = "sample://checkout"
        case .list, .context:
            break
        }
        return arguments
    }

    var invocation: FakeTrailMCPClient.Invocation {
        switch self {
        case .list:
            .listApplications(deviceID: appDeviceSelector)
        case .context:
            .applicationContext(deviceID: appDeviceSelector)
        case .select:
            .selectApplication(deviceID: appDeviceSelector, applicationID: appApplicationID)
        case .install:
            .installApplication(
                deviceID: appDeviceSelector,
                bundleURL: URL(fileURLWithPath: "/tmp/Sample.app")
            )
        case .uninstall:
            .uninstallApplication(deviceID: appDeviceSelector, applicationID: appApplicationID)
        case .launch:
            .launchApplication(
                deviceID: appDeviceSelector,
                applicationID: appApplicationID,
                options: ApplicationLaunchOptions()
            )
        case .relaunch:
            .launchApplication(
                deviceID: appDeviceSelector,
                applicationID: appApplicationID,
                options: ApplicationLaunchOptions(relaunch: true, arguments: ["-UITests", "1"])
            )
        case .activate:
            .activateApplication(deviceID: appDeviceSelector, applicationID: appApplicationID)
        case .terminate:
            .terminateApplication(deviceID: appDeviceSelector, applicationID: appApplicationID)
        case .reset:
            .resetApplication(deviceID: appDeviceSelector, applicationID: appApplicationID)
        case .openURL:
            .openURL(deviceID: appDeviceSelector, url: URL(string: "sample://checkout")!)
        case .icon:
            .applicationIconImage(deviceID: appDeviceSelector, applicationID: appApplicationID)
        }
    }

    func expectedOutput() throws -> Value {
        switch self {
        case .list: try Value(ApplicationListBrief(appList))
        case .context: try Value(ApplicationFrontBrief(appContext))
        case .icon: try Value(ApplicationIconSummary(appIcon.descriptor))
        case .uninstall, .reset: try Value(appReceipt(receiptOperation))
        default: try Value(ApplicationBrief(appReceipt(receiptOperation)))
        }
    }

    private var receiptOperation: ApplicationOperation {
        switch self {
        case .select: .select
        case .install: .install
        case .uninstall: .uninstall
        case .launch, .relaunch: .launch
        case .activate: .activate
        case .terminate: .terminate
        case .reset: .reset
        case .openURL: .openURL
        case .list, .context, .icon: .select
        }
    }

    private var operation: String {
        switch self {
        case .list: "list"
        case .context: "context"
        case .select: "select"
        case .install: "install"
        case .uninstall: "uninstall"
        case .launch, .relaunch: "launch"
        case .activate: "activate"
        case .terminate: "terminate"
        case .reset: "reset"
        case .openURL: "open_url"
        case .icon: "icon"
        }
    }
}

private enum InvalidAppCase: CaseIterable, Sendable {
    case missingOperation
    case unknownOperation
    case extraField
    case crossVariantField
    case selectWithoutApplication
    case uninstallWithoutApplication
    case installWithoutPath
    case installRelativePath
    case openURLWithoutURL
    case openURLWithoutScheme
    case wrongArgumentsType

    var arguments: [String: Value] {
        switch self {
        case .missingOperation: [:]
        case .unknownOperation: ["operation": "kill"]
        case .extraField: ["operation": "list", "endpoint": "must-not-pass"]
        case .crossVariantField: ["operation": "context", "applicationId": "com.example.Sample"]
        case .selectWithoutApplication: ["operation": "select"]
        case .uninstallWithoutApplication: ["operation": "uninstall"]
        case .installWithoutPath: ["operation": "install"]
        case .installRelativePath: ["operation": "install", "path": "build/Sample.app"]
        case .openURLWithoutURL: ["operation": "open_url"]
        case .openURLWithoutScheme: ["operation": "open_url", "url": "checkout"]
        case .wrongArgumentsType: ["operation": "launch", "arguments": "-UITests"]
        }
    }
}

private func appDefinition(client: FakeTrailMCPClient) throws -> TrailMCPToolDefinition {
    try #require(
        AppTool.definitions(client: client, environmentDeviceID: environmentDeviceID).routed
    )
}

/// The one tool the published app tools are split from: its schema is their shared contract.
private func appSourceDefinition(client: FakeTrailMCPClient) throws -> TrailMCPToolDefinition {
    try #require(
        AppTool.unsplitDefinitions(client: client, environmentDeviceID: environmentDeviceID).first
    )
}

private func makeAppClient() -> FakeTrailMCPClient {
    var handlers = FakeTrailMCPClient.Handlers()
    handlers.listApplications = { _ in appList }
    handlers.applicationContext = { _ in appContext }
    handlers.applicationOperation = { _, operation in appReceipt(operation) }
    handlers.applicationIconImage = { _, _ in appIcon }
    return FakeTrailMCPClient(handlers: handlers)
}

private let environmentDeviceID = "ios-simulator:environment"
private let appDeviceSelector = "7639d677"
private let appCanonicalDeviceID = "ios-simulator:7639d677-0000-4000-8000-000000000001"
private let appApplicationID = "com.example.Sample"
private let appMetadata = ResponseMetadata(protocolVersion: .current, correlationID: "app-correlation")

private let appList = ApplicationList(
    applications: [
        InstalledApplication(
            applicationID: appApplicationID,
            name: "Sample",
            isSystem: false,
            bundlePath: "/tmp/Sample.app"
        ),
        InstalledApplication(applicationID: "com.apple.Preferences", name: "Settings", isSystem: true),
    ],
    selectedApplicationID: appApplicationID,
    metadata: appMetadata
)

private let appContext = ApplicationContextSnapshot(
    deviceID: appCanonicalDeviceID,
    sessionID: "session-app",
    sessionGeneration: 2,
    surface: .application,
    surfaceApplicationID: "com.example.Other",
    visibleApplicationIDs: ["com.example.Other", appApplicationID],
    selectedApplicationID: appApplicationID,
    applicationPresence: ApplicationPresenceSnapshot(
        targetApplicationID: appApplicationID,
        targetApplicationInstanceID: "instance-1",
        presence: .visible,
        observedSurface: .application,
        observedApplicationID: "com.example.Other",
        origin: .observed,
        hint: ApplicationPresenceHint(
            applicationID: appApplicationID,
            instanceID: "instance-1",
            revision: ApplicationContextRevision(generation: 2, sequence: 5),
            observedAtMonotonicNanoseconds: 90
        ),
        revision: ApplicationContextRevision(generation: 2, sequence: 6),
        observedAtMonotonicNanoseconds: 100,
        relaunched: false
    ),
    observationGeneration: 2,
    observationSequence: 6,
    observedAtMonotonicNanoseconds: 100,
    health: .healthy,
    lastFailureCode: .timeout,
    metrics: ApplicationContextMetrics(
        eventCount: 4,
        pullCount: 1,
        recoveryCount: 0,
        ignoredObservationCount: 2
    ),
    metadata: appMetadata
)

private func appReceipt(_ operation: ApplicationOperation) -> ApplicationOperationReceipt {
    ApplicationOperationReceipt(
        operation: operation,
        deviceID: appCanonicalDeviceID,
        applicationID: appApplicationID,
        selectedApplicationID: appApplicationID,
        sessionID: "session-app",
        generation: 2,
        sequence: 7,
        metadata: appMetadata
    )
}

private let appIcon = ApplicationIconResult(
    descriptor: ApplicationIconDescriptor(
        applicationID: appApplicationID,
        availability: .available,
        mediaType: "image/png",
        byteCount: 4,
        sha256: String(repeating: "a", count: 64),
        revision: String(repeating: "a", count: 64)
    ),
    data: Data([0x89, 0x50, 0x4E, 0x47]),
    metadata: appMetadata
)
