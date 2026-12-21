import Foundation

/// A capability of a Simulator's guest as a person testing an app would name it: Photos, push,
/// widgets.
///
/// The identifier is the stable key everywhere — config, state, the typed error, the String
/// Catalog — so it never carries user-facing text.
public struct SimulatorFeatureID: RawRepresentable, Hashable, Sendable, Codable, Comparable,
    CustomStringConvertible
{
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    public var description: String { rawValue }
}

/// One feature of the catalog, as the surfaces see it. The labels are opaque to them; they carry
/// them so a report or a Capture stamp can be raw.
public struct SimulatorFeature: Hashable, Sendable, Codable {
    public let id: SimulatorFeatureID
    /// Organization only; it never takes part in resolution.
    public let group: String
    /// Features that must stay on whenever this one is on, because this one's jobs talk to theirs.
    public let requires: [SimulatorFeatureID]
    /// The feature's closure: every launchd label that has to be loaded for it to work.
    public let labels: [String]
    /// Never shown and never turned on while Trail slims a device: nothing an app can reach, or
    /// nothing that can happen on a Simulator on its own.
    public let hidden: Bool
    /// Whether an app that does not declare this feature provably does not use it. False where
    /// Apple offers a way in without declaring anything (the photo and contact pickers, a web
    /// view, StoreKit).
    public let absenceProves: Bool
    /// The device's own rather than the app's, such as the wallpaper.
    public let isDeviceFeature: Bool

    public init(
        id: SimulatorFeatureID,
        group: String,
        requires: [SimulatorFeatureID] = [],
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

    private enum CodingKeys: String, CodingKey {
        case id
        case group
        case requires
        case labels
        case hidden
        case absenceProves
        case isDeviceFeature = "device"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(SimulatorFeatureID.self, forKey: .id)
        group = try container.decode(String.self, forKey: .group)
        requires = try container.decodeIfPresent([SimulatorFeatureID].self, forKey: .requires) ?? []
        labels = try container.decode([String].self, forKey: .labels)
        hidden = try container.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
        absenceProves = try container.decodeIfPresent(Bool.self, forKey: .absenceProves) ?? false
        isDeviceFeature = try container.decodeIfPresent(Bool.self, forKey: .isDeviceFeature) ?? false
    }
}

/// How a device came to be slim, which decides what counts as proof.
public enum SimulatorProfilePhase: String, Hashable, Sendable, Codable {
    /// Trail wrote the override store and booted the device.
    case boot
    /// Trail unloaded jobs in a device that was already running, writing nothing.
    case live
}

public enum SimulatorProfileCondition: String, Hashable, Sendable, Codable {
    case stock
    case slim
    /// The slim boot is done and the store is being put back.
    case undoing
    /// Trail asked and the guest did not obey. Never reported as slim.
    case ineffective
    /// The catalog blocks this runtime build: the device boots stock.
    case unsupportedRuntime = "unsupported-runtime"
    /// The store holds entries that did not come from Trail; Trail reports and does not touch.
    case foreignOverrides = "foreign-overrides"
}

/// A feature someone turned on for a device, and what made them.
public struct SimulatorFeatureEnablement: Hashable, Sendable, Codable {
    public let feature: SimulatorFeatureID
    /// What the person was doing when they turned it on: an action name, or an app's bundle id.
    public let reason: String
    public let decidedAt: Date

    public init(feature: SimulatorFeatureID, reason: String, decidedAt: Date = Date()) {
        self.feature = feature
        self.reason = reason
        self.decidedAt = decidedAt
    }
}

/// What one device's profile actually is, measured against the guest, never against the file
/// Trail wrote.
public struct SimulatorProfileState: Hashable, Sendable, Codable {
    public let condition: SimulatorProfileCondition
    public let phase: SimulatorProfilePhase?
    public let desiredDisabled: [String]
    /// Labels proved off: disabled in the guest's own view, or unloaded, depending on the phase.
    public let effectiveDisabled: [String]
    /// Labels Trail asked to disable that the guest did not honor.
    public let lost: [String]
    /// Labels that are disabled and still have a PID, after the retries.
    public let runningButDisabled: [String]
    /// Labels of the profile that this runtime build has no job for: ignored, and reported.
    public let missingInRuntime: [String]
    /// Features this person turned back on for this device, with what made them.
    public let liveEnabledFeatures: [SimulatorFeatureEnablement]
    public let catalogVersion: Int
    public let runtimeBuild: String

    public init(
        condition: SimulatorProfileCondition,
        phase: SimulatorProfilePhase? = nil,
        desiredDisabled: [String] = [],
        effectiveDisabled: [String] = [],
        lost: [String] = [],
        runningButDisabled: [String] = [],
        missingInRuntime: [String] = [],
        liveEnabledFeatures: [SimulatorFeatureEnablement] = [],
        catalogVersion: Int = 0,
        runtimeBuild: String = ""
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

    /// The answer for a platform this mechanism does not cover. Android says it out loud rather
    /// than leaving the field empty, so the asymmetry is visible wherever a profile is shown.
    public static let unmanaged = SimulatorProfileState(condition: .stock)

    public func withLiveEnabledFeatures(
        _ features: [SimulatorFeatureEnablement]
    ) -> SimulatorProfileState {
        SimulatorProfileState(
            condition: condition,
            phase: phase,
            desiredDisabled: desiredDisabled,
            effectiveDisabled: effectiveDisabled,
            lost: lost,
            runningButDisabled: runningButDisabled,
            missingInRuntime: missingInRuntime,
            liveEnabledFeatures: features,
            catalogVersion: catalogVersion,
            runtimeBuild: runtimeBuild
        )
    }
}

/// Why Trail is telling someone that a feature is off.
public enum SimulatorFeatureNoticeOrigin: Hashable, Sendable, Codable {
    /// An action they asked for needs the feature, and did not run.
    case action(String)
    /// An app they installed or launched looks like it uses the feature.
    case application(bundleID: String, evidence: String)

    public var kind: String {
        switch self {
        case .action: "action"
        case .application: "application"
        }
    }
}

/// Something Trail noticed and wants the person to decide about. Trail never acts on one by
/// itself: a notice is an offer, and it stays until they answer it or it stops being true.
public struct SimulatorFeatureNotice: Hashable, Sendable, Codable {
    public let feature: SimulatorFeatureID
    public let origin: SimulatorFeatureNoticeOrigin
    public let raisedAt: Date

    public init(
        feature: SimulatorFeatureID,
        origin: SimulatorFeatureNoticeOrigin,
        raisedAt: Date = Date()
    ) {
        self.feature = feature
        self.origin = origin
        self.raisedAt = raisedAt
    }
}

/// What one device's profile should be, after the global config and the device's own say.
///
/// A slim device runs with every feature of the catalog off except the ones turned on: there is no
/// preset, only "all off", "all on", or the person's own choice feature by feature.
public struct SimulatorProfileSettings: Hashable, Sendable, Codable {
    public let isSlimEnabled: Bool
    /// Features the person turned on for this device; they survive the next boot.
    public let enabledFeatures: Set<SimulatorFeatureID>
    public let disabledFeatures: Set<SimulatorFeatureID>
    /// Advanced escape hatch: labels that stay loaded whatever the features say.
    public let keepLabels: Set<String>
    public let enablementReasons: [SimulatorFeatureEnablement]

    /// The wallpaper feature, which also decides the picker's gallery.
    public static let wallpaperFeature = SimulatorFeatureID("wallpaper")

    /// Whether the wallpaper picker's gallery keeps running: it goes with the wallpaper feature
    /// (one switch). Off, Trail terminates the wallpaper extensions that only
    /// fill the gallery; it writes nothing either way.
    public var keepsWallpaperGallery: Bool {
        !isSlimEnabled || enabledFeatures.contains(Self.wallpaperFeature)
    }

    public init(
        isSlimEnabled: Bool,
        enabledFeatures: Set<SimulatorFeatureID> = [],
        disabledFeatures: Set<SimulatorFeatureID> = [],
        keepLabels: Set<String> = [],
        enablementReasons: [SimulatorFeatureEnablement] = []
    ) {
        self.isSlimEnabled = isSlimEnabled
        self.enabledFeatures = enabledFeatures
        self.disabledFeatures = disabledFeatures
        self.keepLabels = keepLabels
        self.enablementReasons = enablementReasons
    }

    public static let off = SimulatorProfileSettings(isSlimEnabled: false)
}

/// What one device overrides of the global profile. An absent value inherits.
public struct SimulatorProfileDeviceConfig: Hashable, Sendable, Codable {
    public var isSlimEnabled: Bool?
    public var enabledFeatures: Set<SimulatorFeatureID>
    public var disabledFeatures: Set<SimulatorFeatureID>
    public var keepLabels: Set<String>
    public var enablementReasons: [SimulatorFeatureEnablement]
    public var notices: [SimulatorFeatureNotice]

    public init(
        isSlimEnabled: Bool? = nil,
        enabledFeatures: Set<SimulatorFeatureID> = [],
        disabledFeatures: Set<SimulatorFeatureID> = [],
        keepLabels: Set<String> = [],
        enablementReasons: [SimulatorFeatureEnablement] = [],
        notices: [SimulatorFeatureNotice] = []
    ) {
        self.isSlimEnabled = isSlimEnabled
        self.enabledFeatures = enabledFeatures
        self.disabledFeatures = disabledFeatures
        self.keepLabels = keepLabels
        self.enablementReasons = enablementReasons
        self.notices = notices
    }

    public var isEmpty: Bool {
        isSlimEnabled == nil
            && enabledFeatures.isEmpty
            && disabledFeatures.isEmpty
            && keepLabels.isEmpty
            && enablementReasons.isEmpty
            && notices.isEmpty
    }

    private enum CodingKeys: String, CodingKey {
        case isSlimEnabled
        case enabledFeatures
        case disabledFeatures
        case keepLabels
        case enablementReasons
        case notices
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isSlimEnabled = try container.decodeIfPresent(Bool.self, forKey: .isSlimEnabled)
        enabledFeatures = try container
            .decodeIfPresent(Set<SimulatorFeatureID>.self, forKey: .enabledFeatures) ?? []
        disabledFeatures = try container
            .decodeIfPresent(Set<SimulatorFeatureID>.self, forKey: .disabledFeatures) ?? []
        keepLabels = try container.decodeIfPresent(Set<String>.self, forKey: .keepLabels) ?? []
        enablementReasons = try container
            .decodeIfPresent([SimulatorFeatureEnablement].self, forKey: .enablementReasons) ?? []
        notices = try container
            .decodeIfPresent([SimulatorFeatureNotice].self, forKey: .notices) ?? []
    }
}

/// Everything Trail remembers about how it should run Simulators.
public struct SimulatorProfileConfig: Hashable, Sendable, Codable {
    public var isSlimEnabled: Bool
    public var enabledFeatures: Set<SimulatorFeatureID>
    public var disabledFeatures: Set<SimulatorFeatureID>
    public var keepLabels: Set<String>
    public var devices: [String: SimulatorProfileDeviceConfig]

    public init(
        isSlimEnabled: Bool = true,
        enabledFeatures: Set<SimulatorFeatureID> = [],
        disabledFeatures: Set<SimulatorFeatureID> = [],
        keepLabels: Set<String> = [],
        devices: [String: SimulatorProfileDeviceConfig] = [:]
    ) {
        self.isSlimEnabled = isSlimEnabled
        self.enabledFeatures = enabledFeatures
        self.disabledFeatures = disabledFeatures
        self.keepLabels = keepLabels
        self.devices = devices
    }

    /// The global default with no device saying otherwise: slim.
    public static let `default` = SimulatorProfileConfig()

    /// Nothing slimmed: what a Trail that cannot remember its choices does.
    public static let stock = SimulatorProfileConfig(isSlimEnabled: false)

    /// What should happen on one device: its own say wins over the global one, feature by feature.
    public func settings(forDevice udid: String) -> SimulatorProfileSettings {
        let device = devices[udid]
        return SimulatorProfileSettings(
            isSlimEnabled: device?.isSlimEnabled ?? isSlimEnabled,
            enabledFeatures: enabledFeatures.union(device?.enabledFeatures ?? []),
            // A feature the person turned on for this device is on, whatever a disable says.
            disabledFeatures: disabledFeatures
                .union(device?.disabledFeatures ?? [])
                .subtracting(device?.enabledFeatures ?? []),
            keepLabels: keepLabels.union(device?.keepLabels ?? []),
            enablementReasons: device?.enablementReasons ?? []
        )
    }

    private enum CodingKeys: String, CodingKey {
        case isSlimEnabled
        case enabledFeatures
        case disabledFeatures
        case keepLabels
        case devices
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isSlimEnabled = try container.decodeIfPresent(Bool.self, forKey: .isSlimEnabled) ?? true
        enabledFeatures = try container
            .decodeIfPresent(Set<SimulatorFeatureID>.self, forKey: .enabledFeatures) ?? []
        disabledFeatures = try container
            .decodeIfPresent(Set<SimulatorFeatureID>.self, forKey: .disabledFeatures) ?? []
        keepLabels = try container.decodeIfPresent(Set<String>.self, forKey: .keepLabels) ?? []
        devices = try container
            .decodeIfPresent([String: SimulatorProfileDeviceConfig].self, forKey: .devices) ?? [:]
    }
}

/// Where the profile config lives, as every consumer sees it.
///
/// One owner, one document, the same answers for the CLI, the MCP and the Desktop. The
/// iOS provider reads it at boot; the surfaces read and change it.
public protocol SimulatorProfileConfiguring: Sendable {
    func configuration() async -> SimulatorProfileConfig

    func settings(forDevice udid: String) async -> SimulatorProfileSettings

    /// Turns a feature on or off for one device, remembering what made the person do it.
    @discardableResult
    func setFeature(
        _ feature: SimulatorFeatureID,
        enabled: Bool,
        reason: String,
        forDevice udid: String
    ) async throws -> SimulatorProfileSettings

    /// Turns slimming on or off, globally when `udid` is nil.
    @discardableResult
    func setSlim(enabled: Bool, forDevice udid: String?) async throws -> SimulatorProfileConfig

    /// Replaces a device's whole choice at once: slim or not, and exactly which features are on.
    /// "All on" and "all off" are this, and so is the first feature turned off on a stock device.
    @discardableResult
    func setDeviceFeatures(
        slim: Bool,
        enabled: Set<SimulatorFeatureID>,
        reason: String,
        forDevice udid: String
    ) async throws -> SimulatorProfileSettings

    /// Forgets every device-level choice: the device goes back to the global profile.
    @discardableResult
    func resetDevice(_ udid: String) async throws -> SimulatorProfileSettings

    func notices(forDevice udid: String) async -> [SimulatorFeatureNotice]

    /// Records something the person should decide about. A notice for a feature already noticed
    /// is not raised twice.
    func raiseNotice(_ notice: SimulatorFeatureNotice, forDevice udid: String) async throws

    func clearNotice(feature: SimulatorFeatureID, forDevice udid: String) async throws
}

/// A profile config nothing can change: the answer for a host with no store, and for tests that
/// are not about the config. With no store there is nowhere to keep what a slim boot must undo,
/// so it leaves Simulators stock unless told otherwise.
public struct StaticSimulatorProfileConfiguration: SimulatorProfileConfiguring {
    private let config: SimulatorProfileConfig

    public init(_ config: SimulatorProfileConfig = .stock) {
        self.config = config
    }

    public func configuration() async -> SimulatorProfileConfig { config }

    public func settings(forDevice udid: String) async -> SimulatorProfileSettings {
        config.settings(forDevice: udid)
    }

    public func setFeature(
        _: SimulatorFeatureID,
        enabled _: Bool,
        reason _: String,
        forDevice udid: String
    ) async throws -> SimulatorProfileSettings {
        throw Self.readOnly()
    }

    public func setSlim(enabled _: Bool, forDevice _: String?) async throws -> SimulatorProfileConfig {
        throw Self.readOnly()
    }

    public func setDeviceFeatures(
        slim _: Bool,
        enabled _: Set<SimulatorFeatureID>,
        reason _: String,
        forDevice _: String
    ) async throws -> SimulatorProfileSettings {
        throw Self.readOnly()
    }

    public func resetDevice(_: String) async throws -> SimulatorProfileSettings {
        throw Self.readOnly()
    }

    public func notices(forDevice _: String) async -> [SimulatorFeatureNotice] { [] }

    public func raiseNotice(_: SimulatorFeatureNotice, forDevice _: String) async throws {}

    public func clearNotice(feature _: SimulatorFeatureID, forDevice _: String) async throws {}

    private static func readOnly() -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "This Trail has no Simulator profile store to change."
        )
    }
}

/// One guest process, as the host kernel accounts for it.
public struct SimulatorProcessEntry: Hashable, Sendable, Codable {
    public let pid: Int32
    public let name: String
    public let physicalFootprintBytes: UInt64

    public init(pid: Int32, name: String, physicalFootprintBytes: UInt64) {
        self.pid = pid
        self.name = name
        self.physicalFootprintBytes = physicalFootprintBytes
    }
}

/// What one Simulator is costing the host, and how loaded the host is.
///
/// A device that is not booted has no tree: `processCount` is nil rather than zero, because zero
/// would read as a Simulator that costs nothing.
public struct SimulatorProfileMeasurement: Hashable, Sendable, Codable {
    public let processCount: Int?
    public let physicalFootprintBytes: UInt64?
    public let heaviest: [SimulatorProcessEntry]
    public let hostLoadAverage1m: Double
    public let hostSwapUsedBytes: UInt64

    public init(
        processCount: Int?,
        physicalFootprintBytes: UInt64?,
        heaviest: [SimulatorProcessEntry] = [],
        hostLoadAverage1m: Double,
        hostSwapUsedBytes: UInt64
    ) {
        self.processCount = processCount
        self.physicalFootprintBytes = physicalFootprintBytes
        self.heaviest = heaviest
        self.hostLoadAverage1m = hostLoadAverage1m
        self.hostSwapUsedBytes = hostSwapUsedBytes
    }

    public var isBooted: Bool { processCount != nil }
}

/// The catalog as a surface shows it.
public struct SimulatorProfileCatalogSummary: Hashable, Sendable {
    public let version: Int
    public let blockedRuntimeBuilds: [String]
    /// In the catalog's own order: most likely used by an app first. Hidden ones included.
    public let features: [SimulatorFeature]

    public init(
        version: Int,
        blockedRuntimeBuilds: [String],
        features: [SimulatorFeature]
    ) {
        self.version = version
        self.blockedRuntimeBuilds = blockedRuntimeBuilds
        self.features = features
    }

    /// What a surface lists: everything but the hidden features.
    public var listedFeatures: [SimulatorFeature] { features.filter { !$0.hidden } }
}

/// A guest feature an app looks like it uses, and what in the app says so.
public struct SimulatorAppFeatureEvidence: Hashable, Sendable {
    public let feature: SimulatorFeatureID
    /// The entitlement, Info.plist key or extension point the guess came from, verbatim.
    public let evidence: String

    public init(feature: SimulatorFeatureID, evidence: String) {
        self.feature = feature
        self.evidence = evidence
    }
}

/// What a platform can do about a Simulator profile, as the daemon asks for it.
///
/// Only the iOS Simulator implements this. A platform without it reports `stock` out loud rather
/// than leaving the field empty, so the asymmetry is visible wherever a profile is shown.
/// Something the person asked Trail to do to a Simulator's home screen layout.
///
/// The layout lives in SpringBoard's own files, which it rewrites from memory when it stops, so a
/// change can only land while the device is down: it waits for the next boot Trail does. Trail
/// never restarts a Simulator to apply one.
public enum SimulatorHomeLayoutChange: String, Hashable, Sendable, Codable, CaseIterable {
    /// Takes Apple's widgets off the home screen and the Today view; apps, folders and other apps'
    /// widgets stay. A copy of the layout is kept first.
    case clearAppleWidgets = "clear_apple_widgets"
    /// Puts back the layout copied before the widgets were cleared.
    case restore
}

/// What Trail knows about one Simulator's home screen layout.
public struct SimulatorHomeLayoutStatus: Hashable, Sendable {
    /// Apple widgets on the home screen and Today view; `nil` before the first boot writes a layout.
    public let appleWidgets: Int?
    /// The change waiting for the next boot Trail does, if any.
    public let pending: SimulatorHomeLayoutChange?
    /// Whether a copy of the layout from before a clear exists to put back.
    public let canRestore: Bool
    /// What Apple's widget extensions hold right now, measured on the running guest; `nil` while
    /// the device is down. One extension serves every widget of its app, so this is not per widget.
    public let appleWidgetsFootprintBytes: UInt64?

    public init(
        appleWidgets: Int?,
        pending: SimulatorHomeLayoutChange?,
        canRestore: Bool,
        appleWidgetsFootprintBytes: UInt64? = nil
    ) {
        self.appleWidgets = appleWidgets
        self.pending = pending
        self.canRestore = canRestore
        self.appleWidgetsFootprintBytes = appleWidgetsFootprintBytes
    }
}

public protocol SimulatorProfileOperating: Sendable {
    func simulatorProfileCatalog() async -> SimulatorProfileCatalogSummary?

    /// The profile this device is running, or nil when Trail has not touched it in this daemon.
    func simulatorProfileState(_ deviceID: DeviceID) async -> SimulatorProfileState?

    /// Unloads the profile's jobs in a device that is already up, writing nothing to it.
    func slimRunningSimulator(_ deviceID: DeviceID) async throws -> SimulatorProfileState

    /// Turns one feature on or off in the running guest, and remembers it for this device.
    func setSimulatorFeature(
        _ feature: SimulatorFeatureID,
        enabled: Bool,
        reason: String,
        on deviceID: DeviceID
    ) async throws -> SimulatorProfileState

    /// Loads everything back into the running guest, for this session.
    func restoreSimulatorStock(_ deviceID: DeviceID) async throws -> SimulatorProfileState

    func measureSimulator(
        _ deviceID: DeviceID,
        topCount: Int
    ) async -> SimulatorProfileMeasurement?

    /// The device's home screen layout: Apple widgets on it, and any change waiting for a boot.
    func simulatorHomeLayout(_ deviceID: DeviceID) async -> SimulatorHomeLayoutStatus?

    /// Records a layout change for the next boot Trail does. Only ever because the person asked.
    func requestSimulatorHomeLayoutChange(
        _ change: SimulatorHomeLayoutChange,
        on deviceID: DeviceID
    ) async throws -> SimulatorHomeLayoutStatus

    /// Takes back a layout change that has not reached a boot yet.
    func cancelSimulatorHomeLayoutChange(on deviceID: DeviceID) async throws -> SimulatorHomeLayoutStatus

    /// Turns every listed feature on or off at once, live when the device runs.
    func setAllSimulatorFeatures(
        enabled: Bool,
        reason: String,
        on deviceID: DeviceID
    ) async throws -> SimulatorProfileState?

    /// What an installed app's bundle declares about the guest features it uses.
    func simulatorAppFeatureEvidence(
        bundleID: String,
        on deviceID: DeviceID
    ) async throws -> [SimulatorAppFeatureEvidence]

    /// Host process ids of the guest jobs the device's profile keeps off that are alive right
    /// now. A job's exit is an event the daemon watches instead of reading on a timer. Empty
    /// where there is nothing to watch.
    func simulatorProfileProcessIDs(_ deviceID: DeviceID) async -> Set<Int32>
}

extension SimulatorProfileOperating {
    public func simulatorProfileProcessIDs(_: DeviceID) async -> Set<Int32> { [] }
}
