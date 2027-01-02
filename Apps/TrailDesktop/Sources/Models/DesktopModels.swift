import Foundation
import TrailAppUI
import TrailClient
import TrailMedia
import TrailMirror

enum DesktopDevicePlatform: String, Hashable, Sendable {
    case iOS
    case android

    var systemImage: String {
        switch self {
        case .iOS: "trail.iphone"
        case .android: "trail.android-phone"
        }
    }
}

enum DesktopDeviceState: String, Hashable, Sendable {
    case stopped
    case started
    case transitioning
    case unavailable
    case unknown
}

extension DesktopDeviceState {
    var localizationKey: LocalizedStringResource {
        switch self {
        case .started: "device.state.started"
        case .stopped: "device.state.stopped"
        case .transitioning: "device.state.transitioning"
        case .unavailable: "device.state.unavailable"
        case .unknown: "device.state.unknown"
        }
    }
}

/// Whether the Mac reaches a physical device (cable or network).
enum DesktopDevicePresence: String, Hashable, Sendable {
    case connected
    case disconnected
}

extension DesktopDevicePresence {
    init(_ presence: DevicePresence) {
        switch presence {
        case .connected: self = .connected
        case .disconnected: self = .disconnected
        }
    }
}

extension DesktopDeviceDisplayState {
    /// The state the daemon derived; the Desktop never recomputes it.
    init(_ state: DeviceDisplayState) {
        switch state {
        case .starting: self = .starting
        case .stopping: self = .stopping
        case .off: self = .off
        case .disconnected: self = .disconnected
        case .inUseByOtherTrail: self = .inUseByOtherTrail
        case .needsAttention: self = .needsAttention
        case .connected: self = .connected
        case .on: self = .on
        case .opening: self = .opening
        case .inUse: self = .inUse
        case .reconnecting: self = .reconnecting
        case .failed: self = .failed
        }
    }
}

extension DesktopDeviceUsage {
    init(_ usage: DeviceUsage) {
        let state: DesktopDeviceUsageState = switch usage.state {
        case .free: .free
        case .opening: .opening
        case .inUse: .inUse
        case .reconnecting: .reconnecting
        case .failed: .failed
        }
        self.init(
            state: state,
            requested: usage.requested,
            activeOperations: usage.activeOperations,
            failureCode: usage.failureCode,
            failureReason: usage.failureReason,
            clients: usage.clients.map { client in
                // A kind this build does not know is still an external client: it maps to `.other`.
                DesktopDeviceUsageClient(
                    kind: DesktopDeviceUsageClient.Kind(rawValue: client.kind) ?? .other,
                    instanceID: client.instanceID,
                    active: client.active
                )
            }
        )
    }
}

/// What the list and the Info show of a device, in the daemon's precedence. The wire carries it; `init(fallbackFrom:)` derives the same from the older fields
/// until the wire field is mapped.
enum DesktopDeviceDisplayState: String, Hashable, Sendable {
    case starting
    case stopping
    case off
    case disconnected
    case inUseByOtherTrail
    case needsAttention
    case connected
    case on
    /// A physical device this Trail is opening (the user clicked Use).
    case opening
    /// A physical device this Trail has open: mirror, input and inspection run.
    case inUse
    /// A physical device in use whose route dropped; Trail brings it back by itself.
    case reconnecting
    /// A physical device Trail could not open (or keep open) and will not retry by itself.
    case failed

    init(fallbackFrom device: DesktopDevice) {
        if device.isPhysical, device.presence != .disconnected, let usage = device.usage {
            switch usage.state {
            case .free: break
            case .opening: self = .opening; return
            case .inUse: self = .inUse; return
            case .reconnecting: self = .reconnecting; return
            case .failed: self = .failed; return
            }
        }
        if device.presence == .disconnected {
            self = .disconnected
        } else if device.state == .transitioning {
            self = .starting
        } else if device.holder != nil {
            self = .inUseByOtherTrail
        } else if device.isPhysical || device.presence != nil {
            self = device.diagnosticCode != nil || device.state == .unavailable ? .needsAttention : .connected
        } else {
            switch device.state {
            case .stopped: self = .off
            case .started: self = .on
            case .transitioning: self = .starting
            case .unavailable, .unknown: self = .needsAttention
            }
        }
    }

    var localizationKey: LocalizedStringResource {
        switch self {
        case .starting: "device.display_state.starting"
        case .stopping: "device.display_state.stopping"
        case .off: "device.display_state.off"
        case .disconnected: "device.display_state.disconnected"
        case .inUseByOtherTrail: "device.display_state.in_use_by_other_trail"
        case .needsAttention: "device.display_state.needs_attention"
        case .connected: "device.display_state.connected"
        case .on: "device.display_state.on"
        case .opening: "device.display_state.opening"
        case .inUse: "device.display_state.in_use"
        case .reconnecting: "device.display_state.reconnecting"
        case .failed: "device.display_state.failed"
        }
    }

    /// A transition: the list shows a spinner and the row keeps its place.
    var isTransition: Bool {
        self == .starting || self == .stopping || self == .opening || self == .reconnecting
    }
}

enum DesktopSessionReadiness: String, Hashable, Sendable {
    case notProbed
    case probing
    case ready
    case failed
}

enum DesktopDeviceTransport: String, Hashable, Sendable {
    case usb
    case network

    init(_ transport: DeviceTransport) {
        switch transport {
        case .usb: self = .usb
        case .network: self = .network
        }
    }
}

/// Where a physical device stands in Trail's use of it (device states E4): nothing opens until the
/// user asks to use it.
enum DesktopDeviceUsageState: String, Hashable, Sendable {
    case free
    case opening
    case inUse
    case reconnecting
    case failed
}

/// Who holds a Session on the device besides the daemon's own lease.
struct DesktopDeviceUsageClient: Hashable, Sendable {
    enum Kind: String, Hashable, Sendable {
        case cli
        case mcp
        case desktop
        /// A kind the wire carries that this build does not know (a newer client); treated as external.
        case other
    }

    let kind: Kind
    /// The Desktop instance that holds it, when the kind is `desktop`; nil for the others.
    let instanceID: String?
    /// Holds a lease now; false during the grace after its last one (a CLI whose command ended).
    var active: Bool = true

    /// The one rule shared with the CLI (`DeviceUsageClient.interruptsWhenUseStops`).
    var interruptsWhenUseStops: Bool {
        DeviceUsageClient.interruptsWhenUseStops(kind: kind.rawValue, active: active)
    }
}

/// The daemon's usage axis for a device, pushed with the `devices` topic. Nil on a device means
/// the daemon did not say: a physical device that is connected reads as free.
struct DesktopDeviceUsage: Hashable, Sendable {
    let state: DesktopDeviceUsageState
    /// The person (or an agent) asked to use the device and it stays asked across a dropped route.
    let requested: Bool
    let activeOperations: Int
    /// The code of the error that made the state `failed`.
    var failureCode: String? = nil
    /// The `reason` of that error, when it named one.
    var failureReason: String? = nil
    var clients: [DesktopDeviceUsageClient] = []

    /// The same use, ignoring how many finite operations run now: each tap or screenshot moves
    /// `activeOperations`, and that alone must not reopen or re-settle the workspace.
    func sameUse(as other: DesktopDeviceUsage?) -> Bool {
        guard let other else { return false }
        return state == other.state && requested == other.requested
            && failureCode == other.failureCode && failureReason == other.failureReason
            && clients == other.clients
    }
}

struct DesktopDevice: Identifiable, Hashable, Sendable {
    let id: String
    let reference: String
    let platform: DesktopDevicePlatform
    let name: String
    let runtime: String?
    let state: DesktopDeviceState
    let readiness: DesktopSessionReadiness
    let diagnosticCode: String?
    /// The daemon's hardware model (iOS device type, Android `hw.device.name`); nil when the
    /// platform does not say.
    var hardwareModel: String? = nil
    /// The model to show (`DeviceDescriptor.shownModel`): the commercial name, else the
    /// identifier; nil when the daemon knows neither.
    var model: String? = nil
    /// The maker as the daemon reports it (`DeviceDescriptor.manufacturer`: "samsung", "Xiaomi" for
    /// Redmi and POCO too, "Apple"); nil when it does not say.
    var manufacturer: String? = nil
    /// The oldest OS the daemon supports, from an `os_version_unsupported` diagnostic: the iOS major
    /// version, or the Android SDK level. nil for any other diagnostic.
    var diagnosticMinimumVersion: Int? = nil
    var isPhysical: Bool = false
    var appInstance: AppInstance? = nil
    var isInstance: Bool { appInstance != nil }
    var enrollmentDrivesDeviceUI: Bool { platform == .android && !isInstance }
    var instanceButtons: [MirrorHardwareButton] {
        guard let appInstance, appInstance.state == .ready else { return [] }
        return MirrorHardwareButton.allCases.filter { appInstance.operations.contains("press_button.\($0.rawValue)") }
    }

    var supportsSoundOutput: Bool {
        guard let appInstance else { return allowsWorkspaceSession }
        return appInstance.state == .ready && appInstance.operations.contains("get_sound_output")
            && appInstance.operations.contains("set_sound_output")
    }
    /// Whether the device offers an operation. A target that lists its operations offers only those; a whole
    /// device offers what its platform has. Views ask this, never which kind of device it is.
    func supports(_ operation: String) -> Bool { appInstance?.operations.contains(operation) ?? true }

    /// The device runs its whole system: a home screen behind the app, protected screens, several fingers.
    var runsSystem: Bool { appInstance == nil }
    /// Behind the app there is a home screen to touch.
    var showsHomeScreen: Bool { supports("go_home.screen") }
    /// The device only stands upright or on its side, with no upside down and no left or right.
    var turnsBetweenTwoPositions: Bool { !runsSystem }
    var supportsVideoCapture: Bool { supports("start_video") }
    var supportsScreenshot: Bool { supports("take_screenshot") }
    var installsApplications: Bool { supports("install_app") }
    var hasSimulatorServices: Bool { platform == .iOS && supports("set_simulator_services") }

    var systemButtons: Set<DeviceSystemButton> {
        DeviceSystemButton.all(isAndroid: platform == .android).filter {
            switch $0 {
            case .home: supports("go_home")
            case .back: supports("go_back")
            case .appSwitcher: supports("open_app_switcher")
            }
        }
    }

    /// What the app pill's menu can do on this device.
    var applicationActions: [ApplicationPillAction] {
        ApplicationPillAction.allCases.filter {
            switch $0 {
            case .relaunch: supports("launch_app.relaunch")
            case .terminate: supports("terminate_app")
            case .reset, .uninstall: supports("erase_app")
            }
        }
    }
    var transports: [DesktopDeviceTransport] = []
    var activeTransport: DesktopDeviceTransport? = nil
    /// The daemon's word on whether the Wi-Fi connection is set up for this Mac: an
    /// iPhone's switches are on, an Android has a network route; nil when it does not know.
    var wirelessSetUp: Bool? = nil
    /// Whether the Mac reaches a physical device; nil for a virtual one.
    var presence: DesktopDevicePresence? = nil
    /// Whether Trail has this device on its list of known devices (a physical device it saw
    /// before); a virtual device is always known.
    var isKnown: Bool = true
    /// The last moment the daemon saw a physical device present.
    var lastSeen: Date? = nil
    /// The route the device was last reached by.
    var lastTransport: DesktopDeviceTransport? = nil
    /// The other Trail that drives the device, when one does.
    var holder: TrailDeviceHolder? = nil
    /// The daemon's `displayState`, when the wire carries it; `displayState` falls back to the
    /// local derivation until then.
    var reportedDisplayState: DesktopDeviceDisplayState? = nil
    /// The use of the device by Trail; nil when the daemon does not say (read as free).
    var usage: DesktopDeviceUsage? = nil

    /// What the list and the Info say of the device: the daemon's word, else derived locally.
    var displayState: DesktopDeviceDisplayState {
        reportedDisplayState ?? DesktopDeviceDisplayState(fallbackFrom: self)
    }

    /// A physical device on its cable whose Wi-Fi connection the daemon says is not set up yet:
    /// "Use over Wi-Fi" turns it on (Android: wireless debugging; iPhone: the Wi-Fi switches of
    /// lockdown). Unknown (`nil`) and already set up (`true`) are not offered.
    var canUseOverWifi: Bool {
        isPhysical && transports.contains(.usb) && wirelessSetUp == false
    }

    var isOnWifi: Bool {
        transports.contains(.network)
    }

    var isStarted: Bool {
        state == .started
    }

    /// The 3D model the fold mirror draws this device on; nil for a device without its own
    /// model, which stays in the 2D mirror (never another device's model).
    var foldModel: FoldDeviceModel? {
        FoldDeviceModel(hardwareModel: hardwareModel)
    }
}

struct DesktopDaemonIdentity: Hashable, Sendable {
    let bootID: String
    let processID: Int32
    let baseURL: URL
    let protocolVersion: String
}

/// Whether the device's lock screen holds the Session back. While it does, the mirror shows
/// the lock screen and takes the user's input to unlock it; what needs the unlocked device
/// (the Runner) waits. Trail never unlocks a device by itself.
enum DesktopDeviceLock: String, Hashable, Sendable {
    case locked
    case unlocking
    case unlocked

    var holdsSessionBack: Bool { self != .unlocked }
}

struct DesktopDeviceProbe: Hashable, Sendable {
    let sessionID: String
    let generation: UInt64
    let readiness: DesktopSessionReadiness
    let released: Bool
    let roundTripMilliseconds: Double
    /// Nil when the platform has no lock that holds a Session back.
    var deviceLock: DesktopDeviceLock? = nil
}

struct DesktopApplication: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let isSystem: Bool
    let bundlePath: String?
    /// The version people see and the build, when the platform says them.
    var version: String? = nil
    var build: String? = nil

    var versionAndBuild: String? {
        let values = [version, build.map { "(\($0))" }].compactMap { $0 }
        return values.isEmpty ? nil : values.joined(separator: " ")
    }
}

enum DesktopApplicationBuildType: Hashable, Sendable {
    case debug
    case profile
    case release
}

/// One app read on demand; every field the platform cannot say is nil.
struct DesktopApplicationDetails: Hashable, Sendable {
    let installedAt: Date?
    let updatedAt: Date?
    let minimumOSVersion: String?
    /// iOS: the SDK it was built with; Android: `targetSdk`.
    var targetSDKVersion: String? = nil
    /// Android only: `compileSdkVersion`.
    var compileSDKVersion: String? = nil
    /// iOS only: the Xcode that built it and that Xcode's build.
    var xcodeVersion: String? = nil
    var xcodeBuild: String? = nil
    /// Debug, Profile (Android only) or Release, when the build tells.
    let buildType: DesktopApplicationBuildType?
    var pushUnavailableReason: String? = nil
    let urlSchemes: [String]
    let linkDomains: [String]
    let bundleSizeBytes: Int64?
    let dataSizeBytes: Int64?
    /// The app's data folder on this Mac (iOS Simulator only).
    let dataContainerURL: URL?
}

struct DesktopApplicationInventory: Hashable, Sendable {
    let applications: [DesktopApplication]
    let selectedApplicationID: String?
}

enum DesktopApplicationOperation: String, Hashable, Sendable {
    case select
    case install
    case uninstall
    case launch
    case activate
    case terminate
    case reset
    case clearData
    case openURL
}

struct DesktopApplicationReceipt: Hashable, Sendable {
    let operation: DesktopApplicationOperation
    let applicationID: String?
    let selectedApplicationID: String?
    let sequence: UInt64
}

struct DesktopScreenshot: Hashable, Sendable {
    let png: Data
    let geometry: MirrorScreenGeometry
    let sha256: String
    /// The gallery's record when the image was kept there (an image Capture), nil for a look.
    var capture: Capture?
}

struct DesktopPerceptionElement: Identifiable, Hashable, Sendable {
    let id: String
    let stableID: String
    let parentID: String?
    let depth: Int
    let role: String
    let platformRole: String
    let accessibilityIdentifier: String?
    let label: String?
    let title: String?
    let value: String?
    let placeholder: String?
    let frame: CGRect
    let enabled: Bool
    let focused: Bool?
    let selected: Bool?

    var displayName: String {
        label ?? title ?? value ?? accessibilityIdentifier ?? role
    }
}

struct DesktopPerceptionSnapshot: Hashable, Sendable {
    let id: String
    let applicationID: String
    let geometry: MirrorScreenGeometry
    let quality: String
    let truncated: Bool
    let elements: [DesktopPerceptionElement]
    let semanticFingerprint: String
}

struct DesktopInputReceipt: Hashable, Sendable {
    let actionID: String
    let kind: String
    let sequence: UInt64
}


extension DesktopDevice: DeviceListEntry {
    var isAndroid: Bool { platform == .android }
    var searchIdentifiers: [String] { [id, reference] }
    var orderID: String { id }
}

extension DesktopDevice {
    var runtimeDisplayName: String? {
        if let appInstance { return "\(appInstance.engine) \(appInstance.version) · \(appInstance.deviceID.suffix(6))" }
        return DeviceRuntimeName.display(runtime)
    }
}

extension DeviceFilter.Platform {
    func includes(_ platform: DesktopDevicePlatform) -> Bool {
        includes(isAndroid: platform == .android)
    }
}

enum DeviceSelectionIntentPolicy {
    static func reconcile(
        preferredID: String?,
        currentID: String?,
        devices: [DesktopDevice]
    ) -> String? {
        if let preferredID {
            return devices.contains(where: { $0.id == preferredID }) ? preferredID : nil
        }
        return DeviceSelectionPolicy.reconcile(currentID: currentID, devices: devices.filter { !$0.isInstance })
    }
}
