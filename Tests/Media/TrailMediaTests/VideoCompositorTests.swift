import CoreImage
import CoreVideo
import Testing
@testable import TrailMedia

@Suite("Video compositor")
struct VideoCompositorTests {
    @Test("The clean aperture locates the screen even when the segment size differs", arguments: [
        (-10.0, CGRect(x: 0, y: 20, width: 1179, height: 2556)),
        (10.0, CGRect(x: 0, y: 0, width: 1179, height: 2556)),
    ])
    func cleanAperture(verticalOffset: Double, expected: CGRect) throws {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/105
        let buffer = try paddedFrame()
        let aperture = [
            kCVImageBufferCleanApertureWidthKey: 1179.0,
            kCVImageBufferCleanApertureHeightKey: 2556.0,
            kCVImageBufferCleanApertureHorizontalOffsetKey: -2.5,
            kCVImageBufferCleanApertureVerticalOffsetKey: verticalOffset,
        ] as CFDictionary
        CVBufferSetAttachment(buffer, kCVImageBufferCleanApertureKey, aperture, .shouldPropagate)

        let screen = VideoCompositor.screenImage(buffer, visibleSize: CGSize(width: 1080, height: 1920))
        #expect(screen.extent == expected)
    }

    @Test("Without a clean aperture the segment's screen starts at the top left")
    func segmentSize() throws {
        let buffer = try paddedFrame()
        let screen = VideoCompositor.screenImage(buffer, visibleSize: CGSize(width: 1179, height: 2556))
        #expect(screen.extent == CGRect(x: 0, y: 20, width: 1179, height: 2556))
    }

    private func paddedFrame() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 1184, 2576, kCVPixelFormatType_32BGRA, nil, &buffer)
        try #require(status == kCVReturnSuccess)
        return try #require(buffer)
    }
}
