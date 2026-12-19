import AVFoundation
import CoreImage
import Testing
@testable import TrailMedia

@Suite("Video preview timing")
struct VideoCompositionTimingTests {
    private let timing = VideoExportTiming.preview(
        duration: 10_000_000_000,
        sections: [1_000_000_000 ..< 3_000_000_000, 5_000_000_000 ..< 9_000_000_000],
        accelerated: false
    )

    private func range(_ start: Int64, _ end: Int64) -> CMTimeRange {
        CMTimeRange(start: CMTime(value: start, timescale: 1), end: CMTime(value: end, timescale: 1))
    }

    /// Only the edit list is needed. No player or decoder opens the referenced media.
    private func track(in asset: AVMutableComposition) throws -> AVMutableCompositionTrack {
        let track = try #require(asset.addMutableTrack(withMediaType: .video, preferredTrackID: 1))
        track.segments = [
            AVCompositionTrackSegment(
                url: URL(fileURLWithPath: "/example.mp4"), trackID: 1,
                sourceTimeRange: range(0, 10), targetTimeRange: range(0, 10)
            ),
        ]
        return track
    }

    @Test("Two cuts keep the original boundaries of the second cut")
    func cuts() throws {
        let asset = AVMutableComposition()
        let video = try track(in: asset)
        let playback = VideoComposition.apply(timing, to: video, hasSound: false)
        #expect(playback.edits == timing.edits)
        #expect(video.segments.map { $0.timeMapping.source } == [range(0, 1), range(3, 5), range(9, 10)])
        #expect(video.segments.map { $0.timeMapping.target } == [range(0, 1), range(1, 3), range(3, 4)])
        #expect(asset.duration == CMTime(value: 4, timescale: 1))
    }

    @Test("Accelerated sections keep their pictures and shorten only their playback")
    func accelerated() throws {
        let asset = AVMutableComposition()
        let video = try track(in: asset)
        let speed = VideoExportTiming.preview(
            duration: 10_000_000_000, sections: [3_000_000_000 ..< 7_000_000_000], accelerated: true
        )
        let playback = VideoComposition.apply(speed, to: video, hasSound: false)
        #expect(video.segments.map { $0.timeMapping.source } == [range(0, 3), range(3, 7), range(7, 10)])
        #expect(video.segments.map { $0.timeMapping.target } == [range(0, 3), range(3, 4), range(4, 7)])
        #expect(playback.sourceTime(CMTime(value: 7, timescale: 2)) == 5_000_000_000)
        #expect(asset.duration == CMTime(value: 7, timescale: 1))
    }

    @Test("Sound or a missing end of the source keeps the entire track without indicators", arguments: [true, false])
    func unchanged(hasSound: Bool) throws {
        let asset = AVMutableComposition()
        let video = try track(in: asset)
        let tooLong = VideoExportTiming.preview(
            duration: 12_000_000_000, sections: [2_000_000_000 ..< 11_000_000_000], accelerated: false
        )
        let playback = VideoComposition.apply(hasSound ? timing : tooLong, to: video, hasSound: hasSound)
        #expect(playback.edits == [])
        #expect(playback.markers.isEmpty)
        #expect(video.segments.map { $0.timeMapping.target } == [range(0, 10)])
    }

    @Test("After a jump the next caption and gesture use source time while the indicator uses playback time")
    func clocks() throws {
        let size = CGSize(width: 200, height: 400)
        let strips = try #require(VideoCaptionStrips(
            captions: [VideoCaption(text: "Orders", start: 9, end: 10)], canvas: size
        ))
        let timeline = VideoTimeline(
            holds: [], uprights: [], actions: [.init(
                t: 9_000_000_000, name: "touch", driver: "human",
                points: [.init(x: 0.5, y: 0.5, ms: 0)], durationMilliseconds: 300
            )], foldable: false
        )
        let instruction = VideoCompositionInstruction(
            trackID: 1, timeRange: range(0, 4), segments: [], timing: timing, visibleSize: size,
            captions: strips, plain: VideoPreviewScreen(timeline: timeline, style: .init(), rotateByHeldOrientation: false)
        )
        let source = instruction.sourceTime(CMTime(value: 31, timescale: 10))
        #expect(source == 9_100_000_000)
        #expect(instruction.indicators?.caption(at: 2.75) == 1)
        #expect(instruction.indicators?.caption(at: 3) == nil)
        let screen = CIImage(color: .white).cropped(to: CGRect(origin: .zero, size: size))
        let image = instruction.image(screen: screen, at: source)
        let caption = try #require(strips.strip(at: 9.1))
        #expect(red(image, x: caption.frame.minX + 3, y: caption.frame.midY) < 100)
        #expect(red(image, x: 100, y: 200) < 255)
        #expect(red(image, x: 100, y: 100) == 255)
    }

    @Test("A physical panel follows the hold, a simulator panel follows its recorded upright turn")
    func rotation() {
        let timeline = VideoTimeline(
            holds: [.init(t: 0, turns: 0)], uprights: [.init(t: 1_000_000_000, quarterTurns: 1)],
            actions: [], foldable: false
        )
        let segments = [VideoSource.Segment(file: "panel.mp4", panel: "panel", startMilliseconds: 0, width: 200, height: 400)]
        let raw = VideoPreviewScreen(timeline: timeline, style: .init(), rotateByHeldOrientation: false)
        let held = VideoPreviewScreen(timeline: timeline, style: .init(), rotateByHeldOrientation: true)
        let portrait = CGSize(width: 200, height: 400)
        let landscape = CGSize(width: 400, height: 200)
        let screen = CIImage(color: .white).cropped(to: CGRect(origin: .zero, size: portrait))
        #expect(raw.canvas(segments: segments, duration: 4_000_000_000) == landscape)
        #expect(held.canvas(segments: segments, duration: 4_000_000_000) == portrait)
        #expect(raw.upright(screen, at: 999_999_999).extent.size == portrait)
        #expect(raw.upright(screen, at: 1_000_000_000).extent.size == landscape)
        #expect(held.upright(screen, at: 1_000_000_000).extent.size == portrait)
    }

    private func red(_ image: CIImage, x: CGFloat, y: CGFloat) -> UInt8 {
        var pixel = [UInt8](repeating: 0, count: 4)
        CaptureFrameRenderer.context.render(
            image, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: x, y: y, width: 1, height: 1),
            format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
        )
        return pixel[0]
    }
}
