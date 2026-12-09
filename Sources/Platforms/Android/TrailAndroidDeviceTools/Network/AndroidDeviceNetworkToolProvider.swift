import Foundation
import TrailRuntime
import TrailTools

/// A physical Android phone has no network interception in v1: Android's proxy setting is global,
/// so every app on the phone would lose HTTPS while Trail intercepts. Every operation says so,
/// before any adb call; nothing is written to the device or to a restore ledger.
extension AndroidDeviceToolsProvider: NetworkToolProvider {
    package static let networkUnsupportedMessage =
        "Network interception isn’t available on a physical Android device. Android’s proxy setting applies to every app on the phone, so HTTPS would stop working in all of them while it runs."

    package static func networkUnsupportedDiagnostic() -> SafeDiagnostic {
        PhysicalDeviceDiagnostic.physicalUnsupported.diagnostic(
            message: networkUnsupportedMessage,
            fields: [.init(key: "capability", value: "network")]
        )
    }

    package static func networkUnsupportedError() -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: networkUnsupportedMessage,
            details: [
                .init(key: "reason", value: PhysicalDeviceDiagnostic.physicalUnsupported.rawValue),
                .init(key: "capability", value: "network"),
            ]
        )
    }

    package var networkCapability: ToolCapabilityAvailability {
        let diagnostic = Self.networkUnsupportedDiagnostic()
        return ToolCapabilityAvailability(
            id: .network,
            status: .unavailable,
            operations: ["clear", "configure", "probe"].map {
                ToolOperationAvailability(id: $0, status: .unavailable, diagnostic: diagnostic)
            },
            diagnostic: diagnostic
        )
    }

    package func configureNetworkProxy(
        _: NetworkProxyConfiguration,
        for context: ToolSessionContext
    ) async throws -> NetworkProxyConfigurationPayload {
        try validate(context)
        throw Self.networkUnsupportedError()
    }

    package func clearNetworkProxy(for context: ToolSessionContext) async throws {
        try validate(context)
        throw Self.networkUnsupportedError()
    }

    package func probeNetworkProxy(
        _: NetworkProxyProbeRequest,
        for context: ToolSessionContext
    ) async throws -> NetworkProxyProbePayload {
        try validate(context)
        throw Self.networkUnsupportedError()
    }
}
