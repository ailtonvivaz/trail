import AVFoundation
import CoreVideo
import Foundation
import Testing
@testable import TrailMedia

@Suite("Framed video export")
struct FramedVideoExporterTests {
    @Test(
        "A one-frame alert between 30 Hz ticks survives both default and compact export",
        .timeLimit(.minutes(1)),
        arguments: [VideoExportTiming(), VideoExportTiming(bitRate: .compact)]
    )
    func briefAlert(timing: VideoExportTiming) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = VideoSource(
            folder: folder,
            segments: [.init(file: "panel.mp4", panel: "panel-0", startMilliseconds: 0, width: 64, height: 64)],
            timelineFile: "timeline.jsonl", durationMilliseconds: 500, foldModel: nil
        )
        try Data().write(to: video.timelineURL)
        try await Self.writePanel(to: folder.appendingPathComponent("panel.mp4"))
        let shell = DeviceShell(
            frameSize: CGSize(width: 80, height: 80), displayRect: CGRect(x: 8, y: 8, width: 64, height: 64),
            cornerRadii: [], quarterTurns: 0, layers: []
        )
        let art = try #require(DeviceShellArt.render(shell: shell, displayPixels: shell.displayRect.size))
        let output = folder.appendingPathComponent("framed.mp4")
        try await FramedVideoExporter.export(
            video: video, art: art, style: .init(), codec: .h264, timing: timing, to: output
        ) { _ in }

        try await VideoExportQueue.run {
            let asset = AVURLAsset(url: output)
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            let reader = try AVAssetReader(asset: asset)
            let pictures = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            ])
            reader.add(pictures)
            try #require(reader.startReading())
            defer { reader.cancelReading() }
            var alertTimes: [CMTime] = []
            var clearedAt: CMTime?
            while let sample = pictures.copyNextSampleBuffer() {
                let time = CMSampleBufferGetPresentationTimeStamp(sample)
                let picture = try #require(CMSampleBufferGetImageBuffer(sample))
                let green = try Self.centerGreen(picture)
                if green < 50 { alertTimes.append(time) }
                if !alertTimes.isEmpty, clearedAt == nil, green > 200 { clearedAt = time }
            }
            #expect(reader.status == .completed)
            #expect(alertTimes == [CMTime(value: 7, timescale: 60)])
            #expect(clearedAt == CMTime(value: 8, timescale: 60))
        }
    }

    /// The panel is white except for a black alert from 7/60 to 8/60 seconds.
    private static func writePanel(to file: URL) async throws {
        let writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
            AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let white = try picture(color: 0xFFFFFFFF)
        let black = try picture(color: 0xFF000000)
        for tick: Int64 in [0, 7, 8, 24] {
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation()
                try #require(writer.status == .writing)
                await Task.yield()
            }
            let time = CMTime(value: tick, timescale: 60)
            try #require(adaptor.append(tick == 7 ? black : white, withPresentationTime: time))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 2))
        await writer.finishWriting()
        try #require(writer.status == .completed)
    }

    private static func picture(color: UInt32) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
        let picture = try #require(buffer)
        try #require(CVPixelBufferLockBaseAddress(picture, []) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(picture, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(picture))
        base.initializeMemory(as: UInt32.self, repeating: color, count: CVPixelBufferGetBytesPerRow(picture) * 64 / 4)
        return picture
    }

    private static func centerGreen(_ picture: CVPixelBuffer) throws -> UInt8 {
        try #require(CVPixelBufferLockBaseAddress(picture, .readOnly) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        let bytes = try #require(CVPixelBufferGetBaseAddress(picture)).assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetHeight(picture) / 2 * CVPixelBufferGetBytesPerRow(picture)
        return bytes[row + CVPixelBufferGetWidth(picture) / 2 * 4 + 1]
    }
}
