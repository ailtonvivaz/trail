import AppKit
import SwiftUI
import TrailAppUI
import TrailClient
import TrailMirror
import UniformTypeIdentifiers

private extension DesktopCapture {
    var appFilterID: String {
        if let application = capture.applicationID { return FilterChoice.appKey(application, on: platform) }
        return applicationName.map { "name/" + $0 } ?? ""
    }
    var platform: DeviceFilter.Platform? {
        if deviceID.hasPrefix("android-") { return .android }
        return deviceID.hasPrefix("ios-") ? .iOS : nil
    }
    var deviceFilterID: String { deviceID.isEmpty ? "name/" + deviceName : deviceID }
}

/// What the gallery's grid and its inspector share: the kind on screen (images or videos), the
/// app and device filters, the selection and the frame choice. The host owns it (the Captures window and the
/// main window each create their own) and hands it to `GalleryContent` and `GalleryInspector`.
@MainActor
@Observable
final class GalleryModel {
    let library: CaptureLibrary
    /// Which surface this model answers `library.focusedID` for. The id is a one-shot request to
    /// open a gallery on a capture; with two models mounted, only the one the request names consumes it.
    let surface: GallerySurface

    var selection: Set<String> = []
    /// The inspector's frame choice, shared with Quick Look from the grid.
    var withFrame = true
    /// Bumped to ask the video detail to Quick Look its video (it holds the export look).
    var videoQuickLook = 0
    var applications: Set<String> = []
    var devices: Set<String> = []
    /// Images or videos.
    var showsVideos = false

    init(library: CaptureLibrary, surface: GallerySurface = .mainWindow) {
        self.library = library
        self.surface = surface
    }

    /// The kind on screen: images or videos, in one grid with the same rules.
    var items: [DesktopCapture] { showsVideos ? library.videos : library.images }
    var hasFilters: Bool { !applications.isEmpty || !devices.isEmpty }

    private func includesApp(_ item: DesktopCapture) -> Bool {
        applications.isEmpty || applications.contains(item.appFilterID)
    }

    private func includesDevice(_ item: DesktopCapture) -> Bool {
        devices.isEmpty || devices.contains(item.deviceFilterID)
    }

    var filtered: [DesktopCapture] { filtered(items) }

    func filtered(_ entries: [DesktopCapture]) -> [DesktopCapture] {
        entries.filter { includesApp($0) && includesDevice($0) }
    }

    var options: (apps: [FilterChoice], devices: [FilterChoice]) { options(for: items) }

    /// The counts beside each facet include the other filter, so an empty combination
    /// can always be widened without closing the popover.
    func options(for entries: [DesktopCapture]) -> (apps: [FilterChoice], devices: [FilterChoice]) {
        var apps: [String: FilterChoice] = [:]
        var devices: [String: FilterChoice] = [:]
        for item in entries {
            let device = item.deviceFilterID
            if devices[device] == nil {
                devices[device] = FilterChoice(id: device, title: item.deviceName)
            }
            if includesApp(item) { devices[device]?.count += 1 }
            let app = item.appFilterID
            guard !app.isEmpty else { continue }
            if apps[app] == nil {
                if let application = item.capture.applicationID {
                    apps[app] = .app(
                        application, name: item.applicationName ?? application, on: item.platform,
                        icon: library.icon(for: application)
                    )
                } else {
                    apps[app] = FilterChoice(id: app, title: item.applicationName ?? app)
                }
            }
            if includesDevice(item) { apps[app]?.count += 1 }
        }
        return (FilterChoice.sorted(apps), FilterChoice.sorted(devices))
    }

    func clearFilters() {
        applications.removeAll()
        devices.removeAll()
    }

    func fitFilters() {
        applications.formIntersection(items.map(\.appFilterID))
        devices.formIntersection(items.map(\.deviceFilterID))
        fitSelection()
    }

    /// Today, Yesterday, then the date.
    var days: [(title: String, captures: [DesktopCapture])] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: filtered) { calendar.startOfDay(for: $0.date) }
        return grouped.keys.sorted(by: >).map { day in
            let title = calendar.isDateInToday(day) ? String(localized: "captures.today")
                : calendar.isDateInYesterday(day) ? String(localized: "captures.yesterday")
                : day.formatted(.dateTime.weekday(.wide).day().month(.wide))
            return (title, grouped[day]!.sorted { $0.date > $1.date })
        }
    }

    /// Only what the filters show: a hidden capture never stays in the inspector.
    var selected: [DesktopCapture] { filtered.filter { selection.contains($0.id) } }

    /// The selection's files, in grid order; a recording has nothing to show yet.
    var quickLookCaptures: [DesktopCapture] {
        selected.filter { $0.capture.phase != .recording }
    }

    /// Selects the capture the thumbnail asked for, clearing filters that would hide it.
    func focus() {
        guard library.focusSurface == surface, let id = library.focusedID else { return }
        // A video just stopped opens the window on the videos.
        if library.videos.contains(where: { $0.id == id }) {
            showsVideos = true
        } else if library.images.contains(where: { $0.id == id }) {
            showsVideos = false
        }
        guard let capture = items.first(where: { $0.id == id }) else { return }
        if !includesApp(capture) { applications.removeAll() }
        if !includesDevice(capture) { devices.removeAll() }
        selection = [id]
        library.focusedID = nil
    }

    /// Keeps the selection inside the filter, falling back to the newest visible capture.
    func fitSelection() {
        selection.formIntersection(Set(filtered.map(\.id)))
        if selection.isEmpty, let first = filtered.first { selection = [first.id] }
    }

    func quickLookUpdate() {
        // A video has its own preview window, opened on request.
        guard !showsVideos else { return }
        CaptureQuickLook.shared.update(quickLookCaptures, framed: withFrame, library: library)
    }

    func deleteSelected() {
        library.delete(Set(selected.map(\.id)))
    }

    /// Click selects one; ⌘-click adds or removes; ⇧-click extends.
    func select(_ capture: DesktopCapture) {
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) {
            if selection.contains(capture.id) { selection.remove(capture.id) } else { selection.insert(capture.id) }
        } else if flags.contains(.shift),
                  let anchor = filtered.firstIndex(where: { selection.contains($0.id) }),
                  let index = filtered.firstIndex(of: capture) {
            selection = Set(filtered[min(anchor, index) ... max(anchor, index)].map(\.id))
        } else {
            selection = [capture.id]
        }
    }
}

/// Window › Captures: every image and video the daemon keeps, by day, across devices and apps.
/// Files stay raw; the device frame is only applied when copying, saving or exporting.
/// The composition of the two gallery pieces; the main window composes the same pieces in its
/// own split view.
struct CapturesView: View {
    let state: DesktopAppState
    @State private var model: GalleryModel

    init(state: DesktopAppState) {
        self.state = state
        _model = State(initialValue: GalleryModel(library: state.captures, surface: .captureWindow))
    }

    var body: some View {
        GalleryContent(model: model)
            // Wide enough for the toolbar (title, kind picker, filter) never to overflow.
            .frame(minWidth: GalleryContent.minimumWidth)
            // Always shown: the inspector is how a capture is read, copied and saved.
            .inspector(isPresented: .constant(true)) {
                GalleryInspector(model: model)
                    .inspectorColumnWidth(min: 280, ideal: 380, max: 480)
            }
    }
}

/// The gallery's grid, for a window's content or a split view's detail column; it carries its own
/// title and toolbar (kind picker beside the title, app and device filters) and keeps the selection fitted.
struct GalleryContent: View {
    @Bindable var model: GalleryModel
    /// The main window's Captures inspector, toggled from the toolbar as Photos' Info; the Captures
    /// window has no such toggle (its inspector is part of the window).
    var inspectorShown: Binding<Bool>?
    private var library: CaptureLibrary { model.library }

    @FocusState private var gridFocused: Bool
    @State private var showingFilter = false
    /// Each day title's top in the scroll view, to know which day is under the top edge.
    @State private var dayTops: [String: CGFloat] = [:]

    /// Wide enough for the toolbar (title, kind picker, app and device filters) never to overflow,
    /// in the Captures window and in the main window's detail column alike.
    static let minimumWidth: CGFloat = 820

    /// Square thumbnail side.
    private static let thumbnailHeight: Double = 180

    private var days: [(title: String, captures: [DesktopCapture])] { model.days }

    var body: some View {
        Group {
            if model.items.isEmpty {
                if model.showsVideos {
                    ContentUnavailableView(
                        "captures.videos_empty",
                        symbol: "trail.record",
                        description: Text("captures.videos_empty_description")
                    )
                } else {
                    ContentUnavailableView(
                        "captures.images_empty",
                        symbol: "trail.screenshot",
                        description: Text("captures.images_empty_description")
                    )
                }
            } else if model.filtered.isEmpty {
                ContentUnavailableView {
                    Label("captures.filter_empty", systemImage: "line.3.horizontal.decrease")
                } actions: {
                    Button("captures.clear_filters") { model.clearFilters() }
                }
            } else {
                grid
            }
        }
        // Resolved here, not as a `Text` key: the separate window's AppKit title bridge reads its first
        // title before the view's environment is set, which left it untitled with an English count.
        .navigationTitle(String(localized: "captures.title"))
        .navigationSubtitle(model.showsVideos
            ? String(localized: "captures.video_count \(model.filtered.count)")
            : String(localized: "captures.image_count \(model.filtered.count)"))
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Picker("captures.kind", selection: $model.showsVideos) {
                    Text("captures.kind.images").tag(false)
                    Text("captures.kind.videos").tag(true)
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }
            // One Filter menu, as the sidebar's: the toolbar never changes shape with the width.
            ToolbarItem { filterMenu }
            if let inspectorShown {
                ToolbarItem {
                    Toggle(isOn: inspectorShown) {
                        Label("captures.info", symbol: "trail.info")
                    }
                    .help(Text("captures.info"))
                }
            }
        }
        .onDeleteCommand { model.deleteSelected() }
        // Opens on the newest capture, so the inspector is never empty on arrival.
        .task { library.startFollowing(); library.startFollowingDeviceArt() }
        .onAppear { model.focus(); model.fitFilters(); gridFocused = true }
        .onChange(of: library.focusedID) { model.focus() }
        .onChange(of: model.items) { model.fitFilters() }
        .onChange(of: model.showsVideos) { model.fitFilters() }
        .onChange(of: model.applications) { model.fitSelection() }
        .onChange(of: model.devices) { model.fitSelection() }
        .onChange(of: model.selection) { model.quickLookUpdate() }
        .onChange(of: model.withFrame) { model.quickLookUpdate() }
    }

    private var filterMenu: some View {
        Button { showingFilter.toggle() } label: {
            Label("captures.filter", systemImage: "line.3.horizontal.decrease")
                .foregroundStyle(model.hasFilters ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        }
        .help(Text("captures.filter"))
        .popover(isPresented: $showingFilter, arrowEdge: .top) {
            let options = model.options
            ApplicationFilterPanel(
                apps: options.apps, selected: $model.applications, visible: model.filtered.count,
                total: model.items.count, hasFilters: model.hasFilters, clear: model.clearFilters
            ) {
                if !options.devices.isEmpty {
                    DeviceFilterChoices(devices: options.devices, selected: $model.devices)
                }
            }
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                ForEach(days, id: \.title) { day in
                    VStack(alignment: .leading, spacing: 10) {
                        // The first day's title is the top bar itself; later ones scroll up into it.
                        if day.title != days.first?.title {
                            dayTitle(day.title)
                                .opacity(currentDay == day.title ? 0 : 1)
                                .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .scrollView).minY }) {
                                    dayTops[day.title] = $0
                                }
                        }
                        LazyVGrid(
                            columns: [GridItem(
                                .adaptive(minimum: Self.thumbnailHeight + 12, maximum: Self.thumbnailHeight * 1.2),
                                spacing: 12,
                                alignment: .top
                            )],
                            alignment: .leading,
                            spacing: 16
                        ) {
                            ForEach(day.captures) { capture in
                                CaptureCell(
                                    capture: capture,
                                    // The grid always shows the device (a foldable in its saved 3D
                                    // render); the frame toggle decides only how a capture leaves.
                                    image: library.gridImage(for: capture),
                                    height: Self.thumbnailHeight,
                                    selected: model.selection.contains(capture.id)
                                )
                                .onTapGesture {
                                    // A click moves keyboard focus to the grid, so space reaches it.
                                    gridFocused = true
                                    model.select(capture)
                                }
                                .onDrag { NSItemProvider(contentsOf: library.url(for: capture)) ?? NSItemProvider() }
                                .contextMenu { menu(for: capture) }
                            }
                        }
                    }
                }
            }
            .padding([.horizontal, .bottom], 16)
        }
        // Room between the bars above and the first row.
        .contentMargins(.top, 12, for: .scrollContent)
        // The day being scrolled through rides in a full-width top bar.
        .safeAreaBar(edge: .top) {
            if let currentDay {
                dayTitle(currentDay)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .contentShape(.rect)
        .onTapGesture { model.selection = []; gridFocused = true }
        // Space opens Quick Look, as in Finder.
        .focusable()
        .focusEffectDisabled()
        .focused($gridFocused)
        .onKeyPress(.space) {
            guard !model.quickLookCaptures.isEmpty else { return .ignored }
            if model.showsVideos {
                model.videoQuickLook += 1
                return .handled
            }
            CaptureQuickLook.shared.toggle(model.quickLookCaptures, framed: model.withFrame, library: library)
            return .handled
        }
    }

    private func dayTitle(_ title: String) -> some View {
        Text(verbatim: title).font(.headline)
    }

    /// The day under the top edge: the last whose title has scrolled into the bar, else the first.
    private var currentDay: String? {
        days.dropFirst().map(\.title).last { (dayTops[$0] ?? .infinity) < 0 } ?? days.first?.title
    }

    @ViewBuilder
    private func menu(for capture: DesktopCapture) -> some View {
        let targets = model.selection.contains(capture.id) ? model.selected : [capture]
        // Same actions, same order as the inspector toolbar; a video leaves by its export.
        if capture.kind == .image {
            Button("captures.copy", systemImage: "doc.on.doc") {
                CaptureSharing.copy(targets, framed: false, library: library)
            }
            Button("captures.save", systemImage: "square.and.arrow.down") {
                CaptureSharing.save(targets, framed: false, library: library)
            }
            Divider()
        }
        if capture.kind == .image {
            Button("captures.quick_look", symbol: "trail.full-screen") {
                CaptureQuickLook.shared.show(targets, framed: model.withFrame, library: library)
            }
        }
        Button("captures.show_in_finder", systemImage: "finder") {
            NSWorkspace.shared.activateFileViewerSelecting(targets.map(library.url(for:)))
        }
        Divider()
        Button("captures.delete", systemImage: "trash", role: .destructive) {
            library.delete(Set(targets.map(\.id)))
        }
    }
}

/// The inspector column's content: the selection's preview, facts and actions (Copy, Save…, "…").
/// Inside its own `NavigationStack`, so its toolbar sits over the inspector column and not over
/// the grid's. The host decides whether the inspector is open (fixed open for the gallery).
struct GalleryInspector: View {
    @Bindable var model: GalleryModel

    var body: some View {
        NavigationStack {
            Group {
                if model.showsVideos {
                    VideoDetail(library: model.library, capture: model.selected.first, quickLookRequest: $model.videoQuickLook)
                } else {
                    CaptureDetail(library: model.library, captures: model.selected, withFrame: $model.withFrame) { ids in
                        model.selection.subtract(ids)
                    }
                }
            }
        }
    }
}

private struct CaptureCell: View {
    let capture: DesktopCapture
    let image: NSImage?
    let height: Double
    let selected: Bool

    var body: some View {
        VStack(spacing: 6) {
            Group {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    Image(symbol: capture.kind == .video ? "trail.video-file" : "trail.image")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            // Square, as the framed preview is drawn.
            .frame(width: height, height: height)
            .overlay(alignment: .topLeading) {
                if capture.capture.phase == .recording {
                    Label("captures.recording", symbol: "trail.record")
                        .font(.caption.bold())
                        .foregroundStyle(.red)
                        .padding(6)
                        .background(.regularMaterial, in: .capsule)
                }
            }
            .padding(6)
            // Selected as in Photos: a ring in the accent color around the picture, the caption
            // left as it is (a filled caption bubble reads as heavy).
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.accentColor, lineWidth: 3)
                }
            }
            VStack(spacing: 1) {
                Text(verbatim: "\(capture.title) · \(capture.date.formatted(date: .omitted, time: .shortened))")
                    .font(.callout.weight(.medium))
                Text(verbatim: subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .padding(.horizontal, 6)
        }
        .contentShape(.rect)
        .help(capture.fileName)
    }

    /// The device, and a video's length.
    private var subtitle: String {
        guard let duration = capture.capture.video?.durationMilliseconds else { return capture.deviceName }
        return "\(capture.deviceName) · \(Duration.milliseconds(duration).formatted(.time(pattern: .minuteSecond)))"
    }
}

/// The selection's preview, facts and actions, in the Captures window's right column and in a
/// capture's own window; the frame is chosen here, when the capture leaves.
struct CaptureDetail: View {
    let library: CaptureLibrary
    let captures: [DesktopCapture]
    /// The window's frame choice: view state, never saved, on again in a new window.
    @Binding var withFrame: Bool
    let removed: (Set<String>) -> Void

    @State private var fitsPage = false
    private var page: DesktopCapture? { captures.count == 1 && captures.first?.isFullPage == true ? captures.first : nil }

    /// Only ordinary captures with a device preview can include a frame.
    private var canFrame: Bool {
        captures.contains { !$0.isFullPage && $0.capture.preview != nil }
    }

    var body: some View {
        Group {
            if captures.isEmpty {
                ContentUnavailableView(
                    "captures.no_selection",
                    symbol: "trail.captures",
                    description: Text("captures.no_selection_description")
                )
            } else {
                Form {
                    // How it leaves first (frame), then what it looks like; facts last. Actions live
                    // in the toolbar above this column.
                    Section {
                        if page != nil {
                            VStack(spacing: 12) {
                                Picker("captures.page.zoom", selection: $fitsPage) {
                                    Text("captures.page.width").tag(false)
                                    Text("captures.page.fit").tag(true)
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .frame(maxWidth: .infinity)
                                preview.frame(maxWidth: .infinity)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.bottom, 8)
                        } else {
                            Toggle("captures.device_frame", isOn: $withFrame)
                                .disabled(!canFrame)
                            preview
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }
                    } footer: {
                        if let page {
                            if let reason = page.pageLimit { Text(reason) }
                        } else {
                            Text(canFrame ? "captures.device_frame_footer" : "captures.device_frame_unavailable")
                        }
                    }
                    if let capture = captures.first, captures.count == 1 {
                        Section("captures.info") {
                            LabeledContent("captures.info.app", value: capture.applicationName ?? "—")
                            LabeledContent("captures.info.device", value: capture.deviceName)
                            LabeledContent("captures.info.date", value: capture.date.formatted(date: .abbreviated, time: .standard))
                            LabeledContent("captures.info.size", value: "\(capture.pixelWidth) × \(capture.pixelHeight)")
                            if let image = capture.capture.image, capture.capture.foldable {
                                if let angle = image.view?.hingeAngleDegrees ?? image.hingeAngleDegrees {
                                    LabeledContent("captures.info.hinge") { Text(Self.degrees(angle)) }
                                }
                                if let posture = image.geometry.display?.posture {
                                    LabeledContent("captures.info.screen") {
                                        Text(posture == .unfolded ? "fold.panel.inner" : "fold.panel.cover")
                                    }
                                }
                            }
                            if let orientation = capture.orientation,
                               let title = CaptureSharing.orientationTitle(orientation) {
                                LabeledContent("captures.info.orientation") { Text(title) }
                            }
                            LabeledContent("captures.info.file") {
                                RevealablePathView(path: library.url(for: capture).path)
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            }
        }
        // Always there, disabled with nothing selected, so the toolbar never changes shape.
        .toolbar {
            // Pushes the actions to the column's trailing edge.
            ToolbarSpacer(.flexible)
            // Its own item, apart from the actions.
            ToolbarItem {
                Button("captures.quick_look", symbol: "trail.full-screen") {
                    CaptureQuickLook.shared.show(captures, framed: withFrame && canFrame, library: library)
                }
                .help(Text("captures.quick_look"))
            }
            ToolbarSpacer(.fixed)
            ToolbarItemGroup {
                Button("captures.copy", systemImage: "doc.on.doc") {
                    CaptureSharing.copy(captures, framed: withFrame && canFrame, library: library)
                }
                .help(Text(withFrame && canFrame ? "captures.copy_framed" : "captures.copy"))
                Button("captures.save", systemImage: "square.and.arrow.down") {
                    CaptureSharing.save(captures, framed: withFrame && canFrame, library: library)
                }
                .help(Text(withFrame && canFrame ? "captures.save_framed" : "captures.save_copy"))
                Menu {
                    Button("captures.show_in_finder", systemImage: "finder") {
                        NSWorkspace.shared.activateFileViewerSelecting(captures.map(library.url(for:)))
                    }
                    // A package opened from elsewhere is the user's file: Trail never deletes it.
                    if captures.allSatisfy(\.inGallery) {
                        Divider()
                        Button("captures.delete", systemImage: "trash", role: .destructive) {
                            let ids = Set(captures.map(\.id))
                            library.delete(ids)
                            removed(ids)
                        }
                    }
                } label: {
                    Label("captures.more", systemImage: "ellipsis")
                }
                .menuIndicator(.hidden)
            }
        }
        .disabled(captures.isEmpty)
    }

    private static func degrees(_ value: Double) -> String {
        Measurement(value: value, unit: UnitAngle.degrees)
            .formatted(.measurement(width: .narrow, numberFormatStyle: .number.precision(.fractionLength(0))))
    }

    @ViewBuilder
    private var preview: some View {
        if captures.count == 1, let capture = captures.first {
            Group {
                if capture.isFullPage, !fitsPage, let image = library.image(for: capture) {
                    ScrollView(.vertical) {
                        Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity)
                    }
                    .id(capture.id)
                    .frame(height: 440)
                } else if withFrame, canFrame, let framed = library.framedImage(for: capture) {
                    Image(nsImage: framed).resizable().aspectRatio(contentMode: .fit)
                } else if let image = library.image(for: capture) {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                }
            }
            // As wide as the column: a wider inspector shows a bigger preview. Capped, so a tall
            // portrait never pushes the facts far below.
            .frame(maxWidth: .infinity, maxHeight: 640)
            .animation(.snappy, value: withFrame)

        } else {
            ZStack {
                ForEach(Array(captures.prefix(3).enumerated()), id: \.element.id) { index, capture in
                    if let image = library.image(for: capture) {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(height: 200)
                            .rotationEffect(.degrees(Double(index - 1) * 6))
                            .shadow(radius: 4)
                    }
                }
            }
            .frame(height: 240)
            Text("captures.image_count \(captures.count)")
                .font(.headline)
                .frame(maxWidth: .infinity)
        }
    }
}

/// Copying and saving images, raw or in their device's frame (the daemon draws it, as for the
/// CLI and MCP).
@MainActor
enum CaptureSharing {
    static func orientationTitle(_ raw: String) -> LocalizedStringResource? {
        switch raw {
        case "portrait": "device.orientation.portrait"
        case "portraitUpsideDown": "device.orientation.portraitUpsideDown"
        case "landscapeLeft": "device.orientation.landscapeLeft"
        case "landscapeRight": "device.orientation.landscapeRight"
        case "faceUp": "device.orientation.faceUp"
        case "faceDown": "device.orientation.faceDown"
        default: nil
        }
    }

    static func copy(_ captures: [DesktopCapture], framed: Bool, library: CaptureLibrary) {
        Task {
            var images: [NSImage] = []
            for capture in captures {
                guard let png = await library.exportedImage(capture, framed: framed),
                      let image = NSImage(data: png)
                else { continue }
                images.append(image)
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects(images)
        }
    }

    /// One capture asks for a file name; several ask for a folder.
    static func save(_ captures: [DesktopCapture], framed: Bool, library: CaptureLibrary) {
        guard !captures.isEmpty else { return }
        // The file the user named in the panel (they agreed to replace it), or a folder where nothing is replaced.
        enum Destination { case file(URL), folder(URL) }
        let destination: Destination
        if captures.count == 1, let capture = captures.first {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = capture.fileName
            panel.allowedContentTypes = [.png]
            guard panel.runModal() == .OK, let url = panel.url else { return }
            destination = .file(url)
        } else {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.prompt = String(localized: "captures.save_here")
            guard panel.runModal() == .OK, let folder = panel.url else { return }
            destination = .folder(folder)
        }
        Task {
            for capture in captures {
                do {
                    guard let png = await library.exportedImage(capture, framed: framed) else {
                        throw CocoaError(.fileReadUnknown)
                    }
                    switch destination {
                    case let .file(url):
                        try CaptureFilePublisher.save(.data(png), replacing: url)
                    case let .folder(folder):
                        try CaptureFilePublisher.save(.data(png), into: folder, named: capture.fileName)
                    }
                } catch {
                    DesktopLog.runtime.error("Could not save capture copy error=\(error: error)")
                    let alert = NSAlert()
                    alert.messageText = String(localized: "error.title")
                    alert.informativeText = String(localized: "captures.save_failed")
                    alert.runModal()
                    return
                }
            }
        }
    }
}

