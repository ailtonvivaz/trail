import Foundation

/// What a device's profile actually is, measured against the guest.
public enum TrailSimulatorProfileCondition: String, Codable, Hashable, Sendable {
    case stock
    case slim
    case undoing
    case ineffective
    case unsupportedRuntime = "unsupported-runtime"
    case foreignOverrides = "foreign-overrides"
}

public enum TrailSimulatorProfilePhase: String, Codable, Hashable, Sendable {
    case boot
    case live
}

public struct TrailSimulatorFeature: Codable, Hashable, Sendable {
    public let id: String
    public let group: String
    public let requires: [String]
    public let labels: [String]
    /// Never listed and never turned on.
    public let hidden: Bool
    /// Whether an app that does not declare this feature provably does not use it.
    public let absenceProves: Bool
    /// The device's own rather than the app's, such as the wallpaper.
    public let isDeviceFeature: Bool

    public init(
        id: String,
        group: String,
        requires: [String],
        labels: [String],
        hidden: Bool = false,
        absenceProves: Bool = false,
        isDeviceFeature: Bool = false
    ) {
        self.id = id
        self.group = group
        self.requires = requires
        self.labels = labels
        self.hidden = hidden
        self.absenceProves = absenceProves
        self.isDeviceFeature = isDeviceFeature
    }
}

public struct TrailSimulatorProfileCatalog: Codable, Hashable, Sendable {
    public let version: Int
    public let validatedRuntimeBuilds: [String]
    /// In the catalog's order: most likely used by an app first. Hidden ones included.
    public let features: [TrailSimulatorFeature]

    public init(version: Int, validatedRuntimeBuilds: [String], features: [TrailSimulatorFeature]) {
        self.version = version
        self.validatedRuntimeBuilds = validatedRuntimeBuilds
        self.features = features
    }

    public func feature(_ id: String) -> TrailSimulatorFeature? {
        features.first { $0.id == id }
    }

    /// What a surface lists, in order.
    public var listedFeatures: [TrailSimulatorFeature] { features.filter { !$0.hidden } }
}

/// Where one feature stands for one app, decided by what the app's bundle declares.
public enum TrailSimulatorFeatureUse: String, Codable, Hashable, Sendable, CaseIterable {
    /// The bundle declares it.
    case uses
    /// Nothing in the bundle says either way.
    case mayUse
    /// The app would have to declare it to use it, and does not.
    case doesNotUse
    /// The device's own, not the app's.
    case device

    public static func of(
        _ feature: TrailSimulatorFeature,
        declared: Set<String>
    ) -> TrailSimulatorFeatureUse {
        if feature.isDeviceFeature { return .device }
        if declared.contains(feature.id) { return .uses }
        return feature.absenceProves ? .doesNotUse : .mayUse
    }
}

/// What an installed app's bundle declares about the guest features it uses.
public struct TrailSimulatorApplicationFeatures: Codable, Hashable, Sendable {
    public struct Evidence: Codable, Hashable, Sendable {
        public let feature: String
        /// The entitlement, Info.plist key or extension point, verbatim.
        public let evidence: String

        public init(feature: String, evidence: String) {
            self.feature = feature
            self.evidence = evidence
        }
    }

    public let bundleID: String
    public let features: [Evidence]

    public init(bundleID: String, features: [Evidence]) {
        self.bundleID = bundleID
        self.features = features
    }

    public var declaredFeatures: Set<String> { Set(features.map(\.feature)) }
}

public struct TrailSimulatorFeatureEnablement: Codable, Hashable, Sendable {
    public let feature: String
    public let reason: String
    public let decidedAt: Date

    public init(feature: String, reason: String, decidedAt: Date) {
        self.feature = feature
        self.reason = reason
        self.decidedAt = decidedAt
    }
}

public enum TrailSimulatorFeatureNoticeOrigin: String, Codable, Hashable, Sendable {
    case action
    case application
}

/// Something Trail noticed and wants the person to decide about.
public struct TrailSimulatorFeatureNotice: Codable, Hashable, Sendable {
    public let feature: String
    public let origin: TrailSimulatorFeatureNoticeOrigin
    public let bundleID: String?
    /// The action that did not run, or what in the app says it needs this.
    public let evidence: String
    public let raisedAt: Date

    public init(
        feature: String,
        origin: TrailSimulatorFeatureNoticeOrigin,
        bundleID: String?,
        evidence: String,
        raisedAt: Date
    ) {
        self.feature = feature
        self.origin = origin
        self.bundleID = bundleID
        self.evidence = evidence
        self.raisedAt = raisedAt
    }
}

/// A slim device runs with every feature off except `enabledFeatures`.
public struct TrailSimulatorProfileSettings: Codable, Hashable, Sendable {
    public let slimEnabled: Bool
    public let enabledFeatures: [String]
    public let disabledFeatures: [String]
    public let keepLabels: [String]

    public init(
        slimEnabled: Bool,
        enabledFeatures: [String],
        disabledFeatures: [String],
        keepLabels: [String]
    ) {
        self.slimEnabled = slimEnabled
        self.enabledFeatures = enabledFeatures
        self.disabledFeatures = disabledFeatures
        self.keepLabels = keepLabels
    }

    /// Whether one feature runs on this device, as the person chose it.
    public func isOn(_ feature: TrailSimulatorFeature) -> Bool {
        if !slimEnabled { return true }
        if feature.hidden { return false }
        return enabledFeatures.contains(feature.id) && !disabledFeatures.contains(feature.id)
    }
}

public struct TrailSimulatorProfileState: Codable, Hashable, Sendable {
    public let condition: TrailSimulatorProfileCondition
    public let phase: TrailSimulatorProfilePhase?
    public let desiredDisabled: [String]
    public let effectiveDisabled: [String]
    public let lost: [String]
    public let runningButDisabled: [String]
    public let missingInRuntime: [String]
    public let liveEnabledFeatures: [TrailSimulatorFeatureEnablement]
    public let catalogVersion: Int
    public let runtimeBuild: String

    public init(
        condition: TrailSimulatorProfileCondition,
        phase: TrailSimulatorProfilePhase?,
        desiredDisabled: [String],
        effectiveDisabled: [String],
        lost: [String],
        runningButDisabled: [String],
        missingInRuntime: [String],
        liveEnabledFeatures: [TrailSimulatorFeatureEnablement],
        catalogVersion: Int,
        runtimeBuild: String
    ) {
        self.condition = condition
        self.phase = phase
        self.desiredDisabled = desiredDisabled
        self.effectiveDisabled = effectiveDisabled
        self.lost = lost
        self.runningButDisabled = runningButDisabled
        self.missingInRuntime = missingInRuntime
        self.liveEnabledFeatures = liveEnabledFeatures
        self.catalogVersion = catalogVersion
        self.runtimeBuild = runtimeBuild
    }
}

/// The profile as a surface reads it: the global switch, and one device when asked about one.
public struct TrailSimulatorProfile: Codable, Hashable, Sendable {
    public let slimEnabled: Bool
    public let deviceID: String?
    public let settings: TrailSimulatorProfileSettings?
    public let state: TrailSimulatorProfileState?
    public let notices: [TrailSimulatorFeatureNotice]
    /// The device's home screen layout, when Trail can read one.
    public let homeLayout: TrailSimulatorHomeLayout?
    /// What one app declares, when the read named one.
    public let application: TrailSimulatorApplicationFeatures?

    public init(
        slimEnabled: Bool,
        deviceID: String?,
        settings: TrailSimulatorProfileSettings?,
        state: TrailSimulatorProfileState?,
        notices: [TrailSimulatorFeatureNotice],
        homeLayout: TrailSimulatorHomeLayout? = nil,
        application: TrailSimulatorApplicationFeatures? = nil
    ) {
        self.slimEnabled = slimEnabled
        self.deviceID = deviceID
        self.settings = settings
        self.state = state
        self.notices = notices
        self.homeLayout = homeLayout
        self.application = application
    }
}

/// A change to the home screen layout, waiting for the next boot Trail does.
public enum TrailSimulatorHomeLayoutChange: String, Codable, Hashable, Sendable, CaseIterable {
    case clearAppleWidgets = "clear_apple_widgets"
    case restore
}

/// Apple widgets on a Simulator's home screen, and what the person asked to do about them.
public struct TrailSimulatorHomeLayout: Codable, Hashable, Sendable {
    /// `nil` before the device's first boot has written a layout.
    public let appleWidgets: Int?
    public let pending: TrailSimulatorHomeLayoutChange?
    public let canRestore: Bool
    /// What Apple's widget extensions hold right now; `nil` while the device is down.
    public let appleWidgetsFootprintBytes: UInt64?

    public init(
        appleWidgets: Int?,
        pending: TrailSimulatorHomeLayoutChange?,
        canRestore: Bool,
        appleWidgetsFootprintBytes: UInt64? = nil
    ) {
        self.appleWidgets = appleWidgets
        self.pending = pending
        self.canRestore = canRestore
        self.appleWidgetsFootprintBytes = appleWidgetsFootprintBytes
    }
}

public struct TrailSimulatorProcess: Codable, Hashable, Sendable {
    public let pid: Int
    public let name: String
    public let physicalFootprintBytes: UInt64

    public init(pid: Int, name: String, physicalFootprintBytes: UInt64) {
        self.pid = pid
        self.name = name
        self.physicalFootprintBytes = physicalFootprintBytes
    }
}

/// What one Simulator costs the host right now, and how loaded the host is.
public struct TrailSimulatorMeasurement: Codable, Hashable, Sendable {
    public let deviceID: String
    public let booted: Bool
    public let processCount: Int?
    public let physicalFootprintBytes: UInt64?
    public let heaviest: [TrailSimulatorProcess]
    public let hostLoadAverage1m: Double
    public let hostSwapUsedBytes: UInt64

    public init(
        deviceID: String,
        booted: Bool,
        processCount: Int?,
        physicalFootprintBytes: UInt64?,
        heaviest: [TrailSimulatorProcess],
        hostLoadAverage1m: Double,
        hostSwapUsedBytes: UInt64
    ) {
        self.deviceID = deviceID
        self.booted = booted
        self.processCount = processCount
        self.physicalFootprintBytes = physicalFootprintBytes
        self.heaviest = heaviest
        self.hostLoadAverage1m = hostLoadAverage1m
        self.hostSwapUsedBytes = hostSwapUsedBytes
    }
}

/// One change to a Simulator profile. Every one of them carries a person's decision: Trail does
/// not turn a service on by itself.
public enum TrailSimulatorProfileChange: Hashable, Sendable {
    /// Turns slimming on or off. Without a device, globally.
    case setSlim(enabled: Bool)
    /// Loads a feature's jobs in the running guest, and remembers it for this device.
    case enableFeature(String, reason: String)
    /// Unloads a feature's jobs, and remembers it for this device.
    case disableFeature(String, reason: String)
    /// Unloads the profile's jobs in a device already up, writing nothing to it.
    case slimNow
    /// Loads everything back, for this session.
    case restoreStock
    /// Forgets this device's own choices; it follows the global profile again.
    case resetDevice
    /// Takes Apple's widgets off the home screen at the next boot Trail does, keeping a copy.
    case clearAppleWidgets
    /// Puts back the home screen from before the widgets were cleared, at the next boot.
    case restoreHomeLayout
    /// Takes back a home screen change that has not reached a boot yet.
    case cancelHomeLayoutChange
    /// Every listed feature on, or every one off; hidden ones stay off.
    case setAll(enabled: Bool, reason: String)
}
