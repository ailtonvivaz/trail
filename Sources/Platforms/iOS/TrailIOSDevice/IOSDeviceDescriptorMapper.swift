import Synchronization
import TrailLogging
import TrailRuntime

/// What lockdown said about a present device, as the descriptor needs it.
public enum IOSLockdownOutcome: Sendable, Hashable {
    case values(IOSLockdownValues)
    case untrusted
    /// The device is locked; Trail never unlocks it and waits for the user.
    case locked
    /// Lockdown could not be read for a reason that is not trust (timeout, device busy or locked
    /// during the handshake, usbmuxd race).
    case unreadable(String)
}

/// Pure mapping from presence + lockdown outcome to a `DeviceDescriptor`.
///
/// A physical device is never `stopped`: it is `started` when Trail can work with it, `unavailable`
/// with a diagnostic when it needs something from the user, and `unknown` with a diagnostic when
/// lockdown could not be read at all. `activeTransport` is the transport the live Session
/// generation rides on (`sessionTransport`) while it is present, else USB before the network.
///
/// The descriptor does not carry `ddi_missing`: reading the mounter costs a device round trip that
/// discovery must not pay on every tick. The Doctor's `developer_disk_image` check reports it
/// (`IOSDeviceReadinessChecks`). Supervision is out of v1 and not special-cased.
public enum IOSDeviceDescriptorMapper {
    /// The lowest OS Trail lets a physical iPhone or iPad try. iOS 17 is where the user-space tunnel
    /// exists; 17 to 25 are untested and promised to nobody (unsupported): they are allowed in, and what
    /// works is whatever works. iOS 26 is the oldest one validated (HID and CMIO USB mirror).
    public static let minimumMajorVersion = 17
    /// `SafeDiagnostic.code` for a lockdown read that failed for a reason other than trust.
    public static let lockdownUnreadableCode = "lockdown_unreadable"

    /// Developer Mode off, with the step that turns it on (the CLI and MCP show this text as is).
    public static var developerModeDisabledDiagnostic: SafeDiagnostic {
        PhysicalDeviceDiagnostic.developerModeDisabled.diagnostic(
            message: "Developer Mode is turned off on the iPhone. Turn it on in Settings › Privacy & Security › Developer Mode, then restart the iPhone."
        )
    }

    public static func descriptor(
        present: IOSPresentDevice,
        outcome: IOSLockdownOutcome,
        sessionTransport: DeviceTransport? = nil,
        slowLink: Bool = false,
        wirelessTurnedOn: Bool = false,
        observedMonotonicNanoseconds: UInt64
    ) throws -> DeviceDescriptor {
        let deviceID = try DeviceID(namespace: .iOSDevice, nativeIdentifier: present.udid)
        var name = present.udid
        var runtime = "iOS"
        var hardwareModel = "unknown"
        var state = DeviceObservedState.started
        var diagnostic: SafeDiagnostic?
        var bootSessionID: String?

        switch outcome {
        case let .values(values):
            bootSessionID = nonEmpty(values.bootSessionID)
            name = nonEmpty(values.deviceName) ?? nonEmpty(values.productType) ?? present.udid
            if let version = nonEmpty(values.productVersion) { runtime = "iOS \(version)" }
            hardwareModel = nonEmpty(values.productType) ?? hardwareModel
            if let version = nonEmpty(values.productVersion),
               let major = Int(version.split(separator: ".").first ?? ""),
               major < minimumMajorVersion
            {
                state = .unavailable
                diagnostic = PhysicalDeviceDiagnostic.osVersionUnsupported.diagnostic(fields: [
                    .init(key: "productVersion", value: version),
                    .init(key: "minimumMajorVersion", value: String(minimumMajorVersion)),
                ])
            } else if values.developerModeEnabled == false {
                state = .unavailable
                diagnostic = developerModeDisabledDiagnostic
            }
        case .untrusted:
            state = .unavailable
            diagnostic = PhysicalDeviceDiagnostic.deviceUntrusted.diagnostic()
        case .locked:
            state = .unavailable
            diagnostic = PhysicalDeviceDiagnostic.requiresUnlock.diagnostic()
        case let .unreadable(cause):
            state = .unknown
            diagnostic = SafeDiagnostic(
                code: lockdownUnreadableCode,
                message: "The device could not be read.",
                fields: [.init(key: "cause", value: cause)]
            )
        }

        // Timeouts in a row with the tunnel alive: the device stays `started`, the diagnostic says why calls lag.
        if slowLink, state == .started, diagnostic == nil {
            diagnostic = IOSDeviceSlowLinkTracker.diagnostic
        }

        return try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .physical,
            name: name,
            runtime: runtime,
            hardwareModel: hardwareModel == "unknown" ? nil : hardwareModel,
            modelName: hardwareModel == "unknown" ? nil : IOSDeviceModelName.name(forProductType: hardwareModel),
            manufacturer: "Apple",
            observedState: state,
            bootIdentity: state == .started ? bootIdentity(of: present, bootSessionID: bootSessionID) : nil,
            diagnostic: diagnostic,
            physicalConnection: PhysicalDeviceConnection(
                transports: present.transports,
                activeTransport: sessionTransport.flatMap { present.transports.contains($0) ? $0 : nil }
                    ?? present.activeTransport,
                hardwareModel: hardwareModel,
                wirelessSetUp: wirelessSetUp(present: present, outcome: outcome, turnedOn: wirelessTurnedOn),
                networkAddress: present.networkAddress
            ),
            observedMonotonicNanoseconds: observedMonotonicNanoseconds
        )
    }

    /// Whether the device's Wi-Fi connection is set up for this Mac: it reaches the Mac over the network
    /// already, Trail turned the switches on during this plug, or lockdown said both are on. `nil`
    /// when lockdown could not be read.
    static func wirelessSetUp(present: IOSPresentDevice, outcome: IOSLockdownOutcome, turnedOn: Bool) -> Bool? {
        if present.transports.contains(.network) || turnedOn { return true }
        guard case let .values(values) = outcome else { return nil }
        return values.wirelessSetUp
    }

    private static let logger = TrailLogger(.ios, "device-boot-identity")
    private static let fallbackLogged = Mutex(Set<String>())

    /// What tells one boot of the device from the next: lockdown's `BootSessionID`, which changes on
    /// every reboot and only then. Without it (not read, or the device does not report it) the
    /// identity falls back to the usbmuxd attach generation: a reboot detaches and re-attaches the
    /// device, which moves it, but so does a replug, which only makes a tool re-apply what it set.
    static func bootIdentity(of present: IOSPresentDevice, bootSessionID: String? = nil) -> String {
        if let bootSessionID, !bootSessionID.isEmpty { return bootSessionID }
        let firstTime = fallbackLogged.withLock { $0.insert(present.udid).inserted }
        if firstTime {
            logger.debug(
                "no BootSessionID; boot identity falls back to the usbmuxd attach generation",
                ["device": .id(present.udid)]
            )
        }
        return "usbmuxd-attach-\(present.attachGeneration)"
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
