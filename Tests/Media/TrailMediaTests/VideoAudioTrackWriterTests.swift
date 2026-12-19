import AVFoundation
import CoreVideo
import Foundation
import Testing
@testable import TrailMedia

@Suite("Audio in video exports")
struct VideoAudioTrackWriterTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let caption = VideoCaption(text: "Orders", start: 0.5, end: 7.5)

    @Test("A cancelled movie writer ends the audio drain with an error", .timeLimit(.minutes(1)))
    func cancelledWriter() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sound = try writeTone(seconds: 1)
        let output = folder.appendingPathComponent("cancel.mp4")
        // A reader holds its thread: run where exports run.
        try await VideoExportQueue.run {
            let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
            writer.add(AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
            ]))
            let audio = try #require(await VideoAudioTrackWriter.attach(
                file: sound, startNanoseconds: 0, endNanoseconds: 8_000_000_000, to: writer
            ))
            let subtitles = try #require(VideoCaptionTrackWriter.attach([caption], duration: 8, to: writer))
            try #require(writer.startWriting())
            writer.startSession(atSourceTime: .zero)
            writer.cancelWriting()
            try #require(writer.status == .cancelled)

            do {
                try await audio.drain(alongside: subtitles)
                Issue.record("The audio drain succeeded after cancellation")
            } catch {
                #expect(writer.status == .cancelled)
            }
            #expect(audio.isFinished)
        }
    }

    @Test("A sparse panel finishes with a seven-second caption and delayed sound", .timeLimit(.minutes(1)))
    func sparseFramedMovie() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sound = try writeTone(seconds: 6)
        try await writePanel()
        let source = VideoSource(
            folder: folder,
            segments: [.init(file: "panel.mp4", panel: "panel-0", startMilliseconds: 0, width: 64, height: 64)],
            timelineFile: "timeline.jsonl", durationMilliseconds: 8_000, foldModel: nil,
            audio: .init(file: sound.lastPathComponent, startMilliseconds: 1_000), captions: [caption]
        )
        try Data().write(to: source.timelineURL)
        let shell = DeviceShell(
            frameSize: CGSize(width: 80, height: 80), displayRect: CGRect(x: 8, y: 8, width: 64, height: 64),
            cornerRadii: [], quarterTurns: 0, layers: []
        )
        let art = try #require(DeviceShellArt.render(shell: shell, displayPixels: shell.displayRect.size))
        let output = folder.appendingPathComponent("movie.mp4")
        try await FramedVideoExporter.export(
            video: source, art: art, style: .init(), codec: .h264, to: output
        ) { _ in }

        try await VideoExportQueue.run {
            let asset = AVURLAsset(url: output)
            let tracks = try await asset.load(.tracks)
            #expect(tracks.count == 3)
            let video = try #require(tracks.first { $0.mediaType == .video })
            let audio = try #require(tracks.first { $0.mediaType == .audio })
            let subtitle = try #require(tracks.first { $0.mediaType == .subtitle })
            let duration = try await asset.load(.duration)
            #expect(duration == CMTime(value: 8, timescale: 1))

            // Frame reordering makes the writer add an edit list. Undecoded samples carry media
            // time; decoded pictures come in presentation time.
            var frames: [CMTime] = []
            let decoded: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            try Self.read(asset, video, settings: decoded) { frames.append(CMSampleBufferGetPresentationTimeStamp($0)) }
            let expected = [0, 1, 4, 60, 62].map { CMTime(value: Int64($0), timescale: 8) }
            #expect(frames.filter { $0 < CMTime(value: 7999, timescale: 1000) }.sorted() == expected)

            var cues: [CMTimeRange] = []
            try Self.read(asset, subtitle) { sample in
                // A tx3g sample with only the two-byte length clears the caption.
                guard CMSampleBufferGetTotalSampleSize(sample) > 2 else { return }
                cues.append(CMTimeRange(
                    start: CMSampleBufferGetPresentationTimeStamp(sample), duration: CMSampleBufferGetDuration(sample)
                ))
            }
            #expect(cues == [CMTimeRange(start: CMTime(value: 1, timescale: 2), duration: CMTime(value: 7, timescale: 1))])
            try Self.checkTone(asset, audio)
        }

        // A movie brought back as a panel can include its own sound, even
        // when the package does not have a separate audio file.
        let embedded = VideoSource(
            folder: folder,
            segments: [.init(file: "movie.mp4", panel: "panel-0", startMilliseconds: 0, width: 80, height: 80)],
            timelineFile: "timeline.jsonl", durationMilliseconds: 8_000, foldModel: nil
        )
        let requested = VideoExportTiming.preview(
            duration: 8_000_000_000, sections: [2_000_000_000..<6_000_000_000], accelerated: false
        )
        let preview = try await VideoComposition.make(video: embedded, renderer: nil, timing: requested)
        #expect(preview.timing.edits.isEmpty)
        #expect(try await preview.asset.loadTracks(withMediaType: .audio).count == 1)
        let copy = folder.appendingPathComponent("copy.mp4")
        try await FramedVideoExporter.export(
            video: embedded, art: art, style: .init(), codec: .h264,
            timing: VideoExportTiming(bitRate: .compact), to: copy
        ) { _ in }
        try await VideoExportQueue.run {
            let asset = AVURLAsset(url: copy)
            let audio = try #require(try await asset.loadTracks(withMediaType: .audio).first)
            try Self.checkTone(asset, audio)
        }
    }

    /// Track ranges include padding and silence. Check the actual tone on the movie clock.
    private static func checkTone(_ asset: AVAsset, _ track: AVAssetTrack) throws {
        var first: Double?
        var last: Double?
        try read(asset, track, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ]) { sample in
            let block = try #require(CMSampleBufferGetDataBuffer(sample))
            let length = CMBlockBufferGetDataLength(block)
            guard length > 0 else { return }
            try #require(length.isMultiple(of: 4))
            var pcm = [Int16](repeating: 0, count: length / 2)
            let status = pcm.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: bytes.baseAddress!)
            }
            try #require(status == kCMBlockBufferNoErr)
            let start = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            // 48 kHz interleaved stereo.
            if let index = pcm.firstIndex(where: { abs(Int($0)) > 1_000 }), first == nil {
                first = start + Double(index / 2) / 48_000
            }
            if let index = pcm.lastIndex(where: { abs(Int($0)) > 1_000 }) {
                last = start + Double(index / 2) / 48_000
            }
        }
        let onset = try #require(first)
        let release = try #require(last)
        let packet = 1024.0 / 48_000
        #expect(abs(onset - 1) < packet)
        #expect(abs(release - 7) < packet)
    }

    private static func read(
        _ asset: AVAsset, _ track: AVAssetTrack, settings: [String: Any]? = nil,
        consume: (CMSampleBuffer) throws -> Void
    ) throws {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        try #require(reader.startReading())
        defer { reader.cancelReading() }
        while let sample = output.copyNextSampleBuffer() { try consume(sample) }
        #expect(reader.status == .completed)
    }

    private func writeTone(seconds: Int) throws -> URL {
        let url = folder.appendingPathComponent("tone.caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.floatChannelData)[0]
        for index in 0..<48_000 { samples[index] = 0.5 * sin(2 * Float.pi * Float(index % 48) / 48) }
        for _ in 0..<seconds { try file.write(from: buffer) }
        return url
    }

    /// Neither caption boundary coincides with a panel update.
    private func writePanel() async throws {
        let writer = try AVAssetWriter(outputURL: folder.appendingPathComponent("panel.mp4"), fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
            AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
        let picture = try #require(buffer)
        do {
            try #require(CVPixelBufferLockBaseAddress(picture, []) == kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(picture, []) }
            let base = try #require(CVPixelBufferGetBaseAddress(picture))
            memset(base, 255, CVPixelBufferGetBytesPerRow(picture) * 64)
        }
        for tick: Int64 in [0, 1, 62] {
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation()
                try #require(writer.status == .writing)
                await Task.yield()
            }
            try #require(adaptor.append(picture, withPresentationTime: CMTime(value: tick, timescale: 8)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 8, timescale: 1))
        await writer.finishWriting()
        try #require(writer.status == .completed)
    }
}
