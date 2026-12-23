import SwiftUI
import TrailMirror

/// Every paired Mac's devices that can be used now, in one list: no section per Mac (a Mac is
/// managed in Settings), each device a `DeviceRow` as in the Desktop sidebar. Without an inspector
/// there is nothing to do with an unavailable device here, so the list leaves those out; a Mac that does not answer counts in the badge of Settings, which says why. Search, the platform scope and a
/// Mac scope (with two Macs or more) are the Desktop's.
struct DeviceListView: View {
    @Environment(RemoteStore.self) private var store
    @Binding var showsSettings: Bool
    @State private var filter = DeviceSidebarFilter()
    /// The Mac whose devices the list shows; nil shows every Mac's.
    @State private var macID: String?
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        @Bindable var store = store
        @Bindable var filter = filter
        List(selection: $store.selectedDeviceID) {
            rows(shown)
        }
        // A row changes band by the user's action or by presence: the move is animated.
        .animation(.smooth, value: store.devices.map { "\($0.id.stringValue):\($0.displayState.listTier(isAvailable: $0.isAvailable))" })
        #if DEBUG
        // A scenario seeds the search text and platform filter (the list's own state).
        .onChange(of: store.scenario, initial: true) {
            filter.query = store.debugListFilter.query
            filter.platform = store.debugListFilter.platform
            macID = nil
        }
        #endif
        // A Mac forgotten while it scopes the list: the list shows every Mac again.
        .onChange(of: store.hosts.map(\.id)) { _, ids in
            if let macID, !ids.contains(macID) { self.macID = nil }
        }
        .navigationTitle("sidebar.devices")
        // Under the title and hidden while scrolling, as Messages and Mail on iPhone.
        .searchable(text: $filter.query, placement: .navigationBarDrawer, prompt: Text("sidebar.search"))
        .overlay { placeholder }
        // iOS 27 defaults the edge under the toolbar to hard; soft reads better.
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                // The badge is the one sign here of a Mac that is not connected:
                // Settings names each one, with why and what helps.
                Button("settings.title", systemImage: "gearshape") {
                    showsSettings = true
                }
                .badge(store.hosts.filter { !$0.isUp }.count)
            }
            ToolbarItem(placement: .topBarTrailing) {
                filterMenu
            }
        }
    }

    /// The available devices the search and scopes keep, in the Desktop sidebar's bands.
    private var shown: [RemoteDevice] {
        let available = store.devices.filter(\.isAvailable)
        let scoped = macID.map { id in available.filter { $0.id.hostID == id } } ?? available
        return RemoteStore.banded(filter.filter.apply(to: scoped))
    }

    private var isFiltering: Bool { filter.isFiltering || macID != nil }

    @ViewBuilder
    private var placeholder: some View {
        if !shown.isEmpty {
            EmptyView()
        } else if store.hosts.isEmpty {
            // No Mac yet (pairing was closed): the way back to it. With two columns the detail
            // says it, once.
            if sizeClass != .regular { NoMacView() }
        } else if store.isConnectingToHosts {
            // Retry (or launch) is reaching the Mac: a real answer decides, never the old list.
            ProgressView("host.status.connecting")
        } else if store.allHostsDown, store.hosts.count == 1, store.nearbySearch != .denied,
                  let host = store.hosts.first,
                  let problem = HostProblem(host, isOnNetwork: store.isOnNetwork(host)) {
            // The only Mac is not connected: the screen says why and what helps, as its (i) in
            // Settings does.
            ContentUnavailableView {
                Label(problem.title, systemImage: problem.symbol)
            } description: {
                Text(problem.detail)
            } actions: {
                Button(problem.actionTitle) { problem.act(on: host, in: store) }
                    .buttonStyle(.glass)
            }
        } else if store.allHostsDown {
            // No Mac answers: nothing usable to list; Settings names each Mac.
            ContentUnavailableView {
                Label("mac.unreachable", systemImage: "wifi.exclamationmark")
            } description: {
                Text("host.notice.all_down")
            } actions: {
                Button("action.retry") { store.hosts.forEach(store.reconnect) }
                    .buttonStyle(.glass)
            }
        } else if !filter.query.isEmpty {
            ContentUnavailableView.search(text: filter.query)
        } else if isFiltering {
            ContentUnavailableView {
                Label("device.filter.empty", systemImage: "line.3.horizontal.decrease")
            } actions: {
                Button("device.filter.clear") {
                    filter.platform = .all
                    macID = nil
                }
                .buttonStyle(.glass)
            }
        } else if store.hosts.contains(where: \.isUp) {
            // Connected and nothing to show: the devices are made on the Mac.
            ContentUnavailableView {
                Label("device.list.empty", systemImage: "iphone.gen3.slash")
            } description: {
                Text("device.list.empty.detail")
            } actions: {
                Button("settings.mac.add") { store.addingMac = true }
                    .buttonStyle(.glass)
            }
        }
    }

    /// An icon, as Trail Desktop's filter button: tinted while a scope is on. The platform, and the
    /// Mac when there is more than one.
    private var filterMenu: some View {
        @Bindable var filter = filter
        return Menu {
            Picker("device.filter.platform", selection: $filter.platform) {
                ForEach(DeviceFilter.Platform.allCases, id: \.self) { platform in
                    Text(platform.localizedTitle).tag(platform)
                }
            }
            .pickerStyle(.inline)
            if store.hosts.count > 1 {
                Picker("device.filter.mac", selection: $macID) {
                    Text("device.filter.all_macs").tag(String?.none)
                    ForEach(store.hosts) { host in
                        Text(verbatim: host.name).tag(Optional(host.id))
                    }
                }
                .pickerStyle(.inline)
            }
        } label: {
            Label("device.filter.platform", systemImage: "line.3.horizontal.decrease")
        }
        // On while a scope is picked, as the Desktop's on/off filter button: the system tint on
        // the icon (a toolbar menu takes no prominent glass), never a hand-made fill.
        .tint(isFiltering ? Color.accentColor : Color.primary)
        .accessibilityValue(Text(filter.platform.localizedTitle))
    }

    private func rows(_ devices: [RemoteDevice]) -> some View {
        ForEach(devices) { device in
            RemoteDeviceRow(device: device)
                .tag(device.id)
                .selectionDisabled(!device.isHostUp)
                .contextMenu {
                    if device.isHostUp {
                        DetachDeviceButton(device: device)
                        DeviceActions(device: device)
                    }
                }
        }
    }
}

private struct RemoteDeviceRow: View {
    let device: RemoteDevice

    var body: some View {
        // The Desktop sidebar's row: lit while this Trail is on the device, a spinner in a
        // transition, a symbol for what the order does not say.
        let state = device.displayState
        DeviceRow(DeviceRowPresentation(
            artworkSymbol: device.family.systemImage(on: device.platform),
            isActive: state.listTier(isAvailable: device.isAvailable) == 0,
            name: device.name,
            subtitle: device.runtime ?? "",
            isNameSecondary: state == .disconnected,
            indicator: device.isHostUp ? state.rowIndicator(route: device.physical?.route) : nil,
            isDimmed: !device.isAvailable,
            accessibilityLabel: "\(device.name), \(device.runtime ?? "")",
            accessibilityValue: state.localizationKey
        ))
    }
}

private extension DeviceFilter.Platform {
    var localizedTitle: LocalizedStringResource {
        switch self {
        case .all: "device.filter.all"
        case .iOS: "device.filter.ios"
        case .android: "device.filter.android"
        }
    }
}

/// The Desktop device menu's actions for a device, shared by the row and the mirror's ⋯ menu.
struct DeviceActions: View {
    @Environment(RemoteStore.self) private var store
    let device: RemoteDevice

    var body: some View {
        actions.disabled(store.pendingDeviceActions[device.id] != nil)
    }

    @ViewBuilder
    private var actions: some View {
        if device.isPhysical {
            // A device in the user's hand is used and let go, never powered from here.
            if device.canUse {
                Button("surface.use", systemImage: "rectangle.inset.filled.and.person.filled") { store.use(device) }
            }
            if device.canStopUsing {
                Button("device.stop_using.action", systemImage: "stop.fill") { store.requestStopUsing(device) }
            }
            if device.heldByOtherTrail != nil {
                Button("surface.take_over", systemImage: "arrow.left.arrow.right") { store.takeOver(device) }
            }
        } else {
            switch device.state {
            case .started:
                Button("command.restart_device", systemImage: "arrow.clockwise") { store.restart(device) }
                Button("command.shutdown_device", systemImage: "power", role: .destructive) {
                    store.shutDown(device)
                }
            case .stopped:
                Button("surface.start", systemImage: "power") { store.start(device) }
            case .starting, .unavailable:
                EmptyView()
            }
        }
    }
}

extension View {
    /// Stop Using asks first only when an agent or a CLI command works on the device (the tap is
    /// the consent otherwise), as Trail Desktop's `stopUsingConfirmation`.
    func stopUsingConfirmation() -> some View { modifier(StopUsingConfirmation()) }
}

private struct StopUsingConfirmation: ViewModifier {
    @Environment(RemoteStore.self) private var store

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "device.stop_using.title",
            isPresented: Binding(get: { store.stopUsingRequest != nil }, set: { if !$0 { store.stopUsingRequest = nil } }),
            titleVisibility: .visible,
            presenting: store.stopUsingRequest.flatMap(store.device)
        ) { device in
            Button("device.stop_using.confirm", role: .destructive) { store.stopUsing(device) }
            Button("action.cancel", role: .cancel) {}
        } message: { _ in
            Text("device.stop_using.message")
        }
    }
}


/// No Mac paired (pairing was closed): the way back to it. The list's empty state on iPhone, the
/// detail's with two columns, never a blank screen.
struct NoMacView: View {
    @Environment(RemoteStore.self) private var store

    var body: some View {
        ContentUnavailableView {
            Label("host.none.title", systemImage: "macbook.and.iphone")
        } description: {
            Text("host.none.detail")
        } actions: {
            Button("pairing.connect") { store.addingMac = true }
                .buttonStyle(.glassProminent)
        }
    }
}
