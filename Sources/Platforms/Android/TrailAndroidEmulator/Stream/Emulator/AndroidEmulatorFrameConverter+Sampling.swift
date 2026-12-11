#if canImport(VideoToolbox) || os(Linux)
    import Foundation
    import TrailRuntime

    /// What every host's frame converter shares: the upright size after a turn and the luma sample.
    extension AndroidEmulatorFrameConverter {
        /// The upright size of a `width`×`height` frame after `clockwiseTurns`.
        static func uprightSize(width: Int, height: Int, clockwiseTurns: Int) -> (width: Int, height: Int) {
            clockwiseTurns % 2 == 0 ? (width, height) : (height, width)
        }

        /// The bounded luma sample (`VisualObservationLimits`) of an upright `width`×`height` picture,
        /// read through `pixel(x, y) -> (red, green, blue)`, with the same sampling and weights as the
        /// screenshot sampler so thresholds mean the same.
        static func lumaSample(
            width: Int,
            height: Int,
            pixel: (Int, Int) -> (red: UInt8, green: UInt8, blue: UInt8)
        ) -> Data {
            let sampleWidth = VisualObservationLimits.sampleWidth
            let sampleHeight = VisualObservationLimits.sampleHeight
            var output = [UInt8](repeating: 0, count: VisualObservationLimits.sampleByteCount)
            for sampleY in 0 ..< sampleHeight {
                let sourceY = min(height - 1, ((sampleY * 2 + 1) * height) / (sampleHeight * 2))
                for sampleX in 0 ..< sampleWidth {
                    let sourceX = min(width - 1, ((sampleX * 2 + 1) * width) / (sampleWidth * 2))
                    let (red, green, blue) = pixel(sourceX, sourceY)
                    output[sampleY * sampleWidth + sampleX] = UInt8(
                        (54 * UInt16(red) + 183 * UInt16(green) + 19 * UInt16(blue)) >> 8
                    )
                }
            }
            return Data(output)
        }
    }
#endif
