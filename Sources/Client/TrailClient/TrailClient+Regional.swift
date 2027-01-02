import Foundation
import TrailAPITypes

// MARK: - Models

/// Language, region, time zone and time of a device.
/// Validation, normalization and the effect of a change live in the daemon; a
/// client reads them back (`previewRegionalChanges`) instead of computing them.
public enum RegionalPlatform: String, Codable, Hashable, Sendable, CaseIterable {
    case iOSSimulator
    case androidEmulator
    case androidDevice
    case iOSDevice
    case iOSInstance
    case androidInstance
}

/// automatic: the Mac's clock (iOS) or network time (Android). statusBar (iOS): only the status
/// bar shows the custom time. application (iOS): the app under test sees it. manual (Android):
/// the device clock is set.
public enum RegionalTimeMode: String, Codable, Hashable, Sendable, CaseIterable {
    case automatic
    case statusBar
    case application
    case manual

    public var usesCustomTime: Bool { self != .automatic }
}

public struct RegionalClock: Codable, Hashable, Sendable {
    public let mode: RegionalTimeMode
    /// Present on every mode but automatic.
    public let customTime: Date?

    public static let automatic = RegionalClock(mode: .automatic, customTime: nil)

    public init(mode: RegionalTimeMode, customTime: Date?) {
        self.mode = mode
        self.customTime = customTime
    }
}

public enum RegionalTimeZone: Hashable, Sendable {
    case automatic
    /// IANA identifier ("America/Sao_Paulo").
    case identifier(String)
}

/// `{"automatic": true}` or `{"identifier": "America/Sao_Paulo"}`, as on the wire.
extension RegionalTimeZone: Codable {
    private enum CodingKeys: String, CodingKey { case automatic, identifier }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let identifier = try container.decodeIfPresent(String.self, forKey: .identifier) {
            self = .identifier(identifier)
        } else if try container.decodeIfPresent(Bool.self, forKey: .automatic) == true {
            self = .automatic
        } else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "A time zone is either automatic or an IANA identifier."
            ))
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

/// A part of the settings a change touches; the daemon's effect tables are lists of these.
public enum RegionalField: String, Codable, Hashable, Sendable, CaseIterable {
    case languages
    case region
    case timeZone
    /// A clock change to, from or within the application mode.
    case applicationTime
}

public struct RegionalCapabilities: Codable, Hashable, Sendable {
    public let platform: RegionalPlatform
    /// iOS keeps the region apart from the language; Android takes it from the first language.
    public let regionIsIndependent: Bool
    /// The time modes the device takes, automatic first.
    public let timeModes: [RegionalTimeMode]
    /// Fields whose change restarts the home screen.
    public let homeScreenRestartFields: [RegionalField]
    /// Fields whose change reopens the app under test.
    public let applicationRelaunchFields: [RegionalField]
    /// What the device itself offers to choose from; `nil` when it does not say (offer every value).
    public let supported: RegionalSupport?
    /// Fields the device shows but Trail cannot change.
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
}

/// What the device itself offers to choose from. A `nil` list is one the platform does not restrict; values keep the
/// device's spelling (an iPhone lists `it`, not `it-IT`). `languageRegions` pairs a language with its script (`pt`,
/// `zh-Hans`) with the regions it takes.
public struct RegionalSupport: Codable, Hashable, Sendable {
    public let languages: [String]?
    public let regions: [String]?
    public let languageRegions: [RegionalLanguageRegions]?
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
}

public struct RegionalLanguageRegions: Codable, Hashable, Sendable {
    public let language: String
    public let regions: [String]

    public init(language: String, regions: [String]) {
        self.language = language
        self.regions = regions
    }
}

public struct RegionalSettings: Codable, Hashable, Sendable {
    /// BCP 47, in order of preference.
    public let languages: [String]
    /// ISO 3166-1.
    public let region: String?
    public let timeZone: RegionalTimeZone
    /// The IANA zone in effect (the automatic one resolved).
    public let effectiveTimeZone: String
    public let clock: RegionalClock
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

/// Only the fields set change, together.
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

public struct RegionalEffect: Codable, Hashable, Sendable {
    /// iOS: SpringBoard restarts.
    public let restartsHomeScreen: Bool
    /// The app under test reopens when it was open.
    public let relaunchesApplication: Bool

    public init(restartsHomeScreen: Bool, relaunchesApplication: Bool) {
        self.restartsHomeScreen = restartsHomeScreen
        self.relaunchesApplication = relaunchesApplication
    }

    public var isImmediate: Bool { !restartsHomeScreen && !relaunchesApplication }
}

public struct RegionalApplyReceipt: Codable, Hashable, Sendable {
    public let restartedHomeScreen: Bool
    public let relaunchedApplicationID: String?

    public init(restartedHomeScreen: Bool, relaunchedApplicationID: String?) {
        self.restartedHomeScreen = restartedHomeScreen
        self.relaunchedApplicationID = relaunchedApplicationID
    }
}

public struct RegionalSettingsResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let settings: RegionalSettings
    public let metadata: ResponseMetadata
}

/// A change set applied, or only checked (`dryRun`: no receipt, nothing changed).
public struct RegionalChangeResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    /// Read back after applying; on a dry run, the device as it is.
    public let settings: RegionalSettings
    /// What differed from the device (empty: nothing to do).
    public let pending: RegionalChanges
    public let effect: RegionalEffect
    /// Absent on a dry run.
    public let receipt: RegionalApplyReceipt?
    public let metadata: ResponseMetadata
}

// MARK: - Operations

/// The same operations for the CLI, the MCP server and the Desktop.
public extension TrailClient {
    func regionalSettings(deviceID: String) async throws -> RegionalSettingsResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.regionalSettings(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    /// Applies `changes` together; the app under test reopens with `relaunchArguments` when the
    /// change needs it and it was open.
    func applyRegionalChanges(
        deviceID: String,
        changes: RegionalChanges,
        relaunchArguments: [String] = []
    ) async throws -> RegionalChangeResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.changeRegionalSettings(
                deviceID: deviceID,
                changes: changes,
                relaunchArguments: relaunchArguments,
                dryRun: false,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    /// What `applyRegionalChanges` would do, nothing changed: the daemon validates and predicts.
    func previewRegionalChanges(deviceID: String, changes: RegionalChanges) async throws -> RegionalChangeResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.changeRegionalSettings(
                deviceID: deviceID,
                changes: changes,
                relaunchArguments: [],
                dryRun: true,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }
}

// MARK: - Wire

/// Wire operations of regional settings. Doubles that never exercise them inherit the refusal.
protocol TrailClientRegionalWire: Sendable {
    func regionalSettings(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> RegionalSettingsResult
    func changeRegionalSettings(
        deviceID: String,
        changes: RegionalChanges,
        relaunchArguments: [String],
        dryRun: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> RegionalChangeResult
}

extension TrailClientWire {
    private var regionalWire: any TrailClientRegionalWire {
        get throws {
            guard let wire = self as? any TrailClientRegionalWire else {
                throw TrailClientError(
                    code: .capabilityUnavailable,
                    message: "Language, region and time are unavailable."
                )
            }
            return wire
        }
    }

    func regionalSettings(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> RegionalSettingsResult {
        try await regionalWire.regionalSettings(
            deviceID: deviceID, clientKind: clientKind, clientInstanceID: clientInstanceID
        )
    }

    func changeRegionalSettings(
        deviceID: String,
        changes: RegionalChanges,
        relaunchArguments: [String],
        dryRun: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> RegionalChangeResult {
        try await regionalWire.changeRegionalSettings(
            deviceID: deviceID,
            changes: changes,
            relaunchArguments: relaunchArguments,
            dryRun: dryRun,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID
        )
    }
}

extension OpenAPIWireClient: TrailClientRegionalWire {
    private func regionalKind(_ clientKind: TrailClientKind) -> Components.Schemas.ClientKind {
        Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
    }

    func regionalSettings(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> RegionalSettingsResult {
        do {
            switch try await api.readRegionalSettings(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: regionalKind(clientKind),
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                let metadata = try GeneratedModelMapper.metadata(body.metadata)
                try validateMetadata(metadata)
                return try RegionalSettingsResult(
                    deviceID: body.deviceId,
                    sessionID: body.sessionId,
                    generation: Self.regionalGeneration(body.generation),
                    settings: Self.regionalSettings(body.settings),
                    metadata: metadata
                )
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func changeRegionalSettings(
        deviceID: String,
        changes: RegionalChanges,
        relaunchArguments: [String],
        dryRun: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> RegionalChangeResult {
        do {
            switch try await api.changeRegionalSettings(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: regionalKind(clientKind),
                    clientInstanceId: clientInstanceID,
                    changes: Self.wireChanges(changes),
                    relaunchArguments: relaunchArguments.isEmpty ? nil : relaunchArguments,
                    dryRun: dryRun ? true : nil
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                let metadata = try GeneratedModelMapper.metadata(body.metadata)
                try validateMetadata(metadata)
                guard dryRun == (body.receipt == nil) else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon answered a different regional request (dry run or apply)."
                    )
                }
                return try RegionalChangeResult(
                    deviceID: body.deviceId,
                    sessionID: body.sessionId,
                    generation: Self.regionalGeneration(body.generation),
                    settings: Self.regionalSettings(body.settings),
                    pending: Self.regionalChanges(body.pending),
                    effect: RegionalEffect(
                        restartsHomeScreen: body.effect.restartsHomeScreen,
                        relaunchesApplication: body.effect.relaunchesApplication
                    ),
                    receipt: body.receipt.map {
                        RegionalApplyReceipt(
                            restartedHomeScreen: $0.restartedHomeScreen,
                            relaunchedApplicationID: $0.relaunchedApplicationId
                        )
                    },
                    metadata: metadata
                )
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    // MARK: Mapping

    private static func regionalGeneration(_ value: Int) throws -> UInt64 {
        guard let generation = UInt64(exactly: value), generation > 0 else {
            throw TrailClientError(code: .protocolMismatch, message: "The daemon returned an invalid generation.")
        }
        return generation
    }

    /// The `regional` observation's payload, the same value `regionalSettings(deviceID:)` returns.
    static func regionalSettingsResult(
        _ body: Components.Schemas.RegionalSettingsResponse
    ) throws -> RegionalSettingsResult {
        try RegionalSettingsResult(
            deviceID: body.deviceId,
            sessionID: body.sessionId,
            generation: regionalGeneration(body.generation),
            settings: regionalSettings(body.settings),
            metadata: GeneratedModelMapper.metadata(body.metadata)
        )
    }

    static func regionalSettings(_ source: Components.Schemas.RegionalSettings) throws -> RegionalSettings {
        try RegionalSettings(
            languages: source.languages,
            region: source.region,
            timeZone: regionalTimeZone(source.timeZone),
            effectiveTimeZone: source.effectiveTimeZone,
            clock: regionalClock(source.clock),
            deviceTime: source.deviceTime,
            capabilities: RegionalCapabilities(
                platform: try regionalPlatform(source.capabilities.platform),
                regionIsIndependent: source.capabilities.regionIsIndependent,
                timeModes: source.capabilities.timeModes.map(regionalTimeMode),
                homeScreenRestartFields: source.capabilities.homeScreenRestartFields.map(regionalField),
                applicationRelaunchFields: source.capabilities.applicationRelaunchFields.map(regionalField),
                supported: source.capabilities.supported.map {
                    RegionalSupport(
                        languages: $0.languages,
                        regions: $0.regions,
                        languageRegions: $0.languageRegions?.map {
                            RegionalLanguageRegions(language: $0.language, regions: $0.regions)
                        },
                        timeZones: $0.timeZones
                    )
                },
                readOnlyFields: (source.capabilities.readOnlyFields ?? []).map(regionalField)
            )
        )
    }

    /// A platform this client does not know is a decoding error: guessing one (the Android
    /// Emulator, say) would show the wrong rules for the device.
    private static func regionalPlatform(_ source: Components.Schemas.RegionalPlatform) throws -> RegionalPlatform {
        guard let platform = RegionalPlatform(rawValue: source.rawValue) else {
            throw TrailClientError(
                code: .protocolMismatch,
                message: "The daemon returned an unknown regional platform.",
                details: [.init(key: "platform", value: source.rawValue)]
            )
        }
        return platform
    }

    static func regionalChanges(_ source: Components.Schemas.RegionalChanges) throws -> RegionalChanges {
        try RegionalChanges(
            languages: source.languages,
            region: source.region,
            timeZone: source.timeZone.map(regionalTimeZone),
            clock: source.clock.map(regionalClock)
        )
    }

    static func wireChanges(_ source: RegionalChanges) -> Components.Schemas.RegionalChanges {
        .init(
            languages: source.languages,
            region: source.region,
            timeZone: source.timeZone.map(wireTimeZone),
            clock: source.clock.map { .init(mode: wireTimeMode($0.mode), customTime: $0.customTime) }
        )
    }

    private static func regionalTimeZone(_ source: Components.Schemas.RegionalTimeZone) throws -> RegionalTimeZone {
        if let identifier = source.identifier { return .identifier(identifier) }
        guard source.automatic == true else {
            throw TrailClientError(code: .protocolMismatch, message: "The daemon returned a time zone with no value.")
        }
        return .automatic
    }

    private static func wireTimeZone(_ source: RegionalTimeZone) -> Components.Schemas.RegionalTimeZone {
        switch source {
        case .automatic: .init(automatic: true)
        case .identifier(let identifier): .init(identifier: identifier)
        }
    }

    private static func regionalClock(_ source: Components.Schemas.RegionalClock) -> RegionalClock {
        RegionalClock(mode: regionalTimeMode(source.mode), customTime: source.customTime)
    }

    private static func regionalField(_ source: Components.Schemas.RegionalField) -> RegionalField {
        switch source {
        case .languages: .languages
        case .region: .region
        case .timeZone: .timeZone
        case .applicationTime: .applicationTime
        }
    }

    private static func regionalTimeMode(_ source: Components.Schemas.RegionalTimeMode) -> RegionalTimeMode {
        switch source {
        case .automatic: .automatic
        case .statusBar: .statusBar
        case .application: .application
        case .manual: .manual
        }
    }

    private static func wireTimeMode(_ source: RegionalTimeMode) -> Components.Schemas.RegionalTimeMode {
        switch source {
        case .automatic: .automatic
        case .statusBar: .statusBar
        case .application: .application
        case .manual: .manual
        }
    }
}
