#if canImport(VideoToolbox)
    import Accelerate
    import CoreVideo
    import Foundation
    import TrailAndroidEmulatorControl
    import TrailRuntime

    /// Turns an Emulator host frame (RGB888 or RGBA8888, rows top-down) into an upright BGRA
    /// `CVPixelBuffer` the hardware encoder takes, and samples the visual-observation luma from it.
    /// Confined to one caller (the stream pipeline); buffers come from a pool per output size.
    final class AndroidEmulatorFrameConverter {
        private var pool: CVPixelBufferPool?
        private var poolSize = (width: 0, height: 0)
        /// BGRA at the frame's own size, used only when the frame needs a turn.
        private var scratch: vImage_Buffer?
        private var scratchSize = (width: 0, height: 0)

        deinit {
            if let scratch { free(scratch.data) }
        }

        /// The upright size of a `width`×`height` frame after `clockwiseTurns`.
        static func uprightSize(width: Int, height: Int, clockwiseTurns: Int) -> (width: Int, height: Int) {
            clockwiseTurns % 2 == 0 ? (width, height) : (height, width)
        }

        func upright(
            pixels: UnsafeRawPointer,
            format: AndroidEmulatorScreenPixelFormat,
            width: Int,
            height: Int,
            clockwiseTurns: Int
        ) throws -> CVPixelBuffer {
            guard width > 0, height > 0, let bytesPerPixel = format.bytesPerPixel else {
                throw Self.failure("frame_format_unsupported")
            }
            let turns = ((clockwiseTurns % 4) + 4) % 4
            let output = Self.uprightSize(width: width, height: height, clockwiseTurns: turns)
            let target = try pixelBuffer(width: output.width, height: output.height)
            CVPixelBufferLockBaseAddress(target, [])
            defer { CVPixelBufferUnlockBaseAddress(target, []) }
            guard let targetBase = CVPixelBufferGetBaseAddress(target) else {
                throw Self.failure("pixel_buffer_base_unavailable")
            }
            var destination = vImage_Buffer(
                data: targetBase,
                height: vImagePixelCount(output.height),
                width: vImagePixelCount(output.width),
                rowBytes: CVPixelBufferGetBytesPerRow(target)
            )
            var source = vImage_Buffer(
                data: UnsafeMutableRawPointer(mutating: pixels),
                height: vImagePixelCount(height),
                width: vImagePixelCount(width),
                rowBytes: width * bytesPerPixel
            )
            if turns == 0 {
                try Self.toBGRA(&source, format: format, into: &destination)
                return target
            }
            var bgra = try scratchBuffer(width: width, height: height)
            try Self.toBGRA(&source, format: format, into: &bgra)
            let black: [UInt8] = [0, 0, 0, 255]
            let status = vImageRotate90_ARGB8888(
                &bgra, &destination, Self.rotationConstant(clockwiseTurns: turns), black,
                vImage_Flags(kvImageNoFlags)
            )
            guard status == kvImageNoError else { throw Self.failure("rotate_failed", status: status) }
            return target
        }

        /// The bounded luma sample (`VisualObservationLimits`) of an upright BGRA buffer, with the
        /// same sampling and weights as the screenshot sampler so thresholds mean the same.
        static func luma(of buffer: CVPixelBuffer) throws -> Data {
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(buffer) else {
                throw failure("pixel_buffer_base_unavailable")
            }
            let width = CVPixelBufferGetWidth(buffer)
            let height = CVPixelBufferGetHeight(buffer)
            let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
            let pixels = base.assumingMemoryBound(to: UInt8.self)
            let sampleWidth = VisualObservationLimits.sampleWidth
            let sampleHeight = VisualObservationLimits.sampleHeight
            var output = [UInt8](repeating: 0, count: VisualObservationLimits.sampleByteCount)
            for sampleY in 0 ..< sampleHeight {
                let sourceY = min(height - 1, ((sampleY * 2 + 1) * height) / (sampleHeight * 2))
                for sampleX in 0 ..< sampleWidth {
                    let sourceX = min(width - 1, ((sampleX * 2 + 1) * width) / (sampleWidth * 2))
                    let pixel = pixels + sourceY * rowBytes + sourceX * 4
                    let blue = UInt16(pixel[0])
                    let green = UInt16(pixel[1])
                    let red = UInt16(pixel[2])
                    output[sampleY * sampleWidth + sampleX] = UInt8((54 * red + 183 * green + 19 * blue) >> 8)
                }
            }
            return Data(output)
        }

        /// vImage names turns counter-clockwise.
        static func rotationConstant(clockwiseTurns: Int) -> UInt8 {
            switch ((clockwiseTurns % 4) + 4) % 4 {
            case 1: UInt8(kRotate90DegreesClockwise)
            case 2: UInt8(kRotate180DegreesClockwise)
            case 3: UInt8(kRotate90DegreesCounterClockwise)
            default: UInt8(kRotate0DegreesClockwise)
            }
        }

        private static func toBGRA(
            _ source: inout vImage_Buffer,
            format: AndroidEmulatorScreenPixelFormat,
            into destination: inout vImage_Buffer
        ) throws {
            let status: vImage_Error = switch format {
            case .rgba8888:
                vImagePermuteChannels_ARGB8888(&source, &destination, [2, 1, 0, 3], vImage_Flags(kvImageNoFlags))
            default:
                vImageConvert_RGB888toBGRA8888(&source, nil, 255, &destination, false, vImage_Flags(kvImageNoFlags))
            }
            guard status == kvImageNoError else { throw failure("convert_failed", status: status) }
        }

        private func pixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
            if pool == nil || poolSize != (width, height) {
                let attributes: [CFString: Any] = [
                    kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey: width,
                    kCVPixelBufferHeightKey: height,
                    kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]() as CFDictionary,
                ]
                var created: CVPixelBufferPool?
                let status = CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &created)
                guard status == kCVReturnSuccess, let created else {
                    throw Self.failure("pixel_buffer_pool_failed", status: Int(status))
                }
                pool = created
                poolSize = (width, height)
            }
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool!, &buffer)
            guard status == kCVReturnSuccess, let buffer else {
                throw Self.failure("pixel_buffer_failed", status: Int(status))
            }
            return buffer
        }

        private func scratchBuffer(width: Int, height: Int) throws -> vImage_Buffer {
            if let scratch, scratchSize == (width, height) { return scratch }
            if let scratch { free(scratch.data) }
            scratch = nil
            var buffer = vImage_Buffer()
            let status = vImageBuffer_Init(
                &buffer, vImagePixelCount(height), vImagePixelCount(width), 32, vImage_Flags(kvImageNoFlags)
            )
            guard status == kvImageNoError else { throw Self.failure("scratch_failed", status: status) }
            scratch = buffer
            scratchSize = (width, height)
            return buffer
        }

        private static func failure(_ reason: String, status: Int = 0) -> TrailError {
            TrailError(
                code: .hostTransportUnavailable,
                message: "The Android Emulator frame could not be prepared for encoding.",
                retryable: true,
                details: [
                    .init(key: "operation", value: "android-emulator-frame-convert"),
                    .init(key: "reason", value: reason),
                    .init(key: "status", value: String(status)),
                ]
            )
        }
    }
#endif
