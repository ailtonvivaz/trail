import Foundation

enum IOSSimulatorDisplayObservation: Sendable, Equatable {
    case attached
    /// CoreSimulator resolved the booted device and its IO ports carry no framebuffer display.
    case absent
    /// The probe could not look (no SimulatorKit, device unknown to CoreSimulator, not booted).
    case inconclusive(String)
}

protocol IOSSimulatorDisplayProbing: Sendable {
    func observe(udid: String) async -> IOSSimulatorDisplayObservation
}

/// Reads the booted Simulator's framebuffer display ports in process, the same IO ports the
/// SimulatorKit stream registers on.
///
/// Xcode 27 can boot a guest without its display when the boot races another Simulator's
/// shutdown: no `SimRenderServer` serves the new device, SpringBoard aborts in
/// `FBSDisplayMonitor` in a loop and `simctl bootstatus` still reports a finished boot. Only a
/// restart heals it, so the adapter acts on `.absent` alone and never on doubt.
struct IOSSimulatorFramebufferDisplayProbe: IOSSimulatorDisplayProbing {
    var runtime: SimulatorKitFramebufferRuntime = .live

    func observe(udid: String) async -> IOSSimulatorDisplayObservation {
        do {
            let developerDirectory = try runtime.loadFrameworks()
            guard let device = try runtime.resolveDevice(udid, developerDirectory) else {
                return .inconclusive("CoreSimulator does not know the device.")
            }
            guard try runtime.deviceState(device) == "Booted" else {
                return .inconclusive("The device is not booted.")
            }
            let descriptors = try runtime.framebufferDescriptors(runtime.ioClient(device))
            return descriptors.isEmpty ? .absent : .attached
        } catch {
            return .inconclusive(String(describing: error))
        }
    }
}
