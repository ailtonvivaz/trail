import Foundation

/// What `/v0/observations` topic `platformSetup` carries: one entry per platform plus the host
/// disk. Nothing here is platform-specific in shape: `platform` is data, steps are a generic list.
public struct PlatformSetupSnapshot: Codable, Sendable, Hashable {
    public var platforms: [PlatformSetupEntry]
    public var disk: HostDiskSpace

    public init(platforms: [PlatformSetupEntry], disk: HostDiskSpace) {
        self.platforms = platforms
        self.disk = disk
    }
}

/// Free space on the volume setup downloads land on (`volumeAvailableCapacityForImportantUsage`).
public struct HostDiskSpace: Codable, Sendable, Hashable {
    public var freeBytes: Int64
    public var volume: String

    public init(freeBytes: Int64, volume: String) {
        self.freeBytes = freeBytes
        self.volume = volume
    }
}

public enum PlatformSetupStatus: String, Codable, Sendable, Hashable, CaseIterable {
    case checking
    case ready
    case needsAction = "needs_action"
    case unsupported
}

/// Stable reason codes. Text never travels in the contract: clients map codes to their own copy.
public enum PlatformSetupReason: String, Codable, Sendable, Hashable, CaseIterable {
    case xcodeNotInstalled = "xcode_not_installed"
    case xcodeUnsupported = "xcode_unsupported"
    case xcodeNeedsFirstLaunch = "xcode_needs_first_launch"
    case macOSUnsupported = "macos_unsupported"
    case runtimeMissing = "runtime_missing"
    case deviceMissing = "device_missing"
    /// The platform's command-line tools are missing (the Android SDK's `sdkmanager`).
    case toolsMissing = "tools_missing"
    /// The tools are there but older than the system to set up needs (an emulator below the
    /// system image's dependency).
    case toolsOutdated = "tools_outdated"
}

/// The tool that drives the platform (Xcode 27.2, an Android SDK).
public struct PlatformToolchainFact: Codable, Sendable, Hashable {
    public var name: String
    public var version: String
    public var path: String?
    /// The oldest version of this toolchain Trail supports (iOS: Xcode 26.2); nil when the
    /// platform has no minimum.
    public var minimumVersion: String?

    public init(name: String, version: String, path: String? = nil, minimumVersion: String? = nil) {
        self.name = name
        self.version = version
        self.path = path
        self.minimumVersion = minimumVersion
    }
}

/// The target system image (iOS 27.2 24B114).
public struct PlatformSystemFact: Codable, Sendable, Hashable {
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

/// The device that exists, or that setup would create.
public struct PlatformDeviceFact: Codable, Sendable, Hashable {
    public var name: String
    /// The model identifier a create call needs (a CoreSimulator device type, an AVD profile).
    public var modelID: String?
    public var exists: Bool

    public init(name: String, modelID: String? = nil, exists: Bool) {
        self.name = name
        self.modelID = modelID
        self.exists = exists
    }
}

/// One piece the platform needs, with where it is on this Mac: `xcode` and `runtime` on iOS,
/// `platform-tools` (the adb) and `emulator` on Android. The id is a stable code, not text.
public struct PlatformComponentFact: Codable, Sendable, Hashable {
    public var id: String
    public var installed: Bool
    public var version: String?
    /// The executable or folder in use (the adb Trail resolved: Homebrew's, the SDK's).
    public var path: String?

    public init(id: String, installed: Bool, version: String? = nil, path: String? = nil) {
        self.id = id
        self.installed = installed
        self.version = version
        self.path = path
    }
}

public enum PlatformSetupStepKind: String, Codable, Sendable, Hashable, CaseIterable {
    case download
    case install
    case createDevice = "create_device"
}

public enum PlatformSetupBlock: Codable, Sendable, Hashable {
    case insufficientDisk(needBytes: Int64, freeBytes: Int64)
    case toolchain(reason: PlatformSetupReason)
    /// The device a step would replace or modify is in use by someone else.
    case deviceInUse(deviceID: String)
}

/// A license the user must accept before the platform's packages install.
public struct PlatformSetupLicense: Codable, Sendable, Hashable {
    public var id: String
    public var accepted: Bool

    public init(id: String, accepted: Bool) {
        self.id = id
        self.accepted = accepted
    }
}

public struct PlatformSetupStep: Codable, Sendable, Hashable {
    public var kind: PlatformSetupStepKind
    public var downloadBytes: Int64?
    public var peakDiskBytes: Int64?
    public var blockedBy: PlatformSetupBlock?
    /// The package or component the step works on (an Android SDK package id); nil when the
    /// step has no component (iOS).
    public var component: String?

    public init(
        kind: PlatformSetupStepKind,
        downloadBytes: Int64? = nil,
        peakDiskBytes: Int64? = nil,
        blockedBy: PlatformSetupBlock? = nil,
        component: String? = nil
    ) {
        self.component = component
        self.kind = kind
        self.downloadBytes = downloadBytes
        self.peakDiskBytes = peakDiskBytes
        self.blockedBy = blockedBy
    }
}

public enum PlatformSetupPhase: String, Codable, Sendable, Hashable, CaseIterable {
    case preparing
    case downloading
    case waitingNetwork = "waiting_network"
    case stalled
    case installing
    case creating
    case cancelling
}

public enum PlatformSetupFailureClass: String, Codable, Sendable, Hashable, CaseIterable {
    case network
    case server
    case timeout
    case disk
    case tool
    /// A downloaded file failed its checksum or signature.
    case integrity
    case unknown
}

public enum PlatformSetupOutcome: Codable, Sendable, Hashable {
    case succeeded
    case cancelled
    case failed(PlatformSetupFailureClass)
    case interrupted
}

public struct PlatformSetupJobState: Codable, Sendable, Hashable {
    public var id: String
    public var platform: DevicePlatform
    public var steps: [PlatformSetupStepKind]
    public var phase: PlatformSetupPhase
    public var outcome: PlatformSetupOutcome?
    public var bytesDone: Int64?
    public var bytesTotal: Int64?
    public var bytesPerSecond: Double?
    public var consecutiveFailures: Int
    public var startedAt: Date
    public var updatedAt: Date
    /// Index into `steps` of the step running now; nil before the first step starts.
    public var stepIndex: Int?
    /// Whether a cancelled or failed run resumes the partial download instead of starting over.
    public var resumable: Bool
    /// Bytes already on disk when the running download resumed; nil when it started from zero.
    public var bytesResumedFrom: Int64?

    public init(
        id: String,
        platform: DevicePlatform,
        steps: [PlatformSetupStepKind],
        phase: PlatformSetupPhase,
        outcome: PlatformSetupOutcome? = nil,
        bytesDone: Int64? = nil,
        bytesTotal: Int64? = nil,
        bytesPerSecond: Double? = nil,
        consecutiveFailures: Int = 0,
        startedAt: Date,
        updatedAt: Date,
        stepIndex: Int? = nil,
        resumable: Bool = false,
        bytesResumedFrom: Int64? = nil
    ) {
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

/// A device model a new device can be created from (a CoreSimulator device type, an AVD profile).
public struct PlatformSetupModel: Codable, Sendable, Hashable {
    /// What `start` takes as `model`.
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// A system version a new device can run, installed or downloadable.
public struct PlatformSetupSystem: Codable, Sendable, Hashable {
    /// The version people read (`27.2`, `16`).
    public var version: String
    /// What `start` takes to pick this system: the iOS runtime build, the Android API level.
    public var build: String?
    public var installed: Bool
    /// The download size when it is not installed and the size is known.
    public var downloadBytes: Int64?
    /// Why the toolchain cannot run this system (needs another Xcode); nil when it can.
    public var unsupportedReason: PlatformSetupReason?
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
        unsupportedReason: PlatformSetupReason? = nil,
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

/// What a "new device" sheet offers: the models and the systems, newest first.
public struct PlatformSetupCatalog: Codable, Sendable, Hashable {
    public var models: [PlatformSetupModel]
    public var systems: [PlatformSetupSystem]

    public init(models: [PlatformSetupModel] = [], systems: [PlatformSetupSystem] = []) {
        self.models = models
        self.systems = systems
    }
}

public struct PlatformSetupEntry: Codable, Sendable, Hashable {
    public var platform: DevicePlatform
    public var status: PlatformSetupStatus
    public var reason: PlatformSetupReason?
    public var toolchain: PlatformToolchainFact?
    public var system: PlatformSystemFact?
    public var device: PlatformDeviceFact?
    public var plan: [PlatformSetupStep]
    public var job: PlatformSetupJobState?
    /// Licenses the plan needs accepted; empty when none (iOS).
    public var licenses: [PlatformSetupLicense]
    /// The models and systems a new device can be made from; nil while the toolchain is missing.
    public var catalog: PlatformSetupCatalog?
    /// The pieces of the platform and where each one is; empty while the toolchain is unknown.
    public var components: [PlatformComponentFact]

    public init(
        platform: DevicePlatform,
        status: PlatformSetupStatus,
        reason: PlatformSetupReason? = nil,
        toolchain: PlatformToolchainFact? = nil,
        system: PlatformSystemFact? = nil,
        device: PlatformDeviceFact? = nil,
        plan: [PlatformSetupStep] = [],
        job: PlatformSetupJobState? = nil,
        licenses: [PlatformSetupLicense] = [],
        catalog: PlatformSetupCatalog? = nil,
        components: [PlatformComponentFact] = []
    ) {
        self.components = components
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

/// What a provider reports while it runs one step.
public struct PlatformSetupProgress: Sendable, Hashable {
    public var phase: PlatformSetupPhase
    public var bytesDone: Int64?
    public var bytesTotal: Int64?
    /// Set when a download resumed a partial file: the bytes that were already on disk.
    public var resumedFromBytes: Int64?

    public init(
        phase: PlatformSetupPhase,
        bytesDone: Int64? = nil,
        bytesTotal: Int64? = nil,
        resumedFromBytes: Int64? = nil
    ) {
        self.resumedFromBytes = resumedFromBytes
        self.phase = phase
        self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal
    }
}

/// Inputs of `PlatformSetupProvider.run`, all optional: the provider derives the defaults.
public struct PlatformSetupRunInput: Sendable, Hashable {
    public var build: String?
    public var deviceTypeID: String?
    public var deviceName: String?
    /// The package or component of the step (`PlatformSetupStep.component`).
    public var component: String?
    /// The license ids the caller accepted for this run.
    public var acceptedLicenses: [String]
    /// The system version to set up (an Android API level, an iOS version); nil for the default.
    public var systemVersion: String?
    /// Component ids to set up alone (`platform-tools`), instead of the platform's whole plan;
    /// empty for the default plan. Never combined with the add-device fields.
    public var components: [String]

    /// Whether the caller asked for one more device of a model, a system or a name, even when the
    /// platform is ready: the plan is then that combination's download, install and create.
    public var isAddDeviceRequest: Bool {
        deviceTypeID != nil || systemVersion != nil || deviceName != nil
    }

    public init(
        build: String? = nil,
        deviceTypeID: String? = nil,
        deviceName: String? = nil,
        component: String? = nil,
        acceptedLicenses: [String] = [],
        systemVersion: String? = nil,
        components: [String] = []
    ) {
        self.components = components
        self.component = component
        self.acceptedLicenses = acceptedLicenses
        self.systemVersion = systemVersion
        self.build = build
        self.deviceTypeID = deviceTypeID
        self.deviceName = deviceName
    }
}

/// One per platform. Detection is always recomputed (never remembered); `run` is cancellable
/// through the calling `Task`.
public protocol PlatformSetupProvider: Sendable {
    var platform: DevicePlatform { get }
    /// The entry without a job; the service attaches the job.
    func detect() async -> PlatformSetupEntry
    /// The entry for what `start` asked for (a system build, a model, a version) instead of the
    /// platform's default; the service plans from it. Defaults to `detect()`.
    func detect(requested: PlatformSetupRunInput) async -> PlatformSetupEntry
    /// Signals that `detect()` may now answer differently.
    func changes() -> AsyncStream<Void>
    func run(
        _ step: PlatformSetupStepKind,
        input: PlatformSetupRunInput,
        progress: @escaping @Sendable (PlatformSetupProgress) -> Void
    ) async throws
    /// The text of a license `PlatformSetupEntry.licenses` lists. Providers without licenses
    /// keep the default, which answers `target_not_found`.
    func licenseText(id: String) async throws -> String
    /// Called once after a run the person cancelled (never after a quit, a restart or a
    /// failure, which may resume): drop whatever partial download the provider kept.
    func discardPartialWork() async
    /// Free bytes on the volume this platform's downloads land on, when that is not the host's
    /// startup volume (the Android SDK may live on another disk). Nil: the service uses `/`.
    func freeDiskBytes() async -> Int64?
    /// Called once when a job's whole step sequence ended (success, failure or cancel): drop
    /// whatever the provider kept across steps (an aggregate progress base).
    func runEnded() async
    /// The component ids `start` may ask for alone (`PlatformSetupRunInput.components`); none by
    /// default.
    var supportedComponents: [String] { get }
}

extension PlatformSetupProvider {
    public func discardPartialWork() async {}

    public func freeDiskBytes() async -> Int64? { nil }

    public func runEnded() async {}

    public var supportedComponents: [String] { [] }

    public func detect(requested: PlatformSetupRunInput) async -> PlatformSetupEntry {
        await detect()
    }

    public func licenseText(id: String) async throws -> String {
        throw TrailError(
            code: .targetNotFound,
            message: "This platform has no license with that id.",
            details: [.init(key: "platform", value: platform.rawValue), .init(key: "id", value: id)]
        )
    }
}
