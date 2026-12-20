#if canImport(AVFoundation)
import Accelerate
import CoreVideo
import Foundation

/// Whether two decoded pictures show the same screen. A compressed stream redraws a still screen
/// with small differences (a new keyframe shifts the edge of a glyph), so the comparison tolerates
/// noise that stays low everywhere and rare overall, and nothing more: a blinking cursor, a clock
/// that ticks or one changed glyph differs.
///
/// Both pictures are 32-bit BGRA of the same size; pictures that cannot be read differ.
package enum VideoPictureComparison {
    /// The largest difference of one color byte that still counts as noise.
    package static let peakNoise: Float = 32

    package static func same(_ lhs: CVPixelBuffer, _ rhs: CVPixelBuffer) -> Bool {
        let width = CVPixelBufferGetWidth(lhs)
        let height = CVPixelBufferGetHeight(lhs)
        guard width > 0, height > 0,
              CVPixelBufferGetPixelFormatType(lhs) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetPixelFormatType(rhs) == kCVPixelFormatType_32BGRA,
              width == CVPixelBufferGetWidth(rhs), height == CVPixelBufferGetHeight(rhs),
              CVPixelBufferLockBaseAddress(lhs, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(lhs, .readOnly) }
        guard CVPixelBufferLockBaseAddress(rhs, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(rhs, .readOnly) }
        guard let left = CVPixelBufferGetBaseAddress(lhs), let right = CVPixelBufferGetBaseAddress(rhs) else {
            return false
        }
        let bytes = width * 4
        let leftStride = CVPixelBufferGetBytesPerRow(lhs)
        let rightStride = CVPixelBufferGetBytesPerRow(rhs)
        guard leftStride >= bytes, rightStride >= bytes else { return false }
        // The squared differences may add up to one per pixel before the pictures differ: noise
        // spread thin, never a changed region. Each sum is exact in Float (16384 terms of at most
        // 32 squared).
        let block = min(bytes, 16_384)
        return withUnsafeTemporaryAllocation(of: Float.self, capacity: 2 * block) { scratch in
            guard let x = scratch.baseAddress else { return false }
            let y = x.advanced(by: block)
            var budget = Float(width * height)
            for row in 0 ..< height {
                let lhsRow = left.advanced(by: row * leftStride).assumingMemoryBound(to: UInt8.self)
                let rhsRow = right.advanced(by: row * rightStride).assumingMemoryBound(to: UInt8.self)
                if memcmp(lhsRow, rhsRow, bytes) == 0 { continue }
                for offset in stride(from: 0, to: bytes, by: block) {
                    let count = vDSP_Length(min(block, bytes - offset))
                    vDSP_vfltu8(lhsRow.advanced(by: offset), 1, x, 1, count)
                    vDSP_vfltu8(rhsRow.advanced(by: offset), 1, y, 1, count)
                    vDSP_vsub(y, 1, x, 1, x, 1, count)
                    var peak: Float = 0
                    vDSP_maxmgv(x, 1, &peak, count)
                    if peak > peakNoise { return false }
                    var sum: Float = 0
                    vDSP_svesq(x, 1, &sum, count)
                    budget -= sum
                    if budget < 0 { return false }
                }
            }
            return true
        }
    }

    /// The size pictures are compared at: the longest side at most `longestSide`, the proportion
    /// kept. Small enough to compare in well under a millisecond, large enough that one changed
    /// glyph still shows.
    package static func comparisonSize(width: Int, height: Int, longestSide: Int = 720) -> (width: Int, height: Int) {
        let longest = max(width, height)
        guard longest > longestSide, longest > 0 else { return (width, height) }
        return (
            max(1, width * longestSide / longest),
            max(1, height * longestSide / longest)
        )
    }
}
#endif
