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
        .task(id: lens) {
            switch lens {
            case .settings:
                await controller.elements.stop()
                // The settings topic opens the form and keeps it current; it ends with the tab.
                await controller.settings.follow()
            case .elements:
                controller.elements.start()
            }
        }
        .onDisappear {
            Task { await controller.elements.stop() }
        }
    }
}
