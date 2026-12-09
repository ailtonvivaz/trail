import Foundation
import Observation
import TrailMirror

/// What the Wi-Fi connection offer reads of a device: both apps' device models answer it, so the
/// rules below live once. Reached by cable, free to use, not held by another Trail.
public protocol WifiConnectionDevice: CableTrackedDevice {
    /// The daemon's word on whether the Wi-Fi connection is set up for this Mac; nil when unknown.
    var wirelessSetUp: Bool? { get }
    /// Another Trail holds the device.
    var isHeldByOtherTrail: Bool { get }
    /// Trail is not using the device, nor opening it.
    var isUsageFree: Bool { get }
}

/// "Use over Wi-Fi" for a physical device on its cable (Android or iPhone); the person's click is
/// the consent. The device's new route arrives on the devices topic.
public protocol WifiConnectionServicing: Sendable {
    func useDeviceOverWifi(deviceID: String) async throws
    /// Restarts the Mac's adb server (kill, then start by Trail), so it runs with Trail's Local
    /// Network access. Offered when the switch failed with `adb_local_network_denied`; the click is
    /// the consent (other programs that use adb reconnect in about a second).
    func restartADBServer() async throws
}

/// When the canvas card of a physical device on its cable offers "Turn On Wi-Fi Connection". A pure
/// decision, every condition on its own. Trail never turns the device's Wi-Fi on by itself unless the
/// global setting says so: with it on the plug already does it, so there is nothing to offer.
public enum WifiConnectionButtonPolicy {
    public static func isShown(
        device: some WifiConnectionDevice,
        route: DeviceSurfaceRoute,
        turnsOnWirelessWhenPlugged: Bool?
    ) -> Bool {
        // On the cable, with the daemon saying the Wi-Fi connection is not set up (`wirelessSetUp == false`;
        // already on, or not known, is never offered).
        guard route == .usb, device.isPhysicalDevice, device.hasUSBRoute, device.wirelessSetUp == false else {
            return false
        }
        // Free to use: not held by another Trail, not already in use or opening.
        guard !device.isHeldByOtherTrail, device.isUsageFree else { return false }
        // Only while the global setting is known to be off.
        return turnsOnWirelessWhenPlugged == false
    }

    /// What the cable card says about the device's Wi-Fi connection, above Use.
    public enum Line: Equatable, Sendable {
        /// Off, with Turn On beside it.
        case offer
        /// The daemon says it is on: only said, nothing to do.
        case on
    }

    /// The line of the card for `route`, nil when there is nothing to say: on Wi-Fi the title already says
    /// it, and an unknown state (`wirelessSetUp == nil`) is never guessed.
    public static func line(
        device: some WifiConnectionDevice,
        route: DeviceSurfaceRoute,
        turnsOnWirelessWhenPlugged: Bool?
    ) -> Line? {
        guard route == .usb, device.isPhysicalDevice else { return nil }
        if device.wirelessSetUp == true { return .on }
        return isShown(device: device, route: route, turnsOnWirelessWhenPlugged: turnsOnWirelessWhenPlugged)
            ? .offer : nil
    }
}

/// The "Turn On Wi-Fi Connection" button of one device's canvas card. The click is the consent. On
/// success nothing is kept: the Wi-Fi route arrives on the devices topic and the button goes away.
@MainActor
@Observable
public final class DeviceWifiConnectionController {
    public enum Phase: Equatable {
        case idle
        case working
        /// The operation failed; the button is back, with the reason beside it.
        case failed(WirelessGuidance)
    }

    public let deviceID: String
    public private(set) var phase: Phase = .idle

    /// The global setting as the daemon last said it (nil until it does); set by the app.
    @ObservationIgnored public var turnsOnWirelessWhenPlugged: @MainActor () -> Bool? = { nil }

    @ObservationIgnored private let service: (any WifiConnectionServicing)?
    @ObservationIgnored private var task: Task<Void, Never>?

    public init(deviceID: String, service: (any WifiConnectionServicing)?) {
        self.deviceID = deviceID
        self.service = service
    }

    public var isWorking: Bool { phase == .working }

    public func line(device: some WifiConnectionDevice, route: DeviceSurfaceRoute) -> WifiConnectionButtonPolicy.Line? {
        WifiConnectionButtonPolicy.line(
            device: device,
            route: route,
            turnsOnWirelessWhenPlugged: turnsOnWirelessWhenPlugged()
        )
    }

    /// The switch failed because the Mac's adb server cannot reach the local network: Restart adb
    /// takes the button's place.
    public var offersADBRestart: Bool {
        if case let .failed(guidance) = phase { return guidance.code == "adb_local_network_denied" }
        return false
    }

    /// Restart adb, then turn the Wi-Fi connection on again: one click for what the failure asked.
    public func restartADBAndTurnOn() {
        guard !isWorking, let service else { return }
        phase = .working
        task = Task { [weak self, deviceID] in
            do {
                try await service.restartADBServer()
                AppUILog.state.info("adb server restarted for Wi-Fi device=\(deviceID, privacy: .id)")
            } catch {
                AppUILog.state.notice(
                    "adb server restart failed device=\(deviceID, privacy: .id) error=\(error: error)"
                )
                self?.phase = .failed(WirelessGuidance.from(error))
                return
            }
            guard let self else { return }
            self.phase = .idle
            self.turnOn()
        }
    }

    public func turnOn() {
        guard !isWorking else { return }
        guard service != nil else {
            AppUILog.state.debug("Wi-Fi connection has no service device=\(deviceID, privacy: .id)")
            phase = .failed(WirelessGuidance(code: "unknown"))
            return
        }
        phase = .working
        task = Task { [weak self, deviceID, service] in
            do {
                try await service?.useDeviceOverWifi(deviceID: deviceID)
                self?.phase = .idle
                AppUILog.state.info("Wi-Fi connection turned on device=\(deviceID, privacy: .id)")
            } catch is CancellationError {
                AppUILog.state.debug("Wi-Fi connection cancelled device=\(deviceID, privacy: .id)")
                self?.phase = .idle
            } catch {
                AppUILog.state.notice(
                    "Wi-Fi connection failed device=\(deviceID, privacy: .id) error=\(error: error)"
                )
                self?.phase = .failed(WirelessGuidance.from(error))
            }
        }
    }
}
