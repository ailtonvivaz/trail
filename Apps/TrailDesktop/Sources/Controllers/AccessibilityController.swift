import Foundation
import Observation

@MainActor
@Observable
final class AccessibilityController {
    enum Lens: String, CaseIterable, Identifiable, Hashable {
        case settings
        case elements

        var id: Self { self }

        var localizedTitle: LocalizedStringResource {
            switch self {
            case .settings: "accessibility.lens.settings"
            case .elements: "accessibility.lens.elements"
            }
        }
    }

    let settings: AccessibilitySettingsController
    let elements: AccessibilityElementsController

    init(deviceID: String, service: any DesktopAccessibilityServicing) {
        settings = AccessibilitySettingsController(deviceID: deviceID, service: service)
        elements = AccessibilityElementsController(deviceID: deviceID, service: service)
    }

    func stop() async {
        await settings.stop()
        await elements.stop()
    }
}
