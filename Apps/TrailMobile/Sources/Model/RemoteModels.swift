import Foundation
import Network
import TrailClient
import TrailMedia
import TrailMirror
import UIKit

/// A Mac this iPhone or iPad is paired with, and where its connection stands.
struct RemoteHost: Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var state: HostConnectionState

    var isUp: Bool { state.isConnected }
}

/// A Mac announcing Trail's remote access on the network (Bonjour). `id` is its daemon ID, so a
/// paired Mac is recognized by it.
struct RemoteMac: Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    /// The first 16 hex characters of the Mac's authority fingerprint, from the announcement.
    var fingerprintPrefix: String?
    /// The Bonjour service to reach it (`MacResolver` turns it into host and port when pairing).
    /// Nil for sample data.
    var endpoint: NWEndpoint?
    /// The announcement's `np=1`: the Mac takes a nearby pairing request now (Trail open there,
    /// remote access on, not paused).
    var nearbyAvailable = false
}

extension FoldPoseName {
    /// Every pose, in the order the poses pill shows them (a sample foldable offers them all).
    static let offered: [FoldPoseName] = [.closed, .book, .open, .laptop, .tent]
}

/// A simulator, an emulator or a physical device on a paired Mac, as that Mac's daemon lists it. The id carries the Mac
/// too: two Macs can each have a device with the same native id.
struct RemoteDevice: Identifiable, Hashable, Sendable {
    let id: HostedDeviceID
    var name: String
    var platform: DevicePlatform
    var family: DeviceFamily
    /// The platform's identifier of the device's hardware model (`DeviceDescriptor.hardwareModel`):
    /// it picks the 3D model of a foldable.
    var hardwareModel: String? = nil
    /// The OS version alone ("27.2"), as the Desktop sidebar shows it.
    var version: String
    var state: State
    /// Where the connection to the device's Mac stands. A device of a Mac that is not connected
    /// stays listed with its last known state, greyed out, until the Mac comes back.
    var hostState: HostConnectionState = .connected(protocolVersion: .current)
    /// Another Trail on the Mac (its data folder) holds the device.
    var heldByOtherTrail: String?
    /// A phone or tablet the Mac reaches by cable or Wi-Fi; nil for a simulator or an emulator.
    var physical: Physical?
    /// The daemon's word on what to show for the device; nil with sample data and while a change
    /// this client asked for is on its way (`displayState` derives it then).
    var reportedDisplayState: DeviceDisplayState?

    enum State: Hashable, Sendable {
        case stopped
        case starting
        case started
        /// Its runtime or system image is missing, or the Mac cannot use the physical device yet.
        case unavailable
    }

    /// What the Mac knows of a physical device: how it reaches it and whether Trail uses it.
    struct Physical: Hashable, Sendable {
        /// Trail's use of the device: nothing opens until its user asks (Use).
        var usage: DeviceUsageState = .free
        /// Trail was asked to use the device (it stays asked while reconnecting or failed).
        var usageRequested = false
        var failureCode: String?
        /// The `reason` of the failure, when it named one (`DeviceUsage.failureReason`).
        var failureReason: String?
        /// An agent or a CLI command works on the device: Stop Using interrupts it.
        var hasAgentOrCLIClient = false
        var transports: [DeviceTransport] = [.usb]
        var activeTransport: DeviceTransport? = .usb
        var lastTransport: DeviceTransport?
        /// The Mac reaches the device now.
        var isConnected = true
        /// Why the Mac cannot use it (`device_untrusted`, `requires_unlock`…).
        var diagnosticCode: String?
        var diagnosticMinimumVersion: Int?
        /// The Mac's word on whether the Wi-Fi connection is set up for it; nil when
        /// it does not know.
        var wirelessSetUp: Bool?

        /// The route the device is reached by now, as Trail Desktop reads it.
        var route: DeviceSurfaceRoute {
            let onWifi = activeTransport == .network
                || (activeTransport == nil && !transports.contains(.usb) && transports.contains(.network))
            return onWifi ? .network : .usb
        }
    }

    var isPhysical: Bool { physical != nil }
    var isHostUp: Bool { hostState.isConnected }

    /// What the list says of the device: the daemon's word, else derived from what this client knows.
    var displayState: DeviceDisplayState {
        if let reportedDisplayState { return reportedDisplayState }
        if let physical {
            guard physical.isConnected else { return .disconnected }
            switch physical.usage {
            case .opening: return .opening
            case .inUse: return .inUse
            case .reconnecting: return .reconnecting
            case .failed: return .failed
            case .free: break
            }
            if heldByOtherTrail != nil { return .inUseByOtherTrail }
            return physical.diagnosticCode != nil || state == .unavailable ? .needsAttention : .connected
        }
        if state == .starting { return .starting }
        if heldByOtherTrail != nil { return .inUseByOtherTrail }
        switch state {
        case .stopped: return .off
        case .started: return .on
        case .starting: return .starting
        case .unavailable: return .needsAttention
        }
    }

    /// The device can be used now: its Mac answers, and it is neither a physical device the Mac
    /// does not reach, one on a system Trail does not support, nor a virtual one without its runtime.
    var isAvailable: Bool {
        guard isHostUp, displayState != .disconnected else { return false }
        if PhysicalDeviceGuidance.keepsDeviceUnavailable(diagnosticCode: physical?.diagnosticCode) { return false }
        return isPhysical || state != .unavailable
    }

    /// The device's screen can be mirrored: a virtual device that runs, a physical one in use. A
    /// Mac that drops does not end this: the stream reconnects by itself.
    var isActive: Bool {
        if let physical { return physical.usage == .inUse && physical.isConnected }
        return state == .started
    }

    /// Use is offered on a connected physical device that is free (or failed: Try Again).
    var canUse: Bool {
        guard let physical, physical.isConnected, heldByOtherTrail == nil else { return false }
        return physical.usage == .free || physical.usage == .failed
    }

    /// Stop Using is offered once Trail was asked to use the physical device.
    var canStopUsing: Bool {
        guard let physical else { return false }
        return physical.usage != .free
    }

    /// What a physical device the Mac cannot use yet asks of its user.
    var guidance: PhysicalDeviceGuidance? {
        guard let physical, state == .unavailable else { return nil }
        return PhysicalDeviceGuidance(.init(
            diagnosticCode: physical.diagnosticCode,
            isAndroid: platform == .android,
            minimumVersion: physical.diagnosticMinimumVersion,
            usageRequested: physical.usageRequested,
            isDisconnected: displayState == .disconnected,
            lastReachedOverNetwork: physical.lastTransport == .network
        ))
    }
}

extension RemoteDevice: DeviceListEntry {
    var isAndroid: Bool { platform == .android }
    /// "iOS 27.2" / "Android 16", as the Desktop's runtime reads, so a search finds either.
    var runtime: String? {
        let system = isAndroid ? "Android" : "iOS"
        // A runtime without a version (an emulator whose image says only "Android") reads as the
        // system alone, never "Android Android".
        guard version.first?.isNumber == true else { return system }
        return "\(system) \(version)"
    }
    var searchIdentifiers: [String] { [id.deviceID] }
    var orderID: String { id.stringValue }
}

enum MirrorLink: Hashable, Sendable {
    case connecting
    case live
    case reconnecting
}

/// Where looking for Macs on the network stands. It goes with the Local Network permission, which
/// iOS asks once: the app explains before asking, and says how to turn it on when it was refused.
enum NearbySearch: Hashable, Sendable {
    /// Never asked: the pairing screen starts it as it shows, so iOS asks there.
    case notStarted
    case searching
    /// Local Network is off for the app: no Mac is found or reached until it is turned on in Settings.
    case denied
}

/// What the nearby sheet can offer. The typed digits belong to the field alone.
enum NearbyPairingStep: Hashable, Sendable {
    case contacting
    case entering(incorrect: Bool)
    case verifying
    case waiting
    case reconciling
}

/// Where pairing with a Mac stands.
enum PairingPhase: Hashable, Sendable {
    case searching
    /// A pairing link opened from outside the app (Camera, a message): the person confirms the
    /// Mac, shown with its whole authority fingerprint, before anything is sent to it.
    case confirmLink(macName: String, fingerprint: String)
    case found
    case nearby(macName: String, step: NearbyPairingStep)
    /// A QR or link. Only a link asks the person to compare the codes on the two screens.
    case awaitingConfirmation(macName: String, code: String?, codeConfirmed: Bool)
    /// The Mac allowed this device: shown until the person closes it, with what the Mac (`hostID`)
    /// brought to the list.
    case paired(macName: String, hostID: RemoteHost.ID)
    case failed(PairingFailure)
}

extension PairingPhase {
    /// A Mac was chosen and the pairing has not closed: its steps show in the pairing sheet (`PairingStep`).
    var isInFlight: Bool {
        switch self {
        case .searching, .found: false
        case .confirmLink, .nearby, .awaitingConfirmation, .paired, .failed: true
        }
    }
}

/// The phone or tablet running Trail Mobile, named as the person knows it ("iPhone", "iPad"): a brand name, so
/// it goes into the text unlocalized.
enum ThisDevice {
    @MainActor static var model: String { UIDevice.current.model }
}

/// Why pairing ended, in words for the person: what happened and what to do about it.
enum PairingFailure: Hashable, Sendable {
    /// Anything not listed: the QR or link may have expired.
    case generic
    case noApprover
    case busy
    case rateLimited
    case paused
    case remoteAccessOff
    case refused
    case expired
    case nearbyExpired(macName: String)
    case nearbyUnsupported
    case nearbyUnavailable
    case nearbyUncertain
    /// The Mac answered with another identity than it announced, or its answer did not match its
    /// commitment: someone else on the network may be posing as it. One text for both: the person
    /// does the same about either.
    case identityChanged
    /// The person said the codes differ: someone else may be answering for the Mac.
    case codesDeclined

    /// Maps the daemon's `reason` (the detail of a `forbidden` answer) to a failure.
    init(reason: String?) {
        switch reason {
        case "pairing_no_approver": self = .noApprover
        case "pairing_nearby_busy": self = .busy
        case "pairing_rate_limited": self = .rateLimited
        case "pairing_nearby_paused": self = .paused
        case "pairing_nearby_unsupported": self = .nearbyUnsupported
        case "remote_access_off": self = .remoteAccessOff
        // The exchange expired before the codes: to the person, the same as nobody answering.
        case "pairing_reveal_expired": self = .expired
        default: self = .generic
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .generic: "pairing.failed.title"
        case .noApprover: "pairing.failure.noApprover.title"
        case .busy: "pairing.failure.busy.title"
        case .rateLimited: "pairing.failure.rateLimited.title"
        case .paused: "pairing.failure.paused.title"
        case .remoteAccessOff: "pairing.failure.remoteOff.title"
        case .refused: "pairing.failure.refused.title"
        case .expired: "pairing.failure.expired.title"
        case .nearbyExpired: "pairing.nearby.expired.title"
        case .nearbyUnsupported: "pairing.nearby.unsupported.title"
        case .nearbyUnavailable: "pairing.nearby.unavailable.title"
        case .nearbyUncertain: "pairing.nearby.uncertain.title"
        case .identityChanged: "pairing.failure.identity.title"
        case .codesDeclined: "pairing.failure.declined.title"
        }
    }

    @MainActor
    var message: LocalizedStringResource {
        switch self {
        case .generic: "pairing.failed.description"
        case .noApprover: "pairing.failure.noApprover.message \(ThisDevice.model)"
        case .busy: "pairing.failure.busy.message"
        case .rateLimited: "pairing.failure.rateLimited.message"
        case .paused: "pairing.failure.paused.message"
        case .remoteAccessOff: "pairing.failure.remoteOff.message"
        case .refused: "pairing.failure.refused.message \(ThisDevice.model)"
        case .expired: "pairing.failure.expired.message"
        case let .nearbyExpired(macName): "pairing.nearby.expired.message \(macName)"
        case .nearbyUnsupported: "pairing.nearby.unsupported.message"
        case .nearbyUnavailable: "pairing.nearby.unavailable.message"
        case .nearbyUncertain: "pairing.nearby.uncertain.message"
        case .identityChanged: "pairing.failure.identity.message"
        case .codesDeclined: "pairing.failure.declined.message"
        }
    }
}

/// A request to a device's Mac that stays pending until the Mac answers.
/// The raw values are written to release logs as they are: a closed set of words, never user text.
enum RemoteDeviceAction: String, CaseIterable, Equatable, Sendable {
    case use
    case takeOver
    case stopUsing
    case restart
    case shutDown
}
