import CoreImage
import ImageIO

/// The bare panel in the player. The composition supplies the picture, and the
/// original recording clock places the gestures and turns on it.
struct VideoPreviewScreen: Sendable {
    let timeline: VideoTimeline
    let style: CaptureStyle
    let rotateByHeldOrientation: Bool

    private func turns(at time: UInt64) -> Int {
        if rotateByHeldOrientation {
            return timeline.holds.last(where: { $0.t <= time })?.turns ?? 0
        }
        return timeline.uprightQuarterTurns(at: time)
    }

    /// Choose the most frequent upright size by time, before any edits. A
    /// change of orientation or of panel dimensions can change that size.
    func canvas(segments: [VideoSource.Segment], duration: UInt64) -> CGSize? {
        struct Size: Hashable {
            let width: Int
            let height: Int
        }
        let changes = rotateByHeldOrientation ? timeline.holds.map(\.t) : timeline.uprights.map(\.t)
        var totals: [Size: UInt64] = [:]
        var best: Size?
        for (index, segment) in segments.enumerated() {
            let start = segment.startNanoseconds
            let end = index + 1 < segments.count ? min(duration, segments[index + 1].startNanoseconds) : duration
            guard start < end else { continue }
            let cuts = [start] + changes.filter { $0 > start && $0 < end }.sorted() + [end]
            for (from, to) in zip(cuts, cuts.dropFirst()) {
                let size = turns(at: from).isMultiple(of: 2)
                    ? Size(width: segment.width, height: segment.height)
                    : Size(width: segment.height, height: segment.width)
                totals[size, default: 0] += to - from
                if totals[size, default: 0] > (best.flatMap { totals[$0] } ?? 0) { best = size }
            }
        }
        return best.map { CGSize(width: $0.width & ~1, height: $0.height & ~1) }
    }

    func upright(_ screen: CIImage, at time: UInt64) -> CIImage {
        // Draw in the native panel coordinates so the trail and the pixels get
        // exactly the same rotation, cropping and letterboxing.
        let panel = style.showsTouches ? touched(screen, at: time) : screen
        switch turns(at: time) {
        case 1: return panel.oriented(.right)
        case 2: return panel.oriented(.down)
        case 3: return panel.oriented(.left)
        default: return panel
        }
    }

    private func touched(_ screen: CIImage, at time: UInt64) -> CIImage {
        let touches = timeline.touchTrails(at: time)
        guard !touches.isEmpty,
              let width = Int(exactly: screen.extent.width), let height = Int(exactly: screen.extent.height),
              width > 0, height > 0,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return screen }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        let accent = style.touchColor
        let color = CGColor(srgbRed: accent.red, green: accent.green, blue: accent.blue, alpha: 1)
        for touch in touches {
            touch.draw(in: context, width: Double(width), height: Double(height), color: color)
        }
        guard let layer = context.makeImage() else { return screen }
        return CIImage(cgImage: layer)
            .transformed(by: CGAffineTransform(translationX: screen.extent.minX, y: screen.extent.minY))
            .composited(over: screen)
    }
}
