import Foundation

/// The brief form of an application operation (open, activate, terminate, install, URL…): `{"operation":"launch","app":"com.x","completed":true}`. A receipt
/// that came back means the operation completed. Not in it: device, session, generation,
/// sequence and `metadata`.
public struct ApplicationBrief: Codable, Hashable, Sendable {
    public let operation: ApplicationOperation
    public let app: String?
    public let completed: Bool

    public init(operation: ApplicationOperation, app: String? = nil, completed: Bool = true) {
        self.operation = operation
        self.app = app
        self.completed = completed
    }

    public init(_ receipt: ApplicationOperationReceipt) {
        self.init(
            operation: receipt.operation,
            app: receipt.applicationID ?? receipt.selectedApplicationID
        )
    }
}

/// The focused surface and the client's selection on this device. A split screen lists
/// the focused application first.
public struct ApplicationFrontBrief: Codable, Hashable, Sendable {
    public let app: String?
    public let surface: ApplicationContextSurface
    public let visible: [String]?

    public let deviceID: String?
    public let selectedApplicationID: String?

    private enum CodingKeys: String, CodingKey {
        case app, surface, visible
        case deviceID = "deviceId"
        case selectedApplicationID = "selectedApplicationId"
    }

    public init(
        app: String? = nil, surface: ApplicationContextSurface, visible: [String]? = nil,
        deviceID: String? = nil, selectedApplicationID: String? = nil
    ) {
        self.deviceID = deviceID
        self.selectedApplicationID = selectedApplicationID
        self.app = app
        self.surface = surface
        self.visible = visible
    }

    public init(_ context: ApplicationContextSnapshot) {
        self.init(
            app: context.surfaceApplicationID,
            surface: context.surface,
            visible: context.visibleApplicationIDs.flatMap { $0.count > 1 ? $0 : nil },
            deviceID: context.deviceID,
            selectedApplicationID: context.selectedApplicationID
        )
    }
}

/// One installed application in the list: what an agent picks an `applicationId` by. Not in it:
/// `bundlePath`, a path on the host the agent never uses.
public struct ApplicationEntryBrief: Codable, Hashable, Sendable {
    public let applicationID: String
    public let name: String
    public let isSystem: Bool
    public let version: String?
    public let build: String?

    public init(_ application: InstalledApplication) {
        applicationID = application.applicationID
        name = application.name
        isSystem = application.isSystem
        version = application.version
        build = application.build
    }
}

/// The installed applications: the same entries as today, without `bundlePath` and `metadata`.
public struct ApplicationListBrief: Codable, Hashable, Sendable {
    public let applications: [ApplicationEntryBrief]
    public let selectedApplicationID: String?

    public init(applications: [ApplicationEntryBrief], selectedApplicationID: String? = nil) {
        self.applications = applications
        self.selectedApplicationID = selectedApplicationID
    }

    public init(_ list: ApplicationList) {
        self.init(
            applications: list.applications.map(ApplicationEntryBrief.init),
            selectedApplicationID: list.selectedApplicationID
        )
    }

    private enum CodingKeys: String, CodingKey {
        case applications
        case selectedApplicationID = "selectedApplicationId"
    }
}

/// One installed app read on demand: the same fields as `ApplicationDetails`, without `metadata`.
/// `urlSchemes` and `linkDomains` only when not empty.
public struct ApplicationInfoBrief: Codable, Hashable, Sendable {
    public let application: InstalledApplication
    public let installedAt: Date?
    public let updatedAt: Date?
    public let minimumOSVersion: String?
    public let targetSDKVersion: String?
    public let compileSDKVersion: String?
    public let xcodeVersion: String?
    public let xcodeBuild: String?
    public let buildType: ApplicationBuildType?
    public let pushUnavailableReason: String?
    public let urlSchemes: [String]?
    public let linkDomains: [String]?
    public let bundleSizeBytes: Int64?
    public let dataSizeBytes: Int64?
    public let dataContainerPath: String?
    public let dataAccess: ApplicationDataAccess?
    public let distribution: ApplicationDistribution?

    public init(_ details: ApplicationDetails) {
        application = details.application
        installedAt = details.installedAt
        updatedAt = details.updatedAt
        minimumOSVersion = details.minimumOSVersion
        targetSDKVersion = details.targetSDKVersion
        compileSDKVersion = details.compileSDKVersion
        xcodeVersion = details.xcodeVersion
        xcodeBuild = details.xcodeBuild
        buildType = details.buildType
        pushUnavailableReason = details.pushUnavailableReason
        urlSchemes = details.urlSchemes.isEmpty ? nil : details.urlSchemes
        linkDomains = details.linkDomains.isEmpty ? nil : details.linkDomains
        bundleSizeBytes = details.bundleSizeBytes
        dataSizeBytes = details.dataSizeBytes
        dataContainerPath = details.dataContainerPath
        dataAccess = details.dataAccess
        distribution = details.distribution
    }
}
