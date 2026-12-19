#if canImport(AVFoundation)
import CoreGraphics
import CoreVideo
import Foundation
import TrailLogging
import TrailMedia
import TrailRuntime

/// The framed export's touch trails, placed on the already upright, letterboxed screen.
/// Both the animation and its extra pictures use the recording's clock.
struct DaemonVideoTouches {
    private static let logger = TrailLogger(.daemon, "captures")
    private let timeline: VideoTimeline
    private let color: CGColor
    private let segments: [ScreenVideoSegment]
    private let rotation: DaemonVideoTimelineReading
    let windows: [Range<UInt64>]

    init(timelineURL: URL, color: CGColor, video: DaemonCaptureManifest.Video, rotation: DaemonVideoTimelineReading) {
        let timeline = VideoTimeline.read(timelineURL)
        self.timeline = timeline
        self.color = color
        self.segments = video.segments.sorted { $0.startNanoseconds < $1.startNanoseconds }
        self.rotation = rotation
        self.windows = timeline.touchWindows
    }

    func isActive(at sourceNanoseconds: UInt64) -> Bool {
        windows.contains { $0.contains(sourceNanoseconds) }
    }

    /// A held picture keeps the segment and rotation it was drawn with, even when a new
    /// geometry event arrives before the next decoded frame.
    func draw(on buffer: CVPixelBuffer, at sourceNanoseconds: UInt64, pictureNanoseconds: UInt64? = nil) {
        let picture = pictureNanoseconds ?? sourceNanoseconds
        guard isActive(at: sourceNanoseconds),
              let segment = segments.last(where: { $0.startNanoseconds <= picture }) ?? segments.first,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess
        else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard let data = CVPixelBufferGetBaseAddress(buffer),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: data, width: width, height: height, bitsPerComponent: 8,
                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              )
        else {
            Self.logger.debug("Unable to draw touch trails on the video frame")
            return
        }
        let turns = rotation.quarterTurns(at: picture)
        let size = segment.pixelSize
        let screenWidth = CGFloat(turns.isMultiple(of: 2) ? size.width : size.height)
        let screenHeight = CGFloat(turns.isMultiple(of: 2) ? size.height : size.width)
        let scale = min(CGFloat(width) / screenWidth, CGFloat(height) / screenHeight)
        let w = screenWidth * scale, h = screenHeight * scale
        context.translateBy(x: (CGFloat(width) - w) / 2, y: (CGFloat(height) + h) / 2)
        context.scaleBy(x: 1, y: -1)
        context.clip(to: CGRect(x: 0, y: 0, width: w, height: h))
        for var touch in timeline.touchTrails(at: sourceNanoseconds) {
            // The video transform already applied the picture's clockwise turns.
            touch.uprightQuarterTurns = (touch.uprightQuarterTurns - turns + 4) % 4
            touch.draw(in: context, width: w, height: h, color: color)
        }
    }
}
#endif
