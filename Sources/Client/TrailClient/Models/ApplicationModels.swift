import Foundation

/// The target accepted a push. Notification permission, when known, does not guarantee a banner.
public struct SimulatedPushReceipt: Hashable, Sendable {
    public let deviceID: String
    public let applicationID: String
    public let notificationsAllowed: Bool?

    public init(deviceID: String, applicationID: String, notificationsAllowed: Bool?) {
        self.deviceID = deviceID
        self.applicationID = applicationID
        self.notificationsAllowed = notificationsAllowed
    }
}

public struct InstalledApplication: Codable, Sendable, Hashable {
    public let applicationID: String
    public let name: String
    public let isSystem: Bool
    public let bundlePath: String?
    /// The version people see (iOS `CFBundleShortVersionString`, Android `versionName`).
    public let version: String?
    /// The build (iOS `CFBundleVersion`, Android `versionCode`).
    public let build: String?

    public init(
        applicationID: String,
        name: String,
        isSystem: Bool,
        bundlePath: String? = nil,
        version: String? = nil,
        build: String? = nil
    ) {
        self.applicationID = applicationID
        self.name = name
        self.isSystem = isSystem
        self.bundlePath = bundlePath
        self.version = version
        self.build = build
    }
}

public struct ApplicationList: Codable, Sendable, Hashable {
    public let applications: [InstalledApplication]
    public let selectedApplicationID: String?
    public let metadata: ResponseMetadata

    public init(
        applications: [InstalledApplication],
        selectedApplicationID: String?,
        metadata: ResponseMetadata
    ) {
        self.applications = applications
        self.selectedApplicationID = selectedApplicationID
        self.metadata = metadata
    }
}

public struct ApplicationLaunchOptions: Codable, Sendable, Hashable {
    public let relaunch: Bool
    public let arguments: [String]

    public init(relaunch: Bool = false, arguments: [String] = []) {
        self.relaunch = relaunch
        self.arguments = arguments
    }
}

public enum ApplicationOperation: String, Codable, Sendable, Hashable {
    case select
    case install
    case uninstall
    case launch
    case activate
    case terminate
    case reset
    case clearData = "clear_data"
    case openURL = "open_url"
}

public struct ApplicationOperationReceipt: Codable, Sendable, Hashable {
    public let operation: ApplicationOperation
    public let deviceID: String
    public let applicationID: String?
    public let selectedApplicationID: String?
    public let sessionID: String
    public let generation: UInt64
    public let sequence: UInt64
    public let metadata: ResponseMetadata

    public init(
        operation: ApplicationOperation,
        deviceID: String,
        applicationID: String?,
        selectedApplicationID: String?,
        sessionID: String,
        generation: UInt64,
        sequence: UInt64,
        metadata: ResponseMetadata
    ) {
        self.operation = operation
        self.deviceID = deviceID
        self.applicationID = applicationID
        self.selectedApplicationID = selectedApplicationID
        self.sessionID = sessionID
        self.generation = generation
        self.sequence = sequence
        self.metadata = metadata
    }
}

enum ClientApplicationOperation: Sendable {
    case select(String)
    case install(String)
    case uninstall(String)
    case launch(String?, ApplicationLaunchOptions)
    case activate(String?)
    case terminate(String?)
    case reset(String?)
    case clearData(String?)
    case openURL(URL)
}

/// How an installed build was made.
public enum ApplicationBuildType: String, Codable, Sendable, Hashable, CaseIterable {
    case debug
    case profile
    case release
}

/// What Trail can reach of an installed app's data on the device.
public enum ApplicationDataAccess: String, Codable, Sendable, Hashable, CaseIterable {
    case full
    case documents
    case none
}

/// How an installed build was signed for distribution.
public enum ApplicationDistribution: String, Codable, Sendable, Hashable, CaseIterable {
    case development
    case adHoc
    case enterprise
    case store
    case system
    case unknown
}

/// One installed app read on demand. Absent fields are ones the platform cannot say.
public struct ApplicationDetails: Codable, Sendable, Hashable {
    public let application: InstalledApplication
    public let installedAt: Date?
    public let updatedAt: Date?
    public let minimumOSVersion: String?
    /// iOS: the SDK it was built with (`DTPlatformVersion`); Android: `targetSdk`.
    public let targetSDKVersion: String?
    /// Android only: `compileSdkVersion`.
    public let compileSDKVersion: String?
    /// iOS only: the Xcode that built it ("26.2") and its build ("17C52").
    public let xcodeVersion: String?
    public let xcodeBuild: String?
    /// How the build was made (`profile` only on Android).
    public let buildType: ApplicationBuildType?
    public let pushUnavailableReason: String?
    /// Custom URL schemes the app declares it opens.
    public let urlSchemes: [String]
    /// Web domains the app declares as its links.
    public let linkDomains: [String]
    public let bundleSizeBytes: Int64?
    public let dataSizeBytes: Int64?
    /// The app's data folder on this Mac (iOS Simulator only).
    public let dataContainerPath: String?
    /// What Trail can reach of the app's data; nil when the daemon does not say.
    public let dataAccess: ApplicationDataAccess?
    /// How the build was signed for distribution; nil when it cannot be told.
    public let distribution: ApplicationDistribution?
    public let metadata: ResponseMetadata

    public init(
        application: InstalledApplication,
        installedAt: Date?,
        updatedAt: Date?,
        minimumOSVersion: String?,
        targetSDKVersion: String? = nil,
        compileSDKVersion: String? = nil,
        xcodeVersion: String? = nil,
        xcodeBuild: String? = nil,
        buildType: ApplicationBuildType?,
        pushUnavailableReason: String? = nil,
        urlSchemes: [String],
        linkDomains: [String],
        bundleSizeBytes: Int64?,
        dataSizeBytes: Int64?,
        dataContainerPath: String?,
        dataAccess: ApplicationDataAccess? = nil,
        distribution: ApplicationDistribution? = nil,
        metadata: ResponseMetadata
    ) {
        self.application = application
        self.installedAt = installedAt
        self.updatedAt = updatedAt
        self.minimumOSVersion = minimumOSVersion
        self.targetSDKVersion = targetSDKVersion
        self.compileSDKVersion = compileSDKVersion
        self.xcodeVersion = xcodeVersion
        self.xcodeBuild = xcodeBuild
        self.buildType = buildType
        self.pushUnavailableReason = pushUnavailableReason
        self.urlSchemes = urlSchemes
        self.linkDomains = linkDomains
        self.bundleSizeBytes = bundleSizeBytes
        self.dataSizeBytes = dataSizeBytes
        self.dataContainerPath = dataContainerPath
        self.dataAccess = dataAccess
        self.distribution = distribution
        self.metadata = metadata
    }
}

/// The files an export wrote on this Mac.
public struct ApplicationExport: Codable, Sendable, Hashable {
    public let applicationID: String
    public let files: [String]
    public let metadata: ResponseMetadata

    public init(applicationID: String, files: [String], metadata: ResponseMetadata) {
        self.applicationID = applicationID
        self.files = files
        self.metadata = metadata
    }
}
