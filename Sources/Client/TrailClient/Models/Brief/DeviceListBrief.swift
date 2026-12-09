import Foundation

/// Whether the device is on, in one word (`DeviceDescriptor.observedState`).
public enum DeviceBriefState: String, Codable, Hashable, Sendable, CaseIterable {
    case on
    case off
    case transitioning
    case unavailable
    case unknown

    public init(_ state: DeviceObservedState) {
        switch state {
        case .started: self = .on
        case .stopped: self = .off
        case .transitioning: self = .transitioning
        case .unavailable: self = .unavailable
        case .unknown: self = .unknown
        }
    }
}

/// Who uses the device. The owner of a device another Trail holds stays in the full result.
public enum DeviceBriefUse: String, Codable, Hashable, Sendable, CaseIterable {
    case free
    case thisTrail
    case otherTrail
}

/// How a physical device is reached (`DeviceTransport.network` is Wi-Fi).
public enum DeviceBriefTransport: String, Codable, Hashable, Sendable, CaseIterable {
    case usb
    case wifi

    public init(_ transport: DeviceTransport) {
        switch transport {
        case .usb: self = .usb
        case .network: self = .wifi
        }
    }
}

/// One device in the brief list. `ref` and `name` are accepted as
/// `deviceId`. Not in it: the canonical id, `bootIdentity`, runtime, executables, pids and counters.
///
/// Only when they exist: `model` (the commercial model, else the hardware identifier; left out
/// when it is the name, as an Android device is named by its model), `lock` (the lock screen holds the Session back; not part of the
/// descriptor, so the caller reads it and passes it in), `transport` (physical devices) and
/// `screenReader` (on).
public struct DeviceBrief: Codable, Hashable, Sendable {
    public let ref: String
    public let name: String
    public let model: String?
    public let platform: DevicePlatform
    public let environment: DeviceEnvironment
    public let state: DeviceBriefState
    public let use: DeviceBriefUse
    public let lock: DeviceLockState?
    public let transport: DeviceBriefTransport?
    public let screenReader: ScreenReaderKind?

    public init(
        ref: String,
        name: String,
        model: String? = nil,
        platform: DevicePlatform,
        environment: DeviceEnvironment,
        state: DeviceBriefState,
        use: DeviceBriefUse,
        lock: DeviceLockState? = nil,
        transport: DeviceBriefTransport? = nil,
        screenReader: ScreenReaderKind? = nil
    ) {
        self.ref = ref
        self.name = name
        self.model = model
        self.platform = platform
        self.environment = environment
        self.state = state
        self.use = use
        self.lock = lock
        self.transport = transport
        self.screenReader = screenReader
    }

    /// `lock` is kept only when the device is `locked` or `unlocking`; an unlocked device has none.
    public init(_ device: DeviceDescriptor, lock: DeviceLockState? = nil) {
        let use: DeviceBriefUse
        if device.holder != nil || device.displayState == .inUseByOtherTrail {
            use = .otherTrail
        } else if let usage = device.usage, usage.state != .free {
            use = .thisTrail
        } else {
            use = .free
        }
        self.init(
            ref: device.reference,
            name: device.name,
            model: device.shownModel.flatMap { $0 == device.name ? nil : $0 },
            platform: device.platform,
            environment: device.environment,
            state: DeviceBriefState(device.observedState),
            use: use,
            lock: lock == .unlocked ? nil : lock,
            transport: device.physicalConnection.map { DeviceBriefTransport($0.activeTransport) },
            screenReader: device.screenReader?.enabled == true ? device.screenReader?.reader : nil
        )
    }
}

/// The brief form of the device list. `notConfigured` and `diagnostics` only when not empty.
/// `configurationRequired` of the full list is left out: it is true exactly when every adapter
/// is in `notConfigured`, which the brief already carries.
public struct DeviceListBrief: Codable, Hashable, Sendable {
    public let devices: [DeviceBrief]
    public let notConfigured: [HostPlatformSetup]?
    public let diagnostics: [SafeDiagnostic]?

    public init(
        devices: [DeviceBrief],
        notConfigured: [HostPlatformSetup]? = nil,
        diagnostics: [SafeDiagnostic]? = nil
    ) {
        self.devices = devices
        self.notConfigured = notConfigured
        self.diagnostics = diagnostics
    }

    /// `locks` holds the lock state a caller read per canonical `deviceID`.
    public init(_ list: DeviceList, locks: [String: DeviceLockState] = [:]) {
        self.init(
            devices: list.devices.map { DeviceBrief($0, lock: locks[$0.deviceID]) },
            notConfigured: list.notConfigured.isEmpty ? nil : list.notConfigured,
            diagnostics: list.diagnostics.isEmpty ? nil : list.diagnostics
        )
    }
}

/// The brief form of a device power operation (start, stop, restart): `{"device":…,"state":"on"}`.
public struct DevicePowerBrief: Codable, Hashable, Sendable {
    public let device: String
    public let state: DeviceBriefState

    public init(device: String, state: DeviceBriefState) {
        self.device = device
        self.state = state
    }

    public init(_ descriptor: DeviceDescriptor) {
        self.init(device: descriptor.reference, state: DeviceBriefState(descriptor.observedState))
    }

    public init(_ receipt: DeviceStartReceipt) { self.init(receipt.device) }
    public init(_ receipt: DeviceStopReceipt) { self.init(receipt.device) }
    public init(_ receipt: DeviceRestartReceipt) { self.init(receipt.device) }
}
