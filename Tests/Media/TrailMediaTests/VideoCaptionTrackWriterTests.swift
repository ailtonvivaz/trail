import AVFoundation
import CoreVideo
import Foundation
import Testing
@testable import TrailMedia

/// The captions track written beside a video by the same writer, as the exporters drive it: after
/// each picture, and while the picture waits for the writer.
@Suite("Video caption track writer")
struct VideoCaptionTrackWriterTests {
    @Test(
        "a video whose captions span seconds finishes with its subtitle track",
        .timeLimit(.minutes(1))
    )
    func longCaptionsDoNotHoldThePicture() async throws {
        // One long phrase, a gap, and a phrase that lasts to the end: samples of several seconds each.
        let captions = [
            VideoCaption(text: "Para ir à tela de Início: deslize um dedo para cima", start: 0.1, end: 3.6),
            VideoCaption(text: "OK, Botão", start: 4.2, end: 8),
        ]
        let file = try await Self.export(seconds: 8, captions: captions)
        let tracks = try await AVURLAsset(url: file).load(.tracks)
        #expect(tracks.map(\.mediaType).sorted { $0.rawValue < $1.rawValue } == [.subtitle, .video])
    }

    @Test("draining after the writer was cancelled ends with an error instead of waiting", .timeLimit(.minutes(1)))
    func drainAfterCancelledWriter() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("captions-\(UUID().uuidString).mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
        ])
        writer.add(input)
        let subtitles = try #require(VideoCaptionTrackWriter.attach(
            [VideoCaption(text: "OK", start: 0, end: 1)], duration: 2, to: writer
        ))
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        writer.cancelWriting()
        await #expect(throws: (any Error).self) { try await subtitles.drain() }
        #expect(subtitles.isFinished)
    }

    /// Writes `seconds` of a small gray picture at 10 frames per second with the exporters' pattern.
    private static func export(seconds: Int, captions: [VideoCaption]) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("captions-\(UUID().uuidString).mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        let subtitles = try #require(VideoCaptionTrackWriter.attach(captions, duration: Double(seconds), to: writer))
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
        let picture = try #require(buffer)
        for frame in 0..<(seconds * 10) {
            let time = CMTime(value: CMTimeValue(frame), timescale: 10)
            while !input.isReadyForMoreMediaData {
                subtitles.pump()
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(adaptor.append(picture, withPresentationTime: time))
            subtitles.pump()
        }
        input.markAsFinished()
        try await subtitles.drain()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(seconds), timescale: 1))
        await writer.finishWriting()
        #expect(writer.status == .completed, "\(String(describing: writer.error))")
        return url
    }
}
