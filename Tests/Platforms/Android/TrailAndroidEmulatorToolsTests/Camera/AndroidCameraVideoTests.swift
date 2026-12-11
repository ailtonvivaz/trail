// Video sources are a Mac feature (AVFoundation).
#if canImport(AVFoundation)
import AVFoundation
import CoreGraphics
import Foundation
import Testing
import TrailRuntime
import TrailTools

@testable import TrailAndroidEmulatorTools

@Suite("Android Camera video composition")
struct AndroidCameraVideoTests {
    @Test("Contain fits a wide video inside the safe area, cover fills it, nothing spills outside")
    func placementFollowsTheImageRule() {
        let canvas = AndroidCameraCanvas.emulatorDefault
        let wide = CGSize(width: 1920, height: 1080)

        let contain = AndroidCameraVideoPlacement(
            naturalSize: wide, preferredTransform: .identity, canvas: canvas, fit: .contain
        )
        #expect(contain.drawnRect.width.rounded() == 360)
        #expect(contain.drawnRect.height.rounded() == 203)
        #expect(contain.drawnRect.midY.rounded() == 240)
        #expect(contain.sourceCrop == CGRect(origin: .zero, size: wide))

        let cover = AndroidCameraVideoPlacement(
            naturalSize: wide, preferredTransform: .identity, canvas: canvas, fit: .cover
        )
        #expect(cover.drawnRect.height.rounded() == 480)
        #expect(cover.drawnRect.midX.rounded() == 180)
        // Only the middle 3:4 slice of the 16:9 frame reaches the safe area.
        #expect(abs(cover.sourceCrop.width - 1080 * 0.75) <= 2)
        #expect(abs(cover.sourceCrop.midX - 960) <= 1)
    }

    @Test("A portrait recording (rotated track) is placed upright")
    func placementAppliesTheTrackRotation() {
        // An iPhone portrait clip: landscape pixels with a 90° preferred transform.
        let rotate = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0)
        let placement = AndroidCameraVideoPlacement(
            naturalSize: CGSize(width: 1920, height: 1080),
            preferredTransform: rotate,
            canvas: .emulatorDefault,
            fit: .contain,
        )
        #expect(placement.drawnRect.width.rounded() == 270)
        #expect(placement.drawnRect.height.rounded() == 480)
        #expect(placement.drawnRect.minX >= 0)
    }

    @Test("Composing writes a canvas-sized H.264 video with the fit baked in", arguments: [CameraSourceFit.contain, .cover])
    func composesIntoTheCanvas(fit: CameraSourceFit) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-android-camera-video-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                Issue.record("Test directory cleanup failed: \(error)")
            }
        }
        let source = directory.appendingPathComponent("wide.mov")
        try await writeSolidVideo(to: source, size: CGSize(width: 320, height: 180), red: 255)
        let output = directory.appendingPathComponent("out.mp4")
        let composer = AndroidCameraVideoComposer()
        // A small canvas keeps the poster decode (swift-png, Debug) cheap; 128×96 is a whole number of
        // H.264 macroblocks with a 72×96 safe area, the same 3:4 shape as the Emulator's.
        let canvas = AndroidCameraCanvas(width: 128, height: 96, background: .white)

        try await composer.compose(source: source, to: output, canvas: canvas, fit: fit)

        let asset = AVURLAsset(url: output)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let size = try await track.load(.naturalSize)
        #expect(size == CGSize(width: 128, height: 96))
        #expect(try await asset.loadTracks(withMediaType: .audio).isEmpty)
        let codec = try await track.load(.formatDescriptions).first.map(CMFormatDescriptionGetMediaSubType)
        #expect(codec == kCMVideoCodecType_H264)

        let poster = try await composer.posterPNG(of: output, canvas: canvas)
        let pixels = try AndroidCameraPNG.decodePixels(poster)
        func pixel(_ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
            let value = pixels.pixels[y * pixels.width + x]
            return (value.r, value.g, value.b)
        }
        // Middle of the safe area: the red picture either way.
        #expect(pixel(36, 48).r > 200 && pixel(36, 48).g < 60)
        // Top of the safe area: white letterbox for contain, picture for cover.
        let top = pixel(36, 10)
        if fit == .contain {
            #expect(top.r > 200 && top.g > 200 && top.b > 200)
        } else {
            #expect(top.r > 200 && top.g < 60)
        }
        // Outside the safe area stays background: nothing spills into what the app never shows.
        let outside = pixel(120, 48)
        #expect(outside.r > 200 && outside.g > 200 && outside.b > 200)
    }

    @Test("A file that is not a video is a typed invalid argument")
    func rejectsNonVideo() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-android-camera-video-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                Issue.record("Test directory cleanup failed: \(error)")
            }
        }
        let source = directory.appendingPathComponent("not-a-video.mp4")
        try Data("plain text".utf8).write(to: source)

        do {
            try await AndroidCameraVideoComposer().compose(
                source: source,
                to: directory.appendingPathComponent("out.mp4"),
                canvas: .emulatorDefault,
                fit: .contain
            )
            Issue.record("A text file must not compose")
        } catch let error as TrailError {
            #expect(error.code == .invalidArgument)
        }
    }

    /// A short solid-color clip, written with AVAssetWriter.
    private func writeSolidVideo(to url: URL, size: CGSize, red: UInt8) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height),
        ])
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0 ..< 10 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixelBuffer = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            let base = try #require(CVPixelBufferGetBaseAddress(pixelBuffer)).assumingMemoryBound(to: UInt8.self)
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            for y in 0 ..< Int(size.height) {
                for x in 0 ..< Int(size.width) {
                    let offset = y * bytesPerRow + x * 4
                    base[offset] = 0
                    base[offset + 1] = 0
                    base[offset + 2] = red
                    base[offset + 3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            #expect(adaptor.append(pixelBuffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
    }
}
#endif
