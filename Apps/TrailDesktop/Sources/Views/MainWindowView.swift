import SwiftUI

/// The main window's content: sidebar · detail (+ inspector), each column declaring its own
/// toolbar. The detail and the inspector follow the sidebar's selection: a device, or the Gallery.
struct MainWindowView: View {
    /// Opens at 360; 320 is the narrowest where every tab strip and tool footer still fits, and
    /// past 520 the mirror loses more than the tools gain.
    static let inspectorInitialWidth: CGFloat = 360
    static let inspectorMinimumWidth: CGFloat = 320
    static let inspectorMaximumWidth: CGFloat = 520
    private static let sidebarMinimumWidth: CGFloat = 240
    private static let sidebarMaximumWidth: CGFloat = 300

    @Bindable var state: DesktopAppState
    let navigation: InspectorNavigation
    /// Which platforms the person left for later: they leave the sidebar footer.
    let onboarding: OnboardingController
    /// Opens Settings on a tab (the sidebar footer's cards). The app hands it in: `NSApp.delegate` is
    /// SwiftUI's own wrapper, so the app delegate cannot be reached from the view by a cast.
    let openSettings: @MainActor (DesktopSettingsTab) -> Void
    /// One gallery for as long as the window lives: its selection and filters survive leaving it.
    @State private var gallery: GalleryModel
    @State private var columnVisibility = NavigationSplitViewVisibility.automatic
    /// The detail column's last size, read once when the device's shape changes (never lays out).
    @State private var detailProbe = DetailSizeProbe()

    init(
        state: DesktopAppState,
        navigation: InspectorNavigation,
        onboarding: OnboardingController,
        openSettings: @escaping @MainActor (DesktopSettingsTab) -> Void
    ) {
        self.state = state
        self.navigation = navigation
        self.onboarding = onboarding
        self.openSettings = openSettings
        _gallery = State(initialValue: GalleryModel(library: state.captures))
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            // 240 keeps the filter button beside the window controls instead of in the overflow.
            DeviceSidebarView(
                state: state,
                skippedPlatforms: onboarding.skipped,
                openSettings: openSettings,
                showsFilter: columnVisibility != .detailOnly,
                openGalleryInNewWindow: { state.captures.showInWindow(nil) }
            )
                .navigationSplitViewColumnWidth(
                    min: Self.sidebarMinimumWidth, ideal: Self.sidebarMinimumWidth + 20, max: Self.sidebarMaximumWidth
                )
        } detail: {
            RootView(state: state, gallery: gallery, navigation: navigation, skippedPlatforms: onboarding.skipped)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { detailProbe.size = $0 }
                // A column minimum, not a frame: the split keeps every column at or above its minimum
                // and grows the window, where a frame wider than its column overflows the window.
                .navigationSplitViewColumnWidth(min: detailMinimumWidth, ideal: detailMinimumWidth)
        }
        .inspector(isPresented: inspectorShown) {
            inspector
                // Outermost: the column reads its width from the inspector's root view only.
                .inspectorColumnWidth(
                    min: Self.inspectorMinimumWidth, ideal: Self.inspectorInitialWidth, max: Self.inspectorMaximumWidth
                )
        }
        .environment(state.captures)
        // The window's, not the sidebar's: Delete also comes from the Device menu, with the sidebar
        // collapsed.
        .deleteDeviceConfirmation(state: state)
        .instanceDialogs(state: state)
        // Only the columns' declared minimums: the split builds the window's minimum from them. No width of our own
        // (the columns' live widths fed back into it laid the split out again on every pass, and dragging the
        // inspector wider hung the window at 100% CPU).
        .frame(minHeight: 440)
        .background(MainWindowHost())
        // The device's ideal detail width, applied once per change of its drawn shape (device, turn, a
        // foldable's panel); then the person resizes freely. The minimum is the same for every device.
        .onChange(of: state.workspace?.drawnShape) { _, shape in
            guard let shape, !state.showsInstances else { return }
            MainWindowDeviceFit.fit(to: shape, detailSize: detailProbe.size, showsGallery: state.showsGallery)
        }
    }

    /// The device controls never stack: the canvas fits the widest control row any device has,
    /// whatever device is selected. The same for the Gallery, so the minimum never jumps on a
    /// change of destination (a larger one overflowed the window: the columns keep their widths);
    /// the grid adapts and its toolbar overflows into the system's » menu.
    private var detailMinimumWidth: CGFloat { DeviceCanvasView.minimumWidth }

    @ViewBuilder
    private var inspector: some View {
        if state.showsGallery {
            GalleryInspector(model: gallery)
        } else {
            DeviceInspectorColumn(state: state, navigation: navigation)
        }
    }

    /// Each context keeps its own: the device's tools, the Captures' preview and facts.
    private var inspectorShown: Binding<Bool> {
        Binding(
            get: { state.showsGallery ? state.isCapturesInspectorShown : state.isInspectorShown },
            set: { if state.showsGallery { state.isCapturesInspectorShown = $0 } else { state.isInspectorShown = $0 } }
        )
    }
}
