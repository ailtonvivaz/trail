import AppKit
import SwiftUI
import TrailClient

/// The screen's accessibility tree: the outline on top, the selected element's details below,
/// search and options in a bar at the bottom. Unnamed single-child containers fold into their
/// child by default, since React Native screens nest dozens of them.
struct AccessibilityElementsView: View {
    @Bindable var controller: AccessibilityElementsController
    @AppStorage("accessibility.elements.compact") private var compact = true
    /// Branches the user closed; everything else is open, so a fresh read shows the structure
    /// and a live refresh keeps what was folded.
    @State private var collapsed: Set<Int> = []
    @State private var focusID: Int?
    @Environment(\.inspectorToolStripHeight) private var toolStripHeight

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onExitCommand {
                if focusID != nil {
                    focusID = nil
                } else if controller.selectedNodeIndex != nil {
                    controller.select(nodeIndex: nil)
                } else if !controller.query.isEmpty {
                    controller.query = ""
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        switch controller.presentationState {
        case .idle, .loading:
            ContentUnavailableView {
                Label("accessibility.elements.loading", systemImage: "viewfinder")
            } actions: {
                ProgressView().controlSize(.small)
            }
        case let .unavailable(error):
            unavailable(
                title: "accessibility.unavailable",
                description: error.localizationKey,
                systemImage: "nosign"
            )
        case let .failed(error)
            where error.reason == Self.serviceUnresponsiveReason || controller.serviceRestart != .idle:
            serviceUnresponsive
        case let .failed(error):
            unavailable(
                title: "accessibility.elements.failed",
                description: error.localizationKey,
                systemImage: "exclamationmark.triangle"
            )
        case .empty:
            unavailable(
                title: "accessibility.elements.empty",
                description: "accessibility.elements.empty_description",
                systemImage: "viewfinder"
            )
        case .live, .refreshing:
            observationContent
        }
    }

    // MARK: Tree

    private var fullTree: [AccessibilityElementTree] {
        AccessibilityElementTree.roots(of: controller.observation?.nodes ?? [])
    }

    private func base(_ full: [AccessibilityElementTree]) -> [AccessibilityElementTree] {
        compact ? full.map { $0.compacted() } : full
    }

    private func find(_ id: Int?, in trees: [AccessibilityElementTree]) -> AccessibilityElementTree? {
        id.flatMap { id in trees.lazy.compactMap { $0.find(id) }.first }
    }

    /// The bar sits on the bottom-most scroll view: `VSplitView` doesn't pass safe-area insets
    /// down, so a bar on the whole tool would cover the end of the details.
    @ViewBuilder
    private var observationContent: some View {
        let full = fullTree
        let base = base(full)
        let focused = find(focusID, in: base)
        let scope = focused.map { [$0] } ?? base
        let query = controller.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let roots = query.isEmpty ? scope : scope.compactMap { $0.filtered(query) }

        if roots.isEmpty {
            ContentUnavailableView.search(text: controller.query)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaBar(edge: .bottom) { controls(full) }
        } else {
            // One structure whether or not a row is selected: swapping a lone tree for a split
            // rebuilt the outline and drew the selected row twice (B3). The split passes the
            // toolbar's inset to its panes but not the tool strip's, so the tree pads by the strip
            // (else it slid under the tabs, live toggle included).
            let selected = find(controller.selectedNodeIndex, in: base)
            VSplitView {
                tree(roots, focused: focused, forceOpen: !query.isEmpty)
                    .safeAreaPadding(.top, toolStripHeight)
                    .safeAreaBar(edge: .bottom) {
                        if selected == nil { controls(full) }
                    }
                    .frame(minHeight: 140, idealHeight: 260)
                if let selected {
                    AccessibilityElementDetail(tree: selected)
                        .safeAreaBar(edge: .bottom) { controls(full) }
                        .frame(minHeight: 200, idealHeight: 420)
                }
            }
        }
    }

    private func tree(
        _ roots: [AccessibilityElementTree],
        focused: AccessibilityElementTree?,
        forceOpen: Bool
    ) -> some View {
        List(selection: selection) {
            ForEach(roots) { tree in
                AccessibilityElementRow(
                    tree: tree,
                    collapsed: $collapsed,
                    forceOpen: forceOpen,
                    onFocus: { focusID = $0.id },
                    onExpand: setExpanded
                )
            }
        }
        .listStyle(.inset)
        .environment(\.defaultMinListRowHeight, 24)
        .accessibilityIdentifier("accessibility.elements.list")
        .overlay(alignment: .topTrailing) { liveControl }
        .safeAreaBar(edge: .top) {
            if let focused {
                HStack(spacing: 8) {
                    Button { focusID = nil } label: {
                        Label("accessibility.elements.whole_tree", systemImage: "chevron.backward")
                    }
                    .buttonStyle(.borderless)
                    Spacer(minLength: 4)
                    Label {
                        Text(verbatim: focused.title ?? "")
                    } icon: {
                        Image(systemName: "scope")
                    }
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                }
                .font(.callout)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
        }
    }

    private func setExpanded(_ tree: AccessibilityElementTree, _ open: Bool) {
        let ids = tree.branchIDs
        if open { collapsed.subtract(ids) } else { collapsed.formUnion(ids) }
    }

    private var selection: Binding<Int?> {
        Binding(
            get: { controller.selectedNodeIndex },
            set: { controller.select(nodeIndex: $0) }
        )
    }

    // MARK: Controls

    private func layerBinding(_ layer: AccessibilityTreeLayer) -> Binding<Bool> {
        Binding(
            get: { controller.layers.contains(layer) },
            set: { keep in
                if keep { controller.layers.insert(layer) } else { controller.layers.remove(layer) }
            }
        )
    }

    /// One row: search and the options menu. The markers on the mirror are always on; live/frozen floats
    /// over the tree (`liveControl`).
    private func controls(_ full: [AccessibilityElementTree]) -> some View {
        HStack(spacing: 8) {
            FilterSearchField(prompt: "accessibility.elements.search", text: $controller.query)
                .accessibilityIdentifier("accessibility.elements.search")

            Menu {
                Section("accessibility.elements.layers") {
                    Toggle("accessibility.elements.layer.keyboard", isOn: layerBinding(.keyboard))
                    Toggle("accessibility.elements.layer.offscreen", isOn: layerBinding(.offscreen))
                    Toggle("accessibility.elements.layer.system", isOn: layerBinding(.system))
                }
                Divider()
                Toggle("accessibility.elements.compact", isOn: $compact)
                Divider()
                Button("accessibility.elements.expand_all") { collapsed = [] }
                Button("accessibility.elements.collapse_all") {
                    collapsed = Set(full.flatMap(\.branchIDs)).subtracting(full.map(\.id))
                }
                if hasActiveFilters {
                    Divider()
                    Button("accessibility.elements.clear_filters") {
                        compact = false
                        controller.layers = []
                    }
                }
            } label: {
                Image(systemName: hasActiveFilters
                    ? "line.3.horizontal.decrease.circle.fill"
                    : "line.3.horizontal.decrease.circle")
                    .accessibilityLabel(Text("accessibility.filter"))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("accessibility.elements.options")
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var hasActiveFilters: Bool { compact || !controller.layers.isEmpty }

    /// Live or frozen, floating on the tree: a glass toggle and, only while frozen, the refresh that reads the
    /// screen once. The container morphs the refresh out of the toggle.
    private var liveControl: some View {
        GlassEffectContainer {
            HStack {
                if !controller.isLive {
                    Button("accessibility.elements.refresh", systemImage: "arrow.clockwise") {
                        controller.refresh()
                    }
                    .symbolEffect(.rotate, value: controller.refreshCount)
                    .labelStyle(.iconOnly)
                    .buttonBorderShape(.circle)
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(controller.isRefreshing)
                    .help("accessibility.elements.refresh_help")
                    .accessibilityIdentifier("accessibility.elements.refresh")
                }
                Toggle(
                    "accessibility.elements.live",
                    systemImage: "dot.radiowaves.left.and.right",
                    isOn: Binding(get: { controller.isLive }, set: { controller.setLive($0) })
                )
                .toggleStyle(.button)
                .buttonBorderShape(.capsule)
                .help(controller.isLive ? "accessibility.elements.live_help" : "accessibility.elements.frozen_help")
                .accessibilityIdentifier("accessibility.elements.live")
            }
            .buttonStyle(.glass)
            .animation(.default, value: controller.isLive)
        }
        .padding(10)
    }

    /// `accessibility_service_unresponsive` of a physical iPhone: the tree cannot be read until the service is
    /// restarted, which needs the person's yes (the device-effect dialog).
    private static let serviceUnresponsiveReason = "accessibility_service_unresponsive"

    @ViewBuilder
    private var serviceUnresponsive: some View {
        switch controller.serviceRestart {
        case .restarting:
            ContentUnavailableView {
                Label("accessibility.service.restarting", systemImage: "arrow.clockwise")
            } description: {
                Text("accessibility.service.restarting_description")
            } actions: {
                ProgressView().controlSize(.small)
            }
        case .notRecovered:
            ContentUnavailableView {
                Label("accessibility.service.not_recovered", systemImage: "exclamationmark.triangle")
            } description: {
                Text("accessibility.service.not_recovered_description")
            } actions: {
                Button("action.retry") { controller.restartAccessibilityService() }
            }
        case .idle:
            ContentUnavailableView {
                Label("accessibility.service.unresponsive", systemImage: "exclamationmark.triangle")
            } description: {
                Text("error.accessibility_service_unresponsive")
            } actions: {
                Button("accessibility.service.restart") { controller.restartAccessibilityService() }
            }
        }
    }

    private func unavailable(
        title: LocalizedStringResource,
        description: LocalizedStringResource,
        systemImage: String
    ) -> some View {
        ContentUnavailableView {
            Label {
                Text(title)
            } icon: {
                Image(systemName: systemImage)
            }
        } description: {
            Text(description)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Row

private struct AccessibilityElementRow: View {
    let tree: AccessibilityElementTree
    @Binding var collapsed: Set<Int>
    let forceOpen: Bool
    let onFocus: (AccessibilityElementTree) -> Void
    let onExpand: (AccessibilityElementTree, Bool) -> Void

    var body: some View {
        if tree.children.isEmpty {
            label.tag(tree.id)
        } else {
            DisclosureGroup(isExpanded: Binding(
                get: { forceOpen || !collapsed.contains(tree.id) },
                set: { if $0 { collapsed.remove(tree.id) } else { collapsed.insert(tree.id) } }
            )) {
                ForEach(tree.children) {
                    AccessibilityElementRow(
                        tree: $0, collapsed: $collapsed, forceOpen: forceOpen, onFocus: onFocus, onExpand: onExpand
                    )
                }
            } label: {
                label
            }
            .tag(tree.id)
        }
    }

    private var roleText: String? { tree.node.role ?? tree.node.subrole }

    /// Full name on hover: deep rows truncate instead of scrolling sideways.
    private var tooltip: Text {
        let name = tree.title.map { Text(verbatim: $0) } ?? Text("accessibility.element.unnamed")
        var lines = [name]
        if let summary = tree.summary { lines.append(Text(verbatim: summary)) }
        if let roleText { lines.append(Text(verbatim: roleText)) }
        if tree.hiddenWrappers > 0 {
            lines.append(Text("accessibility.elements.compacted_above \(tree.hiddenWrappers)"))
        }
        return lines.dropFirst().reduce(lines[0]) { $0 + Text(verbatim: "\n") + $1 }
    }

    private var label: some View {
        Label {
            HStack(spacing: 6) {
                Group {
                    if let summary = tree.summary {
                        Text(verbatim: tree.title ?? "").foregroundStyle(.secondary)
                            + Text(verbatim: "  \(summary)").foregroundStyle(.tertiary)
                    } else if let title = tree.title {
                        Text(verbatim: title).foregroundStyle(tree.isUnnamed ? .secondary : .primary)
                    } else {
                        Text("accessibility.element.unnamed").foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 4)
                if tree.node.heading == true {
                    Text("accessibility.element.heading")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let roleText {
                    Text(verbatim: roleText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .help(tooltip)
        } icon: {
            Image(systemName: tree.systemImage).foregroundStyle(.secondary)
        }
        .opacity(tree.node.enabled == false ? 0.55 : 1)
        .listRowSeparator(.hidden)
        .listItemTint(.secondary)
        .contextMenu {
            if !tree.children.isEmpty {
                Button("accessibility.elements.focus_branch", systemImage: "scope") { onFocus(tree) }
                Button("accessibility.elements.expand_below") { onExpand(tree, true) }
                Button("accessibility.elements.collapse_below") { onExpand(tree, false) }
                Divider()
            }
            if let identifier = tree.node.identifier {
                Button("accessibility.elements.copy_identifier") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(identifier, forType: .string)
                }
            }
        }
    }
}

// MARK: - Detail

private struct AccessibilityElementDetail: View {
    let tree: AccessibilityElementTree

    private var node: DesktopAccessibilityNode { tree.node }

    var body: some View {
        Form {
            Section {
                field("accessibility.element.role", node.role)
                field("accessibility.element.subrole", node.subrole, monospaced: true)
                field("accessibility.element.label", node.label)
                if node.secure {
                    LabeledContent("accessibility.element.value") {
                        Text("accessibility.element.secure_hidden").foregroundStyle(.secondary)
                    }
                } else {
                    field("accessibility.element.value", node.value)
                }
                field("accessibility.element.identifier", node.identifier, monospaced: true)
                field("accessibility.element.help", node.help)
                field("accessibility.element.placeholder", node.placeholder)
                field("accessibility.element.role_description", node.roleDescription)
                if tree.hiddenWrappers > 0 {
                    LabeledContent("accessibility.element.compacted") {
                        Text(tree.hiddenWrappers, format: .number).monospacedDigit()
                    }
                    .help("accessibility.element.compacted_help")
                }
            } header: {
                Label {
                    if let title = tree.title { Text(verbatim: title) } else { Text("accessibility.element.unnamed") }
                } icon: {
                    Image(systemName: tree.systemImage)
                }
            }

            // Traits describe what the element is (like its role), not its state. The normalized,
            // cross-platform flags come first; iOS adds the lossless raw AXPTranslator mask below.
            // Only what the element is: Android reports `false` on every node, which is not a trait.
            if node.heading == true || node.checkable == true || node.iOSTraits != nil {
                Section("accessibility.element.traits") {
                    if node.heading == true { flag("accessibility.element.heading", true) }
                    if node.checkable == true { flag("accessibility.element.checkable", true) }
                    if let traits = node.iOSTraits {
                        rawTraits(AccessibilityTraitsPresentation(traits: traits))
                    }
                }
            }

            Section("accessibility.element.section.state") {
                flag("accessibility.element.enabled", node.enabled)
                flag("accessibility.element.focused", node.focused)
                flag("accessibility.element.selected", node.selected)
                flag("accessibility.element.checked", node.checked)
                if node.secure { flag("accessibility.element.secure", true) }
            }

            if let frame = node.frame {
                Section("accessibility.element.frame") {
                    // Axis letters, not a comma: in pt-BR the comma is the decimal separator.
                    LabeledContent("accessibility.element.origin") {
                        Text(verbatim: "x \(Self.point(frame.minX))  y \(Self.point(frame.minY))").monospacedDigit()
                    }
                    LabeledContent("accessibility.element.size") {
                        Text(verbatim: "\(Self.point(frame.width)) × \(Self.point(frame.height))").monospacedDigit()
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func rawTraits(_ presentation: AccessibilityTraitsPresentation) -> some View {
        ForEach(presentation.items) { item in
            // Apple's trait name is platform data, shown as is; only the explanation is localized.
            Label {
                if let name = item.name {
                    Text(verbatim: name)
                } else {
                    Text("accessibility.element.trait.unknown_bit \(item.bit)")
                }
            } icon: {
                Image(systemName: item.systemImage)
            }
            .foregroundStyle(item.isSignal ? HierarchicalShapeStyle.primary : .secondary)
            .help(item.help)
        }
    }

    /// Points with at most one decimal: AX frames carry sub-point noise (15.9996).
    private static func point(_ value: CGFloat) -> String {
        Double(value).formatted(.number.precision(.fractionLength(0...1)))
    }

    @ViewBuilder
    private func field(_ title: LocalizedStringResource, _ value: String?, monospaced: Bool = false) -> some View {
        if let value {
            LabeledContent {
                Text(verbatim: value.isEmpty ? "\"\"" : value)
                    .font(monospaced ? .body.monospaced() : .body)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
            } label: {
                Text(title)
            }
        }
    }

    @ViewBuilder
    private func flag(_ title: LocalizedStringResource, _ value: Bool?) -> some View {
        if let value {
            LabeledContent {
                Image(systemName: value ? "checkmark" : "minus")
                    .foregroundStyle(value ? .primary : .tertiary)
                    .accessibilityLabel(Text(value ? "value.yes" : "value.no"))
            } label: {
                Text(title)
            }
        }
    }
}

struct AccessibilityTraitsPresentation: Hashable, Sendable {
    let items: [AccessibilityTraitPresentationItem]

    init(traits: DesktopIOSAccessibilityTraits) {
        items = traits.items.map(AccessibilityTraitPresentationItem.init)
    }
}

struct AccessibilityTraitPresentationItem: Identifiable, Hashable, Sendable {
    let bit: Int
    let name: String?
    let availability: DesktopIOSAccessibilityTraitDefinition.Availability?
    /// `false` for a bit that is present but says nothing about the element (bit 33 `scrollable`).
    let isSignal: Bool
    let systemImage: String

    init(_ trait: DesktopAccessibilityTrait) {
        bit = trait.bit
        name = trait.definition?.name
        availability = trait.definition?.availability
        isSignal = trait.definition?.isSignal ?? true
        systemImage = trait.definition?.systemImage ?? DesktopIOSAccessibilityTraitTable.unknownSystemImage
    }

    var id: Int { bit }
    var isUnknown: Bool { name == nil }

    var helpKey: LocalizedStringResource {
        switch availability {
        case .sdk: "accessibility.element.trait.sdk \(bit)"
        case .privateRuntime: "accessibility.element.trait.private \(bit)"
        case nil: "accessibility.element.trait.unnamed \(bit)"
        }
    }

    var help: Text {
        isSignal
            ? Text(helpKey)
            : Text(helpKey) + Text(verbatim: " ") + Text("accessibility.element.trait.not_a_signal")
    }
}
