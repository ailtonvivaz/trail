#if canImport(AVFoundation)
import AVFoundation
import CoreVideo
import Testing

/// A recorded segment for the unframed exporter's tests.
enum PlainExportFixture {
    /// A white 160 × 320 H.264 screen that changed at `times`, `seconds` long.
    static func writeSegment(to url: URL, times: [Double], seconds: Double = 4) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 320,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 160, 320, kCVPixelFormatType_32BGRA, nil, &buffer)
        let picture = try #require(buffer)
        CVPixelBufferLockBaseAddress(picture, [])
        memset(CVPixelBufferGetBaseAddress(picture), 0xFF, CVPixelBufferGetBytesPerRow(picture) * 320)
        CVPixelBufferUnlockBaseAddress(picture, [])
        for time in times {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            #expect(adaptor.append(picture, withPresentationTime: CMTime(seconds: time, preferredTimescale: 600)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: seconds, preferredTimescale: 600))
        await writer.finishWriting()
        #expect(writer.status == .completed, "\(String(describing: writer.error))")
    }
}
#endif
