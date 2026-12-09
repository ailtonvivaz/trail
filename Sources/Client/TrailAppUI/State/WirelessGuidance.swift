import Foundation
import TrailClient

/// What a refused Wi-Fi connection asks of its user: the localized reason for a daemon diagnostic
/// code, and the action beside it when there is one. The same words in both apps; their catalogs
/// carry the keys.
public struct WirelessGuidance: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case openLocalNetworkSettings
    }

    public let code: String
    public let message: LocalizedStringResource
    public let action: Action?

    public init(code: String) {
        self.code = code
        action = code == "adb_local_network_denied" ? .openLocalNetworkSettings : nil
        message = switch code {
        case "adb_server_unavailable": "wifi.diagnostic.adb_server_unavailable"
        case "adb_mdns_unavailable": "wifi.diagnostic.adb_mdns_unavailable"
        case "pairing_service_not_found": "wifi.diagnostic.pairing_service_not_found"
        case "pairing_service_ambiguous": "wifi.diagnostic.pairing_service_ambiguous"
        case "pairing_rejected": "wifi.diagnostic.pairing_rejected"
        case "connect_failed": "wifi.diagnostic.connect_failed"
        case "pairing_expired": "wifi.diagnostic.pairing_expired"
        case "adb_local_network_denied": "wifi.diagnostic.adb_local_network_denied"
        case "wireless_connection_address_needed": "wifi.diagnostic.wireless_connection_address_needed"
        case "wireless_invalid_address": "wifi.diagnostic.wireless_invalid_address"
        case "wireless_route_timeout": "wifi.diagnostic.wireless_route_timeout"
        case "wireless_enable_failed": "wifi.diagnostic.wireless_enable_failed"
        case "wireless_needs_cable": "wifi.diagnostic.wireless_needs_cable"
        // An iPhone refusing "Use over Wi-Fi": the same words as the device's own unavailable card.
        case "device_untrusted": "device.unavailable.device_untrusted.ios.detail"
        case "requires_unlock": "wifi.diagnostic.requires_unlock"
        default: "wifi.diagnostic.unknown"
        }
    }

    public static func from(_ error: any Error) -> Self {
        guard let error = error as? TrailClientError else { return Self(code: "unknown") }
        let code = error.details.first { $0.key == "diagnostic" }?.value ?? error.code.rawValue
        return Self(code: code)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.code == rhs.code
    }
}
