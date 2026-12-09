import Foundation
import TrailRuntime

/// A provisioning profile read from `embedded.mobileprovision` (host side) or from the device's `misagent`
/// (T1-a3 / T1-d). Only the fields Trail decides on; the profile is never re-signed or modified.
public struct ProvisioningProfile: Sendable, Hashable {
    public let name: String
    public let uuid: String
    public let teamIdentifier: String?
    public let applicationIdentifier: String?
    public let creationDate: Date?
    public let expirationDate: Date
    /// UDIDs a development or ad hoc profile covers; nil when the profile carries no list.
    public let provisionedDevices: [String]?
    /// Enterprise profiles run on any device.
    public let provisionsAllDevices: Bool
    /// `get-task-allow`: the app is debuggable, so the device's file service opens its container.
    public let getTaskAllow: Bool

    public init(
        name: String,
        uuid: String,
        teamIdentifier: String? = nil,
        applicationIdentifier: String? = nil,
        creationDate: Date? = nil,
        expirationDate: Date,
        provisionedDevices: [String]? = nil,
        provisionsAllDevices: Bool = false,
        getTaskAllow: Bool = false
    ) {
        self.name = name
        self.uuid = uuid
        self.teamIdentifier = teamIdentifier
        self.applicationIdentifier = applicationIdentifier
        self.creationDate = creationDate
        self.expirationDate = expirationDate
        self.provisionedDevices = provisionedDevices
        self.provisionsAllDevices = provisionsAllDevices
        self.getTaskAllow = getTaskAllow
    }

    /// How the profile says the build is distributed.
    public var distribution: ApplicationDistribution {
        if provisionsAllDevices { return .enterprise }
        if provisionedDevices != nil { return getTaskAllow ? .development : .adHoc }
        return .store
    }

    /// Whether the profile lets the device with this UDID run the app. UDIDs compare without dashes, case-insensitive.
    public func covers(udid: String) -> Bool {
        if provisionsAllDevices { return true }
        guard let provisionedDevices else { return false }
        let wanted = Self.normalized(udid)
        return provisionedDevices.contains { Self.normalized($0) == wanted }
    }

    public func hasExpired(at now: Date) -> Bool { expirationDate <= now }

    /// Time left (negative once expired).
    public func remaining(at now: Date) -> TimeInterval { expirationDate.timeIntervalSince(now) }

    static func normalized(_ udid: String) -> String {
        udid.replacingOccurrences(of: "-", with: "").lowercased()
    }
}
