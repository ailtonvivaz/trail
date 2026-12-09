import Foundation
import TrailRuntime
import TrailAPITypes

/// Pairing and connecting a physical device over the network (`/v0/physical-device-pairings`,
/// `/v0/physical-device-connections`, `/v0/device-wifi-connections` and the `devicePairings` topic).
///
/// What leaves the daemon here never carries the pairing code: the request maps it into a
/// `PhysicalDevicePairingSecret` and no response type has a field for it. The QR payload is the one
/// secret a reply holds, and only the ticket replies do.
extension DaemonWireMapper {
    static func physicalDevicePairingRequest(
        _ source: Components.Schemas.PhysicalDevicePairingRequest
    ) -> PhysicalDevicePairingRequest {
        PhysicalDevicePairingRequest(
            platform: devicePlatform(source.platform),
            method: pairingMethod(source.method),
            code: source.code.map(PhysicalDevicePairingSecret.init),
            address: source.address
        )
    }

    static func devicePlatform(_ source: Components.Schemas.DevicePlatform) -> DevicePlatform {
        switch source {
        case .ios: .iOS
        case .android: .android
        }
    }

    static func physicalDevicePairing(
        _ source: PhysicalDevicePairing
    ) -> Components.Schemas.PhysicalDevicePairing {
        .init(
            id: source.id,
            platform: source.platform == .iOS ? .ios : .android,
            method: source.method == .qr ? .qr : .code,
            state: pairingState(source.state),
            deviceId: source.deviceID?.rawValue,
            diagnostic: source.diagnostic.map(diagnostic),
            startedAtMilliseconds: milliseconds(source.startedAt),
            expiresAtMilliseconds: milliseconds(source.expiresAt)
        )
    }

    static func physicalDevicePairingTicket(
        _ source: PhysicalDevicePairingTicket,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.PhysicalDevicePairingTicketResponse {
        .init(
            pairing: physicalDevicePairing(source.pairing),
            qrPayload: source.qrPayload,
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    static func physicalDevicePairingResponse(
        _ source: PhysicalDevicePairing,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.PhysicalDevicePairingResponse {
        .init(
            pairing: physicalDevicePairing(source),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    /// The `devicePairings` topic value and nothing more: the attempts, never a secret.
    static func physicalDevicePairings(
        _ source: [PhysicalDevicePairing],
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.PhysicalDevicePairingsResponse {
        .init(
            pairings: source.map(physicalDevicePairing),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    static func physicalDeviceConnection(
        deviceID: DeviceID?,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.PhysicalDeviceConnectionResponse {
        .init(
            deviceId: deviceID?.rawValue,
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    private static func pairingMethod(
        _ source: Components.Schemas.PhysicalDevicePairingMethod
    ) -> PhysicalDevicePairingMethod {
        switch source {
        case .qr: .qr
        case .code: .code
        }
    }

    private static func pairingState(
        _ source: PhysicalDevicePairingState
    ) -> Components.Schemas.PhysicalDevicePairingState {
        switch source {
        case .waitingForScan: .waitingForScan
        case .discovering: .discovering
        case .pairing: .pairing
        case .paired: .paired
        case .connecting: .connecting
        case .connected: .connected
        case .pairedNotConnected: .pairedNotConnected
        case .failed: .failed
        case .cancelled: .cancelled
        case .expired: .expired
        }
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }
}
