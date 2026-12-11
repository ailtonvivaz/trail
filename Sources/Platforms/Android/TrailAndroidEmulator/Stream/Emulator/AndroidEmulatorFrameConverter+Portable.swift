#if os(Linux)
    import Foundation
    import TrailAndroidEmulatorControl
    import TrailH264Encoding
    import TrailRuntime

    /// Turns an Emulator host frame (RGB888 or RGBA8888, rows top-down) into an upright encoder
    /// frame on Linux. The pixels are copied out at once: with the shared mapping the Emulator writes
    /// the next frame into the same bytes. The colour conversion is left to the encoder (one swscale
    /// pass into its YUV picture), so a frame that needs no turn is a plain copy.
    final class AndroidEmulatorFrameConverter {
        func upright(
            pixels: UnsafeRawPointer,
            format: AndroidEmulatorScreenPixelFormat,
            width: Int,
            height: Int,
            clockwiseTurns: Int
        ) throws -> H264EncoderFrame {
            guard width > 0, height > 0, let bytesPerPixel = format.bytesPerPixel else {
                throw Self.failure("frame_format_unsupported")
            }
            let encoderFormat: H264EncoderFrame.PixelFormat = format == .rgba8888 ? .rgba : .rgb24
            let turns = ((clockwiseTurns % 4) + 4) % 4
            let output = Self.uprightSize(width: width, height: height, clockwiseTurns: turns)
            let sourceRowBytes = width * bytesPerPixel
            let outputRowBytes = output.width * bytesPerPixel
            var data = Data(count: outputRowBytes * output.height)
            data.withUnsafeMutableBytes { raw in
                let target = raw.bindMemory(to: UInt8.self).baseAddress!
                let source = pixels.assumingMemoryBound(to: UInt8.self)
                if turns == 0 {
                    target.update(from: source, count: sourceRowBytes * height)
                    return
                }
                // out(x, y) = in(sourceX, sourceY), per turn (clockwise): 1 → (y, H-1-x),
                // 2 → (W-1-x, H-1-y), 3 → (W-1-y, x).
                for y in 0 ..< output.height {
                    let row = target + y * outputRowBytes
                    for x in 0 ..< output.width {
                        let (sourceX, sourceY) = switch turns {
                        case 1: (y, height - 1 - x)
                        case 2: (width - 1 - x, height - 1 - y)
                        default: (width - 1 - y, x)
                        }
                        let from = source + sourceY * sourceRowBytes + sourceX * bytesPerPixel
                        let to = row + x * bytesPerPixel
                        for channel in 0 ..< bytesPerPixel {
                            to[channel] = from[channel]
                        }
                    }
                }
            }
            guard let frame = H264EncoderFrame(
                format: encoderFormat,
                width: output.width,
                height: output.height,
                bytesPerRow: outputRowBytes,
                pixels: data
            ) else {
                throw Self.failure("frame_bytes_short")
            }
            return frame
        }

        /// The bounded luma sample of an upright frame (`lumaSample`, shared with the Mac).
        static func luma(of frame: H264EncoderFrame) throws -> Data {
            let bytesPerPixel = frame.format.bytesPerPixel
            let (redIndex, blueIndex) = frame.format == .bgra ? (2, 0) : (0, 2)
            return frame.pixels.withUnsafeBytes { raw in
                let pixels = raw.bindMemory(to: UInt8.self).baseAddress!
                return lumaSample(width: frame.width, height: frame.height) { x, y in
                    let pixel = pixels + y * frame.bytesPerRow + x * bytesPerPixel
                    return (red: pixel[redIndex], green: pixel[1], blue: pixel[blueIndex])
                }
            }
        }

        private static func failure(_ reason: String) -> TrailError {
            TrailError(
                code: .hostTransportUnavailable,
                message: "The Android Emulator frame could not be prepared for encoding.",
                retryable: true,
                details: [
                    .init(key: "operation", value: "android-emulator-frame-convert"),
                    .init(key: "reason", value: reason),
                ]
            )
        }
    }
#endif
