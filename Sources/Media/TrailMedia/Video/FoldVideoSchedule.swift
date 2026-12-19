import CoreMedia

/// The next visible change across both panels, the device pose and the overlays.
/// Times are on the recording clock. Multi-panel movies keep the entire timeline.
struct FoldVideoSchedule {
    private let duration: UInt64
    private var redraws: VideoRedrawSchedule

    @MainActor
    init(timeline: VideoTimeline, captions: [VideoCaption], showsTouches: Bool, duration: UInt64) {
        self.duration = duration
        var animations = showsTouches ? timeline.touchWindows : []
        // The pose eases when the lit display or the way it is held changes.
        let ease = UInt64(FoldVideoExporter.poseSeconds * 1e9)
        for lit in timeline.lits.dropFirst() where lit.t < duration {
            animations.append(lit.t ..< lit.t + min(duration - lit.t, ease))
        }
        // The renderer interpolates close readings. Beyond that, it holds the
        // current hinge or view until the next observation.
        for samples in [timeline.hinges.map(\.t), timeline.views.map(\.t)] {
            for (a, b) in zip(samples, samples.dropFirst()) where a < b && b < duration {
                let start = b - a < 250_000_000 ? a : b
                animations.append(start ..< b + min(duration - b, ease))
                if start != b { animations.append(b ..< b + min(duration - b, ease)) }
            }
        }
        redraws = VideoRedrawSchedule(captions: captions, animations: animations, timing: .init())
    }

    mutating func next(after time: UInt64, panel: UInt64?, blanking: UInt64?, cameraMoving: Bool) -> UInt64? {
        guard time < duration, duration <= Int64.max else { return nil }
        let closing = duration - min(1_000_000, duration)
        var next = closing > time ? closing : duration
        if let panel, panel > time { next = min(next, panel) }
        if let blanking, blanking > time { next = min(next, blanking) }
        let last = CMTime(value: Int64(time), timescale: 1_000_000_000)
        let boundary = CMTime(value: Int64(next), timescale: 1_000_000_000)
        if let extra = redraws.next(after: last, before: boundary, animating: cameraMoving),
           extra.convertScale(VideoExportTiming.timescale, method: .roundHalfAwayFromZero)
            < boundary.convertScale(VideoExportTiming.timescale, method: .roundHalfAwayFromZero) {
            let value = extra.convertScale(1_000_000_000, method: .roundHalfAwayFromZero).value
            if value > time { return UInt64(value) }
        }
        return next < duration ? next : nil
    }
}
