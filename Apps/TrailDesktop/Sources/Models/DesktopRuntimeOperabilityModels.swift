import Foundation

enum DesktopRuntimeSignalStatus: String, Hashable, Sendable {
    case ready
    case degraded
    case unavailable
    /// The adapter's host toolchain is absent: optional platform, informational only.
    case notConfigured
}

enum DesktopHostReadinessStatus: String, Hashable, Sendable {
    case ready
    case blocked
    case unavailable
    case notConfigured
}

enum DesktopPlatformSetupReason: String, Hashable, Sendable {
    case xcodeNotInstalled
    case xcodeUnsupported
    case macOSUnsupported
    case androidSDKNotFound

    var localizedGuidance: LocalizedStringResource {
        switch self {
        case .xcodeNotInstalled: "platform.setup.xcode_not_installed"
        case .xcodeUnsupported: "platform.setup.xcode_unsupported"
        case .macOSUnsupported: "platform.setup.macos_unsupported"
        case .androidSDKNotFound: "platform.setup.android_sdk_not_found"
        }
    }
}

/// One optional platform whose toolchain is absent on this Mac.
struct DesktopPlatformSetup: Identifiable, Hashable, Sendable {
    let platform: DesktopDevicePlatform
    let reason: DesktopPlatformSetupReason

    var id: String { platform.rawValue }

    var localizedTitle: LocalizedStringResource {
        switch platform {
        case .iOS: "platform.not_configured.ios"
        case .android: "platform.not_configured.android"
        }
    }
}

enum DesktopRuntimeDiagnosticSource: String, Hashable, Sendable {
    case daemon
    case hostReadiness
    case deviceDiscovery
    case sessions
    case toolCapabilities
}

struct DesktopRuntimeDiagnostic: Identifiable, Hashable, Sendable {
    let source: DesktopRuntimeDiagnosticSource
    let code: String
    let status: DesktopRuntimeSignalStatus
    let subjectID: String?

    var id: String {
        [source.rawValue, subjectID, code]
            .compactMap { $0 }
            .joined(separator: ":")
    }
}

struct DesktopDaemonAdapterHealth: Identifiable, Hashable, Sendable {
    let adapterID: String
    let status: DesktopRuntimeSignalStatus
    let diagnosticCode: String?

    var id: String { adapterID }
}

struct DesktopDaemonHealth: Hashable, Sendable {
    let bootID: String
    let adapters: [DesktopDaemonAdapterHealth]
}

struct DesktopHostToolchainPayloadSkew: Hashable, Sendable {
    let installedVersion: String
    let repairCommand: String
}

struct DesktopHostToolchainEvidence: Hashable, Sendable {
    let selection: String
    let path: String
    let version: String
    let build: String?
    let payloadSkew: DesktopHostToolchainPayloadSkew?
    /// The Xcode `xcode-select` named that Trail stepped over; only for `matched_simulator`.
    var selectedVersion: String? = nil
    var selectedPath: String? = nil
}

/// How a Doctor check of a physical device ended (`ReadinessCheckStatus` of the wire).
enum DesktopReadinessCheckStatus: String, Hashable, Sendable {
    case passed
    /// Does not stop use, but something works worse until the user acts.
    case attention
    /// Stops use until the user acts.
    case blocked
    /// The check could not be read.
    case unknown
}

/// One Doctor check of a physical device: its code (`pairing`, `developer_mode`, `developer_disk_image`,
/// `os_version`, `lock`, `adb_authorization`, `input_injection`…) and how it ended.
struct DesktopReadinessCheck: Hashable, Sendable {
    let code: String
    let status: DesktopReadinessCheckStatus
}

/// A connected physical device's readiness: every Doctor check the daemon ran, in its order.
struct DesktopPhysicalDeviceReadiness: Identifiable, Hashable, Sendable {
    let deviceID: String
    let name: String
    let checks: [DesktopReadinessCheck]

    /// Code of the first check that did not pass (Settings' attention row); nil when every check passed.
    var attentionCode: String? { checks.first { $0.status != .passed }?.code }

    var needsDeveloperImage: Bool {
        status(of: "developer_disk_image") == .blocked
            && status(of: "pairing") == .passed
            && status(of: "developer_mode") == .passed
            && status(of: "os_version") != .blocked
    }

    var ok: Bool { attentionCode == nil }
    var id: String { deviceID }

    /// How the check of `code` ended; nil when the daemon did not run it for this device.
    func status(of code: String) -> DesktopReadinessCheckStatus? {
        checks.first { $0.code == code }?.status
    }
}

struct DesktopShellFrameAdvisory: Identifiable, Hashable, Sendable {
    let deviceID: String
    let hardwareModel: String?
    let stateCode: String
    var canRepair: Bool = false
    var trailShowsFrame: Bool = false

    var id: String { deviceID }
}

struct DesktopHostReadinessProbe: Identifiable, Hashable, Sendable {
    let adapterID: String
    let platform: DesktopDevicePlatform
    let status: DesktopHostReadinessStatus
    let availableDeviceCount: Int
    let diagnosticCode: String?
    var setupReason: DesktopPlatformSetupReason? = nil
    var diagnosticMessage: String? = nil
    var toolchain: DesktopHostToolchainEvidence? = nil
    var shellFrameAdvisories: [DesktopShellFrameAdvisory] = []
    /// The adapter lists real hardware.
    var isPhysical = false
    /// Codes of the host-wide Doctor checks that did not pass. Not shown yet:
    /// the Doctor lives in the CLI and MCP.
    var attentionCheckCodes: [String] = []
    /// Physical devices the adapter lists, with their readiness.
    var physicalDevices: [DesktopPhysicalDeviceReadiness] = []

    var id: String { adapterID }

    /// The Desktop's own text for a probe's diagnostic code; nil for a code it has no text for, which
    /// falls back to the daemon's English `diagnosticMessage`.
    var localizedDiagnostic: LocalizedStringResource? {
        switch diagnosticCode {
        case "usbmuxd_unavailable": "settings.platforms.diagnostic.usbmuxd_unavailable"
        case "idevice_library_abi_mismatch": "settings.platforms.diagnostic.idevice_library_abi_mismatch"
        case "adb_client_unresolved": "settings.platforms.diagnostic.adb_client_unresolved"
        case "adb_server_version_mismatch": "settings.platforms.diagnostic.adb_server_version_mismatch"
        default: nil
        }
    }

    /// The toolchain works but no device exists yet: no virtual device configured, or no physical
    /// device connected (or none usable yet). Not a degradation while another platform runs.
    var isMissingDevicesOnly: Bool {
        guard status == .blocked, availableDeviceCount == 0 else { return false }
        switch diagnosticCode {
        case "host_platform_has_no_devices",
             "physical_device_none_connected",
             "physical_device_not_ready":
            return true
        default:
            return false
        }
    }
}

struct DesktopHostReadiness: Hashable, Sendable {
    let canUseTrail: Bool
    let probes: [DesktopHostReadinessProbe]
    /// No platform toolchain at all: setup guidance, never degradation.
    var configurationRequired = false

    var notConfiguredPlatforms: [DesktopPlatformSetup] {
        probes.compactMap { probe in
            guard probe.status == .notConfigured, let reason = probe.setupReason else {
                return nil
            }
            return DesktopPlatformSetup(platform: probe.platform, reason: reason)
        }
    }
}

struct DesktopDeviceCatalog: Hashable, Sendable {
    let devices: [DesktopDevice]
    let diagnostics: [DesktopRuntimeDiagnostic]

    static let empty = DesktopDeviceCatalog(devices: [], diagnostics: [])

    /// The catalog as the host readiness probe depends on it: everything except how many finite
    /// operations run on each device and which clients run them. The probe itself runs one on every device this Trail uses
    /// (the Doctor's checks), the daemon pushes that count, and a push that re-ran the probe closed
    /// a loop (about three `adb shell` per second on an idle device).
    var probeRelevant: DesktopDeviceCatalog {
        DesktopDeviceCatalog(
            devices: devices.map { device in
                guard let usage = device.usage else { return device }
                var copy = device
                copy.usage = DesktopDeviceUsage(
                    state: usage.state,
                    requested: usage.requested,
                    activeOperations: 0,
                    failureCode: usage.failureCode,
                    failureReason: usage.failureReason,
                    // The probe's own operation shows as a client (CLI/MCP ones come and go the
                    // same way): who runs something on the device is not what the probe reads.
                    clients: []
                )
                return copy
            },
            diagnostics: diagnostics
        )
    }
}

enum DesktopRuntimeActivitySource: String, Hashable, Sendable {
    case owner
    case claim
}

struct DesktopRuntimeActivity: Identifiable, Hashable, Sendable {
    let id: String
    let deviceID: String
    let sessionID: String
    let generation: UInt64
    let source: DesktopRuntimeActivitySource
    let ownerID: String
    let clientKind: String?
    let operation: String
    let claimKinds: [String]
    let acquiredMonotonicNanoseconds: UInt64?
}

struct DesktopRuntimeToolOperation: Identifiable, Hashable, Sendable {
    let operationID: String
    let status: DesktopRuntimeSignalStatus
    let diagnosticCode: String?

    var id: String { operationID }
}

struct DesktopRuntimeToolCapability: Identifiable, Hashable, Sendable {
    let capabilityID: String
    let status: DesktopRuntimeSignalStatus
    let operations: [DesktopRuntimeToolOperation]
    let diagnosticCode: String?

    var id: String { capabilityID }
}

enum DesktopRuntimeRecoveryAction: String, CaseIterable, Hashable, Sendable {
    case retryBootstrap
    case reprobe

    var localizedTitle: LocalizedStringResource {
        switch self {
        case .retryBootstrap: "runtime.action.retry_bootstrap"
        case .reprobe: "runtime.action.reprobe"
        }
    }

    var systemImage: String {
        switch self {
        case .retryBootstrap: "trail.reconnect"
        case .reprobe: "trail.diagnostics"
        }
    }
}

enum DesktopRuntimeOperabilityPhase: Hashable, Sendable {
    case idle
    case probing
    case ready
    /// Bootstrap failed in a way that can heal on its own (a daemon that did not answer); the
    /// next attempt is scheduled and shown, and the person can still retry right away.
    case retrying(DesktopBootstrapRetry)
    case failed(PresentationError)
}

/// One scheduled bootstrap retry, as the person sees it.
struct DesktopBootstrapRetry: Hashable, Sendable {
    let error: PresentationError
    /// 1-based count of automatic retries since the last successful bootstrap.
    let attempt: Int
    let retryAt: Date
}

/// Paces automatic bootstrap retries. Only a daemon that did not answer (a timeout or a
/// transient unavailability) is retried; anything else waits for the person. The last delay
/// repeats, so a stuck daemon is picked up as soon as it answers again.
struct DesktopBootstrapRetryPolicy: Hashable, Sendable {
    let delays: [Duration]

    static let standard = Self(delays: [
        .seconds(2), .seconds(5), .seconds(10), .seconds(20), .seconds(30),
    ])

    init(delays: [Duration]) {
        self.delays = delays.isEmpty ? [.seconds(30)] : delays
    }

    func retries(_ error: PresentationError) -> Bool {
        switch error.kind {
        case .timeout: true
        case .daemon: error.retryable
        default: false
        }
    }

    /// The wait before retry number `attempt` (1-based).
    func delay(beforeRetry attempt: Int) -> Duration {
        delays[min(max(attempt, 1), delays.count) - 1]
    }
}

struct DesktopRuntimeOperabilitySnapshot: Hashable, Sendable {
    let daemonStatus: DaemonPresentationState
    let daemonHealth: DesktopDaemonHealth?
    let hostReadiness: DesktopHostReadiness
    let deviceCatalog: DesktopDeviceCatalog
    let activities: [DesktopRuntimeActivity]
    let toolCapabilities: [DesktopRuntimeToolCapability]
    let supplementalDiagnostics: [DesktopRuntimeDiagnostic]

    var diagnostics: [DesktopRuntimeDiagnostic] {
        var values = supplementalDiagnostics

        if case let .failed(error) = daemonStatus {
            values.append(DesktopRuntimeDiagnostic(
                source: .daemon,
                code: error.technicalCode,
                status: .unavailable,
                subjectID: nil
            ))
        }

        values.append(contentsOf: daemonHealth?.adapters.compactMap { adapter in
            guard adapter.status != .ready, adapter.status != .notConfigured else { return nil }
            return DesktopRuntimeDiagnostic(
                source: .daemon,
                code: adapter.diagnosticCode ?? "daemon_adapter_not_ready",
                status: adapter.status,
                subjectID: adapter.adapterID
            )
        } ?? [])

        // A platform with no virtual device yet (an Android SDK without an AVD) is setup, not a
        // failure, while another platform can run devices. It degrades only when none can.
        let anyPlatformReady = hostReadiness.probes.contains { $0.status == .ready }
        values.append(contentsOf: hostReadiness.probes.compactMap { probe in
            guard probe.status != .ready, probe.status != .notConfigured else { return nil }
            if anyPlatformReady, probe.isMissingDevicesOnly { return nil }
            return DesktopRuntimeDiagnostic(
                source: .hostReadiness,
                code: probe.diagnosticCode ?? "host_platform_not_ready",
                status: probe.status == .unavailable ? .unavailable : .degraded,
                subjectID: probe.adapterID
            )
        })

        values.append(contentsOf: deviceCatalog.diagnostics)
        values.append(contentsOf: toolCapabilities.compactMap { capability in
            guard capability.status != .ready else { return nil }
            return DesktopRuntimeDiagnostic(
                source: .toolCapabilities,
                code: capability.diagnosticCode ?? "tool_capability_not_ready",
                status: capability.status,
                subjectID: capability.capabilityID
            )
        })

        return Array(Set(values)).sorted { $0.id < $1.id }
    }

    /// Only a configured platform that actually fails degrades the runtime. Absent toolchains
    /// are informational, and having none at all is `requiresConfiguration`, not degradation.
    var isDegraded: Bool {
        guard !requiresConfiguration else { return false }
        return diagnostics.contains { diagnostic in
            diagnostic.source != .toolCapabilities
        }
    }

    var requiresConfiguration: Bool {
        hostReadiness.configurationRequired
    }

    func replacingDeviceCatalog(_ catalog: DesktopDeviceCatalog) -> Self {
        Self(
            daemonStatus: daemonStatus,
            daemonHealth: daemonHealth,
            hostReadiness: hostReadiness,
            deviceCatalog: catalog,
            activities: activities,
            toolCapabilities: toolCapabilities,
            supplementalDiagnostics: supplementalDiagnostics
        )
    }

    func replacingSupplementalDiagnostics(
        _ diagnostics: [DesktopRuntimeDiagnostic]
    ) -> Self {
        Self(
            daemonStatus: daemonStatus,
            daemonHealth: daemonHealth,
            hostReadiness: hostReadiness,
            deviceCatalog: deviceCatalog,
            activities: activities,
            toolCapabilities: toolCapabilities,
            supplementalDiagnostics: diagnostics
        )
    }

    func replacingActivities(_ activities: [DesktopRuntimeActivity]) -> Self {
        Self(
            daemonStatus: daemonStatus,
            daemonHealth: daemonHealth,
            hostReadiness: hostReadiness,
            deviceCatalog: deviceCatalog,
            activities: activities,
            toolCapabilities: toolCapabilities,
            supplementalDiagnostics: supplementalDiagnostics
        )
    }

    func replacingHostReadiness(_ hostReadiness: DesktopHostReadiness) -> Self {
        Self(
            daemonStatus: daemonStatus,
            daemonHealth: daemonHealth,
            hostReadiness: hostReadiness,
            deviceCatalog: deviceCatalog,
            activities: activities,
            toolCapabilities: toolCapabilities,
            supplementalDiagnostics: supplementalDiagnostics
        )
    }
}
