import AppKit
import SwiftUI
import TrailAppUI
import TrailClient
import TrailMirror

/// Device browser in the style of Xcode's device list: artwork rows grouped by availability.
/// Search and filter live in the window chrome, as in Device Hub: the sidebar's search field over
/// the list, the filter menu in the sidebar column's toolbar, both writing `state.sidebarFilter`.
/// The Gallery sits above the devices; the search is about devices, so it hides the Gallery.
/// Its context menu, on a device row, is about that device (power or use, identifier, delete).
struct DeviceSidebarView: View {
    @Bindable var state: DesktopAppState
    /// Platforms the person left for later ("Set Up Later"): no setup in the footer, no
    /// not-configured row. Settings › Platforms keeps them.
    var skippedPlatforms: Set<DevicePlatform> = []
    /// Opens Settings on a tab (the footer's popover and offers); wired by the main window.
    var openSettings: @MainActor (DesktopSettingsTab) -> Void = { _ in }

    /// Offers the person dismissed (persisted), for the footer's deck.
    @State private var footerDismissals = SidebarFooterDismissals()

    /// Opens the Captures window: the Gallery's "Open in New Window".
    /// The filter belongs to the list: with the sidebar collapsed it goes with it.
    var showsFilter = true
    var openGalleryInNewWindow: () -> Void = {}

    private var filter: DeviceSidebarFilter { state.sidebarFilter }

    var body: some View {
        List(selection: selection) {
            if filter.query.isEmpty {
                Label("captures.title", symbol: "trail.captures")
                    .tag(SidebarDestination.gallery)
                if state.supportsInstances {
                    Label("instance.title", symbol: "trail.device-grid")
                        .badge(state.instanceBoard.cards.count)
                        .tag(SidebarDestination.instances)
                }
            }
            // A row of the list, not an overlay of it: the Gallery row above stays visible and
            // clickable while the catalog loads, fails or is empty.
            if showsPlaceholder {
                placeholder
                    .frame(maxWidth: .infinity)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .selectionDisabled()
            }
            if case .loaded = state.catalogState {
                if filter.groupByAvailability {
                    if !availableDevices.isEmpty {
                        Section("sidebar.available") { rows(availableDevices) }
                    }
                    if !unavailableDevices.isEmpty || !notConfigured.isEmpty {
                        Section("sidebar.unavailable") {
                            rows(unavailableDevices)
                            notConfiguredRows
                        }
                    }
                } else {
                    rows(filteredDevices)
                    notConfiguredRows
                }
            }
        }
        .listStyle(.sidebar)
        .dropDestination(for: URL.self, action: { files, _ -> Bool in
            state.openAppBuild(files)
        })
        // Setup, doctor and offers live under the list, not in it: the rows are too wide for the sidebar.
        .safeAreaBar(edge: .bottom, spacing: 0) {
            SidebarFooterPending(
                state: state, platforms: footerPlatforms, dismissals: footerDismissals, openSettings: openSettings
            )
        }
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .contextMenu(forSelectionType: SidebarDestination.self) { destinations in
            if destinations == [.gallery] {
                Button("sidebar.gallery.open_in_new_window", symbol: "trail.new-window") {
                    openGalleryInNewWindow()
                }
                Divider()
            }
            if case let .device(id)? = destinations.first, destinations.count == 1,
               let device = state.devices.first(where: { $0.id == id }) {
                deviceMenu(for: device)
            }
        } primaryAction: { destinations in
            // Double click: the Gallery opens in its own window; a device has nothing to open here.
            if destinations == [.gallery] { openGalleryInNewWindow() }
        }
        .searchable(text: query, placement: .sidebar, prompt: Text("sidebar.search"))
        .toolbar {
            addDeviceItem
            filterItem
        }
        // A row changes band by the user's action or by presence: the move is animated.
        .animation(.smooth, value: DeviceListOrdering.signature(filteredDevices))
        .sheet(item: $state.newDevice) { request in
            NewDeviceSheet(controller: state.platformSetup, platform: request.platform)
        }
        .forgetDeviceConfirmation(state: state, origin: .sidebar)
        .stopUsingConfirmation(state: state, origin: .sidebar)
    }

    /// The device's own menu, lean: window, power or use, the platform identifier,
    /// and the one destructive action at the end. Runtime status and diagnostics live in Settings and Doctor.
    @ViewBuilder
    private func deviceMenu(for device: DesktopDevice) -> some View {
        let id = device.id
        if state.isDetached(id) {
            Button("window.show_detached", symbol: "trail.detached-window") { state.detachDevice(id) }
            Button("window.attach", symbol: "trail.attach-window") { state.attachAndSelectDevice(id) }
        } else {
            Button("window.detach", symbol: "trail.detach-window") { state.detachDevice(id) }
        }
        if !device.isInstance { SoundMuteMenuItem(sound: state.soundOutputs[id]) }
        if device.canPowerOn {
            Button("device.start.action", symbol: "trail.power") { state.startDevice(id) }
        }
        if device.canPowerOff {
            Button("command.shutdown_device", symbol: "trail.power") { state.shutDownDevice(id) }
        }
        if device.canUse {
            Button("surface.use", symbol: "trail.use") { state.useDevice(id) }
        }
        if device.canStopUsing {
            Button("device.stop_using.action", symbol: "trail.stop") {
                state.requestStopUsing(id, from: .sidebar)
            }
        }
        if device.isPhysical, device.holder != nil {
            Button("surface.take_over", symbol: "trail.take-over") { state.takeOverDevice(id) }
        }
        Button(
            device.isInstance ? LocalizedStringResource("instance.copy_id") :
                (device.platform == .android ? LocalizedStringResource("device.copy_serial") : "device.copy_udid"),
            systemImage: "number"
        ) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(device.isInstance ? id : device.nativeIdentifier, forType: .string)
        }
        if device.canForget || device.canDelete {
            Divider()
        }
        if device.canForget {
            Button("device.forget.action", systemImage: "trash") {
                state.requestForgetDevice(id, from: .sidebar)
            }
        }
        if device.canDelete, !state.deletingDeviceIDs.contains(id) {
            Button(device.isInstance ? LocalizedStringResource("instance.discard.action") : "device.delete.action", systemImage: "trash", role: .destructive) {
                state.requestDeleteDevice(id)
            }
        }
    }

    private var selection: Binding<SidebarDestination?> {
        Binding(
            get: { state.destination },
            set: { state.selectDestination($0) }
        )
    }

    private var query: Binding<String> {
        Binding(
            get: { state.sidebarFilter.query },
            set: { state.sidebarFilter.query = $0 }
        )
    }

    private var platform: Binding<DeviceFilter.Platform> {
        Binding(
            get: { state.sidebarFilter.platform },
            set: { state.sidebarFilter.platform = $0 }
        )
    }

    private var groupByAvailability: Binding<Bool> {
        Binding(
            get: { state.sidebarFilter.groupByAvailability },
            set: { state.sidebarFilter.groupByAvailability = $0 }
        )
    }

    /// The sidebar's `+`: New iPhone Simulator… / New Android Emulator…. An entry is on only while the
    /// daemon has a catalog for its platform (not while the toolchain is missing or the first
    /// snapshot has not arrived).
    @ToolbarContentBuilder
    private var addDeviceItem: some ToolbarContent {
        if showsFilter {
            ToolbarItem {
                Menu {
                    if state.supportsInstances {
                        Button("instance.new.action") { state.instanceBoard.presentingCreator = true }
                        Divider()
                    }
                    Button("sidebar.add_device.ios") { state.newDevice = NewDeviceRequest(platform: .ios) }
                        .disabled(state.platformSetup.entry(for: .ios)?.catalog == nil)
                    Button("sidebar.add_device.android") { state.newDevice = NewDeviceRequest(platform: .android) }
                        .disabled(state.platformSetup.entry(for: .android)?.catalog == nil)
                } label: {
                    Label("sidebar.add_device", systemImage: "plus")
                }
                .menuIndicator(.hidden)
                .help(Text("sidebar.add_device_help"))
            }
        }
    }

    /// Over the sidebar, as Device Hub's: platform and grouping. An active filter shows in the
    /// accent color.
    @ToolbarContentBuilder
    private var filterItem: some ToolbarContent {
        if showsFilter {
            ToolbarItem {
                Menu {
                    // The inline picker is its own titled section (a Section around it drew a second
                    // separator under the title).
                    Picker("device.filter.platform", selection: platform) {
                        ForEach(DeviceFilter.Platform.allCases, id: \.self) { platform in
                            Text(platform.localizedTitle).tag(platform)
                        }
                    }
                    .pickerStyle(.inline)
                    Toggle("sidebar.group_by_availability", isOn: groupByAvailability)
                } label: {
                    Label(
                        "sidebar.filter",
                        systemImage: "line.3.horizontal.decrease"
                    )
                    // Filtering shows in the accent color: the symbol has no filled variant.
                    .foregroundStyle(filter.isFiltering ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                }
                .menuIndicator(.hidden)
                .help(Text("sidebar.filter_help"))
            }
        }
    }

    private func rows(_ devices: [DesktopDevice]) -> some View {
        ForEach(devices) { device in
            DesktopDeviceRow(
                device: device,
                isDetached: state.isDetached(device.id),
                isDeleting: state.deletingDeviceIDs.contains(device.id),
                sound: state.soundOutputs[device.id]
            )
                .tag(SidebarDestination.device(device.id))
                // The row's menu as named actions: the context menu has no AXShowMenu on a List row,
                // so VoiceOver and AX clients reach Delete and the rest here (A6).
                .accessibilityActions { deviceMenu(for: device) }
        }
    }

    /// A platform the daemon has no setup for keeps the plain not-configured row (the ones with a
    /// setup say so in the footer).
    private var notConfiguredRows: some View {
        Group {
            ForEach(notConfigured) { setup in
                NotConfiguredPlatformRow(setup: setup)
                    .selectionDisabled()
            }
        }
    }

    private var showsPlaceholder: Bool {
        switch state.catalogState {
        case .idle, .loading, .failed: true
        case .loaded: (state.catalogDevices.isEmpty || filteredDevices.isEmpty) && notConfigured.isEmpty
        }
    }

    @ViewBuilder
    private var placeholder: some View {
        switch state.catalogState {
        case .idle, .loading:
            ProgressView("device.discovering")
                .controlSize(.small)
        case let .failed(error):
            ContentUnavailableView {
                Label("device.catalog_failed", symbol: "trail.warning")
            } description: {
                Text(error.localizationKey)
            }
        case .loaded:
            if state.catalogDevices.isEmpty, notConfigured.isEmpty {
                ContentUnavailableView("device.empty", symbol: "trail.no-device")
            } else if filteredDevices.isEmpty, notConfigured.isEmpty {
                ContentUnavailableView.search(text: filter.query)
            }
        }
    }

    private var filteredDevices: [DesktopDevice] {
        DeviceListOrdering.sorted(filter.filter.apply(to: state.catalogDevices))
    }

    private var availableDevices: [DesktopDevice] {
        filteredDevices.filter(\.isAvailable)
    }

    private var unavailableDevices: [DesktopDevice] {
        filteredDevices.filter { !$0.isAvailable }
    }

    /// Platforms the runtime cannot drive yet; they only follow the platform filter, since a
    /// search is about devices.
    private var notConfigured: [DesktopPlatformSetup] {
        state.operability.notConfiguredPlatforms.filter {
            filter.platform.includes($0.platform)
                && !setupPlatforms.contains($0.platform.setupPlatform)
                && !skippedPlatforms.contains($0.platform.setupPlatform)
        }
    }

    /// Platforms the sidebar's platform filter lets the footer talk about.
    private var footerPlatforms: [DevicePlatform] {
        [DevicePlatform.ios, .android].filter {
            filter.platform.includes($0.desktopPlatform) && !skippedPlatforms.contains($0)
        }
    }

    /// Platforms whose setup shows in the footer (the daemon says they need action, or they have a
    /// job or a failure); they replace the not-configured row. Ready platforms list their devices.
    private var setupPlatforms: [DevicePlatform] {
        state.platformSetup.footerRowPlatforms(among: footerPlatforms)
    }
}

private struct DesktopDeviceRow: View {
    let device: DesktopDevice
    /// The device's canvas is in its own window.
    var isDetached = false
    /// Delete is running: the row shows progress and reads "Deleting…".
    var isDeleting = false
    var sound: SoundOutputController?

    var body: some View {
        DeviceRow(presentation) {
            // The same rule as the speaker under the device: it plays and nobody hears it.
            if let sound, sound.showsControl, sound.isSilent {
                Image(symbol: "trail.sound-off")
                    .foregroundStyle(.secondary)
                    .help(Text("sound.muted_badge"))
                    .accessibilityLabel(Text("sound.muted_badge"))
            }
            if isDetached {
                Image(symbol: "trail.detached-window")
                    .foregroundStyle(.secondary)
                    .help(Text("window.detached_badge"))
                    .accessibilityLabel(Text("window.detached_badge"))
            }
        }
    }

    private var presentation: DeviceRowPresentation {
        DeviceRowPresentation(
            artworkSymbol: device.artworkSymbol,
            isActive: device.lightsArtwork,
            name: device.name,
            subtitle: systemName,
            isNameSecondary: device.displayState == .disconnected,
            indicator: indicator,
            indicatorHelp: isDeleting ? "device.delete.deleting" : indicatorHelp,
            isDimmed: !device.isAvailable || isDeleting,
            accessibilityLabel: "\(device.name), \(systemName)",
            accessibilityValue: isDeleting ? "device.delete.deleting" : stateName,
            help: device.reference
        )
    }

    /// The trailing column: a spinner in a transition, a symbol for what the order and the group
    /// do not say. Empty otherwise.
    private var indicator: DeviceRowIndicator? {
        if isDeleting || device.displayState.isTransition { return .busy }
        return indicatorSymbol.map(DeviceRowIndicator.symbol)
    }

    private var indicatorSymbol: String? {
        switch device.displayState {
        case .inUseByOtherTrail: "trail.person-using"
        case .needsAttention, .failed: "trail.warning-fill"
        // A physical device shows the route it is connected by, free to use or in use.
        case .connected, .inUse: device.isPhysical ? routeSymbol : nil
        case .starting, .stopping, .off, .disconnected, .on, .opening, .reconnecting: nil
        }
    }

    private var onWifi: Bool {
        device.activeTransport == .network
            || (device.activeTransport == nil && !device.transports.contains(.usb) && device.isOnWifi)
    }

    private var routeSymbol: String { onWifi ? "trail.wifi" : "trail.usb" }

    private var indicatorHelp: LocalizedStringResource {
        guard device.displayState == .connected || device.displayState == .inUse, device.isPhysical else {
            return stateName
        }
        return onWifi ? "surface.use.connected_wifi" : "surface.use.connected_usb"
    }

    private var systemName: String {
        if let runtime = device.runtimeDisplayName { return runtime }
        switch device.platform {
        case .iOS: return "iOS"
        case .android: return "Android"
        }
    }

    private var stateName: LocalizedStringResource { device.displayState.localizationKey }
}

private struct NotConfiguredPlatformRow: View {
    let setup: DesktopPlatformSetup

    var body: some View {
        HStack(spacing: 10) {
            DeviceArtwork(symbol: setup.platform.systemImage, isActive: false)
            Text(setup.localizedTitle)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 6)
        .foregroundStyle(.secondary)
        .help(Text(setup.reason.localizedGuidance))
    }
}

extension DeviceFilter.Platform {
    var localizedTitle: LocalizedStringResource {
        switch self {
        case .all: "device.filter.all"
        case .iOS: "device.filter.ios"
        case .android: "device.filter.android"
        }
    }
}

extension DevicePlatform {
    fileprivate var desktopPlatform: DesktopDevicePlatform {
        switch self {
        case .ios: .iOS
        case .android: .android
        }
    }
}

extension DesktopDevicePlatform {
    fileprivate var setupPlatform: DevicePlatform {
        switch self {
        case .iOS: .ios
        case .android: .android
        }
    }
}
