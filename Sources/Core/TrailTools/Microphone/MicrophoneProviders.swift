import Foundation
import TrailRuntime

/// One microphone provider per device namespace, behind the single provider the controller uses.
/// A namespace without a provider supports no source.
public struct MicrophoneProviders: MicrophoneProvider {
    private let providers: [DeviceNamespace: any MicrophoneProvider]
    private let host: (any MicrophoneProvider)?

    /// `host` answers `permission`, the Mac's microphone authorization; it is usually the provider
    /// that can open the Mac's input.
    public init(_ providers: [DeviceNamespace: any MicrophoneProvider], host: (any MicrophoneProvider)? = nil) {
        self.providers = providers
        self.host = host
    }

    public var permission: String { host?.permission ?? "unavailable" }

    public func permission(for deviceID: DeviceID) -> String {
        providers[deviceID.namespace]?.permission(for: deviceID) ?? "unavailable"
    }

    public func supportedSources(for deviceID: DeviceID) -> [String] {
        providers[deviceID.namespace]?.supportedSources(for: deviceID) ?? []
    }

    public var hostInputs: [MicrophoneInput] { host?.hostInputs ?? [] }
    public var defaultHostInput: String? { host?.defaultHostInput }
    public func hostInputChanges() -> AsyncStream<Void> { host?.hostInputChanges() ?? AsyncStream { $0.finish() } }
    public func monitorHostInput(
        _ input: String?,
        onLevel: @escaping @Sendable (Double) -> Void,
        onFailure: @escaping @Sendable () -> Void
    ) throws -> (any HostMicrophoneRecording)? {
        try host?.monitorHostInput(input, onLevel: onLevel, onFailure: onFailure)
    }

    public func unsupportedReason(for deviceID: DeviceID) -> String? {
        providers[deviceID.namespace]?.unsupportedReason(for: deviceID)
    }

    public func set(
        _ selection: MicrophoneSelection,
        using access: DeviceSessionAccess,
        onEvent: @escaping @Sendable (MicrophoneProviderEvent) -> Void
    ) async throws {
        guard let provider = providers[access.deviceID.namespace] else {
            throw TrailError(code: .capabilityUnavailable, message: "Microphone simulation is unavailable on this device.")
        }
        try await provider.set(selection, using: access, onEvent: onEvent)
    }

    public func stop(deviceID: DeviceID) async throws {
        try await providers[deviceID.namespace]?.stop(deviceID: deviceID)
    }

    public func discard(deviceID: DeviceID) async {
        await providers[deviceID.namespace]?.discard(deviceID: deviceID)
    }
}
