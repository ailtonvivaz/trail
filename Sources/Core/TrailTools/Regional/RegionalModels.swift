import Foundation
import TrailRuntime

/// Which platform rules a device's regional settings follow. Providers report it; the effect of a
/// change is predicted from it (`RegionalEffect.predict`), the same for the Desktop, CLI and MCP.
public enum RegionalPlatform: String, Codable, Hashable, Sendable, CaseIterable {
    /// Language, region and time zone live in the simulator's global preferences and its launchd
    /// environment; the clock is the Mac's.
    case iOSSimulator
    /// Locale through the runner (shell identity), time zone and clock through the shell.
    case androidEmulator
    /// A physical Android device: locale through the runner and time zone through the shell like
    /// the Emulator, and the clock too: the shell sets it without root (`cmd alarm set-time`, live
    /// on a moto g54, Android 15). A device that refuses it (an OEM without the shell's SET_TIME)
    /// fails the change and is put back on network time.
    case androidDevice
    /// A physical iPhone: language and region through lockdown, the time zone read only, no custom clock.
    case iOSDevice
}

/// How the device's time is set.
///
/// The iOS Simulator shares the Mac's kernel, so its clock cannot change: a custom time is either
/// drawn on the status bar only, or seen inside the app under test (and drawn on the status bar).
/// The Android Emulator changes its real clock.
public enum RegionalTimeMode: String, Codable, Hashable, Sendable, CaseIterable {
    /// iOS: the Mac's clock. Android: network time.
    case automatic
    /// iOS only: the status bar shows the custom time; every app keeps the Mac's.
    case statusBar
    /// iOS only: the app under test sees the custom time (relaunched) and the status bar shows it.
    case application
    /// Android only: the device clock is set to the custom time.
    case manual

    public var usesCustomTime: Bool { self != .automatic }
}

/// The time setting: a mode and, for every mode but automatic, the custom time.
public struct RegionalClock: Codable, Hashable, Sendable {
    public let mode: RegionalTimeMode
    public let customTime: Date?

    public static let automatic = RegionalClock(mode: .automatic)

    /// Rejects a custom time on automatic and a missing one on any other mode.
    public init(mode: RegionalTimeMode, customTime: Date? = nil) throws {
        guard mode.usesCustomTime == (customTime != nil) else {
            throw TrailError(
                code: .invalidArgument,
                message: mode.usesCustomTime
                    ? "This time mode needs a custom time."
                    : "The automatic time takes no custom time.",
                details: [.init(key: "mode", value: mode.rawValue)]
            )
        }
        self.mode = mode
        self.customTime = customTime
    }

    private init(mode: RegionalTimeMode) {
        self.mode = mode
        customTime = nil
    }

    private enum CodingKeys: String, CodingKey { case mode, customTime }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            mode: container.decode(RegionalTimeMode.self, forKey: .mode),
            customTime: container.decodeIfPresent(Date.self, forKey: .customTime)
        )
    }
}

/// The time zone setting.
public enum RegionalTimeZone: Hashable, Sendable {
    /// iOS: the Mac's time zone. Android: network time zone.
    case automatic
    /// An IANA identifier ("America/Sao_Paulo").
    case identifier(String)
}

extension RegionalTimeZone: Codable {
    private enum CodingKeys: String, CodingKey { case automatic, identifier }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let identifier = try container.decodeIfPresent(String.self, forKey: .identifier) {
            self = .identifier(identifier)
        } else if try container.decodeIfPresent(Bool.self, forKey: .automatic) == true {
            self = .automatic
        } else {
            throw TrailError(
                code: .invalidArgument,
                message: "A time zone is either automatic or an IANA identifier."
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .automatic: try container.encode(true, forKey: .automatic)
        case .identifier(let identifier): try container.encode(identifier, forKey: .identifier)
        }
    }
}

/// A part of the regional settings a change can touch. The effect of a change is a table over
/// these (`RegionalCapabilities`), so every client reads the same rules from the core.
public enum RegionalField: String, Codable, Hashable, Sendable, CaseIterable {
    case languages
    case region
    case timeZone
    /// A clock change to, from or within the in-app time (`RegionalTimeMode.application`).
    case applicationTime
}

/// What the device itself offers to choose from, so a client lists only that. A `nil` list is one the platform does not
/// restrict (every IANA zone, say); the values are the device's own spelling (an iPhone lists `it`, not `it-IT`).
public struct RegionalSupport: Codable, Hashable, Sendable {
    /// Languages the device takes, BCP 47.
    public let languages: [String]?
    /// Regions the device takes, ISO 3166-1.
    public let regions: [String]?
    /// Regions per language, when a region only pairs with some languages (an iPhone lists locales: `pt` has `BR`,
    /// `PT`, `AO`, not `US`).
    public let languageRegions: [RegionalLanguageRegions]?
    /// IANA time zones the device takes.
    public let timeZones: [String]?

    public init(
        languages: [String]? = nil,
        regions: [String]? = nil,
        languageRegions: [RegionalLanguageRegions]? = nil,
        timeZones: [String]? = nil
    ) {
        self.languages = languages
        self.regions = regions
        self.languageRegions = languageRegions
        self.timeZones = timeZones
    }

    /// Whether any list is present.
    public var isEmpty: Bool { languages == nil && regions == nil && languageRegions == nil && timeZones == nil }
}

/// The regions one language pairs with on the device. `language` carries its script (`pt`, `zh-Hans`).
public struct RegionalLanguageRegions: Codable, Hashable, Sendable {
    public let language: String
    public let regions: [String]

    public init(language: String, regions: [String]) {
        self.language = language
        self.regions = regions
    }
}

/// What the platform can do, so a client offers only that.
public struct RegionalCapabilities: Codable, Hashable, Sendable {
    public let platform: RegionalPlatform
    /// iOS keeps the region apart from the language; Android takes it from the first language.
    public let regionIsIndependent: Bool
    /// The time modes this device takes, `automatic` first.
    public let timeModes: [RegionalTimeMode]
    /// The fields whose change restarts the home screen (iOS: apps read them at launch).
    public let homeScreenRestartFields: [RegionalField]
    /// The fields whose change reopens the app under test.
    public let applicationRelaunchFields: [RegionalField]
    /// What this device lists to choose from; `nil` when it does not say (a client then offers every value).
    public let supported: RegionalSupport?
    /// The fields the device shows but Trail cannot change (iOS ignores a time zone written to a physical device).
    /// A client shows them as values and offers no choice; a change that touches one is refused before any write.
    public let readOnlyFields: [RegionalField]

    public init(
        platform: RegionalPlatform,
        regionIsIndependent: Bool,
        timeModes: [RegionalTimeMode],
        homeScreenRestartFields: [RegionalField] = [],
        applicationRelaunchFields: [RegionalField] = [],
        supported: RegionalSupport? = nil,
        readOnlyFields: [RegionalField] = []
    ) {
        self.platform = platform
        self.regionIsIndependent = regionIsIndependent
        self.timeModes = timeModes
        self.homeScreenRestartFields = homeScreenRestartFields
        self.applicationRelaunchFields = applicationRelaunchFields
        self.supported = supported
        self.readOnlyFields = readOnlyFields
    }

    /// These capabilities with the lists the device itself offers.
    public func with(supported: RegionalSupport?) -> RegionalCapabilities {
        RegionalCapabilities(
            platform: platform,
            regionIsIndependent: regionIsIndependent,
            timeModes: timeModes,
            homeScreenRestartFields: homeScreenRestartFields,
            applicationRelaunchFields: applicationRelaunchFields,
            supported: supported,
            readOnlyFields: readOnlyFields
        )
    }

    /// iOS without the in-app time (until its hooks ship).
    public static let iOSSimulator = RegionalCapabilities(
        platform: .iOSSimulator,
        regionIsIndependent: true,
        timeModes: [.automatic, .statusBar],
        homeScreenRestartFields: [.languages, .region, .timeZone],
        applicationRelaunchFields: [.languages, .region, .timeZone, .applicationTime]
    )

    /// A physical iPhone, over lockdown (probed on iOS 27.3): a language change restarts SpringBoard about 5 s
    /// later (apps end, the toolbox reopens the one under test); a region change reaches the system and apps at once;
    /// the clock is the network's and the device takes one language through lockdown. The time zone is read only:
    /// lockdown answers a `TimeZone` write with success and iOS 27 ignores it in every case (checked live).
    public static let iOSDevice = RegionalCapabilities(
        platform: .iOSDevice,
        regionIsIndependent: true,
        timeModes: [.automatic],
        homeScreenRestartFields: [.languages],
        applicationRelaunchFields: [.languages],
        readOnlyFields: [.timeZone]
    )

    public static let androidEmulator = RegionalCapabilities(
        platform: .androidEmulator,
        regionIsIndependent: false,
        timeModes: [.automatic, .manual]
    )

    /// Manual time like the emulator's: the shell sets a physical device's clock without root
    /// (`cmd alarm set-time`, live on a moto g54, Android 15). A device that refuses it
    /// fails the change with the shell's answer and is put back on network time.
    public static let androidDevice = RegionalCapabilities(
        platform: .androidDevice,
        regionIsIndependent: false,
        timeModes: [.automatic, .manual]
    )
}

/// The device's language, region, time zone and time, as read from the device.
public struct RegionalSettings: Codable, Hashable, Sendable {
    /// Preferred languages, BCP 47, in order ("pt-BR", "en-US").
    public let languages: [String]
    /// ISO 3166-1 region ("BR"). Android: the region of the first language, or nil when it has none.
    public let region: String?
    public let timeZone: RegionalTimeZone
    /// The IANA time zone in effect now (the automatic one resolved).
    public let effectiveTimeZone: String
    public let clock: RegionalClock
    /// The device's current time as its apps see it without a custom time.
    public let deviceTime: Date
    public let capabilities: RegionalCapabilities

    public init(
        languages: [String],
        region: String?,
        timeZone: RegionalTimeZone,
        effectiveTimeZone: String,
        clock: RegionalClock,
        deviceTime: Date,
        capabilities: RegionalCapabilities
    ) {
        self.languages = languages
        self.region = region
        self.timeZone = timeZone
        self.effectiveTimeZone = effectiveTimeZone
        self.clock = clock
        self.deviceTime = deviceTime
        self.capabilities = capabilities
    }
}

/// One request: only the fields set change, together, as one mutation (one restart at most).
public struct RegionalChanges: Codable, Hashable, Sendable {
    public var languages: [String]?
    public var region: String?
    public var timeZone: RegionalTimeZone?
    public var clock: RegionalClock?

    public init(
        languages: [String]? = nil,
        region: String? = nil,
        timeZone: RegionalTimeZone? = nil,
        clock: RegionalClock? = nil
    ) {
        self.languages = languages
        self.region = region
        self.timeZone = timeZone
        self.clock = clock
    }

    public var isEmpty: Bool { languages == nil && region == nil && timeZone == nil && clock == nil }
}

/// What applying a change does to the device beyond the setting itself.
public struct RegionalEffect: Codable, Hashable, Sendable {
    /// iOS: SpringBoard restarts so the home screen and system UI take the change.
    public let restartsHomeScreen: Bool
    /// The app under test reopens (when it was open) so it reads the change.
    public let relaunchesApplication: Bool

    public init(restartsHomeScreen: Bool, relaunchesApplication: Bool) {
        self.restartsHomeScreen = restartsHomeScreen
        self.relaunchesApplication = relaunchesApplication
    }

    public static let immediate = RegionalEffect(restartsHomeScreen: false, relaunchesApplication: false)

    public var isImmediate: Bool { !restartsHomeScreen && !relaunchesApplication }

    /// The effect of `changes` on a device in `current`, with no change already in place
    /// counting for nothing: the changed fields against the platform's tables
    /// (`RegionalCapabilities.homeScreenRestartFields` / `applicationRelaunchFields`).
    public static func predict(current: RegionalSettings, changes: RegionalChanges) -> RegionalEffect {
        let fields = changes.fields(against: current)
        let capabilities = current.capabilities
        return RegionalEffect(
            restartsHomeScreen: !fields.isDisjoint(with: capabilities.homeScreenRestartFields),
            relaunchesApplication: !fields.isDisjoint(with: capabilities.applicationRelaunchFields)
        )
    }
}

extension RegionalChanges {
    /// The fields this change set actually changes on a device in `current`.
    public func fields(against current: RegionalSettings) -> Set<RegionalField> {
        var fields: Set<RegionalField> = []
        if let languages, languages != current.languages { fields.insert(.languages) }
        if let region, region != current.region { fields.insert(.region) }
        if let timeZone, timeZone != current.timeZone { fields.insert(.timeZone) }
        if let clock, clock != current.clock, clock.mode == .application || current.clock.mode == .application {
            fields.insert(.applicationTime)
        }
        return fields
    }
}

/// What a provider actually did while applying (the app reopens only when it was open).
public struct RegionalApplyReceipt: Codable, Hashable, Sendable {
    public let restartedHomeScreen: Bool
    public let relaunchedApplicationID: String?

    public init(restartedHomeScreen: Bool, relaunchedApplicationID: String?) {
        self.restartedHomeScreen = restartedHomeScreen
        self.relaunchedApplicationID = relaunchedApplicationID
    }

    public static let immediate = RegionalApplyReceipt(restartedHomeScreen: false, relaunchedApplicationID: nil)
}

public struct RegionalSettingsResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let settings: RegionalSettings

    public init(deviceID: DeviceID, sessionID: String, generation: UInt64, settings: RegionalSettings) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.settings = settings
    }
}

/// A change set checked against the device and not applied.
public struct RegionalPreviewResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    /// The device as it is.
    public let settings: RegionalSettings
    /// The changes that differ from the device (empty: applying changes nothing).
    public let pending: RegionalChanges
    public let effect: RegionalEffect

    public init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        settings: RegionalSettings,
        pending: RegionalChanges,
        effect: RegionalEffect
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.settings = settings
        self.pending = pending
        self.effect = effect
    }
}

public struct RegionalMutationResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    /// Read back from the device after applying.
    public let settings: RegionalSettings
    /// The changes that differed from the device and were applied (empty: nothing was).
    public let pending: RegionalChanges
    /// The effect predicted before applying; `receipt` says what happened.
    public let effect: RegionalEffect
    public let receipt: RegionalApplyReceipt

    public init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        settings: RegionalSettings,
        pending: RegionalChanges,
        effect: RegionalEffect,
        receipt: RegionalApplyReceipt
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.settings = settings
        self.pending = pending
        self.effect = effect
        self.receipt = receipt
    }
}
