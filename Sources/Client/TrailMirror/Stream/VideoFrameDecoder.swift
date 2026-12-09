@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public enum VideoFrameDecoderError: Error, Equatable, Sendable {
    case session(OSStatus)
    case decode(OSStatus)
    case noImage
    case formatDescription(OSStatus)
    case sampleBuffer(OSStatus)
}

/// Decodes the compressed stream once, on the pipeline, when a consumer needs the pixels
/// themselves (the 3D fold mirror maps them onto a model). The decoded image goes to the
/// display layer too, so the 2D and 3D mirrors share one decode.
public final class VideoFrameDecoder {
    public init() {}

    private var session: VTDecompressionSession?
    private var sessionFormat: CMVideoFormatDescription?

    public func reset() {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        sessionFormat = nil
    }

    deinit {
        reset()
    }

    /// Decodes one compressed sample synchronously and wraps the image in a display-ready
    /// sample buffer carrying the same presentation time.
    public func decode(_ compressed: VideoSampleBufferBox) throws -> VideoSampleBufferBox {
        let sample = compressed.sampleBuffer
        guard let format = CMSampleBufferGetFormatDescription(sample) else {
            throw VideoFrameDecoderError.noImage
        }
        let session = try session(for: format)

        // Without asynchronous decompression the handler runs before the call returns.
        let output = DecodedOutput()
        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sample,
            flags: [],
            infoFlagsOut: nil
        ) { status, _, imageBuffer, _, _ in
            output.status = status
            output.image = imageBuffer
        }
        guard status == noErr else { throw VideoFrameDecoderError.decode(status) }
        guard output.status == noErr else { throw VideoFrameDecoderError.decode(output.status) }
        guard let decoded = output.image else { throw VideoFrameDecoderError.noImage }

        var imageFormat: CMVideoFormatDescription?
        let formatStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: decoded,
            formatDescriptionOut: &imageFormat
        )
        guard formatStatus == noErr, let imageFormat else {
            throw VideoFrameDecoderError.formatDescription(formatStatus)
        }
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sample),
            decodeTimeStamp: .invalid
        )
        var display: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: decoded,
            formatDescription: imageFormat,
            sampleTiming: &timing,
            sampleBufferOut: &display
        )
        guard sampleStatus == noErr, let display else {
            throw VideoFrameDecoderError.sampleBuffer(sampleStatus)
        }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            display,
            createIfNecessary: true
        ) as? [NSMutableDictionary], let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        return VideoSampleBufferBox(display, pixelBuffer: decoded)
    }

    private func session(for format: CMVideoFormatDescription) throws -> VTDecompressionSession {
        if let session, let sessionFormat, CMFormatDescriptionEqual(sessionFormat, otherFormatDescription: format) {
            return session
        }
        reset()
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: format,
            decoderSpecification: [
                kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true,
            ] as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &created
        )
        guard status == noErr, let created else { throw VideoFrameDecoderError.session(status) }
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = created
        sessionFormat = format
        return created
    }
}

/// The synchronous decode handler's result; written once before `VTDecompressionSessionDecodeFrame`
/// returns and read after it, on the same caller.
private final class DecodedOutput: @unchecked Sendable {
    var status: OSStatus = noErr
    var image: CVImageBuffer?
}
