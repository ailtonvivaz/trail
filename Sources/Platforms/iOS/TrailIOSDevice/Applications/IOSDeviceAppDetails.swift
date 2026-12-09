import Foundation

/// One installed app as the device's installation proxy describes it (`trail_idevice_generation_app_details_json`).
/// Every field the device did not say is nil. Sizes are bytes.
public struct IOSDeviceAppDetails: Sendable, Hashable, Decodable {
    public let bundleIdentifier: String
    public let name: String?
    public let path: String?
    public let version: String?
    public let bundleVersion: String?
    public let minimumOSVersion: String?
    /// `DTPlatformVersion`: the SDK the build was made with.
    public let platformVersion: String?
    public let xcodeVersion: String?
    public let xcodeBuild: String?
    /// `User` or `System`.
    public let applicationType: String?
    public let signerIdentity: String?
    public let getTaskAllow: Bool?
    public let betaReportsActive: Bool?
    public let fileSharingEnabled: Bool?
    public let supportsOpeningDocumentsInPlace: Bool?
    public let urlSchemes: [String]
    public let linkDomains: [String]
    public let staticDiskUsage: Int64?
    public let dynamicDiskUsage: Int64?

    public init(
        bundleIdentifier: String,
        name: String? = nil,
        path: String? = nil,
        version: String? = nil,
        bundleVersion: String? = nil,
        minimumOSVersion: String? = nil,
        platformVersion: String? = nil,
        xcodeVersion: String? = nil,
        xcodeBuild: String? = nil,
        applicationType: String? = nil,
        signerIdentity: String? = nil,
        getTaskAllow: Bool? = nil,
        betaReportsActive: Bool? = nil,
        fileSharingEnabled: Bool? = nil,
        supportsOpeningDocumentsInPlace: Bool? = nil,
        urlSchemes: [String] = [],
        linkDomains: [String] = [],
        staticDiskUsage: Int64? = nil,
        dynamicDiskUsage: Int64? = nil
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.name = name
        self.path = path
        self.version = version
        self.bundleVersion = bundleVersion
        self.minimumOSVersion = minimumOSVersion
        self.platformVersion = platformVersion
        self.xcodeVersion = xcodeVersion
        self.xcodeBuild = xcodeBuild
        self.applicationType = applicationType
        self.signerIdentity = signerIdentity
        self.getTaskAllow = getTaskAllow
        self.betaReportsActive = betaReportsActive
        self.fileSharingEnabled = fileSharingEnabled
        self.supportsOpeningDocumentsInPlace = supportsOpeningDocumentsInPlace
        self.urlSchemes = urlSchemes
        self.linkDomains = linkDomains
        self.staticDiskUsage = staticDiskUsage
        self.dynamicDiskUsage = dynamicDiskUsage
    }
}
