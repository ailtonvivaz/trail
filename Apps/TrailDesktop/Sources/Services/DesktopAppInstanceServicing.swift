import Foundation
import TrailClient

/// Only a local Desktop uses this service. The device catalog stays independent so that
/// temporary builds never participate in setup, device discovery or automatic selection.
protocol DesktopAppInstanceServicing: Sendable {
    func observeAppInstances() async -> AsyncThrowingStream<DesktopObserved<[AppInstance]>, any Error>
    func openAppInstance(build: URL, loopbackPort: UInt16?, deviceSound: Bool?, metro: Bool, foldable: Bool, offline: Bool?) async throws -> AppInstance
    func discardAppInstance(deviceID: String) async throws
}

extension TrailDesktopService: DesktopAppInstanceServicing {
    func observeAppInstances() async -> AsyncThrowingStream<DesktopObserved<[AppInstance]>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<AppInstanceList>.instances),
            topic: "instances"
        ) { $0.instances }
    }

    func openAppInstance(build: URL, loopbackPort: UInt16?, deviceSound: Bool?, metro: Bool, foldable: Bool, offline: Bool?) async throws -> AppInstance {
        try await client.openAppInstance(build: build, loopbackPort: loopbackPort, deviceSound: deviceSound, metro: metro, foldable: foldable, offline: offline).instance
    }

    func discardAppInstance(deviceID: String) async throws {
        _ = try await client.discardAppInstance(deviceID: deviceID)
    }
}

extension DesktopDevice {
    static func temporary(_ instance: AppInstance) -> Self {
        let state: DesktopDeviceState = switch instance.state {
        case .ready: .started
        case .discarding: .transitioning
        case .cleanupRequired: .unavailable
        }
        return Self(
            id: instance.deviceID,
            reference: instance.deviceID,
            platform: instance.platform == .ios ? .iOS : .android,
            name: instance.applicationID,
            runtime: "\(instance.engine) \(instance.version)",
            state: state,
            readiness: .notProbed,
            diagnosticCode: instance.state == .cleanupRequired ? "instance_cleanup_required" : nil,
            appInstance: instance
        )
    }
}
