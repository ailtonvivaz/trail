import Foundation
import TrailAndroidADB
import TrailRuntime

/// What the device itself says about one adb transport, read with `getprop` once the transport is
/// usable. `ro.serialno` is the identity; the adb serial of a network transport is an address.
public struct AndroidDeviceIdentity: Sendable, Hashable {
    public let serialNumber: String
    public let manufacturer: String
    public let model: String
    /// `ro.product.marketname` (else `ro.product.vendor.marketname`): the commercial name some
    /// vendors set apart from a coded `ro.product.model`; nil when the device does not set one.
    public let marketName: String?
    public let releaseVersion: String
    public let sdkLevel: Int?
    /// `ro.kernel.qemu` / `ro.boot.qemu`: an emulator reached over TCP (`adb connect`, Genymotion)
    /// looks like a network device to adb; it is never a physical device.
    public let isEmulator: Bool
    /// `/proc/sys/kernel/random/boot_id`: changes on every boot, so a Session's generation is
    /// tied to one boot (a reboot drops the adb transport, which reads it again).
    public let bootID: String?

    public init(
        serialNumber: String,
        manufacturer: String,
        model: String,
        marketName: String? = nil,
        releaseVersion: String,
        sdkLevel: Int?,
        isEmulator: Bool = false,
        bootID: String? = nil
    ) {
        self.serialNumber = serialNumber
        self.manufacturer = manufacturer
        self.model = model
        self.marketName = marketName.flatMap { $0.isEmpty ? nil : $0 }
        self.releaseVersion = releaseVersion
        self.sdkLevel = sdkLevel
        self.isEmulator = isEmulator
        self.bootID = bootID
    }
}

/// One way the host reaches a physical device right now.
public struct AndroidPhysicalRoute: Sendable, Hashable {
    /// The adb transport name to pass as `-s` / `host:transport:`. Changes on every reconnect for
    /// network transports; never shown as identity.
    public let adbSerial: String
    public let transport: DeviceTransport
    public let state: ADBConnectionState
    public let transportID: String?
}

/// Every route of one physical Android device, grouped by `ro.serialno`.
public struct AndroidPhysicalDeviceObservation: Sendable, Hashable {
    public let deviceID: DeviceID
    public let serialNumber: String
    /// USB first, then network, each ordered by adb serial.
    public let routes: [AndroidPhysicalRoute]
    /// From the device when a route is usable, else adb's `model:` attribute, else nil.
    public let model: String?
    public let identity: AndroidDeviceIdentity?

    /// The route Trail uses: the first usable one (USB preferred, it is faster and never asks the
    /// network). Nil while no route is usable.
    public var activeRoute: AndroidPhysicalRoute? { routes.first { $0.state == .device } }

    public var connection: PhysicalDeviceConnection? {
        guard let activeRoute else { return nil }
        return try? PhysicalDeviceConnection(
            transports: routes.map(\.transport),
            activeTransport: activeRoute.transport,
            hardwareModel: model ?? serialNumber,
            wirelessSetUp: routes.contains { $0.transport == .network }
        )
    }

    /// Why the device cannot be used, or nil when a route is usable.
    public var diagnostic: SafeDiagnostic? {
        guard activeRoute == nil else { return nil }
        let field = [DiagnosticField(key: "adbState", value: routes.map { Self.describe($0.state) }.joined(separator: ","))]
        if routes.contains(where: { $0.state == .unauthorized || $0.state == .authorizing }) {
            return PhysicalDeviceDiagnostic.deviceUntrusted.diagnostic(
                message: "Unlock the phone and allow USB debugging: check \"Always allow from this computer\", then tap Allow.",
                fields: field
            )
        }
        if routes.contains(where: { if case .noPermissions = $0.state { true } else { false } }) {
            return PhysicalDeviceDiagnostic.deviceUntrusted.diagnostic(
                message: "The adb server has no permission to use this USB device. Unplug and plug the phone again; if it persists, restart the adb server.",
                fields: field
            )
        }
        return PhysicalDeviceDiagnostic.deviceDisconnected.diagnostic(
            message: "The phone is not answering over adb. Check the cable or the Wi-Fi network; Trail reconnects on its own.",
            fields: field
        )
    }

    static func describe(_ state: ADBConnectionState) -> String {
        switch state {
        case .device: "device"
        case .offline: "offline"
        case .unauthorized: "unauthorized"
        case .authorizing: "authorizing"
        case .connecting: "connecting"
        case .bootloader: "bootloader"
        case .recovery: "recovery"
        case .rescue: "rescue"
        case .sideload: "sideload"
        case .host: "host"
        case .noPermissions: "no_permissions"
        case .other: "other"
        }
    }
}

/// Groups the adb server's transports into physical devices. Pure: the caller supplies the
/// identities it has read from usable transports.
///
/// Identity of a transport, most to least authoritative:
/// 1. `ro.serialno` read from it (only possible in state `device`).
/// 2. USB: the adb serial, which adbd publishes from `ro.serialno` as the USB serial string.
/// 3. mDNS: the serial embedded in the instance name `adb-<serial>-<suffix>`.
/// A network address transport that cannot be read yet has no identity and is left out until it
/// becomes usable. Emulators are never physical devices.
public enum AndroidPhysicalDeviceInventory {
    public static func observe(
        entries: [ADBDeviceEntry],
        identities: [String: AndroidDeviceIdentity]
    ) -> [AndroidPhysicalDeviceObservation] {
        var routesBySerial: [String: [AndroidPhysicalRoute]] = [:]
        var adbModelBySerial: [String: String] = [:]
        var identityBySerial: [String: AndroidDeviceIdentity] = [:]

        for entry in entries {
            let transport: DeviceTransport
            switch entry.transportKind {
            case .emulator, .unknown: continue
            case .usb: transport = .usb
            case .networkMDNS, .networkAddress: transport = .network
            }
            let identity = entry.state == .device ? identities[entry.serial] : nil
            if identity?.isEmulator == true { continue }
            guard let serialNumber = identity?.serialNumber ?? inferredSerialNumber(entry) else {
                continue
            }
            routesBySerial[serialNumber, default: []].append(
                AndroidPhysicalRoute(
                    adbSerial: entry.serial,
                    transport: transport,
                    state: entry.state,
                    transportID: entry.transportID
                )
            )
            if let identity { identityBySerial[serialNumber] = identity }
            if let model = entry.model { adbModelBySerial[serialNumber] = model }
        }

        return routesBySerial.compactMap { serialNumber, routes in
            guard let deviceID = try? DeviceID(namespace: .androidDevice, nativeIdentifier: serialNumber)
            else { return nil }
            let identity = identityBySerial[serialNumber]
            return AndroidPhysicalDeviceObservation(
                deviceID: deviceID,
                serialNumber: serialNumber,
                routes: routes.sorted {
                    ($0.transport, $0.adbSerial) < ($1.transport, $1.adbSerial)
                },
                model: identity.flatMap { $0.model.isEmpty ? nil : $0.model } ?? adbModelBySerial[serialNumber],
                identity: identity
            )
        }
        .sorted { $0.deviceID < $1.deviceID }
    }

    static func inferredSerialNumber(_ entry: ADBDeviceEntry) -> String? {
        switch entry.transportKind {
        case .usb:
            return entry.serial
        case .networkMDNS:
            // adb-<serial>-<suffix>._adb-tls-connect._tcp
            return ADBMDNSInstanceName.serialNumber(of: entry.serial)
        case .networkAddress, .emulator, .unknown:
            return nil
        }
    }
}

/// Reads the identity of a usable transport through the adb server (one `getprop` round trip).
public struct AndroidDeviceIdentityReader: Sendable {
    private let client: ADBServerClient

    public init(client: ADBServerClient = ADBServerClient()) {
        self.client = client
    }

    public func read(adbSerial: String) async throws -> AndroidDeviceIdentity {
        let keys = [
            "ro.serialno", "ro.product.manufacturer", "ro.product.model",
            "ro.build.version.release", "ro.build.version.sdk", "ro.kernel.qemu", "ro.boot.qemu",
            "ro.product.marketname", "ro.product.vendor.marketname",
        ]
        // One shell, one line per property, in order; empty lines keep their slot.
        let command = keys.map { "getprop \($0)" }.joined(separator: ";")
            + ";cat /proc/sys/kernel/random/boot_id"
        let output = String(decoding: try await client.shell(serial: adbSerial, command: command), as: UTF8.self)
        let values = output.replacingOccurrences(of: "\r", with: "")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard values.count >= keys.count + 1, !values[0].isEmpty else {
            throw ADBServerError.protocolViolation(detail: "getprop returned no serial number")
        }
        return AndroidDeviceIdentity(
            serialNumber: values[0],
            manufacturer: values[1],
            model: values[2],
            marketName: values[7].isEmpty ? values[8] : values[7],
            releaseVersion: values[3],
            sdkLevel: Int(values[4]),
            isEmulator: values[5] == "1" || values[6] == "1",
            bootID: values[keys.count].isEmpty ? nil : values[keys.count]
        )
    }
}
