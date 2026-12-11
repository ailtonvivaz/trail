#if os(Linux)
    import Foundation
    import Testing
    import TrailRuntime
    @testable import TrailH264Encoding

    /// Runs only where FFmpeg's libavcodec 60 is installed (it is loaded at run time).
    @Suite(
        "libavcodec H.264 session",
        .enabled(if: (try? FFmpegLibrary.shared.get()) != nil, "libavcodec.so.60 is not installed")
    )
    struct H264LibavcodecEncodingTests {
        @Test("The first frame is an IDR with avcC, the next a P frame, and a forced keyframe an IDR")
        func encodesKeyframesOnRequest() async throws {
            let width = 320
            let height = 240
            let session = try LibavcodecH264CompressionSessionFactory().makeSession(
                width: width,
                height: height,
                configuration: H264EncoderConfiguration(targetFrameRate: 30, averageBitRate: 1_000_000),
                mediaQueue: DispatchQueue(label: "test.h264"),
                metricsRecorder: ScreenStreamProducerMetricsRecorder(),
                clock: ContinuousRuntimeClock()
            )
            defer { session.invalidate() }

            var outputs: [H264CompressionOutput] = []
            for index in 0 ..< 3 {
                let frame = try #require(Self.frame(width: width, height: height, shade: UInt8(40 * index)))
                let outcome = try await Self.encode(session, frame, index: index, forceKeyframe: index == 2)
                guard case let .encoded(output) = outcome else {
                    Issue.record("frame \(index) was dropped")
                    return
                }
                outputs.append(output)
            }

            #expect(outputs[0].isKeyframe)
            let record = try #require(outputs[0].decoderConfiguration)
            #expect(record.first == 1)
            #expect(record.dropFirst().first == 77) // Main profile
            #expect(!outputs[1].isKeyframe)
            #expect(outputs[1].decoderConfiguration == nil)
            #expect(outputs[2].isKeyframe)
            #expect(outputs[2].decoderConfiguration != nil)
            for output in outputs {
                #expect(H264AVCCAccessUnit.containsIDR(output.payload, nalUnitHeaderLength: 4) == output.isKeyframe)
            }
        }

        @Test("A frame of another size is refused")
        func refusesOtherSize() async throws {
            let session = try LibavcodecH264CompressionSessionFactory().makeSession(
                width: 320,
                height: 240,
                configuration: H264EncoderConfiguration(targetFrameRate: 30, averageBitRate: 1_000_000),
                mediaQueue: DispatchQueue(label: "test.h264.size"),
                metricsRecorder: ScreenStreamProducerMetricsRecorder(),
                clock: ContinuousRuntimeClock()
            )
            defer { session.invalidate() }
            let frame = try #require(Self.frame(width: 160, height: 120, shade: 0))
            await #expect(throws: TrailError.self) {
                _ = try await Self.encode(session, frame, index: 0, forceKeyframe: false)
            }
        }

        private static func frame(width: Int, height: Int, shade: UInt8) -> H264EncoderFrame? {
            var pixels = Data(count: width * height * 3)
            pixels.withUnsafeMutableBytes { bytes in
                for y in 0 ..< height {
                    for x in 0 ..< width {
                        let offset = (y * width + x) * 3
                        bytes[offset] = UInt8(truncatingIfNeeded: x) &+ shade
                        bytes[offset + 1] = UInt8(truncatingIfNeeded: y)
                        bytes[offset + 2] = shade
                    }
                }
            }
            return H264EncoderFrame(format: .rgb24, width: width, height: height, bytesPerRow: width * 3, pixels: pixels)
        }

        private static func encode(
            _ session: any H264CompressionSession,
            _ frame: H264EncoderFrame,
            index: Int,
            forceKeyframe: Bool
        ) async throws -> H264CompressionOutcome {
            try await withCheckedThrowingContinuation { continuation in
                session.encode(
                    pixelBuffer: frame,
                    presentationTime: H264PresentationTime(value: Int64(index), timescale: 30),
                    epochRawValue: 1,
                    forceKeyframe: forceKeyframe
                ) { result in
                    continuation.resume(with: result)
                }
            }
        }
    }
#endif
