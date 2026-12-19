import AVFoundation
import CoreGraphics
import CoreVideo

/// Streams one panel into a movie. The device frame and the bare screen draw differently,
/// but receive the same pictures, clock, overlay changes and audio.
package enum VideoExportWriter {
    package struct Picture {
        package let panel: CVPixelBuffer
        package let segment: VideoSource.Segment
        /// The time of this screen update in the recording, even when held across a gap.
        package let recordedAt: UInt64
        /// The time of the overlay in the recording and its presentation in the export.
        package let sourceTime: UInt64
        package let presentationTime: CMTime
    }

    private typealias Failure = FramedVideoExporter.Failure

    /// Returns the number of visible updates, excluding the copy that sets the last sample's duration.
    package static func write(
        video: VideoSource, canvas: CGSize, codec: VideoCodec, layout: VideoBitRate.Layout,
        duration: UInt64, timing: VideoExportTiming, redraws: VideoRedrawSchedule, subtitles: [VideoCaption],
        to url: URL, progress: @Sendable (Double) -> Void,
        draw: (Picture, CVPixelBufferPool) throws -> CVPixelBuffer
    ) async throws -> UInt64 {
        guard duration > 0, let stop = Int64(exactly: duration), !video.segments.isEmpty else { throw Failure.noMedia }
        guard !FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileWriteFileExists) }
        let end = CMTime(value: stop, timescale: 1_000_000_000)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = try timing.bitRate.input(
            for: writer, canvas: canvas, codec: codec, layout: layout, seconds: timing.encodingSeconds(duration: duration),
            segments: video.segments.map { video.folder.appendingPathComponent($0.file) }
        )
        guard writer.canAdd(input) else { throw Failure.writer("input") }
        writer.add(input)
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: attributes.merging([
                kCVPixelBufferWidthKey as String: Int(canvas.width),
                kCVPixelBufferHeightKey as String: Int(canvas.height),
            ]) { _, new in new }
        )
        let tracks = try await VideoExportTracks.start(
            writer: writer, input: input, video: video, subtitles: subtitles,
            duration: duration, timing: timing
        )

        var schedule = redraws
        let indicators = VideoCaptionStrips(captions: timing.markers, canvas: canvas)
        var last = CMTime.invalid
        var frames: UInt64 = 0
        var held: (panel: CVPixelBuffer, segment: VideoSource.Segment, time: UInt64)?

        // Never let an annotation take the same encoder tick as a real picture.
        func tick(_ time: CMTime) -> CMTime {
            time.convertScale(VideoExportTiming.timescale, method: .roundHalfAwayFromZero)
        }

        func append(at time: CMTime, closing: Bool = false) async throws {
            try Task.checkCancellation()
            guard let held else { throw Failure.noMedia }
            try await tracks.waitForVideo()
            guard let pool = adaptor.pixelBufferPool else { throw Failure.writer("buffer pool") }
            let picture = Picture(
                panel: held.panel, segment: held.segment, recordedAt: held.time,
                sourceTime: timing.sourceTime(time), presentationTime: time
            )
            let buffer = try autoreleasepool { try draw(picture, pool) }
            indicators?.draw(at: time.seconds, on: buffer, inCorner: true)
            guard adaptor.append(buffer, withPresentationTime: tick(time)) else {
                throw writer.error ?? Failure.writer("video sample")
            }
            try tracks.wrotePicture(at: time)
            last = time
            if !closing {
                frames += 1
                if frames.isMultiple(of: 15) { progress(min(1, time.seconds / end.seconds)) }
            }
        }

        func fill(before next: CMTime) async throws {
            guard last.isValid else { return }
            var cursor = last
            while let change = schedule.next(after: cursor, before: next) {
                guard tick(change) < tick(next) else { break }
                if tick(change) > tick(last) { try await append(at: change) }
                cursor = change
            }
        }

        do {
            for segment in video.segments.sorted(by: { $0.startNanoseconds < $1.startNanoseconds }) {
                try Task.checkCancellation()
                let asset = AVURLAsset(url: video.folder.appendingPathComponent(segment.file))
                guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.noMedia }
                let reader = try AVAssetReader(asset: asset)
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: attributes)
                output.alwaysCopiesSampleData = false
                guard reader.canAdd(output) else { throw Failure.writer("reader") }
                reader.add(output)
                guard reader.startReading() else { throw reader.error ?? Failure.writer("read") }
                defer { reader.cancelReading() }
                while let sample = output.copyNextSampleBuffer() {
                    try Task.checkCancellation()
                    guard let panel = CMSampleBufferGetImageBuffer(sample) else { continue }
                    let original = CMSampleBufferGetPresentationTimeStamp(sample)
                    let pts = original.convertScale(1_000_000_000, method: .roundHalfAwayFromZero)
                    guard pts.isNumeric, pts.value >= 0 else { continue }
                    let at = UInt64(pts.value)
                    // A segment starts on the recording clock. Skip its leading placeholder,
                    // allowing a tick for the recorder's 600 Hz rounding. The first real
                    // picture covers the opening and a gap holds the preceding panel.
                    if at + 1_666_667 < segment.startNanoseconds { continue }
                    guard let time = timing.presentationTime(held == nil ? .zero : original),
                          tick(time) < tick(end), !last.isValid || tick(time) > tick(last) else { continue }
                    try await fill(before: time)
                    held = (panel, segment, max(at, segment.startNanoseconds))
                    try await append(at: time)
                }
                guard reader.status == .completed else { throw reader.error ?? Failure.writer("video segment") }
            }
            guard held != nil else { throw Failure.noMedia }
            // A long still at the end needs a final sample to hold the image to the stop time.
            let closing = end - CMTime(value: 1, timescale: 1_000)
            if tick(closing) > tick(last) {
                try await fill(before: closing)
                try await append(at: closing, closing: true)
            }
            try await tracks.finish(at: end)
        } catch {
            tracks.cancel()
            throw error
        }
        progress(1)
        return frames
    }
}
