#if !canImport(VideoToolbox)
    import Foundation

    /// Off the Mac an encoder frame is packed pixels in memory, rows top-down, in the layout the
    /// producer already has (the Android Emulator sends RGB888 or RGBA8888): the encoder converts to
    /// its own YUV layout in one pass, so no BGRA copy sits in between.
    package struct H264EncoderFrame: Sendable {
        package enum PixelFormat: Sendable, Hashable {
            case rgb24
            case rgba
            case bgra

            package var bytesPerPixel: Int {
                self == .rgb24 ? 3 : 4
            }
        }

        package let format: PixelFormat
        package let width: Int
        package let height: Int
        package let bytesPerRow: Int
        package let pixels: Data

        /// Nil when the bytes cannot hold `height` rows of `bytesPerRow`, or a row cannot hold
        /// `width` pixels.
        package init?(format: PixelFormat, width: Int, height: Int, bytesPerRow: Int, pixels: Data) {
            guard width > 0, height > 0,
                  bytesPerRow >= width * format.bytesPerPixel,
                  pixels.count >= bytesPerRow * height
            else { return nil }
            self.format = format
            self.width = width
            self.height = height
            self.bytesPerRow = bytesPerRow
            self.pixels = pixels
        }
    }

    /// A frame's presentation time, `value / timescale` seconds (the shape of `CMTime`).
    package struct H264PresentationTime: Sendable, Hashable {
        package let value: Int64
        package let timescale: Int32

        package init(value: Int64, timescale: Int32) {
            self.value = value
            self.timescale = timescale
        }
    }
#endif
