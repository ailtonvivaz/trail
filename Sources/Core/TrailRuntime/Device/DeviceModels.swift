public enum DevicePlatform: String, Codable, Sendable, CaseIterable {
    case iOS = "ios"
    case android

    var deterministicOrder: Int {
        switch self {
        case .iOS: 0
        case .android: 1
        }
    }
}

public enum DeviceEnvironment: String, Codable, Sendable, CaseIterable {
    case simulator
    case emulator
    /// Real hardware the user owns. Trail never starts, stops or erases it.
    case physical

    var deterministicOrder: Int {
        switch self {
        case .simulator: 0
        case .emulator: 1
        case .physical: 2
        }
    }
}

/// How the host currently reaches a physical device. A transport is an attribute of the
/// connection, never part of the device's identity.
public enum DeviceTransport: String, Codable, Sendable, CaseIterable, Comparable {
    case usb
    case network

    public static func < (lhs: DeviceTransport, rhs: DeviceTransport) -> Bool {
        lhs.order < rhs.order
    }

    private var order: Int {
        switch self {
        case .usb: 0
        case .network: 1
        }
    }
}

/// The observed connection of a physical device: every transport it is reachable through, the
/// one Trail uses, and the hardware model the device reports.
public struct PhysicalDeviceConnection: Codable, Sendable, Hashable {
    /// Distinct transports in canonical order (USB first).
    public let transports: [DeviceTransport]
    public let activeTransport: DeviceTransport
    /// Hardware model as the platform reports it, e.g. `iPhone18,1` or `Pixel 10`.
    public let hardwareModel: String
    /// Whether the Wi-Fi connection is set up for this Mac: an iPhone's lockdown
    /// switches are on, an Android has a network route; `nil` when it is not known (yet).
    public let wirelessSetUp: Bool?
    /// The device's IP address on the network, from usbmuxd's network entry; `nil` when it
    /// is not reachable over the network or the platform gives none. A client uses it to tell which listed
    /// device is the one it runs on.
    public let networkAddress: String?

    public init(
        transports: [DeviceTransport],
        activeTransport: DeviceTransport,
        hardwareModel: String,
        wirelessSetUp: Bool? = nil,
        networkAddress: String? = nil
    ) throws {
        let canonical = Array(Set(transports)).sorted()
        guard !canonical.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "A physical device connection needs at least one transport.",
                details: [.init(key: "field", value: "transports")]
            )
        }
        guard canonical.contains(activeTransport) else {
            throw TrailError(
                code: .invalidArgument,
                message: "The active transport must be one of the device's transports.",
                details: [
                    .init(key: "field", value: "activeTransport"),
                    .init(key: "activeTransport", value: activeTransport.rawValue),
                ]
            )
        }
        guard !hardwareModel.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "A physical device connection needs a hardware model.",
                details: [.init(key: "field", value: "hardwareModel")]
            )
        }
        self.transports = canonical
        self.activeTransport = activeTransport
        self.hardwareModel = hardwareModel
        self.wirelessSetUp = wirelessSetUp
        self.networkAddress = networkAddress
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        do {
            try self.init(
                transports: container.decode([DeviceTransport].self, forKey: .transports),
                activeTransport: container.decode(DeviceTransport.self, forKey: .activeTransport),
                hardwareModel: container.decode(String.self, forKey: .hardwareModel),
                wirelessSetUp: container.decodeIfPresent(Bool.self, forKey: .wirelessSetUp),
                networkAddress: container.decodeIfPresent(String.self, forKey: .networkAddress)
            )
        } catch let error as TrailError {
            throw DecodingError.dataCorruptedError(
                forKey: .transports,
                in: container,
                debugDescription: error.message
            )
        }
    }

    private enum CodingKeys: String, CodingKey {
        case transports
        case activeTransport
        case hardwareModel
        case wirelessSetUp
        case networkAddress
    }
}

/// Stable reasons a physical device, or one of its capabilities, cannot be used. The raw value is
/// the `SafeDiagnostic.code` on the wire.
public enum PhysicalDeviceDiagnostic: String, Codable, Sendable, CaseIterable {
    /// The host is not trusted: no pairing record, or adb authorization was refused.
    case deviceUntrusted = "device_untrusted"
    /// A device with a live Session is no longer reachable on any transport.
    case deviceDisconnected = "device_disconnected"
    /// A device on Wi-Fi is gone because macOS denies Trail the Local Network. Reads as disconnected, and
    /// the Wi-Fi route cannot come back by itself until the user allows it. iOS only.
    case localNetworkDenied = "local_network_denied"
    case developerModeDisabled = "developer_mode_disabled"
    case developerDiskImageMissing = "ddi_missing"
    /// The device's OS is below what this capability needs.
    case osVersionUnsupported = "os_version_unsupported"
    /// A vendor setting blocks the operation (for example Xiaomi "USB debugging (Security settings)").
    case blockedByVendor = "blocked_by_oem"
    /// The user must unlock the device; Trail never unlocks it on their behalf.
    case requiresUnlock = "requires_unlock"
    /// Real hardware offers no channel for this capability.
    case physicalUnsupported = "physical_unsupported"
    /// Another mirror owns the device's media session, so this one cannot start. iOS only.
    case mediaSessionBusy = "media_session_busy"
    /// Another client started its own stream and the device moved the video there: the mirror paused
    /// and opens again only when asked (taking the screen back). iOS only.
    case mediaSessionTaken = "media_session_taken"
    /// The device's accessibility service stopped answering. iOS only.
    case accessibilityServiceUnresponsive = "accessibility_service_unresponsive"
    /// The screen is off, so the mirror is black.
    case screenOff = "screen_off"
    /// The operation needs an app signed for development (`get-task-allow`); this one is not. iOS only.
    case requiresDevSignedApp = "requires_dev_signed_app"
    /// The app's signature or provisioning profile does not cover this device's UDID. iOS only.
    case signatureInvalidForUDID = "signature_invalid_for_udid"
    /// The provisioning profile that signs the app is close to expiring. iOS only.
    case profileExpiring = "profile_expiring"
    /// The provisioning profile that signs the app has expired. iOS only.
    case profileExpired = "profile_expired"
    /// The build targets the iOS Simulator and cannot run on a physical device.
    case simulatorBuild = "simulator_build"
    /// The build is signed for App Store distribution: only the App Store or TestFlight installs it. iOS only.
    case storeBuild = "store_build"
    /// The operation needs an artifact Trail installed and remembered; this app was not installed by it.
    case requiresLocalArtifact = "requires_local_artifact"

    public func diagnostic(fields: [DiagnosticField] = []) -> SafeDiagnostic {
        SafeDiagnostic(code: rawValue, message: message, fields: fields)
    }

    /// Same code with a message that tells the person what to do, for platforms whose fix differs
    /// from the generic text (Android's USB debugging prompt, for example).
    public func diagnostic(message: String, fields: [DiagnosticField] = []) -> SafeDiagnostic {
        SafeDiagnostic(code: rawValue, message: message, fields: fields)
    }

    private var message: String {
        switch self {
        case .deviceUntrusted:
            "The device does not trust this computer yet."
        case .deviceDisconnected:
            "The device is no longer connected."
        case .localNetworkDenied:
            "Local Network access is denied for Trail, so it cannot reach the device on Wi-Fi."
        case .developerModeDisabled:
            "Developer Mode is turned off on the device."
        case .developerDiskImageMissing:
            "The device has no developer disk image mounted."
        case .osVersionUnsupported:
            "The device's OS version is not supported."
        case .blockedByVendor:
            "A manufacturer setting on the device blocks this operation."
        case .requiresUnlock:
            "The device must be unlocked."
        case .physicalUnsupported:
            "This capability is not available on a physical device."
        case .mediaSessionBusy:
            "Another mirror is using the device's media session."
        case .mediaSessionTaken:
            "Another app took over the device's screen."
        case .accessibilityServiceUnresponsive:
            "The device's accessibility service stopped answering."
        case .screenOff:
            "The device's screen is off."
        case .requiresDevSignedApp:
            "The app must be signed for development to allow this."
        case .signatureInvalidForUDID:
            "The app's signature does not cover this device."
        case .profileExpiring:
            "The app's provisioning profile is about to expire."
        case .profileExpired:
            "The app's provisioning profile has expired."
        case .simulatorBuild:
            "This build is for the iOS Simulator and cannot run on a physical device."
        case .storeBuild:
            "This build is signed for the App Store; only the App Store or TestFlight installs it. Use a "
                + "development or ad hoc build."
        case .requiresLocalArtifact:
            "Trail has no installed artifact of this app to work from."
        }
    }
}

/// Whether the host reaches a physical device right now. Virtual devices have no presence: the
/// platform lists them or they are gone.
public enum DevicePresence: String, Codable, Sendable, CaseIterable {
    case connected
    case disconnected
}

public enum DeviceObservedState: String, Codable, Sendable, CaseIterable {
    case stopped
    case started
    case transitioning
    case unavailable
    case unknown
}

public enum SessionReadiness: String, Codable, Sendable, CaseIterable {
    case notProbed
    case probing
    case ready
    case failed
}

public struct DiagnosticField: Codable, Sendable, Hashable {
    public let key: String
    public let value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

public struct SafeDiagnostic: Codable, Sendable, Hashable {
    public let code: String
    public let message: String
    public let fields: [DiagnosticField]

    public init(code: String, message: String, fields: [DiagnosticField] = []) {
        self.code = code
        self.message = message
        self.fields = fields
    }
}

public struct DeviceDescriptor: Codable, Sendable, Hashable {
    public let deviceID: DeviceID
    public let platform: DevicePlatform
    public let environment: DeviceEnvironment
    public let name: String
    public let runtime: String
    /// The platform's own identifier of the device's hardware model: the iOS Simulator device
    /// type (`com.apple.CoreSimulator.SimDeviceType.iPhone-Duo`), the Android AVD's
    /// `hw.device.name` (`pixel_9_pro_fold`). `nil` when the platform does not say.
    public let hardwareModel: String?
    /// The commercial name of the device's model ("iPhone 15 Pro", "Pixel 8", "moto g54 5G"),
    /// resolved once at discovery from the platform's own catalog: the Simulator device type's
    /// name, the iPhone's `ProductType` through the Mac's device-model types, the SDK hardware
    /// profile of an AVD, the Android device's `ro.product.marketname`/`ro.product.model`. `nil`
    /// when no catalog names it; a client then shows `hardwareModel`, never `name`.
    public let modelName: String?
    /// The maker the platform reports (`ro.product.manufacturer` as the device says it: "Xiaomi" for
    /// Redmi and POCO too, "samsung"; "Apple" for an iPhone). `nil` when the platform does not say.
    public let manufacturer: String?
    public let observedState: DeviceObservedState
    public let bootIdentity: String?
    public let sessionReadiness: SessionReadiness
    public let diagnostic: SafeDiagnostic?
    /// Present when the device is a connected physical device: a disconnected one has no
    /// connection to report.
    public let physicalConnection: PhysicalDeviceConnection?
    /// `nil` for a virtual device. A physical device straight from discovery is `.connected`;
    /// `KnownDeviceMerge` marks a remembered one that is gone as `.disconnected`.
    public let presence: DevicePresence?
    /// True once Trail remembers the device (always for a virtual one, which the platform keeps).
    /// A physical device from discovery is not known until `KnownDeviceMerge` records it.
    public let isKnown: Bool
    /// Last instant a daemon saw the physical device present. Only for a remembered physical device.
    public let lastSeenMilliseconds: Int64?
    /// The transport the physical device was last reached through. Only for a remembered physical device.
    public let lastTransport: DeviceTransport?
    /// Whether a Wi-Fi route was listed when the remembered device was last seen (even behind an
    /// active cable): only then can the device come back by itself. Only for a remembered device.
    public let lastHadWirelessRoute: Bool
    public let observedMonotonicNanoseconds: UInt64

    public init(
        deviceID: DeviceID,
        platform: DevicePlatform,
        environment: DeviceEnvironment,
        name: String,
        runtime: String,
        hardwareModel: String? = nil,
        modelName: String? = nil,
        manufacturer: String? = nil,
        observedState: DeviceObservedState,
        bootIdentity: String? = nil,
        sessionReadiness: SessionReadiness = .notProbed,
        diagnostic: SafeDiagnostic? = nil,
        physicalConnection: PhysicalDeviceConnection? = nil,
        presence: DevicePresence? = nil,
        isKnown: Bool = false,
        lastSeenMilliseconds: Int64? = nil,
        lastTransport: DeviceTransport? = nil,
        lastHadWirelessRoute: Bool = false,
        observedMonotonicNanoseconds: UInt64
    ) throws {
        guard !name.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "Device name must not be empty.",
                details: [.init(key: "field", value: "name")]
            )
        }
        guard !runtime.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "Device runtime must not be empty.",
                details: [.init(key: "field", value: "runtime")]
            )
        }

        guard platform == deviceID.namespace.platform,
              environment == deviceID.namespace.environment
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Device namespace does not match its platform and environment.",
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "platform", value: platform.rawValue),
                    .init(key: "environment", value: environment.rawValue),
                ]
            )
        }

        let resolvedPresence = try Self.validatePhysical(
            deviceID: deviceID,
            environment: environment,
            observedState: observedState,
            diagnostic: diagnostic,
            physicalConnection: physicalConnection,
            presence: presence
        )

        self.deviceID = deviceID
        self.platform = platform
        self.environment = environment
        self.name = name
        self.runtime = runtime
        self.hardwareModel = hardwareModel.flatMap { $0.isEmpty ? nil : $0 }
        self.modelName = modelName.flatMap { $0.isEmpty ? nil : $0 }
        self.manufacturer = manufacturer.flatMap { $0.isEmpty ? nil : $0 }
        self.observedState = observedState
        self.bootIdentity = bootIdentity
        self.sessionReadiness = sessionReadiness
        self.diagnostic = diagnostic
        self.physicalConnection = physicalConnection
        self.presence = resolvedPresence
        self.isKnown = environment == .physical ? isKnown : true
        self.lastSeenMilliseconds = environment == .physical ? lastSeenMilliseconds : nil
        self.lastTransport = environment == .physical ? lastTransport : nil
        self.lastHadWirelessRoute = environment == .physical
            && (lastHadWirelessRoute || lastTransport == .network)
        self.observedMonotonicNanoseconds = observedMonotonicNanoseconds
    }

    /// Returns the presence the descriptor carries: `nil` for a virtual device, `.connected` for a
    /// physical one that did not say.
    private static func validatePhysical(
        deviceID: DeviceID,
        environment: DeviceEnvironment,
        observedState: DeviceObservedState,
        diagnostic: SafeDiagnostic?,
        physicalConnection: PhysicalDeviceConnection?,
        presence: DevicePresence?
    ) throws -> DevicePresence? {
        guard environment == .physical else {
            guard physicalConnection == nil, presence == nil else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Only a physical device has a physical connection and a presence.",
                    details: [.init(key: "deviceId", value: deviceID.rawValue)]
                )
            }
            return nil
        }
        let resolvedPresence = presence ?? .connected
        if resolvedPresence == .disconnected {
            // A remembered device that is gone: no connection to report, never ready.
            guard observedState == .unavailable,
                  diagnostic?.code == PhysicalDeviceDiagnostic.deviceDisconnected.rawValue
                  || diagnostic?.code == PhysicalDeviceDiagnostic.localNetworkDenied.rawValue
            else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "A disconnected physical device must be unavailable with the "
                        + "device_disconnected (or local_network_denied) diagnostic.",
                    details: [
                        .init(key: "deviceId", value: deviceID.rawValue),
                        .init(key: "observedState", value: observedState.rawValue),
                    ]
                )
            }
            return resolvedPresence
        }
        guard physicalConnection != nil else {
            throw TrailError(
                code: .invalidArgument,
                message: "A physical device must report its connection.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        // Trail cannot start real hardware, so "stopped" (a state Trail can leave) never applies.
        guard observedState != .stopped else {
            throw TrailError(
                code: .invalidArgument,
                message: "A physical device is never observed stopped.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        guard observedState == .started || diagnostic != nil else {
            throw TrailError(
                code: .invalidArgument,
                message: "A physical device that is not ready must carry a diagnostic.",
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "observedState", value: observedState.rawValue),
                ]
            )
        }
        return resolvedPresence
    }

    /// The same descriptor naming its model `modelName` (discovery resolves the name after it
    /// parsed the device).
    public func withModelName(_ modelName: String?) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: deviceID,
            platform: platform,
            environment: environment,
            name: name,
            runtime: runtime,
            hardwareModel: hardwareModel,
            modelName: modelName,
            manufacturer: manufacturer,
            observedState: observedState,
            bootIdentity: bootIdentity,
            sessionReadiness: sessionReadiness,
            diagnostic: diagnostic,
            physicalConnection: physicalConnection,
            presence: presence,
            isKnown: isKnown,
            lastSeenMilliseconds: lastSeenMilliseconds,
            lastTransport: lastTransport,
            lastHadWirelessRoute: lastHadWirelessRoute,
            observedMonotonicNanoseconds: observedMonotonicNanoseconds
        )
    }

    func hasSameObservation(as other: DeviceDescriptor) -> Bool {
        deviceID == other.deviceID
            && platform == other.platform
            && environment == other.environment
            && name == other.name
            && runtime == other.runtime
            && hardwareModel == other.hardwareModel
            && modelName == other.modelName
            && manufacturer == other.manufacturer
            && observedState == other.observedState
            && bootIdentity == other.bootIdentity
            && sessionReadiness == other.sessionReadiness
            && diagnostic == other.diagnostic
            && physicalConnection == other.physicalConnection
            && presence == other.presence
            && isKnown == other.isKnown
            && lastSeenMilliseconds == other.lastSeenMilliseconds
            && lastTransport == other.lastTransport
            && lastHadWirelessRoute == other.lastHadWirelessRoute
    }

    static func deterministicLessThan(_ lhs: DeviceDescriptor, _ rhs: DeviceDescriptor) -> Bool {
        let lhsKey = (
            lhs.platform.deterministicOrder,
            lhs.environment.deterministicOrder,
            lhs.name,
            lhs.deviceID.rawValue
        )
        let rhsKey = (
            rhs.platform.deterministicOrder,
            rhs.environment.deterministicOrder,
            rhs.name,
            rhs.deviceID.rawValue
        )
        return lhsKey < rhsKey
    }
}

public struct DeviceDiscoverySnapshot: Codable, Sendable, Hashable {
    public let devices: [DeviceDescriptor]
    public let diagnostics: [SafeDiagnostic]
    /// Platforms skipped because their toolchain is absent. Informational, never a diagnostic.
    public let notConfigured: [HostPlatformSetup]
    /// True only when every discovery provider lacks its toolchain.
    public let configurationRequired: Bool

    public init(
        devices: [DeviceDescriptor],
        diagnostics: [SafeDiagnostic],
        notConfigured: [HostPlatformSetup] = [],
        configurationRequired: Bool = false
    ) {
        self.devices = devices
        self.diagnostics = diagnostics
        self.notConfigured = notConfigured
        self.configurationRequired = configurationRequired
    }
}
