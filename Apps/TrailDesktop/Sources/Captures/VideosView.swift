import AppKit
import AVKit
import SwiftUI
import TrailClient
import TrailMedia

enum VideosFormat {
    /// The video's first panel picture, raw, for the preview before it plays.
    static func firstPicture(_ video: DesktopCapture) async -> NSImage? {
        guard let segment = video.capture.video?.segments.min(by: { $0.startMilliseconds < $1.startMilliseconds }) else {
            return nil
        }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: video.capture.url(segment.file)))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 960)
        do {
            let (image, _) = try await generator.image(at: CMTime(value: CMTimeValue(segment.startMilliseconds + 2), timescale: 1_000))
            return NSImage(cgImage: image, size: CGSize(width: image.width, height: image.height))
        } catch {
            DesktopLog.runtime.debug("Video first picture unavailable error=\(error: error)")
            return nil
        }
    }
}

/// The selected video: it playing as it will export, how it exports, and what it is. Its actions
/// live in the toolbar above the column, as the images' do.
struct VideoDetail: View {
    let library: CaptureLibrary
    let capture: DesktopCapture?
    /// Bumped by the grid's space bar: open the selected video's big preview.
    @Binding var quickLookRequest: Int

    /// The window's frame choice: view state, never saved, on again in a new window.
    @State private var framed = true
    @AppStorage("clips.touches") private var touches = true
    @AppStorage("clips.h264") private var h264 = false
    @AppStorage("clips.captions") private var captions = true
    @AppStorage("clips.aspect") private var aspect = CaptureStyle.Aspect.square
    /// The Idle sections choice, kept with the video it was made for: another video opens on
    /// Skip from its first frame, never on the previous video's choice.
    @State private var idleChoice: IdleChoice?
    @State private var color = Color(red: 0.96, green: 0.96, blue: 0.97)
    /// Whether the selected foldable can be drawn on its 3D model: the daemon serves the Duo's
    /// (it ships with Xcode 27); the Pixel Fold's is built here from its emulator skin.
    @State private var canDrawFold = true

    private struct IdleChoice {
        let path: String
        let mode: CaptureExportMode
    }

    private var idlePlayback: CaptureExportMode {
        guard let capture, let idleChoice, idleChoice.path == capture.capture.path else { return .smart }
        return idleChoice.mode
    }

    private var idlePlaybackSelection: Binding<CaptureExportMode> {
        Binding {
            idlePlayback
        } set: { mode in
            if let capture { idleChoice = IdleChoice(path: capture.capture.path, mode: mode) }
        }
    }

    var body: some View {
        Group {
            if let capture {
                Form {
                    Section {
                        VideoPreview(
                            library: library, video: capture, framed: canFrame(capture),
                            style: style, playback: idlePlayback
                        )
                    }
                    if capture.capture.phase != .recording {
                        exportSection(capture)
                    }
                    Section("captures.info") {
                        LabeledContent("captures.info.device", value: capture.deviceName)
                        if let application = capture.applicationName {
                            LabeledContent("captures.info.app", value: application)
                        }
                        LabeledContent("captures.info.started", value: capture.date.formatted(date: .abbreviated, time: .standard))
                        if let duration = capture.capture.video?.durationMilliseconds {
                            LabeledContent("captures.info.duration", value: Duration.milliseconds(duration).formatted(.time(pattern: .minuteSecond(padMinuteToLength: 1, fractionalSecondsLength: 1))))
                        }
                        if let interruptions = capture.capture.video?.interruptions {
                            LabeledContent("captures.info.interrupted") {
                                VStack(alignment: .trailing) {
                                    ForEach(interruptions, id: \.self) { interruption in
                                        Text(interruption.localizedStretch)
                                    }
                                }
                            }
                        }
                        LabeledContent("captures.info.size", value: ByteCountFormatter.string(
                            fromByteCount: Int64(capture.capture.video?.segments.reduce(0) { $0 + $1.byteCount } ?? 0),
                            countStyle: .file
                        ))
                        if capture.capture.phase != .recording, let sound = capture.capture.video?.sound {
                            LabeledContent("captures.info.sound") {
                                if case let .recorded(track) = sound, let gaps = track.gaps, !gaps.isEmpty {
                                    VStack(alignment: .trailing) {
                                        Text("captures.info.interrupted")
                                        ForEach(gaps.prefix(3), id: \.self) { gap in
                                            Text(gap.localizedStretch)
                                        }
                                        if gaps.count > 3 {
                                            DisclosureGroup("captures.more") {
                                                ForEach(gaps.dropFirst(3), id: \.self) { gap in
                                                    Text(gap.localizedStretch)
                                                }
                                            }
                                        }
                                        if track.gapsTruncated == true {
                                            Text("app_data.truncated")
                                        }
                                    }
                                } else {
                                    Text(sound.localizedState)
                                }
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            } else {
                ContentUnavailableView("captures.no_video_selected", systemImage: "film")
            }
        }
        // Always there, disabled with nothing selected, so the toolbar never changes shape.
        .toolbar {
            ToolbarSpacer(.flexible)
            // Its own item, apart from the actions.
            ToolbarItem {
                Button("captures.quick_look", systemImage: "arrow.up.left.and.arrow.down.right") {
                    if let capture { quickLook(capture) }
                }
                .disabled(capture.map { $0.capture.phase == .recording || ($0.capture.foldable && !canDrawFold) } ?? true)
                .help(Text("captures.quick_look"))
            }
            ToolbarSpacer(.fixed)
            ToolbarItemGroup {
                if let capture, capture.capture.phase == .recording {
                    Button("captures.stop_recording", systemImage: "stop.circle") {
                        Task { await library.toggleRecording(deviceID: capture.deviceID) }
                    }
                } else {
                    Button("captures.export", systemImage: "square.and.arrow.down") {
                        if let capture { export(capture) }
                    }
                    .disabled(capture.map { library.exports[$0.id] != nil || ($0.capture.foldable && !canDrawFold) } ?? true)
                    .help(Text("captures.export"))
                }
                Menu {
                    Button("captures.show_in_finder", systemImage: "finder") {
                        if let capture { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: capture.capture.path)]) }
                    }
                    // A package opened from elsewhere is the user's file: Trail never deletes it.
                    if capture?.inGallery ?? true {
                        Divider()
                        Button("captures.delete", systemImage: "trash", role: .destructive) {
                            if let capture { library.delete([capture.id]) }
                        }
                    }
                } label: {
                    Label("captures.more", systemImage: "ellipsis")
                }
                .menuIndicator(.hidden)
            }
        }
        .disabled(capture == nil)
        .onChange(of: quickLookRequest) {
            guard let capture, capture.capture.phase != .recording,
                  !(capture.capture.foldable && !canDrawFold) else { return }
            quickLook(capture)
        }
        // An Android fold's art can arrive meanwhile (the daemon downloads it when the device is
        // shown): its `deviceArt` push checks again.
        .task(id: FoldArtKey(model: capture?.capture.foldModel, art: library.downloadedDeviceArt)) {
            library.startFollowingDeviceArt()  // reopens a follow that ended
            guard let capture, capture.capture.foldable else {
                canDrawFold = true
                return
            }
            canDrawFold = await library.canDrawFold(capture)
        }
    }

    /// The frame kept with the video, as the daemon exports it.
    private func canFrame(_ capture: DesktopCapture) -> Bool {
        framed && !capture.capture.foldable && capture.capture.frame != nil
    }

    @ViewBuilder
    private func exportSection(_ capture: DesktopCapture) -> some View {
        let foldable = capture.capture.foldable
        let frame = capture.capture.frame
        Section {
            Group {
                if !foldable {
                    Toggle("captures.device_frame", isOn: $framed).disabled(frame == nil)
                }
                // A foldable leaves in 3D, always in its device.
                if foldable || canFrame(capture) {
                    Picker("captures.aspect", selection: $aspect) {
                        ForEach(CaptureStyle.Aspect.allCases, id: \.self) { aspect in
                            Text(aspect.title).tag(aspect)
                        }
                    }
                    ColorPicker("captures.background", selection: $color, supportsOpacity: false)
                }
                Toggle("captures.touches", isOn: $touches)
                Picker("captures.codec", selection: $h264) {
                    Text(verbatim: "HEVC").tag(false)
                    Text(verbatim: "H.264").tag(true)
                }
                // Only a video the screen reader spoke in has captions to carry.
                if capture.capture.video?.speech == true {
                    Toggle("captures.captions", isOn: $captions)
                        .help(Text("captures.captions_help"))
                }
                if capture.capture.video?.hasIdleSections == true {
                    Picker("captures.idle_sections", selection: idlePlaybackSelection) {
                        Text("captures.idle_skip").tag(CaptureExportMode.smart)
                        Text("captures.idle_keep").tag(CaptureExportMode.original)
                        Text("captures.idle_speed_up").tag(CaptureExportMode.accelerated)
                    }
                    .help(Text("captures.idle_help"))
                }
                if let export = library.exports[capture.id] {
                    ProgressView(value: export.progress) {
                        Text("captures.exporting")
                    } currentValueLabel: {
                        if let progress = export.progress { Text(progress, format: .percent.precision(.fractionLength(0))) }
                    }
                }
            }
            if let error = library.lastError {
                Text(verbatim: error).font(.caption).foregroundStyle(.red)
            }
        } header: {
            Text("captures.export_section")
        } footer: {
            if foldable, !canDrawFold {
                switch capture.capture.foldModel {
                case .iPhoneDuo: Text("captures.fold_needs_xcode")
                case let model?:
                    Text("captures.fold_needs_skin \(Text(verbatim: model.androidSpec?.skinName ?? ""))")
                case nil: Text("captures.fold_no_model")
                }
            } else if foldable {
                Text("captures.foldable_3d")
            } else if frame == nil {
                Text("captures.frame_not_loaded")
            }
        }
    }

    private var style: CaptureStyle {
        let background = NSColor(color).usingColorSpace(.sRGB) ?? .white
        let accent = NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? .systemBlue
        return CaptureStyle(
            background: .color(.init(
                red: background.redComponent,
                green: background.greenComponent,
                blue: background.blueComponent
            )),
            aspect: aspect,
            showsTouches: touches,
            touchColor: .init(red: accent.redComponent, green: accent.greenComponent, blue: accent.blueComponent)
        )
    }

    private func export(_ capture: DesktopCapture) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = capture.fileName
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let options = exportOptions(capture)
        Task { await library.export(capture, options: options, to: url) }
    }

    /// What the export section chose, as the daemon takes it.
    private func exportOptions(_ capture: DesktopCapture) -> CaptureExportOptions {
        var options = capture.sharingOptions(playback: idlePlayback)
        options.framed = capture.capture.foldable || canFrame(capture)
        options.background = style.backgroundHex
        options.aspect = CaptureAspect(rawValue: aspect.rawValue)
        options.touches = touches
        options.touchColor = style.touchColor.hex
        options.codec = h264 ? .h264 : .hevc
        options.captions = captions
        return options
    }

    /// The video's own big window, playing live with the look chosen here (no export first).
    private func quickLook(_ capture: DesktopCapture) {
        VideoPreviewWindows.toggle(
            capture, framed: canFrame(capture), style: style, playback: idlePlayback, library: library
        )
    }
}

extension CaptureStyle {
    /// The background as the daemon takes it.
    var backgroundHex: String {
        switch background {
        case let .color(color): color.hex
        case .none: "none"
        }
    }
}

extension CaptureStyle.RGB {
    /// `#RRGGBB`.
    var hex: String {
        func byte(_ value: Double) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(red), byte(green), byte(blue))
    }
}

/// The video playing as it will export: in its frame with the chosen look, or the raw screen.
/// One still recording, or of a foldable, shows its first picture.
struct VideoPreview: View {
    let library: CaptureLibrary
    let video: DesktopCapture
    let framed: Bool
    let style: CaptureStyle
    let playback: CaptureExportMode
    /// How tall the picture may grow; it is as wide as it can be within that.
    var maximumHeight = 560.0

    /// The export's choice, shared with the detail column: the preview draws the reader's captions
    /// as the export will.
    @AppStorage("clips.captions") private var captions = true
    @State private var player: AVPlayer?
    @State private var composition: VideoComposition?
    @State private var loadedPath: String?
    @State private var loadedTiming = VideoExportTiming()
    @State private var duration = 0.0
    @State private var still: NSImage?
    /// Whether it has played or been scrubbed: until then the first valid picture covers the player,
    /// as in the grid (a foldable's 3D preview opens on a black screen).
    @State private var started = false
    /// Where to put the playhead back after a reload. It lives until a new player has it, so a
    /// reload cancelled by the next one (the idle sections changed twice in a row) keeps it.
    @State private var resumePoint: ResumePoint?
    /// A foldable's 3D preview being made, and how far.
    @State private var making: Double?
    @State private var cornerRadius = VideoPreview.plainCornerRadius

    private struct ResumePoint {
        let path: String
        /// On the recording's clock, so it survives a change of timing.
        let source: UInt64
        let playing: Bool
    }

    private var foldable: Bool { video.capture.foldable }
    private var source: VideoSource { VideoSource(video.capture, captions: captions) }

    private struct PlaybackKey: Equatable {
        let path: String
        let phase: CapturePhase
        let poster: String?
        let framed: Bool
        let captions: Bool
        let mode: CaptureExportMode
        let sections: [CaptureTimeRange]?
        let plainStyle: CaptureStyle?
    }

    private var playbackKey: PlaybackKey {
        PlaybackKey(
            path: video.capture.path, phase: video.capture.phase, poster: video.capture.preview,
            framed: framed, captions: captions, mode: playback, sections: video.capture.video?.idleSections,
            plainStyle: framed || foldable ? nil : style
        )
    }

    private var backdrop: Color {
        guard case let .color(color) = style.background else { return .clear }
        return Color(.sRGB, red: color.red, green: color.green, blue: color.blue)
    }

    /// The radius the card falls back to where the section around it cannot be read.
    private nonisolated static let plainCornerRadius = 4.0

    /// The proportion the video leaves in: the chosen one in its frame, else the screen's own.
    private var ratio: Double {
        if framed || foldable { return style.aspect.ratio }
        if let size = composition?.videoComposition?.renderSize, size.height > 0 { return size.width / size.height }
        if let still, still.size.height > 0 { return still.size.width / still.size.height }
        guard let segment = video.capture.video?.segments.first, segment.height > 0 else { return 1 }
        return Double(segment.width) / Double(segment.height)
    }

    var body: some View {
        VStack(spacing: 8) {
            // The room the video takes from the start, in its proportion: nothing moves as it loads.
            picture
                .aspectRatio(ratio, contentMode: .fit)
                // Rounded with the section around it, read by `concentricCornerRadii` (macOS 27);
                // on macOS 26 there is no such reading and the card keeps its own. The movie plays
                // in an AppKit layer, which SwiftUI's clip doesn't reach, so it takes the radius
                // itself.
                .onGeometryChange(for: Double.self) { proxy in
                    if #available(macOS 27, *) {
                        max(Self.plainCornerRadius, proxy.concentricCornerRadii?.topLeading ?? 0)
                    } else {
                        Self.plainCornerRadius
                    }
                } action: {
                    cornerRadius = $0
                }
                .clipShape(.rect(cornerRadius: cornerRadius))
                .frame(maxWidth: maximumHeight * ratio)
                .frame(maxWidth: .infinity)
            if let player {
                // A new player gets new controls: a time observer belongs to its player.
                VideoPlayerControls(player: player, duration: duration, started: $started)
                    .id(ObjectIdentifier(player))
            }
        }
        .task(id: playbackKey) { await load() }
        .task(id: foldKey) { await makeFoldPreview() }
        .onChange(of: style) { restyle() }
        .onDisappear { player?.pause() }
    }

    private var picture: some View {
        Group {
            if let player {
                VideoPlayerView(player: player, cornerRadius: cornerRadius)
                    .overlay {
                        if !started, let still { firstPicture(still) }
                    }
            } else if let still {
                firstPicture(still)
            } else {
                ProgressView()
            }
        }
        .overlay {
            if let making {
                ProgressView(value: making)
                    .progressViewStyle(.circular)
                    .padding(12)
                    .glassEffect(in: .circle)
            }
        }
    }

    /// Until the movie plays, its first picture as it will look: the framed picture on the chosen
    /// background.
    @ViewBuilder
    private func firstPicture(_ still: NSImage) -> some View {
        if framed || foldable {
            backdrop
                .aspectRatio(style.aspect.ratio, contentMode: .fit)
                .overlay {
                    Image(nsImage: still).resizable().aspectRatio(contentMode: .fit).padding(24)
                }
        } else {
            Image(nsImage: still).resizable().aspectRatio(contentMode: .fit)
        }
    }

    private func renderer() -> CaptureFrameRenderer? {
        guard framed, let frame = video.capture.frame,
              let shell = DeviceShell(frame, package: video.packageURL),
              let segment = video.capture.video?.segments.first,
              let art = DeviceShellArt.render(
                  shell: shell,
                  displayPixels: CGSize(width: segment.width, height: segment.height)
              )
        else { return nil }
        return CaptureFrameRenderer(
            art: art,
            timeline: VideoTimeline.read(source.timelineURL),
            style: style,
            durationNanoseconds: UInt64(video.capture.video?.durationMilliseconds ?? 0) * 1_000_000,
            captions: source.captions
        )
    }

    private func load() async {
        if let player, started, loadedPath == video.capture.path {
            resumePoint = ResumePoint(
                path: video.capture.path, source: loadedTiming.sourceTime(player.currentTime()),
                playing: player.rate > 0
            )
        } else if resumePoint?.path != video.capture.path {
            resumePoint = nil
        }
        let resume = resumePoint
        player?.pause()
        player = nil
        composition = nil
        started = false
        // The first picture as it will leave (framed, or the 3D device), as the grid shows it.
        if framed || foldable, let framedStill = library.framedImage(for: video) {
            still = framedStill
        } else {
            let picture = await VideosFormat.firstPicture(video)
            guard !Task.isCancelled else { return }
            still = picture
        }
        guard video.capture.phase != .recording, !foldable else { return }
        do {
            let timing = video.capture.video?.previewTiming(playback) ?? VideoExportTiming()
            let made = try await VideoComposition.make(
                video: source, renderer: renderer(), timing: timing, plainStyle: framed ? nil : style,
                rotateByHeldOrientation: video.capture.video?.rotateByHeldOrientation == true
            )
            guard !Task.isCancelled else { return }
            let item = AVPlayerItem(asset: made.asset)
            item.videoComposition = made.videoComposition
            let next = AVPlayer(playerItem: item)
            if let resume {
                let time = made.timing.playbackPosition(for: resume.source)
                await next.seek(to: min(time, made.duration), toleranceBefore: .zero, toleranceAfter: .zero)
                guard !Task.isCancelled else { return }
                started = true
            }
            loadedTiming = made.timing
            loadedPath = video.capture.path
            composition = made
            duration = made.duration.seconds
            player = next
            resumePoint = nil
            if resume?.playing == true { next.play() }
        } catch {
            DesktopLog.runtime.debug("Video preview unavailable error=\(error: error)")
        }
    }

    private func restyle() {
        guard let composition, let item = player?.currentItem, let renderer = renderer() else { return }
        item.videoComposition = composition.restyled(renderer)
    }

    // MARK: Foldable

    /// The look the foldable's preview is made with: a new one makes it again.
    private var foldKey: String {
        guard foldable, video.capture.phase != .recording else { return "" }
        // The version changes when the 3D export draws differently, so old previews go.
        return "\(video.id)-v5-\(Self.stableHash(String(describing: style)))-\(captions && video.capture.video?.speech == true)"
    }

    /// The 3D can't be drawn while playing, so a small export of it plays: made once per look,
    /// kept in the caches folder (the latest per video).
    private func makeFoldPreview() async {
        let key = foldKey
        guard !key.isEmpty else { return }
        let url = Self.previewFolder.appendingPathComponent("\(key).mp4")
        if !FileManager.default.fileExists(atPath: url.path) {
            // A look being picked (a color dragged) settles before the preview is made.
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            making = 0
            defer { making = nil }
            do {
                guard let model = video.capture.foldModel else {
                    DesktopLog.runtime.debug("Video 3D preview not made: no fold model")
                    return
                }
                // The daemon serves every fold's model; without it an Android fold is built from
                // its skin on this Mac, the Duo has no other source.
                let served = await library.foldModel(for: video)
                if model.servedFormat == .usdz, served == nil {
                    DesktopLog.runtime.debug("Video 3D preview not made: the daemon served no fold model")
                    return
                }
                try FileManager.default.createDirectory(at: Self.previewFolder, withIntermediateDirectories: true)
                let partial = url.deletingPathExtension().appendingPathExtension("partial.mp4")
                try await FoldVideoExporter.export(
                    video: source,
                    model: model,
                    style: style,
                    codec: .hevc,
                    longSide: FoldVideoExporter.previewLongSide,
                    to: partial,
                    servedModel: served
                ) { value in
                    Task { @MainActor in if making != nil { making = value } }
                }
                try FileManager.default.moveItem(at: partial, to: url)
                Self.removeOtherPreviews(of: video.id, keeping: url)
            } catch {
                DesktopLog.runtime.debug("Video 3D preview not made error=\(error: error)")
                return
            }
        }
        guard !Task.isCancelled else { return }
        let asset = AVURLAsset(url: url)
        do {
            duration = try await asset.load(.duration).seconds
        } catch {
            DesktopLog.runtime.debug("Video 3D preview duration unread error=\(error: error)")
        }
        let time = player?.currentTime()
        player?.pause()
        let fresh = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        if let time { await fresh.seek(to: time) }
        // A look change mid-video keeps its place: only a video back at its start shows the picture.
        started = (time?.seconds ?? 0) > 0.05
        player = fresh
    }

    private static let previewFolder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("TrailCapturePreview", isDirectory: true)

    private static func removeOtherPreviews(of captureID: String, keeping url: URL) {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: previewFolder, includingPropertiesForKeys: nil)
        } catch {
            DesktopLog.runtime.debug("Video preview folder unreadable error=\(error: error)")
            return
        }
        for file in files where file.lastPathComponent.hasPrefix(captureID) && file != url {
            do {
                try FileManager.default.removeItem(at: file)
            } catch {
                DesktopLog.runtime.debug("Old video preview kept error=\(error: error)")
            }
        }
    }

    /// FNV-1a: the same name for the same look across launches (`hashValue` is seeded per run).
    private static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }
}

/// The movie alone, on no background: the inspector shows through around the picture. A bare
/// `AVPlayerLayer`, because `AVPlayerView` paints black bars and its controls always offer Zoom
/// (no API turns it off); `VideoPlayerControls` plays it instead. SwiftUI's `VideoPlayer` aborts
/// building its metadata on macOS 27 (`getSuperclassMetadata` in `_AVKit_SwiftUI`).
private struct VideoPlayerView: NSViewRepresentable {
    let player: AVPlayer
    let cornerRadius: Double

    final class LayerView: NSView {
        let playerLayer = AVPlayerLayer()

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            playerLayer.videoGravity = .resizeAspect
            playerLayer.backgroundColor = nil
            layer?.masksToBounds = true
            layer?.cornerCurve = .continuous
            layer?.addSublayer(playerLayer)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }
    }

    func makeNSView(context: Context) -> LayerView {
        let view = LayerView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ view: LayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
        view.layer?.cornerRadius = cornerRadius
    }
}

/// Play, where it is, and how fast: all the small preview needs.
private struct VideoPlayerControls: View {
    let player: AVPlayer
    let duration: Double
    /// Set once the video has played or been moved off its first picture.
    @Binding var started: Bool

    @State private var seconds = 0.0
    @State private var playing = false
    @State private var speed: Float = 1
    @State private var observer: (player: AVPlayer, token: Any)?

    private static let speeds: [Float] = [0.5, 1, 1.5, 2]

    var body: some View {
        HStack(spacing: 8) {
            Button(playing ? LocalizedStringResource("captures.pause") : "captures.play", systemImage: playing ? "pause.fill" : "play.fill") {
                if playing {
                    player.pause()
                } else {
                    if duration > 0, seconds >= duration - 0.05 { player.seek(to: .zero) }
                    player.playImmediately(atRate: speed)
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            Text(verbatim: Self.time(seconds)).monospacedDigit().font(.caption).foregroundStyle(.secondary).fixedSize()
            Slider(value: Binding(
                get: { seconds },
                set: { value in
                    seconds = value
                    player.seek(to: CMTime(seconds: value, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                }
            ), in: 0 ... max(duration, 0.01))
            .controlSize(.small)
            .labelsHidden()
            .frame(maxWidth: .infinity)
            .layoutPriority(1)
            Text(verbatim: Self.time(duration)).monospacedDigit().font(.caption).foregroundStyle(.secondary).fixedSize()
            Menu {
                Picker("captures.speed", selection: $speed) {
                    ForEach(Self.speeds, id: \.self) { value in
                        Text(verbatim: "\(value.formatted())×").tag(value)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Label("captures.speed", systemImage: "gauge.with.dots.needle.67percent")
            }
            .menuIndicator(.hidden)
            .menuStyle(.borderlessButton)
            .labelStyle(.iconOnly)
            .fixedSize()
            // A menu takes no glass button style on macOS; the same circle as the play button.
            .frame(width: 24, height: 24)
            .glassEffect(.regular.interactive(), in: .circle)
            .help(Text("captures.speed"))
        }
        .frame(maxWidth: .infinity)
        .onChange(of: speed) { if playing { player.rate = speed } }
        .onAppear(perform: observe)
        .onDisappear {
            if let observer { observer.player.removeTimeObserver(observer.token) }
            observer = nil
        }
    }

    private func observe() {
        guard observer == nil else { return }
        let player = player
        let token = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 20), queue: .main) { time in
            MainActor.assumeIsolated {
                seconds = time.seconds
                playing = player.rate != 0
                if !started, playing || time.seconds > 0.05 { started = true }
            }
        }
        observer = (player, token)
    }

    private static func time(_ seconds: Double) -> String {
        Duration.seconds(max(0, seconds)).formatted(.time(pattern: .minuteSecond))
    }
}

extension CaptureStyle.Aspect {
    var title: LocalizedStringResource {
        switch self {
        case .landscape: "captures.aspect.landscape"
        case .portrait: "captures.aspect.portrait"
        case .square: "captures.aspect.square"
        case .fourByFive: "captures.aspect.four_by_five"
        }
    }
}

/// What decides whether a video's 3D can be drawn: its fold model and the downloaded shell art.
private struct FoldArtKey: Hashable {
    let model: FoldDeviceModel?
    let art: Set<String>
}

extension CaptureInterruption {
    /// The stretch without pictures as the inspector's Info shows it: how long and where, or where the video ended.
    var localizedStretch: LocalizedStringResource {
        let start = Duration.milliseconds(startMilliseconds).formatted(.time(pattern: .minuteSecond))
        guard let durationMilliseconds else { return "captures.info.interrupted.ended \(start)" }
        let length = Duration.milliseconds(durationMilliseconds).formatted(
            .units(allowed: [.seconds], width: .narrow, fractionalPart: .show(length: 1))
        )
        return "captures.info.interrupted.gap \(length) \(start)"
    }
}

extension CaptureAudioGap {
    var localizedStretch: LocalizedStringResource {
        let start = Duration.milliseconds(startMilliseconds).formatted(
            .time(pattern: .minuteSecond(padMinuteToLength: 1, fractionalSecondsLength: 3))
        )
        let length = Duration.milliseconds(durationMilliseconds).formatted(
            .units(allowed: [.seconds, .milliseconds], width: .narrow)
        )
        return "captures.info.interrupted.gap \(length) \(start)"
    }
}

extension CaptureVideoSound {
    /// The video's sound as the inspector's Info shows it: recorded, off, or why it is unavailable.
    /// Versions come from `TrailDeviceSoundRequirement`, never from the text.
    var localizedState: LocalizedStringResource {
        switch self {
        case .recorded:
            "captures.info.sound.recorded"
        case .off:
            "captures.info.sound.off"
        case let .unavailable(reason):
            switch reason {
            case "ios_26_or_earlier":
                "captures.info.sound.unavailable.ios \(TrailDeviceSoundRequirement.minimumIOSMajorVersion)"
            case "android_12_or_earlier":
                "captures.info.sound.unavailable.android \(TrailDeviceSoundRequirement.minimumAndroidMajorVersion)"
            case "permission_denied":
                "captures.info.sound.unavailable.permission_denied"
            case "sound_setting_off":
                "captures.info.sound.unavailable.setting_off"
            default:
                // `capture_failed`, and any reason a newer daemon adds.
                "captures.info.sound.unavailable.capture_failed"
            }
        }
    }
}
