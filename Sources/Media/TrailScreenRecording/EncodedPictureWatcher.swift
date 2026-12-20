#if canImport(AVFoundation)
import CoreMedia
import CoreVideo
import Foundation
import Synchronization
import TrailRuntime
import VideoToolbox

/// Tells `ScreenVideoStillness` when the picture of an encoded stream changes: decodes each access
/// unit on the hardware decoder, small (`VideoPictureComparison.comparisonSize`), and compares it
/// with the last picture that changed, so slow motion adds up instead of hiding frame by frame.
///
/// Only for comparing: what is written to the file stays the stream's own bytes. A unit that cannot
/// be decoded, or a decoder that cannot start, counts as a change: nothing unseen is ever cut.
package final class EncodedPictureWatcher: Sendable {
    /// Safety invariant: the decoder is used from the owning track only (one caller at a time);
    /// VideoToolbox serializes its output callbacks.
    private struct Decoder: @unchecked Sendable {
        let session: VTDecompressionSession
    }

    /// Safety invariant: a decoded buffer is never written again once it leaves the decoder.
    private struct Picture: @unchecked Sendable {
        let buffer: CVPixelBuffer
    }

    private let stillness: ScreenVideoStillness
    private let decoder: Decoder?
    private let anchor = Mutex<Picture?>(nil)
    private let closed = Mutex(false)

    package init(formatDescription: CMVideoFormatDescription, stillness: ScreenVideoStillness) {
        self.stillness = stillness
        let coded = CMVideoFormatDescriptionGetDimensions(formatDescription)
        let size = VideoPictureComparison.comparisonSize(width: Int(coded.width), height: Int(coded.height))
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey: size.width,
            kCVPixelBufferHeightKey: size.height,
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        if status == noErr, let session {
            VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            decoder = Decoder(session: session)
        } else {
            decoder = nil
            MediaLog.recording.debug(
                "Picture watcher has no decoder; every picture counts as a change; osStatus=\(status, privacy: .public)"
            )
        }
    }

    /// Decodes `sample` (one access unit at `nanoseconds` on the video's clock) and compares it.
    package func watch(_ sample: CMSampleBuffer, at nanoseconds: UInt64) {
        guard let decoder else {
            stillness.pictureChanged(at: nanoseconds)
            return
        }
        var flags = VTDecodeInfoFlags()
        let status = VTDecompressionSessionDecodeFrame(
            decoder.session,
            sampleBuffer: sample,
            flags: [._EnableAsynchronousDecompression],
            infoFlagsOut: &flags
        ) { [weak self] status, _, image, _, _ in
            self?.decoded(status: status, image: image, at: nanoseconds)
        }
        if status != noErr {
            stillness.pictureChanged(at: nanoseconds)
            MediaLog.recording.debug("Picture watcher could not decode a unit; osStatus=\(status, privacy: .public)")
        }
    }

    /// Waits for the pictures in the decoder and closes it. Later calls do nothing.
    package func finish() {
        guard let decoder, closed.withLock({ closed in defer { closed = true }; return !closed }) else { return }
        VTDecompressionSessionWaitForAsynchronousFrames(decoder.session)
        VTDecompressionSessionInvalidate(decoder.session)
        anchor.withLock { $0 = nil }
    }

    /// A track dropped without `finish` (its recording failed first) still gives the hardware decoder back.
    deinit {
        guard let decoder, !closed.withLock({ $0 }) else { return }
        VTDecompressionSessionInvalidate(decoder.session)
    }

    private func decoded(status: OSStatus, image: CVImageBuffer?, at nanoseconds: UInt64) {
        guard status == noErr, let image else {
            // A unit that depends on a picture the decoder did not have yet (the stream started
            // after it) decodes to nothing; it still may have changed the screen.
            stillness.pictureChanged(at: nanoseconds)
            return
        }
        let changed = anchor.withLock { anchor -> Bool in
            if let previous = anchor, VideoPictureComparison.same(previous.buffer, image) { return false }
            anchor = Picture(buffer: image)
            return true
        }
        if changed { stillness.pictureChanged(at: nanoseconds) }
    }
}
#endif
