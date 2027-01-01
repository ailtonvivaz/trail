import Foundation
import TrailInstallation
import TrailLogging

public struct TrailProtocolVersion: Codable, Hashable, Sendable, CustomStringConvertible {
    public let major: UInt16
    public let minor: UInt16

    public init(major: UInt16, minor: UInt16) {
        self.major = major
        self.minor = minor
    }

    public static let current = TrailProtocolVersion(major: 0, minor: 12)

    /// The oldest version this client still speaks to another Mac, which may not be updated yet.
    /// The daemon on this Mac is always `current`.
    public static let minimum = TrailProtocolVersion(major: 0, minor: 5)

    public var description: String { "\(major).\(minor)" }
}

extension TrailProtocolVersion: Comparable {
    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor) < (rhs.major, rhs.minor)
    }

    /// `major.minor`, as the protocol header carries it; nil for anything else.
    init?(header: String) {
        let parts = header.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let major = UInt16(parts[0]), let minor = UInt16(parts[1]) else { return nil }
        self.init(major: major, minor: minor)
    }
}

public struct ResponseMetadata: Codable, Hashable, Sendable {
    public let protocolVersion: TrailProtocolVersion
    public let correlationID: String

    public init(protocolVersion: TrailProtocolVersion, correlationID: String) {
        self.protocolVersion = protocolVersion
        self.correlationID = correlationID
    }

    private enum CodingKeys: String, CodingKey {
        case protocolVersion
        case correlationID = "correlationId"
    }
}

public enum TrailClientKind: String, Codable, Hashable, Sendable, CaseIterable {
    case cli
    case desktop
    case mcp
    /// Trail Mobile on iPhone or iPad.
    case remote
    case test
    case unknown
    /// The daemon's own work. Only ever read back (a Session's owners); the daemon
    /// refuses a request that claims it.
    case daemon
}

public enum TrailClientErrorCode: String, Codable, Hashable, Sendable, CaseIterable {
    case invalidArgument = "invalid_argument"
    case unauthenticated
    case forbidden
    case protocolMismatch = "protocol_mismatch"
    case daemonUnavailable = "daemon_unavailable"
    case hostTransportUnavailable = "host_transport_unavailable"
    case deviceNotFound = "device_not_found"
    case deviceAmbiguous = "device_ambiguous"
    case deviceNotReady = "device_not_ready"
    case deviceChanged = "device_changed"
    case deviceIdentityConflict = "device_identity_conflict"
    case capabilityUnavailable = "capability_unavailable"
    case applicationNotForeground = "application_not_foreground"
    case applicationContextChanged = "application_context_changed"
    case applicationNotRunning = "application_not_running"
    case applicationNotInstalled = "application_not_installed"
    /// The target app crashed during the action or wait; details carry `crashId`.
    case applicationCrashed = "application_crashed"
    /// The target app is not responding (Android declared an ANR); details carry `crashId`.
    case applicationNotResponding = "application_not_responding"
    case targetNotFound = "target_not_found"
    case targetAmbiguous = "target_ambiguous"
    case targetNotActionable = "target_not_actionable"
    case inputUnsupported = "input_unsupported"
    case actionOutcomeUnknown = "action_outcome_unknown"
    /// A `fill` ran and the field holds neither the text nor a masked form of it. Details carry
    /// `expected` and `observed`. Read the screen before acting again: the fill already ran.
    /// A system surface (permission dialog, SpringBoard alert) covers the application and the
    /// element target is not in it. Detail `systemOwner` names who draws it. Its
    /// elements are in the snapshot; act on one of them. Trail never acts on it by itself.
    case systemOverlayPresent = "system_overlay_present"
    case runnerBuildFailed = "runner_build_failed"
    case runnerInstallFailed = "runner_install_failed"
    case runnerUnavailable = "runner_unavailable"
    case runnerIncompatible = "runner_incompatible"
    case unsupportedCaptureFormat = "unsupported_capture_format"
    /// The action needs a Simulator service that is off; it did not run.
    case simulatorFeatureDisabled = "simulator_feature_disabled"
    case screenReaderStateMismatch = "screen_reader_state_mismatch"
    case claimConflict = "claim_conflict"
    case deviceControlConflict = "device_control_conflict"
    case deviceInUse = "device_in_use"
    /// The operation needs a device this Trail is using: stop that use first.
    case deviceInUseByThisTrail = "device_in_use_by_this_trail"
    /// The operation needs the person's confirmation and did not run. Details carry
    /// `effect`, `scope` and `summary`.
    case confirmationRequired = "confirmation_required"
    /// A setup needs licenses accepted first; detail `licenses` lists the ids, comma-separated.
    case licenseRequired = "license_required"
    case sessionStale = "session_stale"
    case observationStale = "observation_stale"
    /// A scroll found nothing that scrolls (J3).
    case scrollContainerNotFound = "scroll_container_not_found"
    case cancelled
    case timeout
    case `internal`
}

public struct TrailErrorDetail: Codable, Hashable, Sendable {
    public let key: String
    public let value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

public struct TrailClientError: Error, Codable, Hashable, Sendable, CustomStringConvertible,
    LocalizedError
{
    public let code: TrailClientErrorCode
    public let message: String
    public let retryable: Bool
    public let correlationID: String
    public let details: [TrailErrorDetail]
    public let causes: [TrailClientErrorCode]

    public init(
        code: TrailClientErrorCode,
        message: String,
        retryable: Bool = false,
        correlationID: String = "client",
        details: [TrailErrorDetail] = [],
        causes: [TrailClientErrorCode] = [],
    ) {
        self.code = code
        self.message = message
        self.retryable = retryable
        self.correlationID = correlationID
        self.details = details
        self.causes = causes
    }

    public var description: String { "\(code.rawValue): \(message)" }
    public var errorDescription: String? { description }

    private enum CodingKeys: String, CodingKey {
        case code
        case message
        case retryable
        case correlationID = "correlationId"
        case details
        case causes
    }
}

/// In a release log a client error is its type and its code: the message and the details can repeat
/// what the app under test showed or what the user typed.
extension TrailClientError: TrailLogCodedError {
    public var trailLogCode: TrailLogValue { .public(code) }
}

public struct SafeDiagnostic: Codable, Hashable, Sendable {
    public let code: String
    public let message: String
    public let fields: [TrailErrorDetail]

    public init(code: String, message: String, fields: [TrailErrorDetail] = []) {
        self.code = code
        self.message = message
        self.fields = fields
    }
}

public enum AdapterStatus: String, Codable, Hashable, Sendable, CaseIterable {
    case ready
    case degraded
    case unavailable
    /// Host toolchain absent. Optional platform; never degradation.
    case notConfigured
}

/// Why an optional platform is not configured on this host.
public enum HostPlatformSetupReason: String, Codable, Hashable, Sendable, CaseIterable {
    case xcodeNotInstalled = "xcode_not_installed"
    case xcodeUnsupported = "xcode_unsupported"
    case macOSUnsupported = "macos_unsupported"
    case androidSDKNotFound = "android_sdk_not_found"
}

public struct HostPlatformSetup: Codable, Hashable, Sendable {
    public let adapterID: String
    public let platform: DevicePlatform
    public let reason: HostPlatformSetupReason

    public init(adapterID: String, platform: DevicePlatform, reason: HostPlatformSetupReason) {
        self.adapterID = adapterID
        self.platform = platform
        self.reason = reason
    }

    private enum CodingKeys: String, CodingKey {
        case adapterID = "adapterId"
        case platform
        case reason
    }
}

public struct AdapterHealth: Codable, Hashable, Sendable {
    public let adapterID: String
    public let status: AdapterStatus
    public let diagnostic: SafeDiagnostic?

    public init(adapterID: String, status: AdapterStatus, diagnostic: SafeDiagnostic? = nil) {
        self.adapterID = adapterID
        self.status = status
        self.diagnostic = diagnostic
    }

    private enum CodingKeys: String, CodingKey {
        case adapterID = "adapterId"
        case status
        case diagnostic
    }
}

public struct DaemonHealth: Codable, Hashable, Sendable {
    public let daemonBootID: String
    public let adapters: [AdapterHealth]
    public let metadata: ResponseMetadata

    public init(daemonBootID: String, adapters: [AdapterHealth], metadata: ResponseMetadata) {
        self.daemonBootID = daemonBootID
        self.adapters = adapters
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case daemonBootID = "daemonBootId"
        case adapters
        case metadata
    }
}

public enum HostReadinessStatus: String, Codable, Hashable, Sendable, CaseIterable {
    case ready
    case blocked
    case unavailable
    /// Host toolchain absent. Optional platform; never degradation.
    case notConfigured
}

/// The machine-wide payload a toolchain depends on, when it is older than the toolchain itself.
/// Trail reports it and hands over the command; it never runs it.
public struct HostToolchainPayloadSkew: Codable, Hashable, Sendable {
    public let installedVersion: String
    public let repairCommand: String

    public init(installedVersion: String, repairCommand: String) {
        self.installedVersion = installedVersion
        self.repairCommand = repairCommand
    }
}

/// Which toolchain an adapter resolved and how it was picked. Always the
/// ACTIVE one: `developer_dir` or `xcode_select`.
public struct HostToolchainEvidence: Codable, Hashable, Sendable {
    /// Stable code for how it was picked: `developer_dir` or `xcode_select`.
    public let selection: String
    public let path: String
    public let version: String
    public let build: String?
    /// Present only when the machine-wide payload is behind this toolchain.
    public let payloadSkew: HostToolchainPayloadSkew?
    /// The Xcode `xcode-select` / `DEVELOPER_DIR` named that Trail stepped over; only with
    /// `selection == matched_simulator`.
    public let selectedVersion: String?
    public let selectedPath: String?

    public init(
        selection: String,
        path: String,
        version: String,
        build: String? = nil,
        payloadSkew: HostToolchainPayloadSkew? = nil,
        selectedVersion: String? = nil,
        selectedPath: String? = nil
    ) {
        self.selectedVersion = selectedVersion
        self.selectedPath = selectedPath
        self.selection = selection
        self.path = path
        self.version = version
        self.build = build
        self.payloadSkew = payloadSkew
    }
}

public struct HostReadinessProbe: Codable, Hashable, Sendable {
    public let adapterID: String
    public let platform: DevicePlatform
    public let status: HostReadinessStatus
    public let availableDeviceCount: Int
    public let diagnostic: SafeDiagnostic?
    /// Present exactly when `status == .notConfigured`.
    public let setupReason: HostPlatformSetupReason?
    /// The toolchain this adapter resolved, when it resolved one.
    public let toolchain: HostToolchainEvidence?
    /// Devices of this platform without their physical shell. A warning only.
    public let shellFrameAdvisories: [DeviceShellFrameDiagnosis]
    /// Which kind of device this probe's adapter lists; an absent value reads as simulator (iOS) or
    /// emulator (Android).
    public let environment: DeviceEnvironment
    /// Host-wide checks of the Doctor, e.g. the adb server.
    public let hostChecks: [ReadinessCheck]
    /// Per-device checks of the physical devices the adapter lists.
    public let physicalDevices: [PhysicalDeviceReadiness]

    public init(
        adapterID: String,
        platform: DevicePlatform,
        status: HostReadinessStatus,
        availableDeviceCount: Int,
        diagnostic: SafeDiagnostic?,
        setupReason: HostPlatformSetupReason? = nil,
        toolchain: HostToolchainEvidence? = nil,
        shellFrameAdvisories: [DeviceShellFrameDiagnosis] = [],
        environment: DeviceEnvironment? = nil,
        hostChecks: [ReadinessCheck] = [],
        physicalDevices: [PhysicalDeviceReadiness] = []
    ) {
        self.adapterID = adapterID
        self.platform = platform
        self.status = status
        self.availableDeviceCount = availableDeviceCount
        self.diagnostic = diagnostic
        self.setupReason = setupReason
        self.toolchain = toolchain
        self.shellFrameAdvisories = shellFrameAdvisories
        self.environment = environment ?? (platform == .ios ? .simulator : .emulator)
        self.hostChecks = hostChecks
        self.physicalDevices = physicalDevices
    }

    private enum CodingKeys: String, CodingKey {
        case adapterID = "adapterId"
        case platform
        case status
        case availableDeviceCount
        case diagnostic
        case setupReason
        case toolchain
        case shellFrameAdvisories
        case environment
        case hostChecks
        case physicalDevices
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            adapterID: try container.decode(String.self, forKey: .adapterID),
            platform: try container.decode(DevicePlatform.self, forKey: .platform),
            status: try container.decode(HostReadinessStatus.self, forKey: .status),
            availableDeviceCount: try container.decode(Int.self, forKey: .availableDeviceCount),
            diagnostic: try container.decodeIfPresent(SafeDiagnostic.self, forKey: .diagnostic),
            setupReason: try container.decodeIfPresent(HostPlatformSetupReason.self, forKey: .setupReason),
            toolchain: try container.decodeIfPresent(HostToolchainEvidence.self, forKey: .toolchain),
            shellFrameAdvisories: try container.decodeIfPresent(
                [DeviceShellFrameDiagnosis].self,
                forKey: .shellFrameAdvisories
            ) ?? [],
            environment: try container.decodeIfPresent(DeviceEnvironment.self, forKey: .environment),
            hostChecks: try container.decodeIfPresent([ReadinessCheck].self, forKey: .hostChecks) ?? [],
            physicalDevices: try container.decodeIfPresent(
                [PhysicalDeviceReadiness].self,
                forKey: .physicalDevices
            ) ?? []
        )
    }
}

public enum ReadinessCheckStatus: String, Codable, Hashable, Sendable, CaseIterable {
    case passed
    /// Does not stop use, but something works worse until the user acts.
    case attention
    /// Stops use until the user acts.
    case blocked
    /// The check could not be read.
    case unknown
}

/// One read-only check of the Doctor. `diagnostic` is present unless it passed.
public struct ReadinessCheck: Codable, Hashable, Sendable {
    public let code: String
    public let status: ReadinessCheckStatus
    public let diagnostic: SafeDiagnostic?

    public init(code: String, status: ReadinessCheckStatus, diagnostic: SafeDiagnostic? = nil) {
        self.code = code
        self.status = status
        self.diagnostic = diagnostic
    }
}

/// The Doctor's view of one physical device the adapter lists.
public struct PhysicalDeviceReadiness: Codable, Hashable, Sendable {
    public let deviceID: String
    public let name: String
    public let checks: [ReadinessCheck]

    public init(deviceID: String, name: String, checks: [ReadinessCheck]) {
        self.deviceID = deviceID
        self.name = name
        self.checks = checks
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case name
        case checks
    }
}

public struct HostReadinessReport: Codable, Hashable, Sendable {
    public let canUseTrail: Bool
    /// No platform toolchain is installed: show setup guidance, not degradation.
    public let configurationRequired: Bool
    public let probes: [HostReadinessProbe]
    /// The observations that still read on a timer.
    public let pollExceptions: [ObservationPollException]
    public let metadata: ResponseMetadata

    public init(
        canUseTrail: Bool,
        configurationRequired: Bool = false,
        probes: [HostReadinessProbe],
        pollExceptions: [ObservationPollException] = [],
        metadata: ResponseMetadata
    ) {
        self.canUseTrail = canUseTrail
        self.configurationRequired = configurationRequired
        self.probes = probes
        self.pollExceptions = pollExceptions
        self.metadata = metadata
    }
}

/// One last-resort poll of `/v0/observations`: a state no platform signals, read on a timer while
/// somebody subscribes.
public struct ObservationPollException: Codable, Hashable, Sendable {
    /// Stable identifier, e.g. `metro_start`.
    public let code: String
    public let topics: [String]
    public let platforms: [DevicePlatform]
    public let intervalMilliseconds: Int
    /// Why there is no event.
    public let reason: String

    public init(
        code: String,
        topics: [String],
        platforms: [DevicePlatform],
        intervalMilliseconds: Int,
        reason: String
    ) {
        self.code = code
        self.topics = topics
        self.platforms = platforms
        self.intervalMilliseconds = intervalMilliseconds
        self.reason = reason
    }
}

public enum DevicePlatform: String, Codable, Hashable, Sendable, CaseIterable {
    case ios
    case android
}

public enum DeviceEnvironment: String, Codable, Hashable, Sendable, CaseIterable {
    case simulator
    case emulator
    /// Real hardware. Trail never starts, stops or erases it.
    case physical
    case instance
}

public enum DeviceTransport: String, Codable, Hashable, Sendable {
    case usb
    case network
}

/// How the host reaches a physical device. Present when the physical device is connected.
public struct PhysicalDeviceConnection: Codable, Hashable, Sendable {
    public let transports: [DeviceTransport]
    public let activeTransport: DeviceTransport
    public let hardwareModel: String
    /// Whether the Wi-Fi connection is set up for this Mac; nil when not known.
    public let wirelessSetUp: Bool?
    /// The device's IP address on the network; nil when not known.
    public let networkAddress: String?

    public init(
        transports: [DeviceTransport],
        activeTransport: DeviceTransport,
        hardwareModel: String,
        wirelessSetUp: Bool? = nil,
        networkAddress: String? = nil
    ) {
        self.transports = transports
        self.activeTransport = activeTransport
        self.hardwareModel = hardwareModel
        self.wirelessSetUp = wirelessSetUp
        self.networkAddress = networkAddress
    }
}

/// Whether the host reaches a physical device right now. Virtual devices have none.
public enum DevicePresence: String, Codable, Hashable, Sendable, CaseIterable {
    case connected
    case disconnected
}

/// The state a surface shows for a device, derived once by the daemon. Clients
/// render it and never recompute it from the other fields.
public enum DeviceDisplayState: String, Codable, Hashable, Sendable, CaseIterable {
    case starting
    case stopping
    case off
    case disconnected
    case inUseByOtherTrail
    case needsAttention
    case connected
    case on
    /// The user asked to use the device and its Session is opening.
    case opening
    /// The user asked to use the device and its Session is ready.
    case inUse
    /// The user asked to use the device and Trail is getting its Session back.
    case reconnecting
    /// The user asked to use the device and its Session cannot open.
    case failed
}

/// Where a device stands on the use axis.
public enum DeviceUsageState: String, Codable, Hashable, Sendable, CaseIterable {
    case free
    case opening
    case inUse
    case reconnecting
    case failed
}

/// A client (CLI, MCP, Desktop) using a device, as listed in `DeviceUsage.clients`.
public struct DeviceUsageClient: Codable, Hashable, Sendable {
    /// `cli`, `mcp` or `desktop`.
    public let kind: String
    public let instanceID: String
    public let name: String?
    /// Holds a lease now (a command or a stream is running); false while the client is only
    /// present during the 15 second grace after its last lease. Absent reads as active.
    public let active: Bool

    public init(kind: String, instanceID: String, name: String? = nil, active: Bool = true) {
        self.kind = kind
        self.instanceID = instanceID
        self.name = name
        self.active = active
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case instanceID = "instanceId"
        case name
        case active
    }

    /// Whether stopping the use of a device interrupts this client (CLI, Desktop and MCP share this
    /// rule). The presence of a CLI is residual (an agent runs the CLI once per command, and the
    /// person's own finished command stays present for 15 seconds), so a CLI counts only while it
    /// holds a lease: a follow, observe or stream in progress. An agent over MCP counts while present.
    /// Desktop windows are the person's own and never count. A kind this build does not know (a newer
    /// client) is external, so it counts like a CLI: only while it holds a lease.
    public static func interruptsWhenUseStops(kind: String, active: Bool) -> Bool {
        switch kind {
        case "mcp": true
        case "desktop": false
        default: active
        }
    }

    public var interruptsWhenUseStops: Bool {
        Self.interruptsWhenUseStops(kind: kind, active: active)
    }
}

/// What the daemon was asked to do with a device and what its Session does about it.
/// `requested` lives in the daemon's memory only.
public struct DeviceUsage: Codable, Hashable, Sendable {
    /// Not in use and not requested.
    public static let free = DeviceUsage(state: .free, requested: false)

    public let state: DeviceUsageState
    public let requested: Bool
    /// Finite operations running on the device's Session now; they never change `state`.
    public let activeOperations: Int
    /// Why `state` is `failed`: an error code (`TrailClientErrorCode` raw value).
    public let failureCode: String?
    /// The failure's `reason` detail when it named one (`runner_not_starting`), worded by clients.
    public let failureReason: String?
    public let clients: [DeviceUsageClient]

    public init(
        state: DeviceUsageState,
        requested: Bool,
        activeOperations: Int = 0,
        failureCode: String? = nil,
        failureReason: String? = nil,
        clients: [DeviceUsageClient] = []
    ) {
        self.state = state
        self.requested = requested
        self.activeOperations = activeOperations
        self.failureCode = failureCode
        self.failureReason = failureReason
        self.clients = clients
    }

    /// An agent (MCP) or a CLI with an operation in progress also uses the device: stopping use
    /// interrupts what it is doing (`DeviceUsageClient.interruptsWhenUseStops`).
    public var hasAgentOrCLIClient: Bool {
        clients.contains(where: \.interruptsWhenUseStops)
    }
}

/// The answer to `useDevice`: the device's use once it is `inUse` or `failed`.
public struct DeviceUseReceipt: Codable, Hashable, Sendable {
    public let deviceID: String
    public let usage: DeviceUsage
    public let metadata: ResponseMetadata

    public init(deviceID: String, usage: DeviceUsage, metadata: ResponseMetadata) {
        self.deviceID = deviceID
        self.usage = usage
        self.metadata = metadata
    }
}

/// The answer to `releaseDevice`; `released` is false when no use request stood.
public struct DeviceUseReleaseReceipt: Codable, Hashable, Sendable {
    public let deviceID: String
    public let released: Bool
    public let metadata: ResponseMetadata

    public init(deviceID: String, released: Bool, metadata: ResponseMetadata) {
        self.deviceID = deviceID
        self.released = released
        self.metadata = metadata
    }
}

/// The daemon-wide settings of physical devices.
public struct PhysicalDevicePreferences: Codable, Hashable, Sendable {
    /// Plugging a device turns its Wi-Fi debugging on. Off by default.
    public var turnOnWirelessWhenPlugged: Bool

    public init(turnOnWirelessWhenPlugged: Bool = false) {
        self.turnOnWirelessWhenPlugged = turnOnWirelessWhenPlugged
    }
}

public enum DeviceObservedState: String, Codable, Hashable, Sendable, CaseIterable {
    case stopped
    case started
    case transitioning
    case unavailable
    case unknown
}

public enum SessionReadiness: String, Codable, Hashable, Sendable, CaseIterable {
    case notProbed
    case probing
    case ready
    case failed
}

public struct DeviceDescriptor: Codable, Hashable, Sendable {
    public let deviceID: String
    public let reference: String
    public let platform: DevicePlatform
    public let environment: DeviceEnvironment
    public let name: String
    public let runtime: String
    /// The platform's identifier of the hardware model (iOS device type, Android
    /// `hw.device.name`); nil when the platform does not say. Clients pick artwork and 3D models
    /// by it, never by `name`.
    public let hardwareModel: String?
    /// The commercial name of the model ("iPhone 15 Pro", "Pixel 8"); nil when no
    /// catalog names it or the daemon is older. Show `hardwareModel` then, never `name`.
    public let modelName: String?
    /// The maker as the platform reports it (`samsung`, `Xiaomi` for Redmi and POCO too, `Apple`);
    /// nil when it does not say (simulators, emulators).
    public let manufacturer: String?
    public let observedState: DeviceObservedState
    public let bootIdentity: String?
    public let sessionReadiness: SessionReadiness
    public let diagnostic: SafeDiagnostic?
    /// The device's screen reader, in the device list only and only for a device
    /// with a ready Session.
    public let screenReader: ScreenReaderState?
    /// Present when the physical device is connected; a remembered device that is not has none.
    public let physicalConnection: PhysicalDeviceConnection?
    public let observedMonotonicNanoseconds: UInt64
    /// The other Trail on this Mac that holds the device (device catalog only);
    /// nil when the device is free or this daemon's own.
    public let holder: TrailDeviceHolder?
    /// Physical devices only: connected, or a remembered device that is not.
    public let presence: DevicePresence?
    /// True once Trail remembers the device (always for a virtual one).
    public let isKnown: Bool
    /// Unix milliseconds the daemon last saw the physical device connected; only for a remembered
    /// device that is not connected.
    public let lastSeenMilliseconds: Int64?
    /// The transport the physical device was last reached through.
    public let lastTransport: DeviceTransport?
    /// What to show for the device.
    public let displayState: DeviceDisplayState?
    /// The use axis; nil outside the device list and the
    /// `devices` topic.
    public let usage: DeviceUsage?

    public init(
        deviceID: String,
        reference: String,
        platform: DevicePlatform,
        environment: DeviceEnvironment,
        name: String,
        runtime: String,
        hardwareModel: String? = nil,
        modelName: String? = nil,
        manufacturer: String? = nil,
        observedState: DeviceObservedState,
        bootIdentity: String?,
        sessionReadiness: SessionReadiness,
        diagnostic: SafeDiagnostic?,
        screenReader: ScreenReaderState? = nil,
        physicalConnection: PhysicalDeviceConnection? = nil,
        observedMonotonicNanoseconds: UInt64,
        holder: TrailDeviceHolder? = nil,
        presence: DevicePresence? = nil,
        isKnown: Bool = false,
        lastSeenMilliseconds: Int64? = nil,
        lastTransport: DeviceTransport? = nil,
        displayState: DeviceDisplayState? = nil,
        usage: DeviceUsage? = nil,
    ) {
        self.deviceID = deviceID
        self.reference = reference
        self.platform = platform
        self.environment = environment
        self.name = name
        self.runtime = runtime
        self.hardwareModel = hardwareModel
        self.modelName = modelName
        self.manufacturer = manufacturer
        self.observedState = observedState
        self.bootIdentity = bootIdentity
        self.sessionReadiness = sessionReadiness
        self.diagnostic = diagnostic
        self.screenReader = screenReader
        self.physicalConnection = physicalConnection
        self.observedMonotonicNanoseconds = observedMonotonicNanoseconds
        self.holder = holder
        self.presence = presence
        self.isKnown = isKnown
        self.lastSeenMilliseconds = lastSeenMilliseconds
        self.lastTransport = lastTransport
        self.displayState = displayState
        self.usage = usage
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case reference
        case platform
        case environment
        case name
        case runtime
        case hardwareModel
        case modelName
        case manufacturer
        case observedState
        case bootIdentity
        case sessionReadiness
        case diagnostic
        case screenReader
        case physicalConnection
        case observedMonotonicNanoseconds
        case holder
        case presence
        case isKnown = "known"
        case lastSeenMilliseconds
        case lastTransport
        case displayState
        case usage
    }

    /// The model every surface shows for the device: its commercial name, else the platform's
    /// identifier (`iPhone16,1`, `pixel_8`); nil when neither is known. Never the device's `name`,
    /// which is the user's own label ("iPhone de Ana", an AVD name).
    public var shownModel: String? {
        modelName ?? hardwareModel
    }
}

public struct DeviceList: Codable, Hashable, Sendable {
    public let devices: [DeviceDescriptor]
    public let diagnostics: [SafeDiagnostic]
    /// Optional platforms skipped because their toolchain is absent (informational).
    public let notConfigured: [HostPlatformSetup]
    /// No platform toolchain is installed: setup guidance, not degradation.
    public let configurationRequired: Bool
    public let metadata: ResponseMetadata

    public init(
        devices: [DeviceDescriptor],
        diagnostics: [SafeDiagnostic],
        notConfigured: [HostPlatformSetup] = [],
        configurationRequired: Bool = false,
        metadata: ResponseMetadata,
    ) {
        self.devices = devices
        self.diagnostics = diagnostics
        self.notConfigured = notConfigured
        self.configurationRequired = configurationRequired
        self.metadata = metadata
    }
}

public struct DeviceStartReceipt: Codable, Hashable, Sendable {
    public let device: DeviceDescriptor
    public let alreadyStarted: Bool
    public let metadata: ResponseMetadata

    public init(
        device: DeviceDescriptor,
        alreadyStarted: Bool,
        metadata: ResponseMetadata
    ) {
        self.device = device
        self.alreadyStarted = alreadyStarted
        self.metadata = metadata
    }
}

/// The Trail on this Mac that drives a device: what `device_in_use` names, and what
/// a take over took the device from.
public struct TrailDeviceHolder: Codable, Hashable, Sendable {
    public let processID: Int32
    /// The holding daemon's data folder, which tells one Trail from another.
    public let dataHome: String
    public let executable: String?
    public let buildIdentity: String?
    /// Wall-clock milliseconds since 1970 when it took the device.
    public let sinceMilliseconds: Int64

    public init(
        processID: Int32,
        dataHome: String,
        executable: String?,
        buildIdentity: String?,
        sinceMilliseconds: Int64
    ) {
        self.processID = processID
        self.dataHome = dataHome
        self.executable = executable
        self.buildIdentity = buildIdentity
        self.sinceMilliseconds = sinceMilliseconds
    }

    /// The holder a `device_in_use` error names, `nil` for any other error.
    public init?(inUse error: TrailClientError) {
        guard error.code == .deviceInUse else { return nil }
        func value(_ key: String) -> String? { error.details.first { $0.key == key }?.value }
        self.init(
            processID: value("holderProcessId").flatMap { Int32($0) } ?? 0,
            dataHome: value("holderDataHome") ?? "",
            executable: value("holderExecutable"),
            buildIdentity: value("holderBuild"),
            sinceMilliseconds: value("holderSince").flatMap { Int64($0) } ?? 0
        )
    }
}

/// A device taken over from another Trail on this Mac.
public struct DeviceTakeOverReceipt: Codable, Hashable, Sendable {
    public let deviceID: String
    /// Who had the device; `nil` when nobody else did.
    public let previousHolder: TrailDeviceHolder?
    public let metadata: ResponseMetadata

    public init(deviceID: String, previousHolder: TrailDeviceHolder?, metadata: ResponseMetadata) {
        self.deviceID = deviceID
        self.previousHolder = previousHolder
        self.metadata = metadata
    }
}

/// A device prepared and reconnected.
public struct DevicePrepareReceipt: Codable, Hashable, Sendable {
    public let deviceID: String
    public let metadata: ResponseMetadata

    public init(deviceID: String, metadata: ResponseMetadata) {
        self.deviceID = deviceID
        self.metadata = metadata
    }
}

/// A device removed from what Trail remembers.
public struct DeviceForgetReceipt: Codable, Hashable, Sendable {
    public let deviceID: String
    public let metadata: ResponseMetadata

    public init(deviceID: String, metadata: ResponseMetadata) {
        self.deviceID = deviceID
        self.metadata = metadata
    }
}

/// A virtual device the daemon turned off (when it was on) and deleted.
public struct DeviceDeleteReceipt: Codable, Hashable, Sendable {
    public let deviceID: String
    public let metadata: ResponseMetadata

    public init(deviceID: String, metadata: ResponseMetadata) {
        self.deviceID = deviceID
        self.metadata = metadata
    }
}

/// A device restarted by the daemon: its Session was retired and it booted again.
public struct DeviceRestartReceipt: Codable, Hashable, Sendable {
    public let device: DeviceDescriptor
    /// True when the device was stopped, so it was only started.
    public let wasStopped: Bool
    public let metadata: ResponseMetadata

    public init(
        device: DeviceDescriptor,
        wasStopped: Bool,
        metadata: ResponseMetadata
    ) {
        self.device = device
        self.wasStopped = wasStopped
        self.metadata = metadata
    }
}

public struct DeviceStopReceipt: Codable, Hashable, Sendable {
    public let device: DeviceDescriptor
    public let alreadyStopped: Bool
    public let metadata: ResponseMetadata

    public init(
        device: DeviceDescriptor,
        alreadyStopped: Bool,
        metadata: ResponseMetadata
    ) {
        self.device = device
        self.alreadyStopped = alreadyStopped
        self.metadata = metadata
    }
}

public enum SessionState: String, Codable, Hashable, Sendable {
    case creating
    case ready
    case retiring
    case quarantined
}

public enum SessionHealth: String, Codable, Hashable, Sendable {
    case healthy
    case degraded
    case failed
    case unknown
}

public struct SessionOwner: Codable, Hashable, Sendable {
    public let ownerID: String
    public let clientKind: TrailClientKind
    public let clientInstanceID: String
    public let operation: String
    public let correlationID: String
    public let acquiredMonotonicNanoseconds: UInt64

    public init(
        ownerID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        operation: String,
        correlationID: String,
        acquiredMonotonicNanoseconds: UInt64,
    ) {
        self.ownerID = ownerID
        self.clientKind = clientKind
        self.clientInstanceID = clientInstanceID
        self.operation = operation
        self.correlationID = correlationID
        self.acquiredMonotonicNanoseconds = acquiredMonotonicNanoseconds
    }

    private enum CodingKeys: String, CodingKey {
        case ownerID = "ownerId"
        case clientKind
        case clientInstanceID = "clientInstanceId"
        case operation
        case correlationID = "correlationId"
        case acquiredMonotonicNanoseconds
    }
}

public struct SessionClaim: Codable, Hashable, Sendable {
    public let claimID: String
    public let kind: String
    public let ownerID: String

    public init(claimID: String, kind: String, ownerID: String) {
        self.claimID = claimID
        self.kind = kind
        self.ownerID = ownerID
    }

    private enum CodingKeys: String, CodingKey {
        case claimID = "claimId"
        case kind
        case ownerID = "ownerId"
    }
}

public struct SessionSnapshot: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let daemonBootID: String
    public let generation: UInt64
    public let bootIdentity: String?
    public let state: SessionState
    public let readiness: SessionReadiness
    public let owners: [SessionOwner]
    public let claims: [SessionClaim]
    public let refcount: Int
    public let health: SessionHealth
    public let createdMonotonicNanoseconds: UInt64
    public let idleSinceMonotonicNanoseconds: UInt64?
    public let lastFailure: TrailClientErrorCode?
    public let staleReleaseCount: UInt64

    public init(
        deviceID: String,
        sessionID: String,
        daemonBootID: String,
        generation: UInt64,
        bootIdentity: String?,
        state: SessionState,
        readiness: SessionReadiness,
        owners: [SessionOwner],
        claims: [SessionClaim],
        refcount: Int,
        health: SessionHealth,
        createdMonotonicNanoseconds: UInt64,
        idleSinceMonotonicNanoseconds: UInt64?,
        lastFailure: TrailClientErrorCode?,
        staleReleaseCount: UInt64,
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.daemonBootID = daemonBootID
        self.generation = generation
        self.bootIdentity = bootIdentity
        self.state = state
        self.readiness = readiness
        self.owners = owners
        self.claims = claims
        self.refcount = refcount
        self.health = health
        self.createdMonotonicNanoseconds = createdMonotonicNanoseconds
        self.idleSinceMonotonicNanoseconds = idleSinceMonotonicNanoseconds
        self.lastFailure = lastFailure
        self.staleReleaseCount = staleReleaseCount
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case daemonBootID = "daemonBootId"
        case generation
        case bootIdentity
        case state
        case readiness
        case owners
        case claims
        case refcount
        case health
        case createdMonotonicNanoseconds
        case idleSinceMonotonicNanoseconds
        case lastFailure
        case staleReleaseCount
    }
}

public struct SessionList: Codable, Hashable, Sendable {
    public let sessions: [SessionSnapshot]
    public let metadata: ResponseMetadata

    public init(sessions: [SessionSnapshot], metadata: ResponseMetadata) {
        self.sessions = sessions
        self.metadata = metadata
    }
}

/// Whether the device's lock screen holds the Session back.
///
/// `locked`: the lock screen shows. Screenshots, the screen stream and tap, type and key input
/// work, so the owner can unlock it privately; what needs the
/// unlocked device fails with `device_not_ready` and reason `device_locked`. `unlocking`: just
/// unlocked, Trail is preparing it; retry in a few seconds. `unlocked`: fully usable. Trail
/// never unlocks a device by itself.
public enum DeviceLockState: String, Codable, Hashable, Sendable, CaseIterable {
    case locked
    case unlocking
    case unlocked
}

public struct SessionProbeResult: Codable, Hashable, Sendable {
    public let session: SessionSnapshot
    public let released: Bool
    public let roundTripMilliseconds: Double
    /// Absent when the platform has no lock that holds a Session back, or before
    public let deviceLock: DeviceLockState?
    public let metadata: ResponseMetadata

    public init(
        session: SessionSnapshot,
        released: Bool,
        roundTripMilliseconds: Double,
        deviceLock: DeviceLockState? = nil,
        metadata: ResponseMetadata,
    ) {
        self.session = session
        self.released = released
        self.roundTripMilliseconds = roundTripMilliseconds
        self.deviceLock = deviceLock
        self.metadata = metadata
    }
}

public struct DaemonShutdownResult: Codable, Hashable, Sendable {
    public let accepted: Bool
    public let daemonBootID: String
    public let metadata: ResponseMetadata

    public init(accepted: Bool, daemonBootID: String, metadata: ResponseMetadata) {
        self.accepted = accepted
        self.daemonBootID = daemonBootID
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case accepted
        case daemonBootID = "daemonBootId"
        case metadata
    }
}

public struct RunningDaemon: Codable, Hashable, Sendable {
    public let daemonBootID: String
    public let processID: Int32
    public let baseURL: URL
    public let protocolVersion: TrailProtocolVersion
    public let productVersion: TrailProductVersion?
    public let executable: String?

    public init(
        daemonBootID: String,
        processID: Int32,
        baseURL: URL,
        protocolVersion: TrailProtocolVersion,
        productVersion: TrailProductVersion? = nil,
        executable: String? = nil,
    ) {
        self.daemonBootID = daemonBootID
        self.processID = processID
        self.baseURL = baseURL
        self.protocolVersion = protocolVersion
        self.productVersion = productVersion
        self.executable = executable
    }

    private enum CodingKeys: String, CodingKey {
        case daemonBootID = "daemonBootId"
        case processID = "pid"
        case baseURL
        case protocolVersion
        case productVersion
        case executable
    }
}

public enum DaemonStatus: Codable, Hashable, Sendable {
    case stopped
    case running(RunningDaemon)
    case indeterminate(String)
}

public enum SessionHoldReleaseReason: String, Codable, Hashable, Sendable {
    case clientRequest
    case disconnected
    case cancelled
    case daemonShutdown
    case invalidated
}

public enum SessionHoldEvent: Codable, Hashable, Sendable {
    case acquired(sequence: UInt64, correlationID: String, session: SessionSnapshot)
    case released(
        sequence: UInt64,
        correlationID: String,
        deviceID: String,
        sessionID: String,
        reason: SessionHoldReleaseReason,
    )
}
