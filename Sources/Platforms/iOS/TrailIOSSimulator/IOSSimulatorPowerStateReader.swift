import Foundation
import TrailRuntime

/// Reads a Simulator's power state in process through CoreSimulator, cheap enough for the
/// Runtime's power watch to ask several times a second. CoreSimulator loads on first use and
/// each device resolves once.
actor IOSSimulatorPowerStateReader {
    private let resolver: IOSSimulatorToolchainResolver
    private var frameworks: IOSSimulatorPrivateFrameworks?
    private var devices: [String: NSObject] = [:]

    init(resolver: IOSSimulatorToolchainResolver) {
        self.resolver = resolver
    }

    /// `nil` when CoreSimulator cannot be read: the watch then leaves the Session alone.
    func state(udid: String) -> DeviceObservedState? {
        do {
            let device = try device(udid: udid)
            let raw = (device.value(forKey: "state") as? NSNumber)?.uintValue
            return Self.observedState(raw)
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Could not read the power state of \(udid, privacy: .id); cause=\(error: error)"
            )
            return nil
        }
    }

    /// CoreSimulator's `SimDeviceState`: 0 creating, 1 shutdown, 2 booting, 3 booted,
    /// 4 shutting down.
    static func observedState(_ raw: UInt?) -> DeviceObservedState {
        switch raw {
        case 1: .stopped
        case 3: .started
        case 0, 2, 4: .transitioning
        default: .unknown
        }
    }

    private func device(udid: String) throws -> NSObject {
        if let device = devices[udid] { return device }
        if frameworks == nil {
            do {
                frameworks = try IOSSimulatorPrivateFrameworks.loadActive(
                    includingSimulatorKit: false,
                    resolver: resolver
                )
            } catch {
                throw error.trailError(code: .capabilityUnavailable)
            }
        }
        guard let frameworks else {
            throw TrailError(code: .internal, message: "CoreSimulator was not loaded.")
        }
        let resolved = try IOSSimulatorCoreSimulatorDevice.resolve(
            udid: udid,
            toolchain: frameworks.toolchain,
            requireBooted: false,
            unavailableCode: .capabilityUnavailable
        )
        devices[udid] = resolved
        return resolved
    }
}

extension IOSSimulatorPowerStateReader: SimulatorPowerStateReading {
    func observedState(udid: String) async -> DeviceObservedState? {
        state(udid: udid)
    }
}
