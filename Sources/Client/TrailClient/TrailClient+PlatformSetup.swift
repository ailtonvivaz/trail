import Foundation
import TrailAPITypes

// Platform setup: what each platform needs before it has a device (iOS: the Xcode toolchain, the
// Simulator runtime, a simulator) and the daemon-owned job that gets it there. One document for
// the Desktop, the CLI and the MCP; changes arrive on the `platformSetup` topic. Text never
// travels: clients map the codes to their own copy.

public enum TrailPlatformSetupStatus: String, Codable, Hashable, Sendable, CaseIterable {
    case checking
    case ready
    case needsAction = "needs_action"
    case unsupported
}

public enum TrailPlatformSetupReason: String, Codable, Hashable, Sendable, CaseIterable {
    case xcodeNotInstalled = "xcode_not_installed"
    case xcodeUnsupported = "xcode_unsupported"
    case xcodeNeedsFirstLaunch = "xcode_needs_first_launch"
    case macOSUnsupported = "macos_unsupported"
    case runtimeMissing = "runtime_missing"
    case deviceMissing = "device_missing"
    case toolsMissing = "tools_missing"
    case toolsOutdated = "tools_outdated"
    // An iPhone by cable on Windows: never this Mac's own setup.
    case appleUSBServiceMissing = "apple_usb_service_missing"
    case appleUSBServiceStopped = "apple_usb_service_stopped"
    case administratorUnreachable = "administrator_unreachable"
}

public enum TrailPlatformSetupStepKind: String, Codable, Hashable, Sendable, CaseIterable {
    case download
    case install
    case createDevice = "create_device"
    case remove
}

public enum TrailPlatformSetupPhase: String, Codable, Hashable, Sendable, CaseIterable {
    case preparing
    case downloading
    case waitingNetwork = "waiting_network"
    case stalled
    case installing
    case creating
    case cancelling
}

public enum TrailPlatformSetupFailureClass: String, Codable, Hashable, Sendable, CaseIterable {
    case network
    case server
    case timeout
    case disk
    case tool
    case integrity
    /// Open app instances use the component.
    case inUse = "in_use"
    case unknown
}

public enum TrailPlatformSetupOutcome: Codable, Hashable, Sendable {
    case succeeded
    case cancelled
    case failed(TrailPlatformSetupFailureClass)
    case interrupted
}

public enum TrailPlatformSetupBlock: Codable, Hashable, Sendable {
    case insufficientDisk(needBytes: Int64, freeBytes: Int64)
    case toolchain(reason: TrailPlatformSetupReason)
    case deviceInUse(deviceID: String)
}

/// A license the person accepts before the platform's packages install.
public struct TrailPlatformSetupLicense: Codable, Hashable, Sendable {
    public var id: String
    public var accepted: Bool

    public init(id: String, accepted: Bool) {
        self.id = id
        self.accepted = accepted
    }
}

/// The text of one license, to show before accepting.
public struct TrailPlatformSetupLicenseText: Codable, Hashable, Sendable {
    public var id: String
    public var text: String

    public init(id: String, text: String) {
        self.id = id
        self.text = text
    }
}

public struct TrailPlatformToolchain: Codable, Hashable, Sendable {
    public var name: String
    public var version: String
    public var path: String?
    /// The oldest version Trail supports (iOS: Xcode 26.2); nil when the platform has no minimum.
    public var minimumVersion: String?

    public init(name: String, version: String, path: String? = nil, minimumVersion: String? = nil) {
        self.name = name
        self.version = version
        self.path = path
        self.minimumVersion = minimumVersion
    }
}

public struct TrailPlatformSystem: Codable, Hashable, Sendable {
    public var name: String
    public var version: String
    public var build: String?
    public var installed: Bool

    public init(name: String, version: String, build: String? = nil, installed: Bool) {
        self.name = name
        self.version = version
        self.build = build
        self.installed = installed
    }
}

public struct TrailPlatformSetupDevice: Codable, Hashable, Sendable {
    public var name: String
    public var modelID: String?
    public var exists: Bool

    public init(name: String, modelID: String? = nil, exists: Bool) {
        self.name = name
        self.modelID = modelID
        self.exists = exists
    }
}

public struct TrailPlatformSetupStep: Codable, Hashable, Sendable {
    public var kind: TrailPlatformSetupStepKind
    public var downloadBytes: Int64?
    public var peakDiskBytes: Int64?
    public var blockedBy: TrailPlatformSetupBlock?
    /// The package or component the step works on (an Android SDK package id); nil on iOS.
    public var component: String?

    public init(
        kind: TrailPlatformSetupStepKind,
        downloadBytes: Int64? = nil,
        peakDiskBytes: Int64? = nil,
        blockedBy: TrailPlatformSetupBlock? = nil,
        component: String? = nil
    ) {
        self.component = component
        self.kind = kind
        self.downloadBytes = downloadBytes
        self.peakDiskBytes = peakDiskBytes
        self.blockedBy = blockedBy
    }
}

public struct TrailPlatformSetupJob: Codable, Hashable, Sendable {
    public var id: String
    public var platform: DevicePlatform
    public var steps: [TrailPlatformSetupStepKind]
    public var phase: TrailPlatformSetupPhase
    /// Nil while the job runs.
    public var outcome: TrailPlatformSetupOutcome?
    public var bytesDone: Int64?
    public var bytesTotal: Int64?
    /// Only after a steady window of progress.
    public var bytesPerSecond: Double?
    public var consecutiveFailures: Int
    public var startedAt: Date
    public var updatedAt: Date
    /// Index into `steps` of the running step; nil before the first step starts.
    public var stepIndex: Int?
    /// Whether a cancelled or failed run resumes the partial download.
    public var resumable: Bool
    /// Bytes already on disk when the running download resumed; nil when it started from zero.
    public var bytesResumedFrom: Int64?
    /// The optional component this job installs or removes; nil for the platform's own setup.
    public var component: String?

    public init(
        id: String,
        platform: DevicePlatform,
        steps: [TrailPlatformSetupStepKind],
        phase: TrailPlatformSetupPhase,
        outcome: TrailPlatformSetupOutcome? = nil,
        bytesDone: Int64? = nil,
        bytesTotal: Int64? = nil,
        bytesPerSecond: Double? = nil,
        consecutiveFailures: Int = 0,
        startedAt: Date,
        updatedAt: Date,
        stepIndex: Int? = nil,
        resumable: Bool = false,
        bytesResumedFrom: Int64? = nil,
        component: String? = nil
    ) {
        self.component = component
        self.stepIndex = stepIndex
        self.resumable = resumable
        self.bytesResumedFrom = bytesResumedFrom
        self.id = id
        self.platform = platform
        self.steps = steps
        self.phase = phase
        self.outcome = outcome
        self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal
        self.bytesPerSecond = bytesPerSecond
        self.consecutiveFailures = consecutiveFailures
        self.startedAt = startedAt
        self.updatedAt = updatedAt
    }
}

/// A device model a new device can be made from.
public struct TrailPlatformSetupModel: Codable, Hashable, Sendable {
    /// What `startPlatformSetup(model:)` takes.
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// A system version a new device can run, installed or downloadable.
public struct TrailPlatformSetupSystem: Codable, Hashable, Sendable {
    public var version: String
    /// What picks it in `startPlatformSetup`: the iOS runtime build (`build`), the Android API
    /// level (`systemVersion`).
    public var build: String?
    public var installed: Bool
    public var downloadBytes: Int64?
    /// Why the toolchain cannot run it (needs another Xcode); nil when it can.
    public var unsupportedReason: TrailPlatformSetupReason?
    /// The catalog models this system can run; nil when every model works on it.
    public var modelIDs: [String]?

    private enum CodingKeys: String, CodingKey {
        case version, build, installed, downloadBytes, unsupportedReason
        case modelIDs = "modelIds"
    }

    public init(
        version: String,
        build: String? = nil,
        installed: Bool,
        downloadBytes: Int64? = nil,
        unsupportedReason: TrailPlatformSetupReason? = nil,
        modelIDs: [String]? = nil
    ) {
        self.modelIDs = modelIDs
        self.version = version
        self.build = build
        self.installed = installed
        self.downloadBytes = downloadBytes
        self.unsupportedReason = unsupportedReason
    }
}

/// What a new-device sheet offers, newest first.
public struct TrailPlatformSetupCatalog: Codable, Hashable, Sendable {
    public var models: [TrailPlatformSetupModel]
    public var systems: [TrailPlatformSetupSystem]

    public init(models: [TrailPlatformSetupModel] = [], systems: [TrailPlatformSetupSystem] = []) {
        self.models = models
        self.systems = systems
    }
}

/// A specific package the host can install separately from the platform's default plan.
public struct TrailComponentDistribution: Codable, Hashable, Sendable {
    public var version: String
    public var source: String
    public var licenseID: String
    public var downloadBytes: Int64
    public var managed: Bool

    public init(version: String, source: String, licenseID: String, downloadBytes: Int64, managed: Bool) {
        self.version = version
        self.source = source
        self.licenseID = licenseID
        self.downloadBytes = downloadBytes
        self.managed = managed
    }
}

/// One piece of the platform and where it is on this Mac (`xcode`, `runtime`, `platform-tools`,
/// `emulator`); the `platform-tools` path is the adb in use.
public struct TrailPlatformComponent: Codable, Hashable, Sendable {
    public var id: String
    public var installed: Bool
    public var version: String?
    public var path: String?
    public var distribution: TrailComponentDistribution?

    public init(
        id: String,
        installed: Bool,
        version: String? = nil,
        path: String? = nil,
        distribution: TrailComponentDistribution? = nil
    ) {
        self.distribution = distribution
        self.id = id
        self.installed = installed
        self.version = version
        self.path = path
    }
}

public struct TrailPlatformSetupEntry: Codable, Hashable, Sendable {
    public var platform: DevicePlatform
    public var status: TrailPlatformSetupStatus
    public var reason: TrailPlatformSetupReason?
    public var toolchain: TrailPlatformToolchain?
    public var system: TrailPlatformSystem?
    public var device: TrailPlatformSetupDevice?
    /// What a start would do now, in order; empty when ready.
    public var plan: [TrailPlatformSetupStep]
    public var job: TrailPlatformSetupJob?
    /// The last job of each optional component, which runs beside the platform's own.
    public var componentJobs: [TrailPlatformSetupJob]
    /// Licenses the plan needs accepted; empty when none.
    public var licenses: [TrailPlatformSetupLicense]
    /// The models and systems a new device can be made from; nil while the toolchain is missing.
    public var catalog: TrailPlatformSetupCatalog?
    /// Optional components may be available even when the platform toolchain is missing.
    public var components: [TrailPlatformComponent]

    public init(
        platform: DevicePlatform,
        status: TrailPlatformSetupStatus,
        reason: TrailPlatformSetupReason? = nil,
        toolchain: TrailPlatformToolchain? = nil,
        system: TrailPlatformSystem? = nil,
        device: TrailPlatformSetupDevice? = nil,
        plan: [TrailPlatformSetupStep] = [],
        job: TrailPlatformSetupJob? = nil,
        licenses: [TrailPlatformSetupLicense] = [],
        catalog: TrailPlatformSetupCatalog? = nil,
        components: [TrailPlatformComponent] = [],
        componentJobs: [TrailPlatformSetupJob] = []
    ) {
        self.components = components
        self.componentJobs = componentJobs
        self.catalog = catalog
        self.licenses = licenses
        self.platform = platform
        self.status = status
        self.reason = reason
        self.toolchain = toolchain
        self.system = system
        self.device = device
        self.plan = plan
        self.job = job
    }
}

public struct TrailPlatformSetupDisk: Codable, Hashable, Sendable {
    public var freeBytes: Int64
    public var volume: String

    public init(freeBytes: Int64, volume: String) {
        self.freeBytes = freeBytes
        self.volume = volume
    }
}

public struct TrailPlatformSetupSnapshot: Codable, Hashable, Sendable {
    public var platforms: [TrailPlatformSetupEntry]
    public var disk: TrailPlatformSetupDisk

    public init(platforms: [TrailPlatformSetupEntry], disk: TrailPlatformSetupDisk) {
        self.platforms = platforms
        self.disk = disk
    }
}

/// Why the setup state could not be read: the daemon's code and message when it answered, else a fixed
/// sentence. Never the raw error of the transport, which can carry paths or addresses.
public struct TrailPlatformSetupUnavailable: Codable, Hashable, Sendable {
    public var code: String
    public var message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public init(error: any Error) {
        if let error = error as? TrailClientError {
            let line = error.message.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            self.init(code: error.code.rawValue, message: String(line.prefix(200)))
        } else {
            self.init(code: TrailClientErrorCode.internal.rawValue, message: "The setup state could not be read.")
        }
    }
}

extension TrailClient {
    /// Every platform's needs, plan and job, with the free disk space.
    public func platformSetup() async throws -> TrailPlatformSetupSnapshot {
        try await withEnsuredHostWire {
            try await $0.platformSetup()
        }
    }

    /// Starts the platform's plan as a daemon-owned job, or answers the one already running.
    /// Without `confirm` the daemon refuses with `confirmation_required` and the plan in the details.
    /// Use `components` to install just `platform-tools` or `app-instance`.
    @discardableResult
    public func startPlatformSetup(
        platform: DevicePlatform,
        confirm: Bool,
        build: String? = nil,
        model: String? = nil,
        acceptedLicenses: [String] = [],
        systemVersion: String? = nil,
        deviceName: String? = nil,
        components: [String] = []
    ) async throws -> TrailPlatformSetupJob {
        try await withEnsuredHostWire {
            try await $0.startPlatformSetup(
                platform: platform,
                confirm: confirm,
                build: build,
                model: model,
                acceptedLicenses: acceptedLicenses,
                systemVersion: systemVersion,
                deviceName: deviceName,
                components: components
            )
        }
    }

    /// Removes an optional component managed by this host.
    @discardableResult
    public func removePlatformComponent(
        platform: DevicePlatform,
        component: String,
        confirm: Bool
    ) async throws -> TrailPlatformSetupJob {
        try await withEnsuredHostWire {
            try await $0.removePlatformComponent(platform: platform, component: component, confirm: confirm)
        }
    }

    /// The text of a license the platform's entry lists. An unknown id fails `target_not_found`.
    public func platformSetupLicense(
        platform: DevicePlatform,
        id: String
    ) async throws -> TrailPlatformSetupLicenseText {
        try await withEnsuredHostWire {
            try await $0.platformSetupLicense(platform: platform, id: id)
        }
    }

    /// Cancels the running job of the platform, or of one of its optional components; nil when none ran.
    @discardableResult
    public func cancelPlatformSetup(
        platform: DevicePlatform, component: String? = nil
    ) async throws -> TrailPlatformSetupJob? {
        try await withEnsuredHostWire {
            try await $0.cancelPlatformSetup(platform: platform, component: component)
        }
    }

    /// Detects every platform again now (Check Again, the app became active).
    @discardableResult
    public func detectPlatformSetup() async throws -> TrailPlatformSetupSnapshot {
        try await withEnsuredHostWire {
            try await $0.detectPlatformSetup()
        }
    }
}

extension TrailObservationTopic where Value == TrailPlatformSetupSnapshot {
    /// What each platform needs and every setup job: the snapshot on subscribe and every change,
    /// from any surface.
    public static var platformSetup: TrailObservationTopic<TrailPlatformSetupSnapshot> {
        TrailObservationTopic(name: "platformSetup", wire: Components.Schemas.PlatformSetupResponse.self) {
            try PlatformSetupWireMapper.snapshot($0)
        }
    }
}

enum PlatformSetupWireMapper {
    static func snapshot(_ source: Components.Schemas.PlatformSetupResponse) throws -> TrailPlatformSetupSnapshot {
        try TrailPlatformSetupSnapshot(
            platforms: source.platforms.map(entry),
            disk: TrailPlatformSetupDisk(freeBytes: source.disk.freeBytes, volume: source.disk.volume)
        )
    }

    static func entry(_ source: Components.Schemas.PlatformSetupEntry) throws -> TrailPlatformSetupEntry {
        guard let platform = DevicePlatform(rawValue: source.platform.rawValue),
              let status = TrailPlatformSetupStatus(rawValue: source.status.rawValue)
        else {
            throw GeneratedModelMapper.invalidOutputValue("platformSetup.platform")
        }
        let reason = try source.reason.map { wire in
            guard let reason = TrailPlatformSetupReason(rawValue: wire.rawValue) else {
                throw GeneratedModelMapper.invalidOutputValue("platformSetup.reason")
            }
            return reason
        }
        return try TrailPlatformSetupEntry(
            platform: platform,
            status: status,
            reason: reason,
            toolchain: source.toolchain.map {
                TrailPlatformToolchain(
                    name: $0.name, version: $0.version, path: $0.path, minimumVersion: $0.minimumVersion
                )
            },
            system: source.system.map {
                TrailPlatformSystem(name: $0.name, version: $0.version, build: $0.build, installed: $0.installed)
            },
            device: source.device.map {
                TrailPlatformSetupDevice(name: $0.name, modelID: $0.modelId, exists: $0.exists)
            },
            plan: source.plan.map(step),
            job: source.job.map(job),
            licenses: (source.licenses ?? []).map {
                TrailPlatformSetupLicense(id: $0.id, accepted: $0.accepted)
            },
            catalog: source.catalog.map(catalog),
            components: (source.components ?? []).map {
                TrailPlatformComponent(
                    id: $0.id, installed: $0.installed, version: $0.version, path: $0.path,
                    distribution: $0.distribution.map {
                        TrailComponentDistribution(
                            version: $0.version, source: $0.source, licenseID: $0.licenseId,
                            downloadBytes: $0.downloadBytes, managed: $0.managed
                        )
                    }
                )
            },
            componentJobs: (source.componentJobs ?? []).map(job)
        )
    }

    static func catalog(_ source: Components.Schemas.PlatformSetupCatalog) throws -> TrailPlatformSetupCatalog {
        try TrailPlatformSetupCatalog(
            models: source.models.map { TrailPlatformSetupModel(id: $0.id, name: $0.name) },
            systems: source.systems.map { system in
                let reason = try system.unsupportedReason.map { wire in
                    guard let reason = TrailPlatformSetupReason(rawValue: wire.rawValue) else {
                        throw GeneratedModelMapper.invalidOutputValue("platformSetup.catalog.unsupportedReason")
                    }
                    return reason
                }
                return TrailPlatformSetupSystem(
                    version: system.version,
                    build: system.build,
                    installed: system.installed,
                    downloadBytes: system.downloadBytes,
                    unsupportedReason: reason,
                    modelIDs: system.modelIds
                )
            }
        )
    }

    static func step(_ source: Components.Schemas.PlatformSetupStep) throws -> TrailPlatformSetupStep {
        guard let kind = TrailPlatformSetupStepKind(rawValue: source.kind.rawValue) else {
            throw GeneratedModelMapper.invalidOutputValue("platformSetup.step.kind")
        }
        return try TrailPlatformSetupStep(
            kind: kind,
            downloadBytes: source.downloadBytes,
            peakDiskBytes: source.peakDiskBytes,
            blockedBy: source.blockedBy.map(block),
            component: source.component
        )
    }

    static func block(_ source: Components.Schemas.PlatformSetupBlock) throws -> TrailPlatformSetupBlock {
        switch source.kind.rawValue {
        case "insufficient_disk":
            guard let need = source.needBytes, let free = source.freeBytes else {
                throw GeneratedModelMapper.invalidOutputValue("platformSetup.blockedBy")
            }
            return .insufficientDisk(needBytes: need, freeBytes: free)
        case "toolchain":
            guard let reason = source.reason.flatMap({ TrailPlatformSetupReason(rawValue: $0.rawValue) }) else {
                throw GeneratedModelMapper.invalidOutputValue("platformSetup.blockedBy.reason")
            }
            return .toolchain(reason: reason)
        case "device_in_use":
            guard let deviceID = source.deviceId else {
                throw GeneratedModelMapper.invalidOutputValue("platformSetup.blockedBy.deviceId")
            }
            return .deviceInUse(deviceID: deviceID)
        default:
            throw GeneratedModelMapper.invalidOutputValue("platformSetup.blockedBy.kind")
        }
    }

    static func job(_ source: Components.Schemas.PlatformSetupJob) throws -> TrailPlatformSetupJob {
        guard let platform = DevicePlatform(rawValue: source.platform.rawValue),
              let phase = TrailPlatformSetupPhase(rawValue: source.phase.rawValue)
        else {
            throw GeneratedModelMapper.invalidOutputValue("platformSetup.job")
        }
        let steps = try source.steps.map { wire in
            guard let kind = TrailPlatformSetupStepKind(rawValue: wire.rawValue) else {
                throw GeneratedModelMapper.invalidOutputValue("platformSetup.job.steps")
            }
            return kind
        }
        let outcome = try jobOutcome(source.outcome, failureClass: source.failureClass)
        return TrailPlatformSetupJob(
            id: source.id,
            platform: platform,
            steps: steps,
            phase: phase,
            outcome: outcome,
            bytesDone: source.bytesDone,
            bytesTotal: source.bytesTotal,
            bytesPerSecond: source.bytesPerSecond,
            consecutiveFailures: source.consecutiveFailures,
            startedAt: Date(timeIntervalSince1970: Double(source.startedAtMilliseconds) / 1000),
            updatedAt: Date(timeIntervalSince1970: Double(source.updatedAtMilliseconds) / 1000),
            stepIndex: source.stepIndex,
            resumable: source.resumable ?? false,
            bytesResumedFrom: source.bytesResumedFrom,
            component: source.component
        )
    }

    private static func jobOutcome(
        _ outcome: Components.Schemas.PlatformSetupOutcome?,
        failureClass: Components.Schemas.PlatformSetupFailureClass?
    ) throws -> TrailPlatformSetupOutcome? {
        guard let outcome else { return nil }
        switch outcome.rawValue {
        case "succeeded": return .succeeded
        case "cancelled": return .cancelled
        case "interrupted": return .interrupted
        case "failed":
            guard let failure = failureClass.flatMap({ TrailPlatformSetupFailureClass(rawValue: $0.rawValue) }) else {
                throw GeneratedModelMapper.invalidOutputValue("platformSetup.job.failureClass")
            }
            return .failed(failure)
        default:
            throw GeneratedModelMapper.invalidOutputValue("platformSetup.job.outcome")
        }
    }

    // MARK: Client to wire

    static func wirePlatform(_ platform: DevicePlatform) -> Components.Schemas.DevicePlatform {
        switch platform {
        case .ios: .ios
        case .android: .android
        }
    }
}
