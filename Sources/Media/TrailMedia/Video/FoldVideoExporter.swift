import AVFoundation
import CoreVideo
import Metal
import simd

/// Exports a foldable's video in 3D, as the 3D mirror shows the device: the model folded to the
/// recorded hinge, held the way it was held, each panel's recorded picture on its screen (the
/// one going dark keeps drawing while it still drew) and the touches on the lit screen, so they
/// bend with it. The camera frames the pose of the moment and follows it smoothly, as the mirror
/// does. Both panels keep their presentation times. The camera and gestures can also
/// advance while a panel holds its last picture.
@MainActor
public enum FoldVideoExporter {
    public static let framesPerSecond: Int32 = 30
    /// The picture's long side: the screens are small inside the 3D view.
    public static let longSide = 1_920.0
    /// The inspector's preview: small enough to make in a few seconds.
    public static let previewLongSide = 960.0
    /// How long a panel that is not lit keeps its last picture after drawing (the mirror's).
    public static let companionIdleNanoseconds: UInt64 = 1_500_000_000
    /// A change of pose turns the device over this long, as the mirror eases it.
    public static let poseSeconds = 0.45

    public static func export(
        video: VideoSource,
        model: FoldDeviceModel,
        style: CaptureStyle,
        codec: VideoCodec,
        timing: VideoExportTiming = .init(),
        longSide: Double = longSide,
        to url: URL,
        servedModel: URL? = nil,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let folder = video.folder
        let timeline = VideoTimeline.read(video.timelineURL)
        guard !timeline.lits.isEmpty, let durationMilliseconds = video.durationMilliseconds else {
            throw FramedVideoExporter.Failure.noMedia
        }
        let duration = timing.outputDuration ?? VideoSource.nanoseconds(durationMilliseconds)
        guard duration > 0, duration <= Int64.max else { throw FramedVideoExporter.Failure.noMedia }
        guard timing.map == nil else { throw FramedVideoExporter.Failure.writer("fold timing") }
        guard Set(video.segments.map(\.panel)).isSubset(of: timeline.panels.keys) else {
            throw FramedVideoExporter.Failure.noMedia
        }
        // A client passes the model file the daemon served (`servedModel`); the daemon reads its
        // own Xcode.
        guard let loaded = try await model.load(shell: .drawingDefault, served: servedModel) else {
            throw FramedVideoExporter.Failure.writer("model")
        }
        let renderer = try await FoldSceneRenderer(model: loaded)
        if case let .color(color) = style.background {
            renderer.setBackground(CGColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: 1))
        }
        let touchColor = CGColor(
            srgbRed: style.touchColor.red,
            green: style.touchColor.green,
            blue: style.touchColor.blue,
            alpha: 1
        )

        let canvas = canvasSize(style: style, longSide: longSide)
        let captions = VideoCaptionStrips(captions: video.captions, canvas: canvas)
        var camera: FoldCamera?

        if FileManager.default.fileExists(atPath: url.path) {
            // Only the preview renderer owns its unfinished work file.
            guard longSide == Self.previewLongSide, !timing.requiresAllTracks,
                  url.lastPathComponent.hasSuffix(".partial.mp4"),
                  !url.resolvingSymlinksInPath().pathComponents.contains(where: { $0.lowercased().hasSuffix(".trailcapture") })
            else { throw CocoaError(.fileWriteFileExists) }
            try FileManager.default.removeItem(at: url)
        }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = try timing.bitRate.input(
            for: writer, canvas: canvas, codec: codec, layout: longSide < Self.longSide ? .preview : .framed,
            seconds: timing.encodingSeconds(duration: duration),
            segments: video.segments.map { folder.appendingPathComponent($0.file) }
        )
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: Int(canvas.width),
            kCVPixelBufferHeightKey as String: Int(canvas.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        guard writer.canAdd(input) else { throw FramedVideoExporter.Failure.writer("input") }
        writer.add(input)
        let parts = captions?.captions ?? []
        var cursors: [(panel: FoldPanel, cursor: PanelCursor)] = []
        for (name, panel) in timeline.panels.sorted(by: { $0.key < $1.key }) {
            let segments = video.segments.filter { $0.panel == name }.sorted { $0.startNanoseconds < $1.startNanoseconds }
            cursors.append((panel, try await PanelCursor(folder: folder, segments: segments)))
        }
        var textureCache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, renderer.metalDevice, nil, &textureCache)
        guard let textureCache else { throw FramedVideoExporter.Failure.writer("texture cache") }
        let tracks = try await VideoExportTracks.start(
            writer: writer, input: input, video: video, subtitles: parts,
            duration: duration, timing: timing
        )

        var poser = Poser(timeline: timeline)
        var schedule = FoldVideoSchedule(
            timeline: timeline, captions: parts, showsTouches: style.showsTouches, duration: duration
        )
        let end = CMTime(value: Int64(duration), timescale: 1_000_000_000)
        let stop = end.convertScale(VideoExportTiming.timescale, method: .roundHalfAwayFromZero)
        var next: UInt64? = 0
        var previous: UInt64 = 0
        var lastFrame = CMTime.invalid
        var frames = 0
        do {
            while let t = next {
                try Task.checkCancellation()
                renderer.apply(poser.pose(at: t))
                var moving = false
                if let fitted = FoldCamera.fitting(points: renderer.deviceOutline(), viewSize: canvas, margin: Float(style.padding)) {
                    // Integrate by elapsed time so a 60 Hz panel does not cause a faster pan.
                    let fraction = min(cameraFollow, 1 - exp(-Double(t - previous) / 250_000_000))
                    let followed = camera?.interpolated(to: fitted, fraction: fraction) ?? fitted
                    let pixel = abs(fitted.position.z) / FoldCamera.focalLength(viewHeight: canvas.height)
                    moving = simd_distance(followed.position, fitted.position) > pixel / 4
                    camera = moving ? followed : fitted
                }
                guard let camera else { throw FramedVideoExporter.Failure.noMedia }
                previous = t
                let lit = timeline.lit(at: t)
                var blanking: UInt64?
                for index in cursors.indices {
                    let panel = cursors[index].panel
                    // The lit panel shows its first picture from zero: it arrives a moment after
                    // the video starts, and the movie must not open black.
                    guard let (frame, drewAt) = try cursors[index].cursor.frame(at: t, holdingFirst: panel == lit?.panel) else {
                        renderer.blank(panel)
                        continue
                    }
                    if panel != lit?.panel {
                        let expires = drewAt + companionIdleNanoseconds
                        guard t < expires else {
                            renderer.blank(panel)
                            continue
                        }
                        blanking = min(blanking ?? expires, expires)
                    }
                    let rotation = FoldPresentation.pictureRotation(
                        panel: panel,
                        width: CVPixelBufferGetWidth(frame),
                        height: CVPixelBufferGetHeight(frame),
                        reportedContentRotation: timeline.contentRotation(of: panel, at: drewAt),
                        device: model
                    )
                    let touches = style.showsTouches && panel == lit?.panel ? timeline.touchTrails(at: t) : []
                    renderer.show(frame, on: panel, rotation: rotation, touches: touches, touchColor: touchColor)
                }
                next = schedule.next(
                    after: t, panel: cursors.compactMap { $0.cursor.nextTime }.min(),
                    blanking: blanking, cameraMoving: moving
                )
                let frameTime = CMTime(value: Int64(t), timescale: 1_000_000_000)
                    .convertScale(VideoExportTiming.timescale, method: .roundHalfAwayFromZero)
                guard frameTime < stop, !lastFrame.isValid || lastFrame < frameTime else { continue }

                try await tracks.waitForVideo()
                guard let pool = adaptor.pixelBufferPool else { throw FramedVideoExporter.Failure.writer("pool") }
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
                guard let buffer else { throw FramedVideoExporter.Failure.writer("buffer") }
                var cvTexture: CVMetalTexture?
                CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, textureCache, buffer, nil, .bgra8Unorm_srgb,
                    Int(canvas.width), Int(canvas.height), 0, &cvTexture
                )
                guard let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) else {
                    throw FramedVideoExporter.Failure.writer("texture")
                }
                try await renderer.render(camera: camera, into: texture)
                captions?.draw(at: Double(t) / 1e9, on: buffer)
                guard adaptor.append(buffer, withPresentationTime: frameTime) else {
                    throw FramedVideoExporter.Failure.writer(String(describing: writer.error))
                }
                try tracks.wrotePicture(at: frameTime)
                lastFrame = frameTime
                frames += 1
                if frames.isMultiple(of: 15) { progress(Double(t) / Double(duration)) }
            }
            try await tracks.finish(at: end)
        } catch {
            tracks.cancel()
            throw error
        }
        progress(1)
    }

    /// Share of the way to the pose's own framing the camera moves each picture: about a
    /// quarter second to settle at 30 fps.
    public static let cameraFollow = 1 - exp(-1 / (0.25 * Double(framesPerSecond)))

    /// The device in 3D on its first picture, transparent around it, as a capture of a foldable
    /// is framed: for the grid and the inspector before the preview plays. `renderer` is reused
    /// across videos (loading the model is the costly part).
    public static func still(video: VideoSource, renderer: FoldSceneRenderer, side: Int) async -> CGImage? {
        let folder = video.folder
        let timeline = VideoTimeline.read(video.timelineURL)
        var poser = Poser(timeline: timeline)
        // The first real picture of the lit panel, just after its segment starts.
        let lit = timeline.lit(at: 0)
        let litName = timeline.panels.first { $0.value == lit?.panel }?.key
        let start = video.segments.filter { $0.panel == litName }.map(\.startMilliseconds).min() ?? 0
        let t = UInt64(start + 50) * 1_000_000
        renderer.apply(poser.pose(at: t))
        renderer.blank(.inner)
        renderer.blank(.cover)
        do {
            for (name, panel) in timeline.panels where panel == lit?.panel {
                let segments = video.segments.filter { $0.panel == name }.sorted { $0.startMilliseconds < $1.startMilliseconds }
                var cursor = try await PanelCursor(folder: folder, segments: segments)
                guard let (frame, _) = try cursor.frame(at: t) else { continue }
                renderer.show(
                    frame,
                    on: panel,
                    rotation: FoldPresentation.pictureRotation(
                        panel: panel,
                        width: CVPixelBufferGetWidth(frame),
                        height: CVPixelBufferGetHeight(frame),
                        reportedContentRotation: timeline.contentRotation(of: panel, at: t),
                        device: renderer.model.device
                    )
                )
            }
            return try await renderer.image(side: side, padding: side / 40)
        } catch {
            MediaLog.render.debug("Video 3D still not drawn error=\(error: error)")
            return nil
        }
    }

    /// The chosen proportion, long side `longSide`.
    private static func canvasSize(style: CaptureStyle, longSide: Double) -> CGSize {
        let ratio = style.aspect.ratio
        let size = ratio >= 1
            ? CGSize(width: longSide, height: longSide / ratio)
            : CGSize(width: longSide * ratio, height: longSide)
        return CGSize(width: (size.width / 2).rounded() * 2, height: (size.height / 2).rounded() * 2)
    }

    /// The pose at a time, as the 3D mirror places the device: the hinge, the lit panel's pose,
    /// held the way the device was; a change of placement eases over `poseSeconds`. Asked for
    /// times in order.
    @MainActor
    public struct Poser {
        public let timeline: VideoTimeline
        private var key: FoldPoseName?
        private var holding: String?
        private var from: simd_quatf?
        private var to: simd_quatf?
        private var changedAt: UInt64 = 0

        public init(timeline: VideoTimeline) {
            self.timeline = timeline
        }

        public mutating func pose(at t: UInt64) -> FoldPose {
            // The views the mirror drew while recording are the device as it was seen.
            if let view = Self.view(in: timeline.views, at: t) { return view }
            let tuning = FoldSceneTuning.shared
            let lit = timeline.lit(at: t)
            let panel = lit?.panel ?? .inner
            let angle = FoldPresentation.snappedHingeAngle(timeline.hingeAngle(at: t), panel: panel)
            let held = lit?.holding
            let kept = key.map { FoldPresentation.placement($0, showing: panel) }
            // The pose the device rests in, named as the daemon names it for the mirror (the
            // timeline keeps the hinge, not the name): a tent must not show as the cover's
            // closed placement opened to 50°.
            let poseKey = FoldPresentation.restingPose(hingeAngle: angle, keeping: kept)
                ?? Self.matching(panel: panel, hingeAngle: angle, holding: held)
                ?? kept
                ?? (panel == .inner ? .open : .closed)
            let rotation = tuning.placement(for: poseKey, holding: held)
            var pose = FoldPose(hingeAngle: angle, rotation: rotation, holding: held)
            let target = tuning.scene(for: poseKey, holding: held)
            if poseKey != key || held != holding {
                from = to.map { previous in current(previous, at: t) } ?? target
                changedAt = t
                key = poseKey
                holding = held
            }
            to = target
            pose.scene = current(target, at: t)
            pose.foldTurnShare = FoldReferenceHalf.automaticShare(hingeAngle: angle, placement: poseKey, holding: held)
            return pose
        }

        /// The drawn view at `t`, between two drawn close together (the mirror draws every
        /// frame while anything moves); across a longer gap the last one held. Nil without views.
        public static func view(in views: [VideoTimeline.View], at t: UInt64) -> FoldPose? {
            guard let first = views.first else { return nil }
            func pose(_ view: VideoTimeline.View) -> FoldPose {
                FoldPose(hingeAngle: view.hingeAngle, scene: view.rotation, foldTurnShare: view.foldTurnShare)
            }
            guard let next = views.firstIndex(where: { $0.t > t }) else { return pose(views[views.count - 1]) }
            guard next > 0 else { return pose(first) }
            let a = views[next - 1], b = views[next]
            guard b.t - a.t < 250_000_000 else { return pose(a) }
            let f = Double(t - a.t) / Double(b.t - a.t)
            return FoldPose(
                hingeAngle: a.hingeAngle + (b.hingeAngle - a.hingeAngle) * f,
                scene: simd_slerp(a.rotation, b.rotation, Float(f)),
                foldTurnShare: a.foldTurnShare + (b.foldTurnShare - a.foldTurnShare) * f
            )
        }

        /// The pose whose hinge (within `matchToleranceDegrees`) and lit panel the reading rests
        /// in, however the device is held (`holding`), as `DevicePose.matching` decides in the
        /// daemon.
        public static func matching(panel: FoldPanel, hingeAngle: Double, holding _: String?) -> FoldPoseName? {
            FoldPoseName.allCases.first { pose in
                guard pose.presetPanel == panel,
                      let angle = FoldSceneTuning.defaults[pose]?.hingeAngle
                else { return false }
                return abs(angle - hingeAngle) <= matchToleranceDegrees
            }
        }

        /// The daemon's `DevicePosePreset.matchToleranceDegrees`.
        public static let matchToleranceDegrees = 6.0

        private func current(_ target: simd_quatf, at t: UInt64) -> simd_quatf {
            guard let from else { return target }
            let progress = min(1, Double(t - changedAt) / 1e9 / FoldVideoExporter.poseSeconds)
            let eased = progress < 0.5 ? 4 * progress * progress * progress : 1 - pow(-2 * progress + 2, 3) / 2
            return simd_slerp(from, target, Float(eased))
        }
    }

    /// One panel's pictures in order, from every segment of it: the latest at a time and when it
    /// came. Each segment's file opens on a black picture before its first real one; it is
    /// skipped.
    public nonisolated struct PanelCursor {
        private var readers: [(reader: AVAssetReader, output: AVAssetReaderTrackOutput, start: UInt64)] = []
        private var index = 0
        private var current: (CVPixelBuffer, UInt64)?
        private var next: (sample: CMSampleBuffer, time: UInt64)?
        var nextTime: UInt64? { next?.time }

        init(folder: URL, segments: [VideoSource.Segment]) async throws {
            for segment in segments {
                let asset = AVURLAsset(url: folder.appendingPathComponent(segment.file))
                guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                    throw FramedVideoExporter.Failure.noMedia
                }
                let reader = try AVAssetReader(asset: asset)
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                    kCVPixelBufferMetalCompatibilityKey as String: true,
                ])
                output.alwaysCopiesSampleData = false
                guard reader.canAdd(output) else { throw FramedVideoExporter.Failure.writer("panel reader") }
                reader.add(output)
                guard reader.startReading() else { throw reader.error ?? FramedVideoExporter.Failure.noMedia }
                readers.append((reader, output, segment.startNanoseconds))
            }
        }

        /// `holdingFirst`: before the first picture, that picture (as drawn at `t`).
        mutating func frame(at t: UInt64, holdingFirst: Bool = false) throws -> (CVPixelBuffer, UInt64)? {
            while true {
                if next == nil { next = try pull() }
                guard let (sample, time) = next, time <= t else { break }
                guard let buffer = CMSampleBufferGetImageBuffer(sample) else { throw FramedVideoExporter.Failure.noMedia }
                current = (buffer, time)
                next = nil
            }
            if current == nil, holdingFirst, let sample = next?.sample, let buffer = CMSampleBufferGetImageBuffer(sample) {
                return (buffer, t)
            }
            return current
        }

        private mutating func pull() throws -> (CMSampleBuffer, UInt64)? {
            while index < readers.count {
                if let sample = readers[index].output.copyNextSampleBuffer() {
                    let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                        .convertScale(1_000_000_000, method: .roundHalfAwayFromZero)
                    guard pts.isNumeric, pts.value >= 0 else { throw FramedVideoExporter.Failure.noMedia }
                    let time = UInt64(pts.value)
                    // Ignore the placeholder, allowing for the recorder's 600 Hz quantization.
                    if time + 1_666_667 < readers[index].start { continue }
                    return (sample, time)
                }
                let reader = readers[index].reader
                guard reader.status == .completed else { throw reader.error ?? FramedVideoExporter.Failure.noMedia }
                index += 1
            }
            return nil
        }
    }
}
