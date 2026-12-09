import Foundation
import TrailLogging

extension TrailClient {
    private static let progressLogger = TrailLogger(.client, "progress")

    /// Runs a device lifecycle operation as a progress stage and, while it runs, names the
    /// device's state as the daemon observes it (booting, connecting, ready). Without a progress
    /// reporter it only runs the operation.
    func withDeviceProgress<Value: Sendable>(
        _ stage: String,
        changing: String,
        deviceID: String,
        _ operation: () async throws -> Value
    ) async throws -> Value {
        try await TrailProgress.stage(stage) {
            guard TrailProgress.reporter != nil else { return try await operation() }
            let follower = Task { await self.reportDeviceState(deviceID: deviceID, changing: changing) }
            do {
                let value = try await operation()
                follower.cancel()
                return value
            } catch {
                follower.cancel()
                throw error
            }
        }
    }

    private func reportDeviceState(deviceID: String, changing: String) async {
        do {
            for try await observed in observe(TrailObservationTopic<DeviceList>.devices) {
                guard case let .value(list, _) = observed else { continue }
                await Self.note(list, deviceID: deviceID, changing: changing)
            }
        } catch {
            if !Task.isCancelled {
                Self.progressLogger.debug(
                    "Device progress observation ended early; the stage stays generic.",
                    ["error.type": .type(of: error)]
                )
            }
        }
    }

    private static func note(_ list: DeviceList, deviceID: String, changing: String) async {
        guard let device = list.devices.first(where: { $0.deviceID == deviceID }),
              let stage = deviceStage(device, changing: changing)
        else { return }
        await TrailProgress.note(stage)
    }

    static func deviceStage(_ device: DeviceDescriptor, changing: String) -> String? {
        switch device.observedState {
        case .transitioning:
            return changing
        case .started:
            switch device.sessionReadiness {
            case .probing: return "Connecting to the device"
            case .ready: return "The device is ready"
            case .notProbed, .failed: return "The device is running"
            }
        case .stopped, .unavailable, .unknown:
            return nil
        }
    }
}
