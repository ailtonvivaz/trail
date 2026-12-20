#if canImport(AVFoundation)
@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import TrailRuntime
import TrailVideoTiming

/// Finds the still stretches of a video from its files, for one recorded without them (an older
/// recording, one brought from elsewhere): decodes the pictures small and compares each with the
/// last one that changed on its panel, measures the sound, and decides with the same rule as a
/// recording (`ScreenVideoStillness`).
///
/// AVFoundation's readers hold the calling thread: run it on the export queue, never on a
/// cooperative thread that others wait on.
package enum VideoFileStillness {
    package struct Segment: Sendable {
        package let url: URL
        package let panel: String
        /// Where the segment's first real picture lands on the video's clock; the file opens on a
        /// placeholder before it.
        package let startNanoseconds: UInt64

        package init(url: URL, panel: String, startNanoseconds: UInt64) {
            self.url = url
            self.panel = panel
            self.startNanoseconds = startNanoseconds
        }
    }

    /// The writer rounds a picture's time to 1/600 s: a picture this close before a segment's start
    /// is its first real one.
    private static let rounding: UInt64 = 1_666_667

    /// - Parameters:
    ///   - sound: The sound file and where its first sample lands on the video's clock; nil without sound.
    ///   - report: The video's sound as recorded: its losses count as sound.
    package static func stretches(
        segments: [Segment],
        sound: (url: URL, startNanoseconds: UInt64)?,
        report: ScreenVideoSound,
        durationNanoseconds: UInt64
    ) async throws -> [ScreenVideoStretch] {
        let stillness = ScreenVideoStillness()
        var anchors: [String: CVPixelBuffer] = [:]
        for segment in segments.sorted(by: { $0.startNanoseconds < $1.startNanoseconds }) {
            try Task.checkCancellation()
            try await readPictures(segment, into: stillness, anchor: &anchors[segment.panel])
        }
        if let sound {
            try await readSound(sound.url, startNanoseconds: sound.startNanoseconds, into: stillness)
        }
        return stillness.stretches(durationNanoseconds: durationNanoseconds, sound: report)
    }

    private static func readPictures(
        _ segment: Segment, into stillness: ScreenVideoStillness, anchor: inout CVPixelBuffer?
    ) async throws {
        let asset = AVURLAsset(url: segment.url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw TrailError(code: .invalidArgument, message: "A video segment has no pictures.")
        }
        let natural = try await track.load(.naturalSize)
        let size = VideoPictureComparison.comparisonSize(
            width: Int(natural.width.rounded()), height: Int(natural.height.rounded())
        )
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: size.width,
            kCVPixelBufferHeightKey as String: size.height,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw TrailError(code: .internal, message: "A video segment cannot be read.")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? TrailError(code: .internal, message: "A video segment cannot be read.")
        }
        defer { reader.cancelReading() }
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                .convertScale(1_000_000_000, method: .roundHalfAwayFromZero)
            guard pts.isNumeric, pts.value >= 0 else { continue }
            let at = UInt64(pts.value)
            if at + rounding < segment.startNanoseconds { continue }
            let time = max(at, segment.startNanoseconds)
            guard let picture = CMSampleBufferGetImageBuffer(sample) else {
                stillness.pictureChanged(at: time)
                continue
            }
            if let previous = anchor, VideoPictureComparison.same(previous, picture) { continue }
            anchor = picture
            stillness.pictureChanged(at: time)
        }
        guard reader.status == .completed else {
            throw reader.error ?? TrailError(code: .internal, message: "A video segment could not be read to its end.")
        }
    }

    private static func readSound(_ url: URL, startNanoseconds: UInt64, into stillness: ScreenVideoStillness) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        guard reader.canAdd(output) else {
            throw TrailError(code: .internal, message: "A video's sound cannot be read.")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? TrailError(code: .internal, message: "A video's sound cannot be read.")
        }
        defer { reader.cancelReading() }
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let format = CMSampleBufferGetFormatDescription(sample),
                  let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  let block = CMSampleBufferGetDataBuffer(sample)
            else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                .convertScale(1_000_000_000, method: .roundHalfAwayFromZero)
            guard pts.isNumeric, pts.value >= 0 else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var samples = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
            let status = samples.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(
                    block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!
                )
            }
            let start = startNanoseconds.saturatingAdd(UInt64(pts.value))
            let channels = Int(description.mChannelsPerFrame)
            let frames = channels > 0 ? samples.count / channels : 0
            guard status == kCMBlockBufferNoErr else {
                // Sound that could not be read is sound nobody can prove silent.
                stillness.soundUnknown(
                    start ..< start.saturatingAdd(
                        UInt64(frames) * 1_000_000_000 / UInt64(max(1, Int(description.mSampleRate)))
                    )
                )
                continue
            }
            samples.withUnsafeBufferPointer {
                stillness.measureSound(
                    $0, channels: channels, sampleRate: Int(description.mSampleRate), startNanoseconds: start
                )
            }
        }
        guard reader.status == .completed else {
            throw reader.error ?? TrailError(code: .internal, message: "A video's sound could not be read to its end.")
        }
    }
}
#endif
