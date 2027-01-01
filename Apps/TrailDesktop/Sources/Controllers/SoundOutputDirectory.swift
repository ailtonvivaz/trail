import Foundation
import Observation
import TrailAppUI

/// The sound of each running device or app instance that can play on the Mac. The sidebar, the instance
/// menus and the inspector share the same controller for that target, so they never disagree.
@MainActor
@Observable
final class SoundOutputDirectory {
    private(set) var controllers: [String: SoundOutputController] = [:]
    @ObservationIgnored private let service: any SoundOutputServicing
    @ObservationIgnored var onNeedsDriver: (@MainActor () -> Void)?
    @ObservationIgnored var onFailure: (@MainActor (any Error) -> Void)?

    init(service: any SoundOutputServicing) {
        self.service = service
    }

    subscript(deviceID: String) -> SoundOutputController? { controllers[deviceID] }

    func update(_ devices: [DesktopDevice]) {
        // The daemon reports whether the device plays on the Mac. Observing never opens a stream.
        let running = Set(devices.filter {
            $0.supportsSoundOutput && $0.isAvailable && $0.displayState != .off && !$0.displayState.isTransition
        }.map(\.id))
        for (id, controller) in controllers where !running.contains(id) {
            controller.stop()
            controllers[id] = nil
        }
        for id in running where controllers[id] == nil {
            let controller = SoundOutputController(deviceID: id, service: service)
            controller.onNeedsDriver = { [weak self] in self?.onNeedsDriver?() }
            controller.onFailure = { [weak self] error in self?.onFailure?(error) }
            controllers[id] = controller
            controller.start()
        }
    }
}
