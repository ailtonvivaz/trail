import Foundation
import TrailIOSSimulator
import TrailLogging
import TrailRuntime
import TrailTools

/// The simulator owns its audio route. The application ID scopes activity reporting only.
public actor IOSSimulatorMicrophoneProvider: MicrophoneProvider {
    struct Route: Sendable {
        let select: @Sendable (@escaping @Sendable () -> Void) async throws -> Void
        let ownsHost: @Sendable () async throws -> Bool
        let restore: @Sendable () async throws -> Void

        static func simulator(_ udid: String) -> Self {
            let route = IOSSimulatorAudioRoute(udid: udid)
            return Self(
                select: { _ = try await route.selectHost(onChange: $0) },
                ownsHost: { try await route.ownsHost() },
                restore: { _ = try await route.restore() }
            )
        }
    }

    typealias Close = @Sendable () -> Void
    typealias Observe = @Sendable (String, String, @escaping @Sendable (Bool) -> Void) throws -> Close

    private struct Input {
        let token: UUID
        let route: Route
        let close: Close
        let onEvent: @Sendable (MicrophoneProviderEvent) -> Void
    }

    private static let logger = TrailLogger(.ios, "microphone")
    private let makeRoute: @Sendable (String) -> Route
    private let observe: Observe
    private var inputs: [DeviceID: Input] = [:]
    private var pendingRestores: [DeviceID: Route] = [:]

    public init() {
        makeRoute = Route.simulator
        observe = { udid, app, changed in
            let activity = try SimulatorMicrophoneActivity(
                nativeIdentifier: udid, applicationID: app, onChange: changed
            )
            return { activity.close() }
        }
    }

    init(makeRoute: @escaping @Sendable (String) -> Route, observe: @escaping Observe) {
        self.makeRoute = makeRoute
        self.observe = observe
    }

    public nonisolated var permission: String { "managedBySimulator" }

    public nonisolated func supportedSources(for deviceID: DeviceID) -> [String] {
        deviceID.namespace == .iOSSimulator ? ["host"] : []
    }

    public func set(
        _ selection: MicrophoneSelection,
        using access: DeviceSessionAccess,
        onEvent: @escaping @Sendable (MicrophoneProviderEvent) -> Void
    ) async throws {
        let id = access.deviceID
        guard supportedSources(for: id).contains(selection.source) else {
            throw TrailError(code: .capabilityUnavailable, message: "Choose a supported microphone source.")
        }
        guard let app = selection.applicationID,
              try await access.listApplications().applications.contains(where: { $0.applicationID == app && !$0.isSystem })
        else {
            throw TrailError(code: .invalidArgument, message: "Choose an installed simulator app.")
        }
        try await selectHost(deviceID: id, applicationID: app, onEvent: onEvent)
    }

    func selectHost(
        deviceID id: DeviceID, applicationID: String,
        onEvent: @escaping @Sendable (MicrophoneProviderEvent) -> Void
    ) async throws {
        try Task.checkCancellation()
        try await retryRestore(id)
        let previous = inputs[id]
        let token = previous?.token ?? UUID()
        let route = previous?.route ?? makeRoute(id.nativeIdentifier)
        let close = try observe(id.nativeIdentifier, applicationID) { running in
            onEvent(running ? .started : .finished(duration: nil))
        }
        do {
            // Switching the observed app must preserve the original route for off.
            if previous == nil {
                try await route.select { [weak self] in
                    Task { await self?.inputChanged(id, token: token) }
                }
            }
            try Task.checkCancellation()
            guard try await route.ownsHost(), inputs[id]?.token == previous?.token else {
                throw TrailError(code: .capabilityUnavailable, message: "The simulator's audio input changed. Try again.")
            }
            try Task.checkCancellation()
        } catch {
            close()
            if previous == nil {
                pendingRestores[id] = route
                do {
                    try await retryRestore(id)
                } catch {
                    Self.logger.debug("Could not restore simulator input after selection: \(error: error)")
                    throw TrailError(
                        code: .actionOutcomeUnknown,
                        message: "The simulator input may have changed. Use off to retry restoring it.",
                        retryable: true
                    )
                }
            }
            throw error
        }
        inputs[id] = Input(token: token, route: route, close: close, onEvent: onEvent)
        previous?.close()
    }

    private func inputChanged(_ id: DeviceID, token: UUID) async {
        guard let input = inputs[id], input.token == token else { return }
        do {
            guard try await !input.route.ownsHost() else { return }
        } catch {
            Self.logger.debug("Could not check simulator input: \(error: error)")
            return
        }
        guard let current = inputs[id], current.token == token else { return }
        inputs[id] = nil
        current.close()
        current.onEvent(.failed)
        // The route checks ownership before restoring. A newer choice belongs to its caller.
        do {
            try await current.route.restore()
        } catch {
            Self.logger.debug("Could not release the changed simulator input: \(error: error)")
        }
    }

    public func stop(deviceID id: DeviceID) async throws {
        if let input = inputs.removeValue(forKey: id) {
            input.close()
            pendingRestores[id] = input.route
        }
        try await retryRestore(id)
    }

    public func discard(deviceID: DeviceID) async {
        inputs.removeValue(forKey: deviceID)?.close()
        pendingRestores[deviceID] = nil
    }

    private func retryRestore(_ id: DeviceID) async throws {
        guard let route = pendingRestores[id] else { return }
        try await Task { try await route.restore() }.value
        pendingRestores[id] = nil
    }
}
