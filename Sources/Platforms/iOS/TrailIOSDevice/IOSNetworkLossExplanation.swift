import TrailRuntime

/// Says in one sentence why an iPhone on Wi-Fi is not there, from what the direct discovery knows
/// (`IOSNetworkDiscovery.lastLossReason`, `localNetworkAccess`). Pure; the sentence is the descriptor's
/// `device_disconnected` message so the CLI, MCP and the Desktop all read the same text. Trail never
/// asks for root: every fix is a setting or a cable.
enum IOSNetworkLossExplanation {
    static let localNetworkSettingsPath = "System Settings › Privacy & Security › Local Network"

    /// `nil` when there is nothing to add to the plain `device_disconnected` diagnostic.
    static func diagnostic(reason: String?, localNetworkAccess: IOSLocalNetworkAccess?) -> SafeDiagnostic? {
        var fields: [DiagnosticField] = []
        var message: String?
        if localNetworkAccess == .denied {
            fields.append(DiagnosticField(key: "localNetworkAccess", value: "denied"))
            message = "Local Network access is denied for Trail, so it cannot see the iPhone on Wi-Fi. "
                + "Allow Trail in \(localNetworkSettingsPath)."
        }
        if let reason {
            fields.append(DiagnosticField(key: "networkLoss", value: reason))
            message = message ?? sentence(for: reason)
        }
        guard let message else { return nil }
        return SafeDiagnostic(
            code: (localNetworkAccess == .denied
                ? PhysicalDeviceDiagnostic.localNetworkDenied
                : PhysicalDeviceDiagnostic.deviceDisconnected).rawValue,
            message: message,
            fields: fields
        )
    }

    static func sentence(for reason: String) -> String {
        switch reason {
        case "timeout":
            "The iPhone stopped answering on Wi-Fi."
        case "sleepy":
            "The iPhone is asleep; wake it or connect the cable."
        case "connection":
            "The Wi-Fi connection to the iPhone dropped."
        case "unreachable":
            "The iPhone is not reachable on this network."
        case "refused":
            "The iPhone refused this Mac's heartbeat; reconnect it by cable once."
        case "unresolved":
            "The iPhone advertised itself on Wi-Fi but its address did not resolve."
        case "endpoint":
            "The iPhone's Wi-Fi address could not be used."
        case "open":
            "Trail could not open a Wi-Fi connection to the iPhone."
        default:
            "The iPhone is not reachable on Wi-Fi."
        }
    }

    /// The Doctor's `local_network` check: Local Network permission only matters for the Wi-Fi path, so a
    /// denial is `attention` (the cable still works), never `blocked`.
    static func localNetworkCheck(_ access: IOSLocalNetworkAccess?) throws -> ReadinessCheck? {
        switch access {
        case nil:
            return nil
        case .available?:
            return try .passed(IOSDeviceReadinessChecks.localNetworkCode)
        case .unknown?:
            return try ReadinessCheck(
                code: IOSDeviceReadinessChecks.localNetworkCode,
                status: .unknown,
                diagnostic: SafeDiagnostic(
                    code: "local_network_unknown",
                    message: "macOS has not said yet whether Trail may use the Local Network."
                )
            )
        case .denied?:
            return try ReadinessCheck(
                code: IOSDeviceReadinessChecks.localNetworkCode,
                status: .attention,
                diagnostic: SafeDiagnostic(
                    code: "local_network_denied",
                    message: "Local Network access is denied for Trail, so iPhones on Wi-Fi are not visible "
                        + "(a cable still works). Allow Trail in \(localNetworkSettingsPath).",
                    fields: [DiagnosticField(key: "settings", value: localNetworkSettingsPath)]
                )
            )
        }
    }
}
