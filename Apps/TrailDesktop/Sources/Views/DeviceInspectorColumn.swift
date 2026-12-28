import SwiftUI
import TrailMirror

/// The inspector column for a device: its groups in the column's toolbar (a segmented picker that
/// stays when the inspector is closed; the shown group closes it, any other opens it) and its tools as a tab
/// strip the content scrolls under with a soft edge. The tools themselves are
/// `WorkspaceInspectorView`.
struct DeviceInspectorColumn: View {
    @Bindable var state: DesktopAppState
    let navigation: InspectorNavigation

    private var workspace: DeviceWorkspaceController? { state.inspectorWorkspace }

    private var groups: [InspectorGroup] {
        guard state.showsInstances else { return InspectorGroup.allCases }
        guard let workspace else { return [.device] }
        return InspectorGroup.allCases.filter {
            !$0.tools(
                availability: workspace.toolAvailability,
                javaScriptNetwork: workspace.reactNative.offersJavaScriptNetwork
            ).isEmpty
        }
    }

    /// The tools this device offers in the current group.
    private var tools: [InspectorTool] {
        if state.showsInstances, workspace == nil { return [] }
        return navigation.group.tools(
            availability: workspace?.toolAvailability,
            javaScriptNetwork: workspace?.reactNative.offersJavaScriptNetwork == true
        )
    }

    /// The tool strip's height, for a tool whose content can't take the strip's inset by itself.
    @State private var toolStripHeight: CGFloat = 0

    var body: some View {
        NavigationStack {
            WorkspaceInspectorView(state: state, navigation: navigation)
                .environment(\.inspectorToolStripHeight, tools.isEmpty ? 0 : toolStripHeight)
                .scrollEdgeEffectStyle(.soft, for: .top)
                .safeAreaBar(edge: .top) {
                    if !tools.isEmpty {
                        InspectorToolStrip(
                            tools: tools,
                            platform: workspace?.device.platform,
                            isInstance: workspace?.device.isInstance == true,
                            selection: navigation.tool,
                            onSelect: navigation.select
                        )
                        // SwiftUI hands its own control size to a hosted NSControl, which would undo the
                        // strip's large size (and its capsule).
                        .controlSize(.large)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { toolStripHeight = $0 }
                    }
                }
                .toolbar {
                    // The groups as the old toolbar group: the shown one selected, none with the inspector
                    // closed. Clicking the shown group closes the inspector (a segmented picker reports a
                    // click on its selected segment); any group opens it. They stay while it is closed.
                    ToolbarItem(placement: .principal) {
                        Picker(selection: groupSelection) {
                            ForEach(groups) { group in
                                Image(symbol: group.systemImage)
                                    .accessibilityLabel(Text(group.localizedTitle))
                                    .help(Text(group.localizedTitle))
                                    .tag(Optional(group))
                            }
                        } label: {
                            Text("toolbar.inspector")
                        }
                        .pickerStyle(.segmented)
                    }
                }
        }
        // Resolved synchronously at a device switch and whenever what the device offers changes,
        // so the previous device's tool never mounts on this one.
        .onChange(of: StripState(tools: tools, deviceID: workspace?.device.id, tool: navigation.tool), initial: true) {
            reconcile()
        }
    }

    private var groupSelection: Binding<InspectorGroup?> {
        Binding(
            get: { state.isInspectorShown ? (groups.contains(navigation.group) ? navigation.group : groups.first) : nil },
            set: { group in
                guard let group else { return }
                if state.isInspectorShown, navigation.group == group || groups.count == 1 {
                    state.isInspectorShown = false
                } else {
                    navigation.select(group)
                    state.isInspectorShown = true
                }
            }
        )
    }

    private struct StripState: Hashable {
        let tools: [InspectorTool]
        let deviceID: String?
        let tool: InspectorTool
    }

    private func reconcile() {
        if let workspace {
            navigation.switchDevice(to: workspace.device.id) { $0.isOffered(by: workspace) }
        }
        let tools = tools
        if workspace?.device.isInstance == true, !groups.contains(navigation.group) {
            navigation.select(InspectorTool.info)
        } else if !tools.contains(navigation.tool), let first = tools.first {
            // A tool this device does not offer (reported physical_unsupported): show the group's first.
            navigation.select(first)
        }
    }
}

extension EnvironmentValues {
    /// The height of the inspector's tool strip, which the tool content scrolls under. A
    /// `VSplitView` doesn't pass that inset to its panes, so a tool inside one pads by it.
    @Entry var inspectorToolStripHeight: CGFloat = 0
}
