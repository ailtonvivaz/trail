import Foundation
import TrailRuntime

/// What discovery needs from lockdown's `GetValue`, read over a TLS session with the pairing record.
public struct IOSLockdownValues: Sendable, Hashable {
    public let deviceName: String?
    /// The hardware model, e.g. `iPhone18,1`.
    public let productType: String?
    /// The OS version, e.g. `27.0.1`.
    public let productVersion: String?
    /// Whether a passcode is set. Says nothing about whether the device is locked right now.
    public let passwordProtected: Bool?
    /// `nil` when the device does not report it (before iOS 16, or the read failed).
    public let developerModeEnabled: Bool?
    /// Changes on every reboot of the device; `nil` when the device does not report it.
    public let bootSessionID: String?
    /// The device's language (`com.apple.international`), e.g. `pt-BR`; `nil` when not reported.
    public let language: String?
    /// The device's region (`com.apple.international`), e.g. `pt_BR`; `nil` when not reported.
    public let locale: String?
    /// `EnableWifiConnections` (`com.apple.mobile.wireless_lockdown`), read only; `nil` when not reported.
    public let wifiConnectionsEnabled: Bool?
    /// `EnableWifiDebugging` (Xcode's "Connect via network"), read only; `nil` when not reported.
    public let wifiDebuggingEnabled: Bool?

    public init(
        deviceName: String?,
        productType: String?,
        productVersion: String?,
        passwordProtected: Bool?,
        developerModeEnabled: Bool?,
        bootSessionID: String? = nil,
        language: String? = nil,
        locale: String? = nil,
        wifiConnectionsEnabled: Bool? = nil,
        wifiDebuggingEnabled: Bool? = nil
    ) {
        self.deviceName = deviceName
        self.productType = productType
        self.productVersion = productVersion
        self.passwordProtected = passwordProtected
        self.developerModeEnabled = developerModeEnabled
        self.bootSessionID = bootSessionID
        self.language = language
        self.locale = locale
        self.wifiConnectionsEnabled = wifiConnectionsEnabled
        self.wifiDebuggingEnabled = wifiDebuggingEnabled
    }

    /// Whether the Wi-Fi connection is set up for this Mac: both switches on. `false` when one is
    /// reported off; `nil` when neither says off and one is not reported.
    public var wirelessSetUp: Bool? {
        switch (wifiConnectionsEnabled, wifiDebuggingEnabled) {
        case (true?, true?): true
        case (false?, _), (_, false?): false
        default: nil
        }
    }
}

/// Why lockdown could not be read.
public enum IOSLockdownFailure: Error, Sendable, Hashable {
    /// No pairing record, or the device refused the pairing or the session (not trusted, or the
    /// trust dialog is still open).
    case untrusted(String)
    /// The device is locked: lockdown refuses the session until the user unlocks it.
    case locked(String)
    /// usbmuxd no longer lists the device.
    case notFound(String)
    case other(String)

    public var message: String {
        switch self {
        case let .untrusted(message), let .locked(message), let .notFound(message), let .other(message): message
        }
    }
}

/// Reads lockdown values for one device. Throws `IOSLockdownFailure`. The implementation backed by
/// the Rust library lives in `TrailIOSDeviceIDevice`.
public protocol IOSLockdownReading: Sendable {
    func readValues(udid: String, transport: DeviceTransport) async throws -> IOSLockdownValues
}

/// The JSON the Rust library returns (`trail_idevice_lockdown_values_json`, ABI 14).
public enum IOSLockdownJSON {
    private struct Envelope: Decodable {
        struct Values: Decodable {
            let DeviceName: String?
            let ProductType: String?
            let ProductVersion: String?
            let PasswordProtected: Bool?
            let DeveloperModeStatus: Bool?
            let BootSessionID: String?
            let Language: String?
            let Locale: String?
            let EnableWifiConnections: Bool?
            let EnableWifiDebugging: Bool?
        }

        struct Failure: Decodable {
            let kind: String
            let message: String
        }

        let ok: Bool
        let values: Values?
        let error: Failure?
    }

    public static func decode(_ data: Data) throws -> IOSLockdownValues {
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: data)
        } catch {
            throw IOSLockdownFailure.other("The lockdown reply was not understood.")
        }
        if envelope.ok, let values = envelope.values {
            return IOSLockdownValues(
                deviceName: values.DeviceName,
                productType: values.ProductType,
                productVersion: values.ProductVersion,
                passwordProtected: values.PasswordProtected,
                developerModeEnabled: values.DeveloperModeStatus,
                bootSessionID: values.BootSessionID,
                language: values.Language,
                locale: values.Locale,
                wifiConnectionsEnabled: values.EnableWifiConnections,
                wifiDebuggingEnabled: values.EnableWifiDebugging
            )
        }
        let failure = envelope.error
        let message = failure?.message ?? "The lockdown reply carried no values."
        switch failure?.kind {
        case "untrusted": throw IOSLockdownFailure.untrusted(message)
        case "locked": throw IOSLockdownFailure.locked(message)
        case "not_found": throw IOSLockdownFailure.notFound(message)
        default: throw IOSLockdownFailure.other(message)
        }
    }
}

/// What turning the device's Wi-Fi switches on for this Mac did (`IOSWirelessEnabling`).
public struct IOSWirelessSwitches: Sendable, Hashable {
    /// The switches found off and turned on now; empty when both were already on.
    public let enabled: [String]

    public init(enabled: [String]) {
        self.enabled = enabled
    }
}

/// Turns on, for this Mac, the switches that let it reach the device over Wi-Fi once the cable is
/// gone (lockdown domain `com.apple.mobile.wireless_lockdown`: `EnableWifiConnections`, Finder's
/// "Show this iPhone when on Wi-Fi"; `EnableWifiDebugging`, Xcode's "Connect via network"). A switch
/// already on is left alone. Throws `IOSLockdownFailure`.
public protocol IOSWirelessEnabling: Sendable {
    func enableWireless(udid: String, transport: DeviceTransport) async throws -> IOSWirelessSwitches
}

/// The JSON of `trail_idevice_lockdown_enable_wifi_json` (ABI 13).
public enum IOSWirelessSwitchesJSON {
    private struct Envelope: Decodable {
        struct Values: Decodable {
            let enabled: [String]
        }

        struct Failure: Decodable {
            let kind: String
            let message: String
        }

        let ok: Bool
        let values: Values?
        let error: Failure?
    }

    public static func decode(_ data: Data) throws -> IOSWirelessSwitches {
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: data)
        } catch {
            throw IOSLockdownFailure.other("The lockdown Wi-Fi reply was not understood.")
        }
        if envelope.ok, let values = envelope.values {
            return IOSWirelessSwitches(enabled: values.enabled)
        }
        let message = envelope.error?.message ?? "The lockdown Wi-Fi reply carried no values."
        switch envelope.error?.kind {
        case "untrusted": throw IOSLockdownFailure.untrusted(message)
        case "locked": throw IOSLockdownFailure.locked(message)
        case "not_found": throw IOSLockdownFailure.notFound(message)
        default: throw IOSLockdownFailure.other(message)
        }
    }
}

/// What the device's `mobile_image_mounter` says, read only (`trail_idevice_ddi_status_json`, ABI 14).
public struct IOSDDIStatus: Sendable, Hashable {
    /// Whether a developer disk image is mounted.
    public let mounted: Bool
    /// `nil` when the device did not answer the question.
    public let developerModeEnabled: Bool?

    public init(mounted: Bool, developerModeEnabled: Bool?) {
        self.mounted = mounted
        self.developerModeEnabled = developerModeEnabled
    }
}

/// Reads the developer disk image status of one device. Throws `IOSLockdownFailure`. Never mounts.
public protocol IOSDDIStatusReading: Sendable {
    func readStatus(udid: String, transport: DeviceTransport) async throws -> IOSDDIStatus
}

/// The JSON of `trail_idevice_ddi_status_json` (ABI 14).
public enum IOSDDIStatusJSON {
    private struct Envelope: Decodable {
        struct Failure: Decodable {
            let kind: String
            let message: String
        }

        let ok: Bool
        let mounted: Bool?
        let developerMode: Bool?
        let error: Failure?
    }

    public static func decode(_ data: Data) throws -> IOSDDIStatus {
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: data)
        } catch {
            throw IOSLockdownFailure.other("The developer disk image reply was not understood.")
        }
        if envelope.ok, let mounted = envelope.mounted {
            return IOSDDIStatus(mounted: mounted, developerModeEnabled: envelope.developerMode)
        }
        let message = envelope.error?.message ?? "The developer disk image reply carried no status."
        switch envelope.error?.kind {
        case "untrusted": throw IOSLockdownFailure.untrusted(message)
        case "locked": throw IOSLockdownFailure.locked(message)
        case "not_found": throw IOSLockdownFailure.notFound(message)
        default: throw IOSLockdownFailure.other(message)
        }
    }
}
