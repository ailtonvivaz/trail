import AppKit
import SwiftUI
import TrailMirror

/// The inspector's tools as a tab strip: `NSSegmentedControl.role = .tabs` (public, macOS 27) draws
/// the glass bar with the gray selection Device Hub uses; unlike SwiftUI's `.pickerStyle(.tabs)` the
/// AppKit control spans the column. On macOS 26 the role does not exist, so the same control keeps
/// the system's plain look: we never paint the bar by hand to imitate it.
struct InspectorToolStrip: NSViewRepresentable {
    let tools: [InspectorTool]
    let platform: DesktopDevicePlatform?
    var isInstance = false
    let selection: InspectorTool
    let onSelect: (InspectorTool) -> Void

    final class Coordinator: NSObject {
        var parent: InspectorToolStrip
        /// What the segments were last built from; they are rebuilt only when it changes.
        var builtTools: [InspectorTool] = []
        var builtPlatform: DesktopDevicePlatform?
        var builtInstance = false

        init(_ parent: InspectorToolStrip) { self.parent = parent }

        @objc func changed(_ sender: NSSegmentedControl) {
            guard parent.tools.indices.contains(sender.selectedSegment) else { return }
            parent.onSelect(parent.tools[sender.selectedSegment])
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let strip = NSSegmentedControl()
        if #available(macOS 27, *) {
            strip.role = .tabs
        }
        strip.trackingMode = .selectOne
        strip.segmentDistribution = .fillEqually
        strip.controlSize = .large
        strip.target = context.coordinator
        strip.action = #selector(Coordinator.changed(_:))
        strip.setAccessibilityLabel(String(localized: "inspector.tools"))
        return strip
    }

    func updateNSView(_ strip: NSSegmentedControl, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        if tools != coordinator.builtTools || platform != coordinator.builtPlatform || isInstance != coordinator.builtInstance {
            coordinator.builtInstance = isInstance
            coordinator.builtTools = tools
            coordinator.builtPlatform = platform
            strip.segmentCount = tools.count
            for (index, tool) in tools.enumerated() {
                let title = String(localized: tool.localizedTitle(platform: platform, isInstance: isInstance))
                strip.setImage(
                    DeviceSymbol.menuImage(tool.systemImage, accessibilityDescription: title),
                    forSegment: index
                )
                strip.setToolTip(title, forSegment: index)
            }
        }
        strip.selectedSegment = tools.firstIndex(of: selection) ?? 0
    }
}
