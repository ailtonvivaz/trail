public enum HostReadinessStatus: String, Codable, Sendable, CaseIterable {
    case ready
    case blocked
    case unavailable
    /// The platform's toolchain is absent. Optional platform; informational only.
    case notConfigured
}

/// A host-wide payload that is older than the toolchain driving it.
///
/// Some of what a toolchain needs is installed outside it, machine-wide, and a second toolchain's
/// installer can replace it with an older copy. The toolchain then looks healthy while half of
/// what it drives is missing. Trail reports this and hands over the command; it never runs it,
/// because the cure needs administrator rights and changes the machine for every other tool too.
public struct HostToolchainPayloadSkew: Codable, Sendable, Hashable {
    /// The installed payload's own version.
    public let installedVersion: String
    /// What the user can run to put the active toolchain's payload back.
    public let repairCommand: String

    public init(installedVersion: String, repairCommand: String) {
        self.installedVersion = installedVersion
        self.repairCommand = repairCommand
    }
}

/// Which toolchain a host platform resolved, and how it was picked.
///
/// A host can have more than one toolchain installed, so "which one won, and why" is the first
/// thing a toolchain bug needs. Without it the answer is a ghost hunt.
public struct HostToolchainEvidence: Codable, Sendable, Hashable {
    /// Stable code for how the toolchain was picked. The iOS adapter publishes `developer_dir`
    /// or `xcode_select`: the active toolchain, never one Trail went looking for.
    public let selection: String
    /// Where it lives, e.g. an Xcode's developer directory.
    public let path: String
    /// Its version as the toolchain reports it, e.g. `27.2`.
    public let version: String
    /// Its build identifier, when the toolchain publishes one, e.g. `27B48`.
    public let build: String?
    /// Present only when the machine-wide payload is behind this toolchain.
    public let payloadSkew: HostToolchainPayloadSkew?
    /// The version of the Xcode `xcode-select` / `DEVELOPER_DIR` named that Trail stepped over.
    /// Present only with `selection == matched_simulator`.
    public let selectedVersion: String?
    /// Where the stepped-over Xcode lives. Present only with `selection == matched_simulator`.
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

/// One provider-owned, read-only observation of whether its host platform can be used.
///
/// A probe may execute bounded discovery commands, but it never starts a virtual device or
/// acquires a `DeviceSession`.
public struct HostReadinessProbe: Codable, Sendable, Hashable {
    public let adapterID: String
    public let platform: DevicePlatform
    public let status: HostReadinessStatus
    public let availableDeviceCount: Int
    public let diagnostic: SafeDiagnostic?
    /// Present exactly when `status == .notConfigured`.
    public let setupReason: HostPlatformSetupReason?
    /// The toolchain this adapter resolved, when it resolved one. Absent in any status where
    /// there is nothing to name.
    public let toolchain: HostToolchainEvidence?
    /// Devices of this platform without their physical shell, with why and whether Trail can
    /// repair it. A warning only: it never changes `status`.
    public let shellFrameAdvisories: [DeviceShellFrameDiagnosis]
    /// Which kind of device this probe's adapter lists.
    public let environment: DeviceEnvironment
    /// Host-wide checks of the Doctor (e.g. the adb server), in a stable order.
    public let hostChecks: [ReadinessCheck]
    /// Per-device checks, only for a physical adapter.
    public let physicalDevices: [PhysicalDeviceReadiness]

    /// - Parameter environment: `nil` derives the virtual environment of `platform` (simulator on
    ///   iOS, emulator on Android); a physical adapter passes `.physical` (factories derive it from
    ///   the namespace).
    public init(
        adapterID: String,
        platform: DevicePlatform,
        environment: DeviceEnvironment? = nil,
        status: HostReadinessStatus,
        availableDeviceCount: Int,
        diagnostic: SafeDiagnostic? = nil,
        setupReason: HostPlatformSetupReason? = nil,
        toolchain: HostToolchainEvidence? = nil,
        shellFrameAdvisories: [DeviceShellFrameDiagnosis] = [],
        hostChecks: [ReadinessCheck] = [],
        physicalDevices: [PhysicalDeviceReadiness] = []
    ) throws {
        let environment = environment ?? (platform == .iOS ? .simulator : .emulator)
        guard environment == .physical || physicalDevices.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "Per-device readiness is only for a physical host probe.",
                details: [.init(key: "adapterId", value: adapterID)]
            )
        }
        guard (status == .notConfigured) == (setupReason != nil) else {
            throw TrailError(
                code: .invalidArgument,
                message: "A setup reason is required exactly for a not-configured host probe.",
                details: [.init(key: "adapterId", value: adapterID)]
            )
        }
        guard !adapterID.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "Host readiness adapter ID must not be empty."
            )
        }
        guard availableDeviceCount >= 0 else {
            throw TrailError(
                code: .invalidArgument,
                message: "Host readiness device count must not be negative.",
                details: [.init(key: "adapterId", value: adapterID)]
            )
        }
        switch status {
        case .ready:
            guard availableDeviceCount > 0, diagnostic == nil else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "A ready host probe requires devices and no diagnostic.",
                    details: [.init(key: "adapterId", value: adapterID)]
                )
            }
        case .blocked, .unavailable, .notConfigured:
            guard availableDeviceCount == 0, diagnostic != nil else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "A non-ready host probe requires a diagnostic and no available devices.",
                    details: [.init(key: "adapterId", value: adapterID)]
                )
            }
        }

        self.adapterID = adapterID
        self.platform = platform
        self.status = status
        self.availableDeviceCount = availableDeviceCount
        self.diagnostic = diagnostic
        self.setupReason = setupReason
        self.toolchain = toolchain
        self.shellFrameAdvisories = shellFrameAdvisories.filter(\.needsAttention)
        self.environment = environment
        self.hostChecks = hostChecks
        self.physicalDevices = physicalDevices
    }

    /// Codable stays compatible with probes encoded before the advisories existed.
    private enum CodingKeys: String, CodingKey {
        case adapterID, platform, status, availableDeviceCount, diagnostic, setupReason, toolchain
        case shellFrameAdvisories, environment, hostChecks, physicalDevices
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            adapterID: container.decode(String.self, forKey: .adapterID),
            platform: container.decode(DevicePlatform.self, forKey: .platform),
            environment: container.decodeIfPresent(DeviceEnvironment.self, forKey: .environment),
            status: container.decode(HostReadinessStatus.self, forKey: .status),
            availableDeviceCount: container.decode(Int.self, forKey: .availableDeviceCount),
            diagnostic: container.decodeIfPresent(SafeDiagnostic.self, forKey: .diagnostic),
            setupReason: container.decodeIfPresent(HostPlatformSetupReason.self, forKey: .setupReason),
            toolchain: container.decodeIfPresent(HostToolchainEvidence.self, forKey: .toolchain),
            shellFrameAdvisories: container.decodeIfPresent(
                [DeviceShellFrameDiagnosis].self,
                forKey: .shellFrameAdvisories
            ) ?? [],
            hostChecks: container.decodeIfPresent([ReadinessCheck].self, forKey: .hostChecks) ?? [],
            physicalDevices: container.decodeIfPresent(
                [PhysicalDeviceReadiness].self,
                forKey: .physicalDevices
            ) ?? []
        )
    }

    public static func discovery(
        adapterID: String,
        namespace: DeviceNamespace,
        devices: [DeviceDescriptor],
        toolchain: HostToolchainEvidence? = nil,
        shellFrameAdvisories: [DeviceShellFrameDiagnosis] = [],
        hostChecks: [ReadinessCheck] = [],
        physicalDevices: [PhysicalDeviceReadiness] = []
    ) throws -> Self {
        let availableDeviceCount = devices.filter { $0.observedState != .unavailable }.count
        if availableDeviceCount > 0 {
            return try Self(
                adapterID: adapterID,
                platform: namespace.platform,
                environment: namespace.environment,
                status: .ready,
                availableDeviceCount: availableDeviceCount,
                toolchain: toolchain,
                shellFrameAdvisories: shellFrameAdvisories,
                hostChecks: hostChecks,
                physicalDevices: physicalDevices
            )
        }
        let diagnostic: SafeDiagnostic
        if namespace.environment == .physical {
            diagnostic = devices.isEmpty
                ? SafeDiagnostic(
                    code: "physical_device_none_connected",
                    message: "No physical device is connected with USB debugging or over Wi-Fi.",
                    fields: [
                        .init(key: "adapterId", value: adapterID),
                        // After a restart the phone stays off the USB bus until its first unlock,
                        // and the platform tools cannot see that.
                        .init(key: "hint", value: "usb_debugging"),
                        .init(key: "hint", value: "unlock_after_restart"),
                    ]
                )
                : SafeDiagnostic(
                    code: "physical_device_not_ready",
                    message: "A physical device is connected, but none of them can be used yet.",
                    fields: [.init(key: "adapterId", value: adapterID)]
                )
        } else {
            diagnostic = SafeDiagnostic(
                code: "host_platform_has_no_devices",
                message: "No usable virtual devices are configured for this host platform.",
                fields: [.init(key: "adapterId", value: adapterID)]
            )
        }
        return try Self(
            adapterID: adapterID,
            platform: namespace.platform,
            environment: namespace.environment,
            status: .blocked,
            availableDeviceCount: 0,
            diagnostic: diagnostic,
            toolchain: toolchain,
            hostChecks: hostChecks,
            physicalDevices: physicalDevices
        )
    }

    public static func notConfigured(_ setup: HostPlatformSetup) throws -> Self {
        try Self(
            adapterID: setup.adapterID,
            platform: setup.platform,
            status: .notConfigured,
            availableDeviceCount: 0,
            diagnostic: setup.diagnostic,
            setupReason: setup.reason
        )
    }

    public static func unavailable(
        adapterID: String,
        namespace: DeviceNamespace,
        diagnostic: SafeDiagnostic,
        toolchain: HostToolchainEvidence? = nil,
        hostChecks: [ReadinessCheck] = []
    ) throws -> Self {
        try Self(
            adapterID: adapterID,
            platform: namespace.platform,
            environment: namespace.environment,
            status: .unavailable,
            availableDeviceCount: 0,
            diagnostic: diagnostic,
            toolchain: toolchain,
            hostChecks: hostChecks
        )
    }
}

/// A state the platform does not signal, so its observation reads it on a timer: a last-resort
/// poll, named in the log and in the Doctor. Every
/// other observation follows a platform event and keeps only a safety read as a net.
public struct ObservationPollException: Codable, Sendable, Hashable {
    /// Stable identifier, e.g. `metro_start`.
    public let code: String
    /// The `/v0/observations` topics that read on this timer.
    public let topics: [String]
    /// The platforms where the exception holds.
    public let platforms: [DevicePlatform]
    /// How often the state is read while somebody subscribes.
    public let intervalMilliseconds: Int
    /// Why there is no event: what changes without telling Trail.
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

/// Canonical, provider-neutral Doctor result. Session activity remains exclusively in
/// `SessionSnapshot`/`SessionList`; readiness does not duplicate Runtime ownership state.
public struct HostReadinessReport: Codable, Sendable, Hashable {
    public let canUseTrail: Bool
    /// No platform toolchain is installed at all: setup guidance, not degradation.
    public let configurationRequired: Bool
    public let probes: [HostReadinessProbe]
    /// The observations that still read on a timer. Informational: it never
    /// changes `canUseTrail`.
    public let pollExceptions: [ObservationPollException]

    public init(probes: [HostReadinessProbe], pollExceptions: [ObservationPollException] = []) {
        self.pollExceptions = pollExceptions
        self.probes = probes.sorted {
            let lhsPlatform = $0.platform == .iOS ? 0 : 1
            let rhsPlatform = $1.platform == .iOS ? 0 : 1
            return (lhsPlatform, $0.adapterID) < (rhsPlatform, $1.adapterID)
        }
        self.canUseTrail = probes.contains { $0.status == .ready }
        self.configurationRequired = !probes.isEmpty
            && probes.allSatisfy { $0.status == .notConfigured }
    }
}
