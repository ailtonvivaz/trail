import AVFoundation
import Testing
@testable import TrailMedia
import TrailVideoTiming

private let second: UInt64 = 1_000_000_000

@Suite("VideoTimeMap editing")
struct VideoTimeMapEditingTests {
    /// Still from 2 s to 6 s of a 10 s video: 2.5 s to 5.5 s is edited.
    private let skip = VideoTimeMap(duration: 10 * second, stillStretches: [(2 * second) ..< (6 * second)], handling: .skip)

    @Test("A removed instant lands at the join; others move back by what was removed")
    func outputTimes() {
        #expect(skip.outputNanoseconds(1 * second) == 1 * second)
        #expect(skip.outputNanoseconds(4 * second) == 2_500_000_000)
        #expect(skip.outputNanoseconds(8 * second) == 5 * second)
    }

    @Test("An output picture shows the source instant after the join")
    func sourceTimes() {
        #expect(skip.sourceNanoseconds(CMTime(value: 3, timescale: 1)) == 6 * second)
        #expect(skip.sourceNanoseconds(CMTime(value: 1, timescale: 1)) == 1 * second)
    }

    @Test("Captions move with the edit; one inside a removed stretch is dropped")
    func captions() {
        let mapped = skip.captions([
            VideoCaption(text: "before", start: 1, end: 2),
            VideoCaption(text: "inside", start: 3, end: 4),
            VideoCaption(text: "after", start: 7, end: 8, wholeEnd: 9),
        ])
        #expect(mapped == [
            VideoCaption(text: "before", start: 1, end: 2),
            VideoCaption(text: "after", start: 4, end: 5, wholeEnd: 6),
        ])
    }

    @Test("Removing a stretch from a composition shortens every track by it", .timeLimit(.minutes(1)))
    func composition() async throws {
        let movie = try await Self.movie(seconds: 10)
        defer { try? FileManager.default.removeItem(at: movie) }
        let asset = AVURLAsset(url: movie)
        let source = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let composition = AVMutableComposition()
        let track = try #require(composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
        try track.insertTimeRange(CMTimeRange(start: .zero, duration: VideoTimeMap.time(10 * second)), of: source, at: .zero)
        skip.apply(to: composition)
        #expect(composition.duration == VideoTimeMap.time(7 * second))
        withExtendedLifetime(asset) {}
    }

    /// Writes `seconds` of a small gray picture, one frame per second.
    private static func movie(seconds: Int) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("time-map-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
        let picture = try #require(buffer)
        for frame in 0..<seconds {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            #expect(adaptor.append(picture, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 1)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(seconds), timescale: 1))
        await writer.finishWriting()
        #expect(writer.status == .completed, "\(String(describing: writer.error))")
        return url
    }
}
