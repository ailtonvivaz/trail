import Foundation

public struct InstalledApplication: Codable, Sendable, Hashable {
    public let applicationID: String
    public let name: String
    public let isSystem: Bool
    public let bundlePath: String?
    /// The version people see (iOS `CFBundleShortVersionString`, Android `versionName`), when the
    /// platform says it.
    public let version: String?
    /// The build (iOS `CFBundleVersion`, Android `versionCode`), when the platform says it.
    public let build: String?

    public init(
        applicationID: String,
        name: String,
        isSystem: Bool,
        bundlePath: String? = nil,
        version: String? = nil,
        build: String? = nil
    ) throws {
        guard !applicationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "Application identifier must not be empty.",
                details: [.init(key: "field", value: "applicationId")]
            )
        }
        self.applicationID = applicationID
        self.name = name.isEmpty ? applicationID : name
        self.isSystem = isSystem
        self.bundlePath = bundlePath
        self.version = version.flatMap { $0.isEmpty ? nil : $0 }
        self.build = build.flatMap { $0.isEmpty ? nil : $0 }
    }
}

public struct ApplicationList: Codable, Sendable, Hashable {
    public let applications: [InstalledApplication]
    public let selectedApplicationID: String?

    public init(
        applications: [InstalledApplication],
        selectedApplicationID: String?
    ) {
        self.applications = applications
        self.selectedApplicationID = selectedApplicationID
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
    public let deviceID: DeviceID
    public let applicationID: String?
    public let selectedApplicationID: String?
    public let sessionID: String
    public let generation: UInt64
    public let sequence: UInt64

    public init(
        operation: ApplicationOperation,
        deviceID: DeviceID,
        applicationID: String?,
        selectedApplicationID: String?,
        sessionID: String,
        generation: UInt64,
        sequence: UInt64
    ) {
        self.operation = operation
        self.deviceID = deviceID
        self.applicationID = applicationID
        self.selectedApplicationID = selectedApplicationID
        self.sessionID = sessionID
        self.generation = generation
        self.sequence = sequence
    }
}


/// How an installed build was made. `profile` is Android's profileable build (`<profileable
/// android:shell="true">`, not debuggable, a profiler may attach); iOS cannot tell it from release.
public enum ApplicationBuildType: String, Codable, Sendable, Hashable {
    case debug
    case profile
    case release
}

/// What Trail can do with an installed app's data on this device. `full` is the whole
/// data container (iOS Simulator, a development-signed app on a physical iPhone, a debuggable Android
/// app); `documents` is only the part the app shares (iOS `UIFileSharingEnabled`); `none` is nothing.
public enum ApplicationDataAccess: String, Codable, Sendable, Hashable, CaseIterable {
    case full
    case documents
    case none
}

/// How an installed build was signed for distribution, when its provisioning says.
public enum ApplicationDistribution: String, Codable, Sendable, Hashable, CaseIterable {
    case development
    case adHoc
    case enterprise
    case store
    case system
    case unknown
}

/// One installed app read on demand (never during `list`): dates, build type, minimum OS, links, sizes.
/// Every field the platform cannot say stays nil.
public struct ApplicationDetails: Codable, Sendable, Hashable {
    public let application: InstalledApplication
    /// When the app was first installed on this device.
    public let installedAt: Date?
    /// When the installed build last changed (Android `lastUpdateTime`).
    public let updatedAt: Date?
    /// iOS `MinimumOSVersion`, Android `minSdk` as an API level.
    public let minimumOSVersion: String?
    /// The SDK the build targets: iOS `DTPlatformVersion` (the SDK it was built with), Android
    /// `targetSdk` as an API level.
    public let targetSDKVersion: String?
    /// Android `compileSdkVersion` from the manifest, as an API level.
    public let compileSDKVersion: String?
    /// iOS: the Xcode that built it, from `DTXcode` ("26.2").
    public let xcodeVersion: String?
    /// iOS: that Xcode's build, from `DTXcodeBuild` ("17C52").
    public let xcodeBuild: String?
    /// How the build was made, when its files tell.
    public let buildType: ApplicationBuildType?
    /// Custom URL schemes the app declares it opens (`exampleapp`, not `https`).
    public let urlSchemes: [String]
    /// Web domains the app declares as its links (iOS `applinks:`, Android `https` filters).
    public let linkDomains: [String]
    /// Size of the installed app (iOS bundle, Android APKs).
    public let bundleSizeBytes: Int64?
    /// Size of the app's data, only when it was asked for.
    public let dataSizeBytes: Int64?
    /// The app's data folder on this Mac, when it lives on the Mac (iOS Simulator).
    public let dataContainerPath: String?
    /// What Trail can reach of the app's data; nil when the platform does not say.
    public let dataAccess: ApplicationDataAccess?
    /// How the build was signed for distribution; nil when it cannot be told.
    public let distribution: ApplicationDistribution?

    public init(
        application: InstalledApplication,
        installedAt: Date? = nil,
        updatedAt: Date? = nil,
        minimumOSVersion: String? = nil,
        targetSDKVersion: String? = nil,
        compileSDKVersion: String? = nil,
        xcodeVersion: String? = nil,
        xcodeBuild: String? = nil,
        buildType: ApplicationBuildType? = nil,
        urlSchemes: [String] = [],
        linkDomains: [String] = [],
        bundleSizeBytes: Int64? = nil,
        dataSizeBytes: Int64? = nil,
        dataContainerPath: String? = nil,
        dataAccess: ApplicationDataAccess? = nil,
        distribution: ApplicationDistribution? = nil
    ) {
        self.application = application
        self.installedAt = installedAt
        self.updatedAt = updatedAt
        self.minimumOSVersion = minimumOSVersion.flatMap { $0.isEmpty ? nil : $0 }
        self.targetSDKVersion = targetSDKVersion.flatMap { $0.isEmpty ? nil : $0 }
        self.compileSDKVersion = compileSDKVersion.flatMap { $0.isEmpty ? nil : $0 }
        self.xcodeVersion = xcodeVersion.flatMap { $0.isEmpty ? nil : $0 }
        self.xcodeBuild = xcodeBuild.flatMap { $0.isEmpty ? nil : $0 }
        self.buildType = buildType
        self.urlSchemes = urlSchemes
        self.linkDomains = linkDomains
        self.bundleSizeBytes = bundleSizeBytes
        self.dataSizeBytes = dataSizeBytes
        self.dataContainerPath = dataContainerPath
        self.dataAccess = dataAccess
        self.distribution = distribution
    }
}

/// The files an export wrote: the `.app` on iOS, the APKs (base and splits) on Android.
public struct ApplicationExport: Codable, Sendable, Hashable {
    public let applicationID: String
    public let files: [String]

    public init(applicationID: String, files: [String]) {
        self.applicationID = applicationID
        self.files = files
    }
}
