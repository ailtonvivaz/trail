import Foundation
import Synchronization
import TrailLogging
import TrailRuntime

/// Which ABI of the Rust library is linked and which one the Swift side was written for.
public struct IOSLibraryABI: Sendable, Hashable {
    public let linked: UInt32
    public let expected: UInt32

    public init(linked: UInt32, expected: UInt32) {
        self.linked = linked
        self.expected = expected
    }
}

/// What the device says about its Wi-Fi switches (lockdown domain `com.apple.mobile.wireless_lockdown`).
public struct IOSWirelessState: Sendable, Hashable {
    /// `EnableWifiConnections` (Finder's "Show this iPhone when on Wi-Fi"); `nil` when not reported.
    public let connectionsEnabled: Bool?

    public init(connectionsEnabled: Bool?) {
        self.connectionsEnabled = connectionsEnabled
    }
}

/// Reads the device's Wi-Fi switches without changing them. Throws `IOSLockdownFailure`.
public protocol IOSWirelessStateReading: Sendable {
    func readWirelessState(udid: String, transport: DeviceTransport) async throws -> IOSWirelessState
}

/// The Doctor's checks of the physical iPhone: pure over injected readers, read-only (never writes
/// to a device, so any device may be checked whoever owns it) and never opens a Session.
struct IOSDeviceReadinessChecks: Sendable {
    static let usbmuxdCode = "usbmuxd"
    static let libraryCode = "idevice_library"
    static let pairingCode = "pairing"
    static let osVersionCode = "os_version"
    static let developerModeCode = "developer_mode"
    static let developerDiskImageCode = "developer_disk_image"
    static let lockCode = "lock"
    static let wifiConnectionsCode = "wifi_connections"
    static let transportCode = "transport"
    static let localNetworkCode = "local_network"

    /// Each read has this long per device; devices run in parallel, so the whole probe stays near it.
    static let readTimeoutNanoseconds: UInt64 = 3_000_000_000

    private static let logger = TrailLogger(.ios, "device.doctor")

    /// Asks usbmuxd for its device list (the presence monitor's client); throws when it does not answer.
    let usbmuxdProbe: @Sendable () async throws -> Int
    /// Nil leaves the `idevice_library` check out (no Rust library in this build).
    let libraryABI: (@Sendable () -> IOSLibraryABI)?
    let lockdown: any IOSLockdownReading
    /// Nil makes the `developer_disk_image` check `unknown`.
    let ddiStatus: (any IOSDDIStatusReading)?
    /// A dedicated Wi-Fi switch reader; nil reads the switch from the lockdown values (one session).
    let wirelessState: (any IOSWirelessStateReading)?
    /// What the direct Wi-Fi discovery knows about the Local Network permission; nil (no direct path) leaves
    /// the `local_network` check out.
    let localNetworkAccess: (@Sendable () -> IOSLocalNetworkAccess?)?
    let timeoutNanoseconds: UInt64

    init(
        usbmuxdProbe: @escaping @Sendable () async throws -> Int,
        libraryABI: (@Sendable () -> IOSLibraryABI)? = nil,
        lockdown: any IOSLockdownReading,
        ddiStatus: (any IOSDDIStatusReading)? = nil,
        wirelessState: (any IOSWirelessStateReading)? = nil,
        localNetworkAccess: (@Sendable () -> IOSLocalNetworkAccess?)? = nil,
        timeoutNanoseconds: UInt64 = IOSDeviceReadinessChecks.readTimeoutNanoseconds
    ) {
        self.usbmuxdProbe = usbmuxdProbe
        self.libraryABI = libraryABI
        self.lockdown = lockdown
        self.ddiStatus = ddiStatus
        self.wirelessState = wirelessState
        self.localNetworkAccess = localNetworkAccess
        self.timeoutNanoseconds = timeoutNanoseconds
    }

    // MARK: Host

    /// `usbmuxd`, `idevice_library`, then `local_network` (the iPhone's Wi-Fi path).
    func hostChecks() async throws -> [ReadinessCheck] {
        var checks = [try await usbmuxdCheck()]
        if let libraryABI { checks.append(try Self.libraryCheck(libraryABI())) }
        if let access = localNetworkAccess?(), let check = try IOSNetworkLossExplanation.localNetworkCheck(access) {
            checks.append(check)
        }
        return checks
    }

    private func usbmuxdCheck() async throws -> ReadinessCheck {
        let probe = usbmuxdProbe
        switch await Self.timed(nanoseconds: timeoutNanoseconds, { try await probe() }) {
        case .success:
            return try .passed(Self.usbmuxdCode)
        case let .failure(error):
            Self.logger.debug(
                "usbmuxd did not answer the Doctor",
                ["error.type": .type(of: error), "error": .error(error)]
            )
            return try ReadinessCheck(
                code: Self.usbmuxdCode,
                status: .blocked,
                diagnostic: SafeDiagnostic(
                    code: "usbmuxd_unavailable",
                    message: "usbmuxd did not answer; without it the Mac sees no iPhone."
                )
            )
        }
    }

    static func libraryCheck(_ abi: IOSLibraryABI) throws -> ReadinessCheck {
        let fields = [
            DiagnosticField(key: "linkedABI", value: String(abi.linked)),
            DiagnosticField(key: "expectedABI", value: String(abi.expected)),
        ]
        if abi.linked == abi.expected { return try .passed(libraryCode) }
        return try ReadinessCheck(
            code: libraryCode,
            status: .blocked,
            diagnostic: SafeDiagnostic(
                code: "idevice_library_abi_mismatch",
                message: "The physical device library does not match this Trail build; rebuild it.",
                fields: fields
            )
        )
    }

    // MARK: Devices

    /// One entry per present device, in the given order, devices read in parallel.
    func run(devices: [IOSPresentDevice]) async throws -> [PhysicalDeviceReadiness] {
        let results = await withTaskGroup(of: (Int, PhysicalDeviceReadiness?).self) { group in
            for (index, device) in devices.enumerated() {
                group.addTask {
                    do {
                        return (index, try await self.readiness(of: device))
                    } catch {
                        Self.logger.debug(
                            "device checks could not be built",
                            ["device": .id(device.udid), "error.type": .type(of: error), "error": .error(error)]
                        )
                        return (index, nil)
                    }
                }
            }
            var collected: [Int: PhysicalDeviceReadiness] = [:]
            for await (index, readiness) in group {
                if let readiness { collected[index] = readiness }
            }
            return collected
        }
        return devices.indices.compactMap { results[$0] }
    }

    private func readiness(of device: IOSPresentDevice) async throws -> PhysicalDeviceReadiness {
        async let lockdownRead = read(device) { try await self.lockdown.readValues(udid: device.udid, transport: device.activeTransport) }
        async let ddiRead = readDDI(device)
        let lockdown = await lockdownRead
        // The lockdown values already carry the Wi-Fi switch: one lockdown session per device, not
        // two racing for the same budget. A dedicated reader (tests) still wins when given.
        let wireless: Result<IOSWirelessState, any Error>? = if wirelessState != nil {
            await readWireless(device)
        } else {
            lockdown.map { IOSWirelessState(connectionsEnabled: $0.wifiConnectionsEnabled) }
        }
        let readings = Readings(
            lockdown: lockdown,
            ddi: await ddiRead,
            hasDDIReader: ddiStatus != nil,
            wireless: wireless,
            hasWirelessReader: true
        )
        let values = try? readings.lockdown.get()
        return PhysicalDeviceReadiness(
            deviceID: try DeviceID(namespace: .iOSDevice, nativeIdentifier: device.udid),
            name: values?.deviceName.flatMap { $0.isEmpty ? nil : $0 } ?? device.udid,
            checks: try Self.checks(device: device, readings: readings)
        )
    }

    /// What was read for one device. A nil optional reading means "no reader" (see `has…Reader`).
    struct Readings: Sendable {
        let lockdown: Result<IOSLockdownValues, any Error>
        let ddi: Result<IOSDDIStatus, any Error>?
        let hasDDIReader: Bool
        let wireless: Result<IOSWirelessState, any Error>?
        let hasWirelessReader: Bool

        init(
            lockdown: Result<IOSLockdownValues, any Error>,
            ddi: Result<IOSDDIStatus, any Error>? = nil,
            hasDDIReader: Bool? = nil,
            wireless: Result<IOSWirelessState, any Error>? = nil,
            hasWirelessReader: Bool? = nil
        ) {
            self.lockdown = lockdown
            self.ddi = ddi
            self.hasDDIReader = hasDDIReader ?? (ddi != nil)
            self.wireless = wireless
            self.hasWirelessReader = hasWirelessReader ?? (wireless != nil)
        }
    }

    private func readDDI(_ device: IOSPresentDevice) async -> Result<IOSDDIStatus, any Error>? {
        guard let reader = ddiStatus else { return nil }
        return await read(device) { try await reader.readStatus(udid: device.udid, transport: device.activeTransport) }
    }

    private func readWireless(_ device: IOSPresentDevice) async -> Result<IOSWirelessState, any Error>? {
        guard let reader = wirelessState else { return nil }
        return await read(device) { try await reader.readWirelessState(udid: device.udid, transport: device.activeTransport) }
    }

    private func read<Value: Sendable>(
        _ device: IOSPresentDevice,
        _ operation: @escaping @Sendable () async throws -> Value
    ) async -> Result<Value, any Error> {
        let result = await Self.timed(nanoseconds: timeoutNanoseconds, operation)
        if case let .failure(error) = result {
            Self.logger.debug(
                "device read failed for the Doctor",
                ["device": .id(device.udid), "error.type": .type(of: error), "error": .error(error)]
            )
        }
        return result
    }

    /// Pure: the checks of one device from what was read.
    static func checks(device: IOSPresentDevice, readings: Readings) throws -> [ReadinessCheck] {
        var checks: [ReadinessCheck] = []
        switch readings.lockdown {
        case let .success(values):
            checks.append(try .passed(pairingCode))
            checks.append(try osVersionCheck(productVersion: values.productVersion))
            let developerMode = try developerModeCheck(
                lockdownValue: values.developerModeEnabled,
                ddiValue: (try? readings.ddi?.get())?.developerModeEnabled
            )
            checks.append(developerMode)
            if developerMode.status == .blocked {
                // Developer Mode off keeps the developer disk image from mounting: the one cause to fix is
                // the setting, so the image line must not send the person to Xcode.
                checks.append(try unknown(developerDiskImageCode, reason: "developer_mode_disabled", "The developer disk image mounts only after Developer Mode is turned on."))
            } else if readings.hasDDIReader {
                checks.append(try ddiCheck(readings.ddi))
            } else {
                checks.append(try unknown(developerDiskImageCode, reason: "ddi_reader_unavailable", "The developer disk image status cannot be read in this build."))
            }
            // A trusted device answers lockdown while its screen is locked, so an answer says
            // nothing about the lock: no `lock` line unless lockdown refused for it (below).
        case let .failure(error):
            switch error as? IOSLockdownFailure {
            case .untrusted:
                checks.append(try ReadinessCheck(
                    code: pairingCode,
                    status: .blocked,
                    diagnostic: PhysicalDeviceDiagnostic.deviceUntrusted.diagnostic()
                ))
            case .locked:
                checks.append(try unknown(pairingCode, reason: "device_locked", "Pairing cannot be read while the device is locked."))
                checks.append(try ReadinessCheck(
                    code: lockCode,
                    status: .attention,
                    diagnostic: PhysicalDeviceDiagnostic.requiresUnlock.diagnostic(fields: [
                        .init(key: "hint", value: "Unlock the iPhone; Trail never unlocks it."),
                    ])
                ))
            case .notFound, .other, nil:
                checks.append(try unknown(pairingCode, reason: "lockdown_unreadable", "The device did not answer the check in time."))
            }
        }
        if readings.hasWirelessReader {
            checks.append(try wifiConnectionsCheck(readings.wireless))
        }
        checks.append(try transportCheck(device.transports))
        return checks
    }

    static func osVersionCheck(productVersion: String?) throws -> ReadinessCheck {
        guard let productVersion, let major = Int(productVersion.split(separator: ".").first ?? "") else {
            return try unknown(osVersionCode, reason: "os_version_unreadable", "The iOS version was not reported.")
        }
        let fields = [
            DiagnosticField(key: "productVersion", value: productVersion),
            DiagnosticField(key: "minimumMajorVersion", value: String(IOSDeviceDescriptorMapper.minimumMajorVersion)),
        ]
        if major >= IOSDeviceDescriptorMapper.minimumMajorVersion {
            return try .passed(
                osVersionCode,
                diagnostic: SafeDiagnostic(code: "os_version_supported", message: "The iOS version is supported.", fields: fields)
            )
        }
        return try ReadinessCheck(
            code: osVersionCode,
            status: .blocked,
            diagnostic: PhysicalDeviceDiagnostic.osVersionUnsupported.diagnostic(fields: fields)
        )
    }

    static func developerModeCheck(lockdownValue: Bool?, ddiValue: Bool?) throws -> ReadinessCheck {
        switch lockdownValue ?? ddiValue {
        case true?:
            return try .passed(developerModeCode)
        case false?:
            return try ReadinessCheck(
                code: developerModeCode,
                status: .blocked,
                diagnostic: IOSDeviceDescriptorMapper.developerModeDisabledDiagnostic
            )
        case nil:
            return try unknown(developerModeCode, reason: "developer_mode_unreadable", "The device did not report Developer Mode.")
        }
    }

    static func ddiCheck(_ reading: Result<IOSDDIStatus, any Error>?) throws -> ReadinessCheck {
        switch reading {
        case let .success(status)?:
            if status.mounted { return try .passed(developerDiskImageCode) }
            return try ReadinessCheck(
                code: developerDiskImageCode,
                status: .blocked,
                diagnostic: SafeDiagnostic(
                    code: PhysicalDeviceDiagnostic.developerDiskImageMissing.rawValue,
                    message: "The developer disk image is not mounted. Open Xcode with the iPhone connected "
                        + "so it mounts it; Trail does not mount it."
                )
            )
        case .failure?, nil:
            return try unknown(developerDiskImageCode, reason: "ddi_status_unreadable", "The developer disk image status could not be read.")
        }
    }

    static func wifiConnectionsCheck(_ reading: Result<IOSWirelessState, any Error>?) throws -> ReadinessCheck {
        switch reading {
        case let .success(state)?:
            switch state.connectionsEnabled {
            case true?:
                return try .passed(wifiConnectionsCode)
            case false?:
                return try ReadinessCheck(
                    code: wifiConnectionsCode,
                    status: .attention,
                    diagnostic: SafeDiagnostic(
                        code: "wifi_connections_off",
                        // Trail turns it on itself when asked: no trip to Finder.
                        message: "The iPhone is reachable by cable only. To use it without the cable, turn its "
                            + "Wi-Fi connection on: `trail devices wifi <device>`, or Turn On in Trail Desktop."
                    )
                )
            case nil:
                return try unknown(wifiConnectionsCode, reason: "wifi_state_unreadable", "The device did not report its Wi-Fi switch.")
            }
        case .failure?, nil:
            return try unknown(wifiConnectionsCode, reason: "wifi_state_unreadable", "The Wi-Fi switch could not be read.")
        }
    }

    static func transportCheck(_ transports: [DeviceTransport]) throws -> ReadinessCheck {
        let fields = [
            DiagnosticField(key: "usb", value: String(transports.contains(.usb))),
            DiagnosticField(key: "network", value: String(transports.contains(.network))),
        ]
        guard !transports.isEmpty else {
            return try ReadinessCheck(
                code: transportCode,
                status: .blocked,
                diagnostic: PhysicalDeviceDiagnostic.deviceDisconnected.diagnostic(fields: fields)
            )
        }
        return try .passed(
            transportCode,
            diagnostic: SafeDiagnostic(code: "transport_available", message: "The device is reachable.", fields: fields)
        )
    }

    private static func unknown(_ code: String, reason: String, _ message: String) throws -> ReadinessCheck {
        try ReadinessCheck(code: code, status: .unknown, diagnostic: SafeDiagnostic(code: reason, message: message))
    }

    // MARK: Timeout

    struct TimedOut: Error {}

    /// Runs `operation` unstructured and gives up after `nanoseconds`: the blocking library calls
    /// underneath do not honour cancellation, so a structured race would wait for them.
    static func timed<Value: Sendable>(
        nanoseconds: UInt64,
        _ operation: @escaping @Sendable () async throws -> Value
    ) async -> Result<Value, any Error> {
        await withCheckedContinuation { (continuation: CheckedContinuation<Result<Value, any Error>, Never>) in
            let resumed = Mutex(false)
            let finish: @Sendable (Result<Value, any Error>) -> Void = { result in
                let first = resumed.withLock { done in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: result) }
            }
            let work = Task {
                do { finish(.success(try await operation())) } catch { finish(.failure(error)) }
            }
            Task {
                try? await Task.sleep(nanoseconds: nanoseconds)
                finish(.failure(TimedOut()))
                work.cancel()
            }
        }
    }
}
