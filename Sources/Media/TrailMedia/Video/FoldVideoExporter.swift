import AVFoundation
import CoreVideo
import Metal
import simd
import TrailVideoTiming

/// Exports a foldable's video in 3D, as the 3D mirror shows the device: the model folded to the
/// recorded hinge, held the way it was held, each panel's recorded picture on its screen (the
/// one going dark keeps drawing while it still drew) and the touches on the lit screen, so they
/// bend with it. The camera frames the pose of the moment and follows it smoothly, as the mirror
/// does; poses change with the mirror's easing. 30 fps, one picture at a time from the readers to the GPU to
/// the writer.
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
        let duration = UInt64(durationMilliseconds) * 1_000_000
        // The movie runs on the edited clock; each picture shows the recording at its source instant.
        let outputDuration = video.timeMap?.outputDuration ?? duration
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

        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec == .h264 ? AVVideoCodecType.h264 : .hevc,
            AVVideoWidthKey: Int(canvas.width),
            AVVideoHeightKey: Int(canvas.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: VideoBitRate.average(canvas, preview: longSide < Self.longSide),
            ],
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: Int(canvas.width),
            kCVPixelBufferHeightKey as String: Int(canvas.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        guard writer.canAdd(input) else { throw FramedVideoExporter.Failure.writer("input") }
        writer.add(input)
        // The device's sound, if the video has it; one that cannot be used is left out.
        let audio: VideoAudioTrackWriter?
        if let source = video.audio, let url = video.audioURL {
            audio = await VideoAudioTrackWriter.attach(
                file: url,
                startNanoseconds: UInt64(max(0, source.startMilliseconds)) * 1_000_000,
                endNanoseconds: duration,
                timeMap: video.timeMap,
                to: writer
            )
        } else {
            audio = nil
        }
        // What the screen reader said, drawn on each picture and as a subtitle track the player offers.
        let spoken = captions?.captions ?? []
        let subtitles = VideoCaptionTrackWriter.attach(
            video.timeMap?.captions(spoken) ?? spoken, duration: Double(outputDuration) / 1e9, to: writer
        )
        guard writer.startWriting() else {
            audio?.cancel()
            throw FramedVideoExporter.Failure.writer(String(describing: writer.error))
        }
        writer.startSession(atSourceTime: .zero)

        var textureCache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, renderer.metalDevice, nil, &textureCache)
        guard let textureCache else { throw FramedVideoExporter.Failure.writer("texture cache") }

        var cursors: [(panel: FoldPanel, cursor: PanelCursor)] = []
        for (name, panel) in timeline.panels.sorted(by: { $0.key < $1.key }) {
            let segments = video.segments.filter { $0.panel == name }.sorted { $0.startMilliseconds < $1.startMilliseconds }
            cursors.append((panel, try await PanelCursor(folder: folder, segments: segments)))
        }
        var poser = Poser(timeline: timeline)
        let ticks = max(1, Int((Double(outputDuration) / 1e9 * Double(framesPerSecond)).rounded(.up)))
        do {
            for tick in 0 ..< ticks {
                try Task.checkCancellation()
                let output = UInt64(tick) * 1_000_000_000 / UInt64(framesPerSecond)
                let t = video.timeMap.map { $0.sourceNanoseconds(VideoTimeMap.time(output)) } ?? output
                renderer.apply(poser.pose(at: t))
                if let fitted = FoldCamera.fitting(points: renderer.deviceOutline(), viewSize: canvas, margin: Float(style.padding)) {
                    camera = camera.map { $0.interpolated(to: fitted, fraction: cameraFollow) } ?? fitted
                }
                guard let camera else { throw FramedVideoExporter.Failure.noMedia }
                let lit = timeline.lit(at: t)
                for index in cursors.indices {
                    let panel = cursors[index].panel
                    // The lit panel shows its first picture from zero: it arrives a moment after
                    // the video starts, and the movie must not open black.
                    guard let (frame, drewAt) = try cursors[index].cursor.frame(at: t, holdingFirst: panel == lit?.panel) else {
                        renderer.blank(panel)
                        continue
                    }
                    guard panel == lit?.panel || t - drewAt < companionIdleNanoseconds else {
                        renderer.blank(panel)
                        continue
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
                let frameTime = CMTime(value: CMTimeValue(tick), timescale: framesPerSecond)
                let ahead = frameTime + CMTime(seconds: 1, preferredTimescale: 600)
                while !input.isReadyForMoreMediaData {
                    audio?.pump(upTo: ahead)
                    subtitles?.pump()
                    try await Task.sleep(for: .milliseconds(5))
                }
                guard adaptor.append(buffer, withPresentationTime: frameTime) else {
                    throw FramedVideoExporter.Failure.writer(String(describing: writer.error))
                }
                audio?.pump(upTo: ahead)
                subtitles?.pump()
                if tick % 15 == 0 { progress(Double(tick) / Double(ticks)) }
            }
            input.markAsFinished()
            try await audio?.drain(alongside: subtitles)
            try await subtitles?.drain()
        } catch {
            audio?.cancel()
            subtitles?.cancel()
            writer.cancelWriting()
            throw error
        }
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(ticks), timescale: framesPerSecond))
        await writer.finishWriting()
        guard writer.status == .completed else { throw FramedVideoExporter.Failure.writer(String(describing: writer.error)) }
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
        private var next: CMSampleBuffer?

        init(folder: URL, segments: [VideoSource.Segment]) async throws {
            for segment in segments {
                let asset = AVURLAsset(url: folder.appendingPathComponent(segment.file))
                guard let track = try await asset.loadTracks(withMediaType: .video).first else { continue }
                let reader = try AVAssetReader(asset: asset)
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                    kCVPixelBufferMetalCompatibilityKey as String: true,
                ])
                output.alwaysCopiesSampleData = false
                reader.add(output)
                guard reader.startReading() else { throw reader.error ?? FramedVideoExporter.Failure.noMedia }
                readers.append((reader, output, UInt64(segment.startMilliseconds) * 1_000_000))
            }
        }

        /// `holdingFirst`: before the first picture, that picture (as drawn at `t`).
        mutating func frame(at t: UInt64, holdingFirst: Bool = false) throws -> (CVPixelBuffer, UInt64)? {
            while true {
                if next == nil { next = pull() }
                guard let sample = next else { break }
                let time = CMSampleBufferGetPresentationTimeStamp(sample)
                let nanoseconds = UInt64(max(0, time.seconds) * 1e9)
                guard nanoseconds <= t else { break }
                if let buffer = CMSampleBufferGetImageBuffer(sample) { current = (buffer, nanoseconds) }
                next = nil
            }
            if current == nil, holdingFirst, let sample = next, let buffer = CMSampleBufferGetImageBuffer(sample) {
                return (buffer, t)
            }
            return current
        }

        private mutating func pull() -> CMSampleBuffer? {
            while index < readers.count {
                if let sample = readers[index].output.copyNextSampleBuffer() {
                    let time = UInt64(max(0, CMSampleBufferGetPresentationTimeStamp(sample).seconds) * 1e9)
                    // The black picture before the segment's first real one.
                    if time + 1_000_000 < readers[index].start { continue }
                    return sample
                }
                index += 1
            }
            return nil
        }
    }
}
