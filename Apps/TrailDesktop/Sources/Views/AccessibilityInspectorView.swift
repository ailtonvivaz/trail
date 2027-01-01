import SwiftUI

struct AccessibilityInspectorView: View {
    @Bindable var controller: AccessibilityController
    /// Settings and Elements are separate tabs of the Accessibility group.
    let lens: AccessibilityController.Lens

    var body: some View {
        InspectorToolLayout(title: lens == .settings ? "inspector.accessibility_settings" : "inspector.accessibility_elements") {
            // The tree and the settings are the device's, whatever app is in front (M2): no notice
            // about the selected app, the mirror already shows what is on screen.
            switch lens {
            case .settings:
                AccessibilitySettingsView(controller: controller.settings)
            case .elements:
                AccessibilityElementsView(controller: controller.elements)
            }
        }
        // Each lens follows its topic until this task ends: with the tab, the lens or the device shown.
        .task(id: Target(controller: ObjectIdentifier(controller), lens: lens)) {
            switch lens {
            case .settings: await controller.settings.follow()
            case .elements: await controller.elements.follow()
            }
        }
    }

    private struct Target: Hashable {
        let controller: ObjectIdentifier
        let lens: AccessibilityController.Lens
    }
}
