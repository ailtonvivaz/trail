import AVFoundation
import Foundation

/// The video budget excludes audio, subtitles, previews and the device artwork.
public enum VideoBitRate: Sendable {
    case original
    case compact

    public enum Layout: Sendable {
        case screen
        case framed
        case preview
    }

    /// Use the actual segment files, including for packages brought in from elsewhere.
    /// Inspecting their lengths needs no decoding pass or intermediate movie.
    public func input(
        for writer: AVAssetWriter, canvas: CGSize, codec: VideoCodec, layout: Layout, seconds: Double, segments: [URL]
    ) throws -> AVAssetWriterInput {
        guard let width = UInt16(exactly: canvas.width), let height = UInt16(exactly: canvas.height),
              width > 0, height > 0 else { throw FramedVideoExporter.Failure.writer("canvas") }
        let bytes = self == .compact ? Self.sourceBytes(segments) : nil
        let rate = average(canvas: canvas, codec: codec, layout: layout, seconds: seconds, sourceBytes: bytes)
        var compression: [String: Any] = [AVVideoAverageBitRateKey: rate]
        // In a compact movie the encoder can also predict the touch trail from
        // the next picture. Presentation times still come from the recording.
        if layout == .screen && self != .compact { compression[AVVideoAllowFrameReorderingKey] = false }
        if self == .compact {
            // Bound the work to seek by pictures. A time limit would force expensive
            // key frames on sparse screens even when only a caret changed.
            compression[AVVideoMaxKeyFrameIntervalKey] = 180
        }
        let settings: [String: Any] = [
            AVVideoCodecKey: codec == .h264 ? AVVideoCodecType.h264 : AVVideoCodecType.hevc,
            AVVideoWidthKey: Int(width),
            AVVideoHeightKey: Int(height),
            AVVideoCompressionPropertiesKey: compression,
        ]
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
            throw FramedVideoExporter.Failure.writer("compression")
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        // Preserve sub-millisecond segment boundaries and the same stop time in
        // both renderers, including when the last picture is held for seconds.
        writer.movieTimeScale = VideoExportTiming.timescale
        input.mediaTimeScale = VideoExportTiming.timescale
        input.expectsMediaDataInRealTime = false
        return input
    }

    func average(
        canvas: CGSize, codec: VideoCodec, layout: Layout, seconds: Double, sourceBytes: UInt64?
    ) -> Int {
        let pixels = Int(canvas.width * canvas.height)
        let full = switch layout {
        case .screen: max(2_000_000, pixels * 3)
        case .framed: max(4_000_000, pixels * 3)
        case .preview: max(800_000, pixels)
        }
        guard self != .original else { return full }

        // Keep the native grid for small type. The floor protects detail in sparse
        // recordings, where very few changes can make the source rate arbitrarily low.
        let scale = (Double(pixels) / 1_000_000).squareRoot()
        let floor = max(96_000, 180_000 * scale) * (codec == .h264 ? 4.0 / 3 : 1)
        let compactLimit = max(600_000, scale * (codec == .hevc ? 1_150_000 : 1_650_000))
        let ceiling = min(Double(full), compactLimit)
        guard let sourceBytes, sourceBytes > 0, seconds.isFinite, seconds > 0 else { return Int(ceiling) }

        // The recording's rate is the same for every edit of it. Use the same
        // target whether the viewer keeps, shortens or restores a pause.
        let share = codec == .hevc ? 0.60 : 0.80
        let target = Double(sourceBytes) * 8 * share / seconds
        return Int(min(ceiling, max(floor, target)))
    }

    /// Repeated references to a media file count once, regardless of panel or time.
    package static func sourceBytes(_ files: [URL]) -> UInt64? {
        guard !files.isEmpty else { return nil }
        var total: UInt64 = 0
        for file in Set(files.map(\.standardizedFileURL)) {
            do {
                guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else { return nil }
                let sum = total.addingReportingOverflow(UInt64(size))
                guard !sum.overflow else { return nil }
                total = sum.partialValue
            } catch {
                MediaLog.render.debug("Source media size unavailable for export error=\(error: error)")
                return nil
            }
        }
        return total
    }
}
