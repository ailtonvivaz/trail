import AppKit
import SwiftUI
import TrailMirror

extension DesktopAppState {
    func selectInstance(_ card: InstanceCard, flags: NSEvent.ModifierFlags = []) {
        instanceBoard.select(card, extending: flags.contains(.shift), toggling: flags.contains(.command))
        syncInstanceSelection()
    }

    func expandInstance(_ card: InstanceCard) {
        instanceBoard.expand(card)
        syncInstanceSelection()
    }

    func askToDiscard(_ cards: [InstanceCard]) {
        let ids = cards.compactMap(\.deviceID).filter(canDiscardInstance)
        if ids.count == 1, let first = ids.first {
            requestDeleteDevice(first)
        } else if !ids.isEmpty {
            instanceBoard.pendingDiscard = ids
        }
    }
}

struct InstanceWorkspace: View {
    let state: DesktopAppState
    @Bindable var board: InstanceBoard
    let navigation: InspectorNavigation
    @State private var targeted = false
    @State private var invalidDrop = false

    private var reopening: InstanceCard? {
        board.pendingRelaunch.flatMap { board.card(deviceID: $0) }
    }

    var body: some View {
        Group {
            if board.cards.isEmpty {
                ContentUnavailableView {
                    Label("instance.empty", symbol: "trail.device-grid")
                } description: {
                    Text("instance.empty.drop")
                } actions: {
                    Button("instance.new.action") { board.presentingCreator = true }
                        .buttonStyle(.borderedProminent)
                }
            } else if board.shown.isEmpty {
                ContentUnavailableView {
                    Label("instance.no_matches", systemImage: "line.3.horizontal.decrease")
                } actions: {
                    Button("captures.clear_filters") { board.clearFilters() }
                }
            } else {
                InstanceStage(state: state, board: board)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .underPageBackgroundColor))
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 14).strokeBorder(.tint, lineWidth: 2)
                    .padding(8).allowsHitTesting(false)
            }
        }
        .environment(navigation)
        .animation(InstanceMotion.short, value: targeted)
        .animation(InstanceMotion.short, value: board.shown.isEmpty)
        .navigationTitle(board.expanded.map(state.builds.title) ?? String(localized: "instance.title"))
        .navigationSubtitle(subtitle)
        .toolbar { toolbar }
        .onChange(of: board.applications) { filterChanged() }
        .onChange(of: board.platform) { filterChanged() }
        .dropDestination(for: URL.self, action: { files, _ -> Bool in
            guard !files.isEmpty else { return false }
            if !state.openAppBuild(files) { invalidDrop = true }
            return true
        }, isTargeted: { targeted = $0 })
        .alert(
            Text(ApplicationPillAction.relaunch.title(reopening.map(state.builds.title) ?? "")),
            isPresented: Binding(get: { reopening != nil }, set: { if !$0 { board.pendingRelaunch = nil } }),
            presenting: board.pendingRelaunch
        ) { id in
            Button(ApplicationPillAction.relaunch.confirm) {
                state.liveWorkspace(for: id)?.reopenInstance()
            }
            Button("action.cancel", role: .cancel) {}
        } message: { _ in
            Text(ApplicationPillAction.relaunch.message)
        }
        .alert("instance.new.invalid", isPresented: $invalidDrop) {
            Button("action.ok") {}
        }
    }

    private func filterChanged() {
        let previous = board.selection
        board.constrainSelection()
        if board.selection != previous { state.syncInstanceSelection() }
    }

    private var subtitle: String {
        if let expanded = board.expanded { return String(localized: expanded.platform.localizedTitle) }
        if board.hasFilters {
            let count = String(localized: "filters.count \(board.shown.count) \(board.cards.count)")
            let platforms = board.platform == .all ? [] : [String(localized: board.platform.localizedTitle)]
            let apps = options.filter { board.applications.contains($0.id) }.map(\.title)
                .reduce(into: [String]()) { names, name in if !names.contains(name) { names.append(name) } }
            return ([count] + apps + platforms).joined(separator: " · ")
        }
        if board.cards.isEmpty { return "" }
        let active = board.cards.count { $0.instance?.state == .ready && !$0.cancelling }
        let pending = board.cards.count(where: \.isOpening)
        let failed = board.cards.count { $0.error != nil || $0.instance?.state == .cleanupRequired }
        var parts: [String] = []
        if active > 0 { parts.append(String(localized: "instance.active \(active)")) }
        if pending > 0 { parts.append(String(localized: "instance.preparing \(pending)")) }
        if failed > 0 { parts.append(String(localized: "instance.attention \(failed)")) }
        return parts.joined(separator: " · ")
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if let item = board.expanded {
            ToolbarItemGroup {
                Button { board.showGrid() } label: {
                    Image(symbol: "trail.exit-full-screen")
                }
                .accessibilityLabel(Text("instance.grid.show"))
                .help(Text("instance.grid.back"))
                .keyboardShortcut(.cancelAction)
                Menu("input.more", systemImage: "ellipsis") {
                    InstanceMenu(state: state, item: item, navigation: navigation)
                }
                .menuIndicator(.hidden)
            }
        } else {
            ToolbarItem(placement: .navigation) {
                Button("instance.new.title", systemImage: "plus") { board.presentingCreator = true }
                    .labelStyle(.iconOnly)
                    .help(Text("instance.new.action"))
            }
            if !board.cards.isEmpty {
                ToolbarItem {
                    HStack(spacing: 10) {
                        Image(symbol: "trail.device-grid").imageScale(.small).foregroundStyle(.secondary)
                        Slider(value: $board.height, in: 215...520)
                            .frame(minWidth: 88, idealWidth: 132, maxWidth: 132)
                            .accessibilityLabel(Text("instance.grid.size"))
                        Image(symbol: "trail.device-grid").imageScale(.large).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .help(Text("instance.grid.size"))
                }
                ToolbarSpacer(.fixed)
                ToolbarItemGroup {
                    filter
                    gridOptions
                }
            }
        }
    }

    private var gridOptions: some View {
        Menu("instance.grid.options", systemImage: "ellipsis") {
            Button("instance.grid.restore") { withAnimation(InstanceMotion.reflow) { board.height = 304 } }
            if !board.shown.isEmpty {
                Button(board.hasFilters ? LocalizedStringResource("instance.grid.select_visible") : "instance.grid.select_all") {
                    board.selectAll()
                    state.syncInstanceSelection()
                }
                let available = board.shown.filter { $0.deviceID.map(state.canDiscardInstance) == true }
                if !available.isEmpty {
                    let title: LocalizedStringResource = available.count < board.shown.count
                        ? "instance.grid.discard_free" : board.hasFilters ? "instance.grid.discard_visible" : "instance.grid.discard_all"
                    Button(title, role: .destructive) { state.askToDiscard(available) }
                }
            }
        }
        .menuIndicator(.hidden)
        .help(Text("instance.grid.options"))
    }

    private var options: [FilterChoice] {
        var result: [String: FilterChoice] = [:]
        for item in board.cards {
            guard let application = item.applicationID, let id = item.appKey else { continue }
            if result[id] == nil {
                result[id] = .app(application, name: state.builds.name(for: item), on: item.platform)
            }
            if let icon = state.builds.icon(for: item) { result[id]?.icon = icon }
            if board.platform.includes(isAndroid: item.isAndroid) { result[id]?.count += 1 }
        }
        return FilterChoice.sorted(result)
    }

    private var filter: some View {
        Button { board.filterPresented.toggle() } label: {
            Label("instance.filter", systemImage: "line.3.horizontal.decrease")
                .foregroundStyle(board.hasFilters ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        }
        .help(Text("instance.filter"))
        .popover(isPresented: $board.filterPresented, arrowEdge: .top) {
            ApplicationFilterPanel(
                apps: options, selected: $board.applications, visible: board.shown.count,
                total: board.cards.count, hasFilters: board.hasFilters, clear: board.clearFilters
            ) {
                VStack(alignment: .leading, spacing: 7) {
                    Text("instance.platform").font(.headline)
                    InstancePlatforms(board: board).frame(maxWidth: .infinity)
                }
            }
        }
    }
}

/// The platform picker fills the same width as the grouped app rows.
private struct InstancePlatforms: NSViewRepresentable {
    let board: InstanceBoard

    @MainActor final class Coordinator: NSObject {
        let board: InstanceBoard
        init(_ board: InstanceBoard) { self.board = board }

        @objc func changed(_ sender: NSSegmentedControl) {
            let choices = DeviceFilter.Platform.allCases
            guard choices.indices.contains(sender.selectedSegment) else { return }
            board.platform = choices[sender.selectedSegment]
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(board) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: DeviceFilter.Platform.allCases.map {
                $0 == .all ? String(localized: "instance.platform.all") : String(localized: $0.localizedTitle)
            },
            trackingMode: .selectOne, target: context.coordinator, action: #selector(Coordinator.changed(_:))
        )
        control.segmentDistribution = .fillEqually
        control.controlSize = .regular
        control.setAccessibilityLabel(String(localized: "instance.platform"))
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return control
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.intrinsicContentSize.width, height: nsView.intrinsicContentSize.height)
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        control.selectedSegment = DeviceFilter.Platform.allCases.firstIndex(of: board.platform) ?? 0
    }
}
