import Foundation
import TrailClient
import TrailMirror

@MainActor
protocol ScreenCommandSending: Sendable {
    func sendCommand(_ command: ScreenStreamCommand) async throws
}

/// The device's live screen in Trail Desktop: the shared `MirrorStreamSession`, hosted by the
/// local daemon through `DesktopServicing`.
typealias ScreenStreamController = MirrorStreamSession

extension MirrorStreamSession: ScreenCommandSending {}

extension MirrorStreamSession {
    convenience init(
        deviceID: String,
        service: any DesktopServicing,
        requiresVisibleSurface: Bool = false,
        onDaemonIdentityObserved: @escaping @MainActor @Sendable (
            DesktopDaemonIdentity
        ) -> Void = { _ in }
    ) {
        self.init(
            deviceID: deviceID,
            host: DesktopMirrorStreamHost(
                service: service,
                onDaemonIdentityObserved: onDaemonIdentityObserved
            ),
            requiresVisibleSurface: requiresVisibleSurface
        )
    }
}

/// The local daemon as the mirror's host: `ensureDaemon` may start it, and every daemon it
/// reaches is reported (`onDaemonIdentityObserved`).
struct DesktopMirrorStreamHost: MirrorStreamHosting {
    let service: any DesktopServicing
    let onDaemonIdentityObserved: @MainActor @Sendable (DesktopDaemonIdentity) -> Void

    func openScreenStream(deviceID: String) async throws -> ScreenStream {
        try await service.openScreenStream(deviceID: deviceID)
    }

    func ensureDaemon() async throws {
        let daemon = try await service.ensureDaemon()
        try Task.checkCancellation()
        await onDaemonIdentityObserved(daemon)
    }

    func performFinite(
        _ command: ScreenStreamCommand,
        deviceID: String,
        after error: any Error
    ) async throws {
        switch command {
        case let .type(text):
            _ = try await service.type(deviceID: deviceID, text: text)
        case .home:
            _ = try await service.home(deviceID: deviceID)
        case .back:
            _ = try await service.back(deviceID: deviceID)
        case .appSwitcher:
            _ = try await service.appSwitcher(deviceID: deviceID)
        case .shake:
            _ = try await service.shake(deviceID: deviceID)
        case .hinge, .orientation, .button:
            // Live drives have no finite fallback: the next value supersedes this one, and a
            // button edge replayed late would press or release at the wrong moment.
            throw PresentationError.map(error)
        }
    }

    func classify(_ error: any Error) -> MirrorStreamFailure {
        let mapped = PresentationError.map(error)
        return MirrorStreamFailure(
            technicalCode: mapped.technicalCode,
            retryable: mapped.retryable,
            clientError: error as? TrailClientError
        )
    }
}

/// Another Trail's daemon as a watch-only mirror host: opens `watchScreenStream` from that
/// Trail's data folder, never starts or replaces its daemon, and carries no input.
struct DesktopWatchStreamHost: MirrorStreamHosting {
    let service: any DesktopServicing
    let holderDataHome: String

    func openScreenStream(deviceID: String) async throws -> ScreenStream {
        try await service.watchScreenStream(deviceID: deviceID, holderDataHome: holderDataHome)
    }

    func ensureDaemon() async throws {}

    func performFinite(
        _ command: ScreenStreamCommand,
        deviceID: String,
        after error: any Error
    ) async throws {
        throw PresentationError.map(error)
    }

    func classify(_ error: any Error) -> MirrorStreamFailure {
        let mapped = PresentationError.map(error)
        return MirrorStreamFailure(
            technicalCode: mapped.technicalCode,
            retryable: mapped.retryable,
            clientError: error as? TrailClientError
        )
    }
}

extension PresentationError {
    /// How Trail Desktop words a stream failure.
    static func map(_ failure: MirrorStreamFailure) -> PresentationError {
        if let clientError = failure.clientError { return map(clientError) }
        return PresentationError(
            kind: .unexpected,
            localizationKey: "error.unexpected",
            technicalCode: failure.technicalCode,
            retryable: failure.retryable
        )
    }
}
