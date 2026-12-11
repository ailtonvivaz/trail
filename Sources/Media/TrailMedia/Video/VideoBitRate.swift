import CoreGraphics

/// How many bits a second an export spends: a full export keeps detail (at least 4 Mb/s); a
/// preview, small and only to be watched, spends a third of that per pixel.
enum VideoBitRate {
    static func average(_ canvas: CGSize, preview: Bool) -> Int {
        let pixels = Int(canvas.width * canvas.height)
        return preview ? max(800_000, pixels) : CaptureFrameGeometry.exportBitRate(canvas: canvas)
    }
}
